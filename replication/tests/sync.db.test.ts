// Sync prototype on two throwaway databases (docs/HYBRID-HOSTING.md, Phase 2).
// Needs SYNC_TEST_ADMIN_URL: a PostgreSQL connection allowed to CREATE/DROP DATABASE. Skips without it.
// Never point it at production: it drops and recreates sync_test_src and sync_test_dst.
import { test, before, after } from "node:test";
import assert from "node:assert/strict";
import { PrismaClient } from "@prisma/client";
import { INSTALL_SQL } from "@/lib/sync/install";
import { runSync } from "@/lib/sync/worker";

const admin = process.env.SYNC_TEST_ADMIN_URL;
const skip = !admin && "SYNC_TEST_ADMIN_URL not set";

let src: PrismaClient;
let dst: PrismaClient;

function dbUrl(name: string): string {
  const u = new URL(admin!);
  u.pathname = `/${name}`;
  return u.toString();
}

const SCHEMA = [
  `CREATE TABLE parent (id text PRIMARY KEY, name text NOT NULL UNIQUE, made timestamptz NOT NULL DEFAULT now(), data bytea, tags text[])`,
  `CREATE TABLE child (id text PRIMARY KEY, parent_id text NOT NULL REFERENCES parent(id) ON DELETE CASCADE, n int NOT NULL)`,
  `CREATE TABLE counter (id bigserial PRIMARY KEY, v text)`,
  `CREATE TABLE pair (a text, b text, note jsonb, PRIMARY KEY (a, b))`,
];

async function fresh(db: PrismaClient, mode: "writer" | "replica") {
  for (const t of ["pair", "counter", "child", "parent"]) await db.$executeRawUnsafe(`DROP TABLE IF EXISTS ${t} CASCADE`);
  await db.$executeRawUnsafe(`DROP SCHEMA IF EXISTS sync CASCADE`);
  for (const s of SCHEMA) await db.$executeRawUnsafe(s);
  for (const s of INSTALL_SQL) await db.$executeRawUnsafe(s);
  await db.$queryRawUnsafe(`SELECT * FROM sync.install_triggers()`);
  await db.$executeRawUnsafe(`UPDATE sync.meta SET value = $1 WHERE key = 'mode'`, mode);
}

async function reset() {
  await fresh(src, "writer");
  await fresh(dst, "replica");
}

async function checksum(db: PrismaClient): Promise<Record<string, string>> {
  const out: Record<string, string> = {};
  for (const t of ["parent", "child", "counter", "pair"]) {
    const r = await db.$queryRawUnsafe<{ c: string | null }[]>(`SELECT md5(string_agg(x::text, ',' ORDER BY x::text)) AS c FROM ${t} x`);
    out[t] = r[0].c ?? "empty";
  }
  return out;
}
const count = async (db: PrismaClient, sql: string) => (await db.$queryRawUnsafe<{ n: number }[]>(sql))[0].n;
const journal = (db: PrismaClient) => count(db, `SELECT COUNT(*)::int AS n FROM sync.journal`);

before(async () => {
  if (skip) return;
  const a = new PrismaClient({ datasourceUrl: admin });
  for (const n of ["sync_test_src", "sync_test_dst"]) {
    await a.$executeRawUnsafe(`DROP DATABASE IF EXISTS ${n} WITH (FORCE)`);
    await a.$executeRawUnsafe(`CREATE DATABASE ${n}`);
  }
  await a.$disconnect();
  src = new PrismaClient({ datasourceUrl: dbUrl("sync_test_src") });
  dst = new PrismaClient({ datasourceUrl: dbUrl("sync_test_dst") });
});

after(async () => {
  if (skip) return;
  await Promise.all([src.$disconnect(), dst.$disconnect()]);
});

test("insert, update, delete, cascade, key change, composite key and serial ids reach the replica", { skip }, async () => {
  await reset();
  await src.$executeRawUnsafe(`INSERT INTO parent (id, name, data, tags) VALUES ('p1','one','\\xdeadbeef', ARRAY['a','b']), ('p2','two',NULL,NULL)`);
  await src.$executeRawUnsafe(`INSERT INTO child VALUES ('c1','p1',1), ('c2','p1',2), ('c3','p2',3)`);
  await src.$executeRawUnsafe(`INSERT INTO counter (v) VALUES ('x'), ('y')`);
  await src.$executeRawUnsafe(`INSERT INTO pair VALUES ('a','b','{"k":1}')`);
  await src.$executeRawUnsafe(`UPDATE child SET n = 20 WHERE id = 'c2'`);
  await src.$executeRawUnsafe(`UPDATE parent SET id = 'p2b' WHERE id = 'p2'`.replace("p2b", "p2")); // no-op key
  await src.$executeRawUnsafe(`UPDATE pair SET b = 'c' WHERE a = 'a'`); // composite key change
  await src.$executeRawUnsafe(`DELETE FROM parent WHERE id = 'p1'`); // cascades to c1, c2

  const r = await runSync(src, dst);
  assert.equal(r.status, "ok", r.error);
  assert.deepEqual(await checksum(dst), await checksum(src));
  assert.equal(await count(dst, `SELECT COUNT(*)::int AS n FROM child`), 1);
  assert.equal(await journal(src), 0, "source journal pruned after the target committed");
  assert.equal(await journal(dst), 0, "applied changes are not captured again on the replica");

  const again = await runSync(src, dst);
  assert.equal(again.status, "idle");
  assert.equal(again.transactions, 0);
});

