// Integration with the exact upgraded worker, using only disposable PostgreSQL.
// The runner supplies the fixed loopback URL inside a network-isolated container.
import test,{before,after,beforeEach} from "node:test";
import assert from "node:assert/strict";
import {PrismaClient} from "@prisma/client";
import {INSTALL_SQL} from "@/lib/sync/install";
import {runSync} from "@/lib/sync/worker";
import {CREATE_SHADOW_SQL,recordShadowCheckpoint} from "./checkpoint-shadow";
const url="postgresql://postgres@127.0.0.1:5432/postgres";
assert.equal(process.env.SYNC_TEST_ADMIN_URL,url,"only the disposable lab endpoint is allowed");
assert.equal(process.env.NODE_ENV,"test");
const expected={sourceNode:"lab-source",targetNode:"lab-target",writerEpoch:"13",targetEpoch:"12",tables:2};
const source=new PrismaClient({datasourceUrl:url.replace(/\/postgres$/,"/sx_checkpoint_src")});
const target=new PrismaClient({datasourceUrl:url.replace(/\/postgres$/,"/sx_checkpoint_dst")});
const pause=(ms:number)=>new Promise<void>(r=>setTimeout(r,ms));
async function initialize(db:PrismaClient,node:string,mode:string,epoch:string){
 const info=await db.$queryRawUnsafe<{db:string}[]>("SELECT current_database() AS db");
 assert.ok(["sx_checkpoint_src","sx_checkpoint_dst"].includes(info[0].db));
 await db.$executeRawUnsafe('DROP TABLE IF EXISTS public.child,public.parent CASCADE');
 await db.$executeRawUnsafe('DROP SCHEMA IF EXISTS sync CASCADE');
 await db.$executeRawUnsafe('CREATE TABLE parent(id text PRIMARY KEY,note text NOT NULL,at timestamptz NOT NULL DEFAULT now(),data bytea)');
 await db.$executeRawUnsafe('CREATE TABLE child(id int PRIMARY KEY,parent_id text REFERENCES parent(id) ON DELETE CASCADE,n int NOT NULL)');
 for(const sql of INSTALL_SQL)await db.$executeRawUnsafe(sql);
 await db.$queryRawUnsafe("SELECT * FROM sync.install_triggers()");
 for(const [k,v] of Object.entries({node,mode,epoch}))await db.$executeRawUnsafe("UPDATE sync.meta SET value=$2 WHERE key=$1",k,v);
}
before(async()=>{
 const admin=new PrismaClient({datasourceUrl:url});
 try{
  const info=await admin.$queryRawUnsafe<{db:string;version:string}[]>("SELECT current_database() AS db,current_setting('server_version_num') AS version");
  assert.equal(info[0].db,"postgres");
  assert.ok(Number(info[0].version)>=180000);
  const existing=await admin.$queryRawUnsafe<{n:number}[]>("SELECT count(*)::int AS n FROM pg_database WHERE datname IN ('sx_checkpoint_src','sx_checkpoint_dst')");
  assert.equal(existing[0].n,0,"test databases must not already exist");
  await admin.$executeRawUnsafe("CREATE DATABASE sx_checkpoint_src");
  await admin.$executeRawUnsafe("CREATE DATABASE sx_checkpoint_dst");
 }finally{await admin.$disconnect();}
});
after(async()=>{await Promise.all([source.$disconnect(),target.$disconnect()]);});
beforeEach(async()=>{
 await initialize(source,expected.sourceNode,"writer",expected.writerEpoch);
 await initialize(target,expected.targetNode,"replica",expected.targetEpoch);
 for(const sql of CREATE_SHADOW_SQL)await target.$executeRawUnsafe(sql);
 await source.$transaction(async tx=>{
  await tx.$executeRawUnsafe("INSERT INTO parent(id,note,data) VALUES('p','initial',decode('aabb','hex'))");
  await tx.$executeRawUnsafe("INSERT INTO child VALUES(1,'p',5)");
 });
 await replicate();
});
async function replicate(){
 const r=await runSync(source,target);
 assert.ok(r.status==="ok"||r.status==="idle",r.error);
}
async function count(){return (await target.$queryRawUnsafe<{n:number}[]>("SELECT count(*)::int AS n FROM sync.checkpoint_shadow"))[0].n;}
async function record(){const r=await recordShadowCheckpoint(source,target,expected);assert.equal(r.status,"shadow_recorded",JSON.stringify(r));if(r.status!=="shadow_recorded")throw Error("checkpoint held");assert.equal(r.promotionCertified,false);assert.equal(r.receipt.promotion_certified,false);return r.receipt;}
async function held(reason:string, e=expected){const r=await recordShadowCheckpoint(source,target,e);assert.equal(r.status,"held",JSON.stringify(r));if(r.status!=="held")throw Error("unsafe receipt recorded");assert.equal(r.reason,reason);assert.equal(r.promotionCertified,false);}
test("actual worker produces matching source and target; durable receipt is read back",async()=>{
 const r=await record();
 assert.equal(r.previous_id,null);assert.equal(r.writer_epoch,"13");assert.equal(r.target_epoch,"12");assert.equal(r.table_count,2);
 assert.match(r.row_sha256,/^[a-f0-9]{64}$/);
 const separate=new PrismaClient({datasourceUrl:url.replace(/\/postgres$/,"/sx_checkpoint_dst")});
 try{
  const rows=await separate.$queryRawUnsafe<{id:string;certified:boolean}[]>("SELECT receipt_id::text AS id,promotion_certified AS certified FROM sync.checkpoint_shadow");
  assert.deepEqual(rows,[{id:r.receipt_id,certified:false}]);
 }finally{await separate.$disconnect();}
});
test("successive replicated changes extend the checkpoint chain",async()=>{
 const a=await record();
 await source.$executeRawUnsafe("UPDATE child SET n=6 WHERE id=1");
 await replicate();await pause(5);
 const b=await record();
 assert.equal(b.previous_id,a.receipt_id);assert.notEqual(a.row_sha256,b.row_sha256);
 assert.ok(BigInt(b.source_boundary_ms)>BigInt(a.source_boundary_ms));assert.equal(await count(),2);
});
test("unsynchronized source write prevents a receipt",async()=>{
 await source.$executeRawUnsafe("UPDATE child SET n=7 WHERE id=1");
 await held("source_not_drained");assert.equal(await count(),0);
 await replicate();await record();
});
test("matching journal counts do not hide a replica row divergence",async()=>{
 await target.$transaction(async tx=>{await tx.$executeRawUnsafe("SET LOCAL surveyx.applying='on'");await tx.$executeRawUnsafe("UPDATE child SET n=99 WHERE id=1");});
 await held("row_digest_mismatch");assert.equal(await count(),0);
});
test("schema drift prevents a receipt",async()=>{
 await target.$executeRawUnsafe("ALTER TABLE child ADD COLUMN other int");
 await held("schema_mismatch");assert.equal(await count(),0);
});
test("disabled source capture trigger prevents a receipt",async()=>{
 await source.$executeRawUnsafe("ALTER TABLE child DISABLE TRIGGER surveyx_sync_capture");
 await held("capture_incomplete");assert.equal(await count(),0);
});
test("changed source or target identity and epoch are refused",async()=>{
 await held("identity_or_policy_changed",{...expected,writerEpoch:"14"});
 await held("identity_or_policy_changed",{...expected,targetNode:"wrong-target"});
 await held("identity_or_policy_changed",{...expected,targetEpoch:"11"});
 assert.equal(await count(),0);
});
test("target writer is refused",async()=>{
 await target.$executeRawUnsafe("UPDATE sync.meta SET value='writer' WHERE key='mode'");
 await held("mode_changed");assert.equal(await count(),0);
});
test("a replica with its own journal is refused",async()=>{
 await target.$executeRawUnsafe("UPDATE sync.meta SET value='writer' WHERE key='mode'");
 await target.$executeRawUnsafe("UPDATE child SET n=100 WHERE id=1");
 await target.$executeRawUnsafe("UPDATE sync.meta SET value='replica' WHERE key='mode'");
 await held("target_diverged");assert.equal(await count(),0);
});
test("an open captured writer transaction prevents boundary certification",async()=>{
 let release!:()=>void,entered!:()=>void;
 const gate=new Promise<void>(r=>{release=r;});
 const ready=new Promise<void>(r=>{entered=r;});
 const writer=source.$transaction(async tx=>{await tx.$executeRawUnsafe("UPDATE child SET n=8 WHERE id=1");entered();await gate;},{timeout:15000});
 try{
  await Promise.race([ready,writer.then(()=>{throw Error("writer exited early");})]);
  await held("operation_failed_or_commit_unconfirmed");assert.equal(await count(),0);
 }finally{release();await writer;}
 await replicate();await record();
});
test("a regressed clock boundary is held",async()=>{
 await record();
 await target.$executeRawUnsafe("UPDATE sync.checkpoint_shadow SET source_boundary_ms=9000000000000000");
 await held("checkpoint_regression_or_identity_change");assert.equal(await count(),1);
});
test("receipt cannot be promoted to a certificate, and a new reader sees the committed row",async()=>{
 const r=await record();
 await assert.rejects(target.$executeRawUnsafe("UPDATE sync.checkpoint_shadow SET promotion_certified=true"));
 assert.equal(await count(),1);
 const rows=await target.$queryRawUnsafe<{id:string;certified:boolean}[]>("SELECT receipt_id::text AS id,promotion_certified AS certified FROM sync.checkpoint_shadow");
 assert.deepEqual(rows,[{id:r.receipt_id,certified:false}]);
});
