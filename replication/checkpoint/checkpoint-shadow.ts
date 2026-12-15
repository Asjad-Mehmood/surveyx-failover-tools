// Journal-boundary observation, not an outage promotion certificate.
// Disposable integration candidate; no production call sites or schema migrations.
import { createHash, randomUUID } from "node:crypto";
import type { Prisma, PrismaClient } from "@prisma/client";
type Tx = Prisma.TransactionClient;
type Expected = {sourceNode:string;targetNode:string;writerEpoch:string;targetEpoch:string;tables:number};
type Meta = {node:string;mode:string;epoch:string;role_policy:string};
type Boundary = {ms:string;snapshot:string;pending:boolean};
type Receipt = {receipt_id:string;previous_id:string|null;source_node:string;target_node:string;writer_epoch:string;target_epoch:string;source_boundary_ms:string;source_snapshot:string;schema_sha256:string;table_count:number;row_sha256:string;promotion_certified:boolean};
export const CREATE_SHADOW_SQL = [
 "CREATE TABLE sync.checkpoint_shadow (receipt_id uuid PRIMARY KEY, previous_id uuid UNIQUE REFERENCES sync.checkpoint_shadow(receipt_id), source_node text NOT NULL, target_node text NOT NULL, writer_epoch bigint NOT NULL CHECK(writer_epoch>0), target_epoch bigint NOT NULL CHECK(target_epoch>=0), source_boundary_ms bigint NOT NULL CHECK(source_boundary_ms>0), source_snapshot text NOT NULL, schema_sha256 text NOT NULL CHECK(schema_sha256 ~ '^[a-f0-9]{64}$'), table_count int NOT NULL CHECK(table_count>0), row_sha256 text NOT NULL CHECK(row_sha256 ~ '^[a-f0-9]{64}$'), recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(), promotion_certified boolean NOT NULL DEFAULT false CHECK(NOT promotion_certified))",
 "CREATE UNIQUE INDEX checkpoint_shadow_genesis ON sync.checkpoint_shadow((1)) WHERE previous_id IS NULL",
 "REVOKE ALL ON sync.checkpoint_shadow FROM PUBLIC"
];
const validEpoch=(x:string)=>/^(0|[1-9][0-9]{0,18})$/.test(x)&&BigInt(x)<=BigInt("9223372036854775807");
class Hold extends Error {}
function requireFact(ok:unknown, reason:string):asserts ok {if(!ok)throw new Hold(reason);}
async function lockAndCheck(tx:Tx, db:string, mode:string,node:string,epoch:string):Promise<void>{
 await tx.$executeRawUnsafe("SET LOCAL lock_timeout='2s'");
 await tx.$executeRawUnsafe("SET LOCAL statement_timeout='5s'");
 const names=await tx.$queryRawUnsafe<{db:string}[]>("SELECT current_database() AS db");
 requireFact(names[0]?.db===db,"not_disposable_lab");
 const rows=await tx.$queryRawUnsafe<{value:string}[]>("SELECT value FROM sync.meta WHERE key='mode' FOR UPDATE");
 requireFact(rows[0]?.value===mode,"mode_changed");
 const m=Object.fromEntries((await tx.$queryRawUnsafe<{key:string;value:string}[]>("SELECT key,value FROM sync.meta WHERE key IN ('node','mode','epoch','role_policy')")).map(r=>[r.key,r.value])) as Meta;
 requireFact(m.node===node&&m.epoch===epoch&&m.mode===mode&&m.role_policy==="owner-only-v1","identity_or_policy_changed");
}
async function schema(tx:Tx, count:number):Promise<{digest:string;tables:string[]}>{
 const coverage=await tx.$queryRawUnsafe<{missing:boolean;excluded:boolean}[]>("SELECT EXISTS(SELECT 1 FROM sync.uncaptured()) AS missing, EXISTS(SELECT 1 FROM sync.excluded) AS excluded");
 requireFact(coverage[0]?.missing===false&&coverage[0]?.excluded===false,"capture_incomplete");
 const rows=await tx.$queryRawUnsafe<{tbl:string;f:string}[]>("SELECT tbl,f FROM sync.schema_fingerprint() ORDER BY tbl COLLATE \"C\"");
 requireFact(rows.length===count&&rows.every(x=>x.tbl&&x.f),"table_count_changed");
 return {digest:createHash("sha256").update(JSON.stringify(rows)).digest("hex"),tables:rows.map(r=>r.tbl)};
}
async function rowDigest(tx:Tx,tables:string[]):Promise<string>{
 // Bounded synthetic fixture only. No application row values leave the database.
 await tx.$executeRawUnsafe("SET LOCAL TIME ZONE 'UTC'");
 await tx.$executeRawUnsafe("SET LOCAL DateStyle='ISO, YMD'");
 await tx.$executeRawUnsafe("SET LOCAL bytea_output='hex'");
 await tx.$executeRawUnsafe("SET LOCAL extra_float_digits=3");
 const records=[];
 for(const tbl of tables){
  const q='"'+tbl.replace(/"/g,'""')+'"';
  const r=await tx.$queryRawUnsafe<{n:number;digest:string}[]>(`SELECT count(*)::int AS n,encode(sha256(convert_to(COALESCE(string_agg(h,'' ORDER BY h COLLATE "C"),''),'UTF8')),'hex') AS digest FROM (SELECT encode(sha256(convert_to(to_jsonb(t)::text,'UTF8')),'hex') AS h FROM public.${q} t LIMIT 10001) q`);
  requireFact(r.length===1&&r[0].n<=10000&&/^[a-f0-9]{64}$/.test(r[0].digest),"row_digest_limit_or_invalid");
  records.push({tbl,n:r[0].n,digest:r[0].digest});
 }
 return createHash("sha256").update(JSON.stringify(records)).digest("hex");
}
const fields="receipt_id::text,previous_id::text,source_node,target_node,writer_epoch::text,target_epoch::text,source_boundary_ms::text,source_snapshot,schema_sha256,table_count,row_sha256,promotion_certified";
// Caller runs actual replication first and ensures no other sync/recovery operation
// runs in this disposable fixture. Source lock drains captured writes; target lock
// serializes replica applications. Neither lock is an independent outage fence.
// In this bounded synthetic fixture we compare row hashes under both role locks.
// This is not proof of production-wide capture, DDL exclusion or a wall-clock loss bound.
export async function recordShadowCheckpoint(source:PrismaClient,target:PrismaClient,e:Expected){
 try{
  requireFact(e.sourceNode&&e.targetNode&&e.sourceNode!==e.targetNode&&validEpoch(e.writerEpoch)&&e.writerEpoch!=="0"&&validEpoch(e.targetEpoch)&&Number.isSafeInteger(e.tables)&&e.tables>0,"invalid_expectation");
  const receipt=await source.$transaction(async st=>{
   await lockAndCheck(st,"sx_checkpoint_src","writer",e.sourceNode,e.writerEpoch);
   const sourceSchema=await schema(st,e.tables);
   const digest=sourceSchema.digest;
   const b=(await st.$queryRawUnsafe<Boundary[]>("SELECT floor(extract(epoch from statement_timestamp())*1000)::bigint::text AS ms,pg_current_snapshot()::text AS snapshot,EXISTS(SELECT 1 FROM sync.journal) AS pending"))[0];
   requireFact(b&&b.pending===false&&/^[1-9][0-9]*$/.test(b.ms)&&b.snapshot,"source_not_drained");
   const sourceRows=await rowDigest(st,sourceSchema.tables);
   const id=randomUUID();
   const saved=await target.$transaction(async tt=>{
    await lockAndCheck(tt,"sx_checkpoint_dst","replica",e.targetNode,e.targetEpoch);
    const pending=await tt.$queryRawUnsafe<{pending:boolean}[]>("SELECT EXISTS(SELECT 1 FROM sync.journal) AS pending");
    requireFact(pending[0]?.pending===false,"target_diverged");
    const targetSchema=await schema(tt,e.tables);
    requireFact(targetSchema.digest===digest,"schema_mismatch");
    requireFact(await rowDigest(tt,targetSchema.tables)===sourceRows,"row_digest_mismatch");
    await tt.$executeRawUnsafe("SET LOCAL synchronous_commit='on'");
    const durable=await tt.$queryRawUnsafe<{fsync:string;commit:string}[]>("SELECT current_setting('fsync') AS fsync,current_setting('synchronous_commit') AS commit");
    requireFact(durable[0]?.fsync==="on"&&durable[0]?.commit==="on","target_durability_unproven");
    const heads=await tt.$queryRawUnsafe<Receipt[]>(`SELECT ${fields} FROM sync.checkpoint_shadow p WHERE NOT EXISTS(SELECT 1 FROM sync.checkpoint_shadow n WHERE n.previous_id=p.receipt_id)`.replace("SELECT receipt_id","SELECT p.receipt_id"));
    requireFact(heads.length<=1,"checkpoint_history_ambiguous");
    const prior=heads[0];
    if(prior)requireFact(prior.source_node===e.sourceNode&&prior.target_node===e.targetNode&&prior.writer_epoch===e.writerEpoch&&prior.target_epoch===e.targetEpoch&&prior.schema_sha256===digest&&BigInt(b.ms)>BigInt(prior.source_boundary_ms)&&prior.promotion_certified===false,"checkpoint_regression_or_identity_change");
    const rows=await tt.$queryRawUnsafe<Receipt[]>(`INSERT INTO sync.checkpoint_shadow(receipt_id,previous_id,source_node,target_node,writer_epoch,target_epoch,source_boundary_ms,source_snapshot,schema_sha256,table_count,row_sha256) VALUES($1::uuid,$2::uuid,$3,$4,$5::bigint,$6::bigint,$7::bigint,$8,$9,$10,$11) RETURNING ${fields}`,id,prior?.receipt_id??null,e.sourceNode,e.targetNode,e.writerEpoch,e.targetEpoch,b.ms,b.snapshot,digest,e.tables,sourceRows);
    requireFact(rows.length===1&&rows[0].receipt_id===id&&rows[0].promotion_certified===false,"checkpoint_insert_unconfirmed");
    return rows[0];
   },{timeout:15000,maxWait:3000,isolationLevel:"ReadCommitted"});
   const confirmed=await target.$transaction(async tt=>{
    await lockAndCheck(tt,"sx_checkpoint_dst","replica",e.targetNode,e.targetEpoch);
    return (await tt.$queryRawUnsafe<Receipt[]>(`SELECT ${fields} FROM sync.checkpoint_shadow WHERE receipt_id=$1::uuid`,id))[0];
   },{timeout:8000,maxWait:3000,isolationLevel:"ReadCommitted"});
   requireFact(confirmed&&JSON.stringify(confirmed)===JSON.stringify(saved),"checkpoint_readback_mismatch");
   return confirmed;
  },{timeout:35000,maxWait:3000,isolationLevel:"ReadCommitted"});
  return {status:"shadow_recorded" as const,receipt,promotionCertified:false as const};
 }catch(err){return {status:"held" as const,reason:err instanceof Hold?err.message:"operation_failed_or_commit_unconfirmed",promotionCertified:false as const};}
}