test("an open transaction is not taken until it commits", { skip }, async () => {
  await reset();
  let release!: () => void;
  const gate = new Promise<void>((r) => (release = r));
  let inserted!: () => void;
  const didInsert = new Promise<void>((r) => (inserted = r));
  const open = src.$transaction(async (tx) => {
    await tx.$executeRawUnsafe(`INSERT INTO parent (id, name) VALUES ('late','late')`);
    inserted();
    await gate;
  }, { timeout: 30_000 });
  await didInsert;
  await src.$executeRawUnsafe(`INSERT INTO parent (id, name) VALUES ('early','early')`);

  const first = await runSync(src, dst);
  assert.equal(first.status, "ok", first.error);
  assert.equal(first.transactions, 1);
  release();
  await open;
  const second = await runSync(src, dst);
  assert.equal(second.transactions, 1);
  assert.deepEqual(await checksum(dst), await checksum(src));
});

test("conflicting transactions apply in lock order, not start order", { skip }, async () => {
  await reset();
  await src.$executeRawUnsafe(`INSERT INTO parent (id, name) VALUES ('r','start')`);
  // A starts first and writes elsewhere; B changes r and commits; then A changes r and commits.
  let goA!: () => void;
  const gateA = new Promise<void>((r) => (goA = r));
  let aStarted!: () => void;
  const started = new Promise<void>((r) => (aStarted = r));
  const a = src.$transaction(async (tx) => {
    await tx.$executeRawUnsafe(`INSERT INTO counter (v) VALUES ('a-first')`);
    aStarted();
    await gateA;
    await tx.$executeRawUnsafe(`UPDATE parent SET name = 'from-A' WHERE id = 'r'`);
  }, { timeout: 30_000 });
  await started;
  await src.$executeRawUnsafe(`UPDATE parent SET name = 'from-B' WHERE id = 'r'`);
  goA();
  await a;

  const r = await runSync(src, dst);
  assert.equal(r.status, "ok", r.error);
  const name = await dst.$queryRawUnsafe<{ name: string }[]>(`SELECT name FROM parent WHERE id = 'r'`);
  assert.equal(name[0].name, "from-A");
  assert.deepEqual(await checksum(dst), await checksum(src));
});

test("a lost acknowledgement does not replay an old change over a newer one", { skip }, async () => {
  await reset();
  await src.$executeRawUnsafe(`INSERT INTO parent (id, name) VALUES ('k','v1')`);
  await src.$executeRawUnsafe(`CREATE TABLE sync.keep_test AS SELECT * FROM sync.journal`);
  assert.equal((await runSync(src, dst)).status, "ok");
  await src.$executeRawUnsafe(`UPDATE parent SET name = 'v2' WHERE id = 'k'`);
  assert.equal((await runSync(src, dst)).status, "ok");
  // the first batch's pruning "never happened": its journal rows come back
  await src.$executeRawUnsafe(`INSERT INTO sync.journal SELECT * FROM sync.keep_test`);
  await src.$executeRawUnsafe(`DROP TABLE sync.keep_test`);
  const r = await runSync(src, dst);
  assert.equal(r.status, "ok", r.error);
  const name = await dst.$queryRawUnsafe<{ name: string }[]>(`SELECT name FROM parent WHERE id = 'k'`);
  assert.equal(name[0].name, "v2");
  assert.equal(await journal(src), 0);
});

