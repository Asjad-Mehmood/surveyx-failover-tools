// Non-authoritative production checkpoint observation. No role or lease grants.
// Reuses the existing trusted sync connections and sync.meta; no new schema.
// Existing sync.applied entries remain the durable per-transaction receipts.
import { createHash, randomUUID } from "node:crypto";
import type { Prisma, PrismaClient } from "@prisma/client";
type Tx=Prisma.TransactionClient;
export type ShadowInput={sourceDb:string;sourceNode:string;targetNode:string;sourceEpoch:string;targetEpoch:string;holder:string;runId:string;tables:number};
type Row={key:string;value:string|null};
const key="checkpoint_shadow_v1";
export const READBACK_KEY="checkpoint_shadow_readback_v1";
const epoch=(v:string)=>/^(0|[1-9][0-9]{0,18})$/.test(v)&&BigInt(v)<=BigInt("9223372036854775807");
const hash=(v:string)=>createHash("sha256").update(v).digest("hex");
class Hold extends Error{}
function need(v:unknown,reason:string):asserts v{if(!v)throw new Hold(reason);}
async function limit(tx:Tx,source:boolean){
 await tx.$executeRawUnsafe("SET LOCAL lock_timeout='300ms'");
 await tx.$executeRawUnsafe("SET LOCAL statement_timeout='1500ms'");
 await tx.$executeRawUnsafe("SET LOCAL idle_in_transaction_session_timeout='4s'");
 if(source)await tx.$executeRawUnsafe("SET LOCAL transaction_timeout='6s'");
}
async function inspect(tx:Tx,mode:string,node:string,e:string,tables:number,dbName?:string){
 const m=await tx.$queryRawUnsafe<{value:string}[]>("SELECT value FROM sync.meta WHERE key='mode' FOR UPDATE NOWAIT");
 need(m[0]?.value===mode,"mode_changed");
 const rows=await tx.$queryRawUnsafe<Row[]>("SELECT key,value FROM sync.meta WHERE key IN ('node','epoch','mode','role_policy','schema_version')");
 const facts=Object.fromEntries(rows.map(r=>[r.key,r.value]));
 need(facts.node===node&&facts.epoch===e&&facts.mode===mode&&facts.role_policy==="owner-only-v1"&&facts.schema_version==="4","identity_or_policy_changed");
 const state=(await tx.$queryRawUnsafe<{db:string;pending:boolean;uncaptured:boolean;excluded:boolean;prepared:boolean}[]>("SELECT current_database() AS db,EXISTS(SELECT 1 FROM sync.journal) AS pending,EXISTS(SELECT 1 FROM sync.uncaptured()) AS uncaptured,EXISTS(SELECT 1 FROM sync.excluded) AS excluded,EXISTS(SELECT 1 FROM pg_prepared_xacts WHERE database=current_database()) AS prepared"))[0];
 need(state&&(!dbName||state.db===dbName),"unexpected_database");
 need(!state.pending&&!state.uncaptured&&!state.excluded&&!state.prepared,"journal_or_capture_or_prepared");
 const schema=await tx.$queryRawUnsafe<{tbl:string;f:string}[]>("SELECT tbl,f FROM sync.schema_fingerprint() ORDER BY tbl COLLATE \"C\"");
 need(schema.length===tables&&schema.every(x=>x.tbl&&x.f),"schema_count_changed");
 return {db:state.db,schemaSha256:hash(JSON.stringify(schema))};
}
export async function recordProductionShadow(source:PrismaClient,target:PrismaClient,e:ShadowInput){
 try{
  need((e.sourceDb==="surveyx_primary"&&e.tables===69)||(process.env.NODE_ENV==="test"&&e.sourceDb==="sx_checkpoint_src"&&e.tables===2),"unexpected_source_database_or_table_count");
  need(e.sourceNode&&e.targetNode&&e.sourceNode!==e.targetNode&&epoch(e.sourceEpoch)&&e.sourceEpoch!=="0"&&epoch(e.targetEpoch)&&e.holder&&e.runId&&Number.isSafeInteger(e.tables)&&e.tables>0,"invalid_expected_identity");
  const receipt=await source.$transaction(async st=>{
   await limit(st,true);
   const s=await inspect(st,"writer",e.sourceNode,e.sourceEpoch,e.tables,e.sourceDb);
   const lease=(await st.$queryRawUnsafe<{owned:boolean}[]>("SELECT COALESCE(split_part(value,'|',1)=$1 AND split_part(value,'|',2)::timestamptz>clock_timestamp()+interval '6 seconds',false) AS owned FROM sync.meta WHERE key='lock' FOR UPDATE NOWAIT",e.holder))[0];
   need(lease?.owned===true,"source_lease_unavailable");
   const boundary=(await st.$queryRawUnsafe<{ms:string;snapshot:string;pending:boolean}[]>("SELECT floor(extract(epoch FROM statement_timestamp())*1000)::bigint::text AS ms,pg_current_snapshot()::text AS snapshot,EXISTS(SELECT 1 FROM sync.journal) AS pending"))[0];
   need(boundary&&!boundary.pending&&/^[1-9][0-9]*$/.test(boundary.ms)&&boundary.snapshot,"source_boundary_unavailable");
   const saved=await target.$transaction(async tt=>{
    await limit(tt,false);
    const t=await inspect(tt,"replica",e.targetNode,e.targetEpoch,e.tables,e.sourceDb==="sx_checkpoint_src"?"sx_checkpoint_dst":undefined);
    need(t.schemaSha256===s.schemaSha256,"schema_mismatch");
    await tt.$executeRawUnsafe("SET LOCAL synchronous_commit='on'");
    const d=(await tt.$queryRawUnsafe<{fsync:string;commit:string}[]>("SELECT current_setting('fsync') AS fsync,current_setting('synchronous_commit') AS commit"))[0];
    need(d?.fsync==="on"&&d?.commit==="on","durability_unverified");
    const prior=(await tt.$queryRawUnsafe<{value:string|null}[]>("SELECT value FROM sync.meta WHERE key=$1 FOR UPDATE",key))[0]?.value??null;
    if(prior!==null){
     const p=JSON.parse(prior);
     need(p.format===1&&p.promotionCertified===false&&p.sourceCoverageCertified===false&&p.fenceCertified===false,"unexpected_prior_receipt");
     // A different epoch or database requires explicit checkpoint history review.
     need(p.sourceNode===e.sourceNode&&p.targetNode===e.targetNode&&p.writerEpoch===e.sourceEpoch&&p.targetEpoch===e.targetEpoch&&p.schemaSha256===s.schemaSha256&&/^[1-9][0-9]*$/.test(p.sourceBoundaryMs)&&BigInt(boundary.ms)>BigInt(p.sourceBoundaryMs),"checkpoint_history_changed");
    }
    const record={format:1,id:randomUUID(),previousSha256:prior===null?null:hash(prior),sourceNode:e.sourceNode,targetNode:e.targetNode,writerEpoch:e.sourceEpoch,targetEpoch:e.targetEpoch,sourceBoundaryMs:boundary.ms,sourceSnapshot:boundary.snapshot,schemaSha256:s.schemaSha256,tables:e.tables,runId:e.runId,journalEmptyObserved:true,promotionCertified:false,sourceCoverageCertified:false,fenceCertified:false};
    const encoded=JSON.stringify(record);
    const n=await tt.$executeRawUnsafe("INSERT INTO sync.meta(key,value) VALUES($1,$2) ON CONFLICT(key) DO UPDATE SET value=EXCLUDED.value WHERE sync.meta.value IS NOT DISTINCT FROM $3",key,encoded,prior);
    need(n===1,"checkpoint_compare_and_set_failed");
    return encoded;
   },{maxWait:500,timeout:3000,isolationLevel:"ReadCommitted"});
   // A separate target transaction verifies commit/readback. Not a proof of
   // cross-database equality, clock bounds, or independent writer termination.
   const readback=await target.$transaction(async tt=>{
    await limit(tt,false);
    const m=await tt.$queryRawUnsafe<{value:string}[]>("SELECT value FROM sync.meta WHERE key='mode' FOR SHARE NOWAIT");
    need(m[0]?.value==="replica","target_mode_changed_after_commit");
    const observed=Object.fromEntries((await tt.$queryRawUnsafe<Row[]>("SELECT key,value FROM sync.meta WHERE key IN ('node','epoch')")).map(r=>[r.key,r.value]));
    need(observed.node===e.targetNode&&observed.epoch===e.targetEpoch,"target_identity_changed_after_commit");
    return (await tt.$queryRawUnsafe<{value:string}[]>("SELECT value FROM sync.meta WHERE key=$1",key))[0]?.value;
   },{maxWait:500,timeout:1500,isolationLevel:"ReadCommitted"});
   need(readback===saved,"target_readback_unconfirmed");
   // Store a local readback marker only after the standby commit was confirmed.
   // If this transaction fails, no new local marker exists. A stale marker is not proof.
   await st.$executeRawUnsafe("SET LOCAL synchronous_commit='on'");
   const n=await st.$executeRawUnsafe("INSERT INTO sync.meta(key,value) VALUES($1,$2) ON CONFLICT(key) DO UPDATE SET value=EXCLUDED.value",READBACK_KEY,saved);
   need(n===1,"local_readback_marker_unconfirmed");
   return JSON.parse(saved);
  },{maxWait:500,timeout:6500,isolationLevel:"ReadCommitted"});
  return {status:"shadow_recorded" as const,receipt};
 }catch(err){
  return {status:"held" as const,reason:err instanceof Hold?err.message:"lock_timeout_or_unconfirmed_commit"};
 }
}