test("a failing transaction rolls back whole, keeps the journal, and retries after the fix", { skip }, async () => {
  await reset();
  // the replica already has the name 'dup' under another id (a clash the sync must not overwrite)
  await dst.$transaction(async (tx) => {
    await tx.$executeRawUnsafe(`SET LOCAL surveyx.applying = 'on'`);
    await tx.$executeRawUnsafe(`INSERT INTO parent (id, name) VALUES ('other','dup')`);
  });
  await src.$executeRawUnsafe(`INSERT INTO parent (id, name) VALUES ('ok1','fine')`);
  await src.$transaction([
    src.$executeRawUnsafe(`INSERT INTO parent (id, name) VALUES ('p','dup')`),
    src.$executeRawUnsafe(`INSERT INTO child VALUES ('c','p',1)`),
  ]);
  const r = await runSync(src, dst);
  assert.equal(r.status, "failed");
  assert.match(r.error!, /parent/);
  assert.equal(r.transactions, 1, "the transaction before the clash was applied");
  assert.equal(await count(dst, `SELECT COUNT(*)::int AS n FROM child`), 0, "nothing of the failed transaction");
  assert.equal(await journal(src), 2, "its changes stay in the source journal");
  const runs = await src.$queryRawUnsafe<{ status: string }[]>(`SELECT status FROM sync.runs ORDER BY id DESC LIMIT 1`);
  assert.equal(runs[0].status, "failed");

  await dst.$transaction(async (tx) => {
    await tx.$executeRawUnsafe(`SET LOCAL surveyx.applying = 'on'`);
    await tx.$executeRawUnsafe(`DELETE FROM parent WHERE id = 'other'`);
  });
  assert.equal((await runSync(src, dst)).status, "ok");
  assert.deepEqual(await checksum(dst), await checksum(src));
});

test("a schema difference stops the run before anything is applied", { skip }, async () => {
  await reset();
  await dst.$executeRawUnsafe(`ALTER TABLE child ADD COLUMN extra text`);
  await src.$executeRawUnsafe(`INSERT INTO parent (id, name) VALUES ('p','n')`);
  await src.$executeRawUnsafe(`INSERT INTO child VALUES ('c','p',1)`);
  const r = await runSync(src, dst);
  assert.equal(r.status, "failed");
  assert.match(r.error!, /child differs/);
  assert.equal(await count(dst, `SELECT COUNT(*)::int AS n FROM parent`), 0);
  assert.equal(await journal(src), 2);
});

test("the database fence: a replica refuses application writes", { skip }, async () => {
  await reset();
  await assert.rejects(dst.$executeRawUnsafe(`INSERT INTO parent (id, name) VALUES ('no','no')`), /SURVEYX_FENCED/);
  await src.$executeRawUnsafe(`UPDATE sync.meta SET value = 'fenced' WHERE key = 'mode'`);
  await assert.rejects(src.$executeRawUnsafe(`UPDATE parent SET name = 'x'`).then(() => src.$executeRawUnsafe(`INSERT INTO parent (id, name) VALUES ('f','f')`)), /SURVEYX_FENCED/);
  assert.equal(await count(dst, `SELECT COUNT(*)::int AS n FROM parent`), 0);
});

test("a fenced source can still be drained", { skip }, async () => {
  await reset();
  await src.$executeRawUnsafe(`INSERT INTO parent (id, name) VALUES ('last','last')`);
  await src.$executeRawUnsafe(`UPDATE sync.meta SET value = 'fenced' WHERE key = 'mode'`);
  const r = await runSync(src, dst);
  assert.equal(r.status, "ok", r.error);
  assert.equal(r.transactions, 1);
});

test("a replica with writes of its own is not overwritten", { skip }, async () => {
  await reset();
  // writes that got in while it was (wrongly) a writer
  await dst.$executeRawUnsafe(`UPDATE sync.meta SET value = 'writer' WHERE key = 'mode'`);
  await dst.$executeRawUnsafe(`INSERT INTO parent (id, name) VALUES ('mine','mine')`);
  await dst.$executeRawUnsafe(`UPDATE sync.meta SET value = 'replica' WHERE key = 'mode'`);
  await src.$executeRawUnsafe(`INSERT INTO parent (id, name) VALUES ('p','n')`);
  const r = await runSync(src, dst);
  assert.equal(r.status, "failed");
  assert.match(r.error!, /changes of its own/);
});

test("only writer to replica, and one run at a time", { skip }, async () => {
  await reset();
  await dst.$executeRawUnsafe(`UPDATE sync.meta SET value = 'writer' WHERE key = 'mode'`);
  assert.equal((await runSync(src, dst)).status, "refused");
  await reset();
  await src.$executeRawUnsafe(`UPDATE sync.meta SET value = 'replica' WHERE key = 'mode'`);
  assert.equal((await runSync(src, dst)).status, "refused");
  await reset();
  await src.$executeRawUnsafe(`UPDATE sync.meta SET value = 'someone|' || (now() + interval '10 minutes')::text WHERE key = 'lock'`);
  assert.equal((await runSync(src, dst)).status, "busy");
  await src.$executeRawUnsafe(`UPDATE sync.meta SET value = 'someone|' || (now() - interval '1 minute')::text WHERE key = 'lock'`);
  assert.equal((await runSync(src, dst)).status, "idle", "an expired lease is taken over");
});

test("small batches still carry whole transactions", { skip }, async () => {
  await reset();
  for (let i = 0; i < 5; i++) {
    await src.$transaction([
      src.$executeRawUnsafe(`INSERT INTO parent (id, name) VALUES ($1, $1)`, `p${i}`),
      src.$executeRawUnsafe(`INSERT INTO child VALUES ($1, $2, $3)`, `c${i}`, `p${i}`, i),
    ]);
  }
  const r = await runSync(src, dst, { batchTransactions: 2, batchBytes: 1 });
  assert.equal(r.status, "ok", r.error);
  assert.equal(r.transactions, 5);
  assert.equal(r.batches, 5);
  assert.deepEqual(await checksum(dst), await checksum(src));
});

test("TRUNCATE is refused on captured tables", { skip }, async () => {
  await reset();
  await assert.rejects(src.$executeRawUnsafe(`TRUNCATE counter`), /not synced/);
});

test("an update sends only the columns that changed; a no-op update sends nothing", { skip }, async () => {
  await reset();
  await src.$executeRawUnsafe(`INSERT INTO parent (id, name, data) VALUES ('big', 'big', decode(repeat('ab', 300000), 'hex'))`);
  assert.equal((await runSync(src, dst)).status, "ok");
  await src.$executeRawUnsafe(`UPDATE parent SET name = 'renamed' WHERE id = 'big'`);
  await src.$executeRawUnsafe(`UPDATE parent SET name = name WHERE id = 'big'`);
  const j = await src.$queryRawUnsafe<{ op: string; size: number }[]>(`SELECT op, octet_length(row::text)::int AS size FROM sync.journal`);
  assert.equal(j.length, 1, "the no-op update is not recorded");
  assert.equal(j[0].op, "P");
  assert.ok(j[0].size < 200, `patch is small (${j[0].size} bytes)`);
  const r = await runSync(src, dst);
  assert.equal(r.status, "ok", r.error);
  assert.ok(r.bytes < 200);
  assert.deepEqual(await checksum(dst), await checksum(src));
});

test("an update of a row the replica doesn't have stops the run", { skip }, async () => {
  await reset();
  await src.$executeRawUnsafe(`INSERT INTO parent (id, name) VALUES ('x', 'x')`);
  assert.equal((await runSync(src, dst)).status, "ok");
  await dst.$transaction(async (tx) => {
    await tx.$executeRawUnsafe(`SET LOCAL surveyx.applying = 'on'`);
    await tx.$executeRawUnsafe(`DELETE FROM parent WHERE id = 'x'`);
  });
  await src.$executeRawUnsafe(`UPDATE parent SET name = 'y' WHERE id = 'x'`);
  const r = await runSync(src, dst);
  assert.equal(r.status, "failed");
  assert.match(r.error!, /missing on the replica/);
});

test("a new table without the trigger, or on one side only, stops the run", { skip }, async () => {
  await reset();
  await src.$executeRawUnsafe(`CREATE TABLE extra (id text PRIMARY KEY)`);
  let r = await runSync(src, dst);
  assert.equal(r.status, "failed");
  assert.match(r.error!, /without the sync trigger on the source: extra/);
  await src.$queryRawUnsafe(`SELECT * FROM sync.install_triggers()`);
  r = await runSync(src, dst);
  assert.equal(r.status, "failed");
  assert.match(r.error!, /extra differs/);
  await dst.$executeRawUnsafe(`CREATE TABLE extra (id text PRIMARY KEY)`);
  await dst.$queryRawUnsafe(`SELECT * FROM sync.install_triggers()`);
  await src.$executeRawUnsafe(`INSERT INTO extra VALUES ('e1')`);
  r = await runSync(src, dst);
  assert.equal(r.status, "ok", r.error);
  await src.$executeRawUnsafe(`DROP TABLE extra`);
  await dst.$executeRawUnsafe(`DROP TABLE extra`);
});

test("the replica's id counters move past the ids it holds", { skip }, async () => {
  await reset();
  await src.$executeRawUnsafe(`INSERT INTO counter (v) SELECT 'v' || g FROM generate_series(1, 7) g`);
  assert.equal((await runSync(src, dst)).status, "ok");
  await dst.$executeRawUnsafe(`UPDATE sync.meta SET value = 'writer' WHERE key = 'mode'`);
  const id = await dst.$queryRawUnsafe<{ id: string }[]>(`INSERT INTO counter (v) VALUES ('after promotion') RETURNING id::text AS id`);
  assert.equal(id[0].id, "8");
});


// A separate authenticated login, not SET ROLE under the trusted owner.
test("restricted login cannot evade fencing or forge journal transaction identity", { skip }, async () => {
  await reset();
  const { randomBytes } = await import("node:crypto");
  const role = "sx_app_" + randomBytes(8).toString("hex");
  const pass = randomBytes(24).toString("hex");
  let app: PrismaClient | undefined;
  await src.$executeRawUnsafe(`CREATE ROLE "${role}" LOGIN PASSWORD '${pass}'`);
  try {
    await src.$executeRawUnsafe(`GRANT USAGE ON SCHEMA public TO "${role}"`);
    await src.$executeRawUnsafe(`GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.parent TO "${role}"`);
    const u = new URL(dbUrl("sync_test_src"));
    u.username = role;
    u.password = pass;
    app = new PrismaClient({ datasourceUrl: u.toString() });
    await app.$transaction(async (tx) => {
      await tx.$executeRawUnsafe("SET LOCAL surveyx.applying = 'on'");
      await tx.$executeRawUnsafe("SET LOCAL surveyx.txuuid = '00000000-0000-0000-0000-000000000001'");
      await tx.$executeRawUnsafe("INSERT INTO public.parent (id,name) VALUES ('app1','app1'), ('app2','app2')");
    });
    await app.$transaction(async (tx) => {
      await tx.$executeRawUnsafe("SET LOCAL surveyx.txuuid = '00000000-0000-0000-0000-000000000001'");
      await tx.$executeRawUnsafe("INSERT INTO public.parent (id,name) VALUES ('app3','app3')");
    });
    assert.equal(await journal(src), 3);
    assert.equal(await count(src, "SELECT count(DISTINCT txuuid)::int AS n FROM sync.journal"), 2);
    assert.equal((await runSync(src,dst)).status, "ok");
    assert.deepEqual(await checksum(src), await checksum(dst));
    await src.$executeRawUnsafe("UPDATE sync.meta SET value = 'replica' WHERE key = 'mode'");
    await assert.rejects(app.$transaction(async (tx) => {
      await tx.$executeRawUnsafe("SET LOCAL surveyx.applying = 'on'");
      await tx.$executeRawUnsafe("INSERT INTO public.parent (id,name) VALUES ('bypass','bypass')");
    }), /SURVEYX_FENCED/);
    await assert.rejects(app.$executeRawUnsafe("UPDATE sync.meta SET value = 'writer' WHERE key = 'mode'"));
    await assert.rejects(app.$executeRawUnsafe("ALTER TABLE public.parent DISABLE TRIGGER surveyx_sync_capture"));
    assert.equal(await count(src, "SELECT count(*)::int AS n FROM public.parent"), 3);
    await src.$executeRawUnsafe("ALTER TABLE public.parent DISABLE TRIGGER surveyx_sync_capture");
    assert.equal(await count(src, "SELECT count(*)::int AS n FROM sync.uncaptured() AS t WHERE t='parent'"), 1);
    await src.$executeRawUnsafe("ALTER TABLE public.parent ENABLE TRIGGER surveyx_sync_capture");
  } finally {
    await app?.$disconnect();
    await src.$executeRawUnsafe(`DROP OWNED BY "${role}"`);
    await src.$executeRawUnsafe(`DROP ROLE "${role}"`);
  }
});

test("fencing waits for an earlier write transaction to commit", { skip }, async () => {
  await reset();
  let release!: () => void;
  const hold = new Promise<void>(r => { release = r; });
  let ready!: () => void;
  const inserted = new Promise<void>(r => { ready = r; });
  const earlier = src.$transaction(async tx => {
    await tx.$executeRawUnsafe("INSERT INTO public.parent (id,name) VALUES ('before-fence','before-fence')");
    ready();
    await hold;
  }, { timeout: 15000 });
  await inserted;
  let finished = false;
  const fence = src.$queryRawUnsafe("SELECT sync.set_mode('fenced',ARRAY['writer'],NULL,'test')").then(r => { finished = true; return r; });
  try {
    await new Promise(r => setTimeout(r, 100));
    assert.equal(finished, false);
  } finally {
    release();
    await earlier;
    await fence;
  }
  await assert.rejects(src.$executeRawUnsafe("INSERT INTO public.parent (id,name) VALUES ('after-fence','after-fence')"), /SURVEYX_FENCED/);
  assert.equal(await journal(src), 1);
});
