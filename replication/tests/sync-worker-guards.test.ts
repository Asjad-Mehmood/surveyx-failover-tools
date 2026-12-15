import test from "node:test";
import assert from "node:assert/strict";
import type { Prisma } from "@prisma/client";
import { lockReplicaForApply, SyncStop } from "../lib/sync/worker";

type Fixture = {mode?: string; node?: string; epoch?: string; pending?: boolean | null; missingMode?: boolean};
function fixture(overrides: Fixture = {}) {
  const values = {mode:"replica",node:"replica-a",epoch:"13",pending:false,...overrides};
  const queries: string[] = [];
  const tx = {async $queryRawUnsafe(sql:string,...args:unknown[]) {
    queries.push(sql);
    if(sql.includes("WHERE key = 'mode' FOR UPDATE")) return values.missingMode?[]:[{value:values.mode}];
    if(sql.includes("WHERE key = $1")) return [{value:args[0]==="node"?values.node:values.epoch}];
    if(sql.includes("EXISTS(SELECT 1 FROM sync.journal)")) return values.pending===null?[]:[{pending:values.pending}];
    throw Error("unexpected query");
  }} as unknown as Prisma.TransactionClient;
  return {tx,queries};
}
const expected={node:"replica-a",epoch:"13"};
test("replica applies acquire exclusive role lock before checking identity and journal",async()=>{
  const f=fixture(); await lockReplicaForApply(f.tx,expected);
  assert.equal(f.queries.length,4);
  assert.match(f.queries[0],/FOR UPDATE/);
  assert.match(f.queries[3],/sync.journal/);
});
for(const [name,overrides] of [
  ["promoted target",{mode:"writer"}],
  ["fenced target",{mode:"fenced"}],
  ["missing mode",{missingMode:true}],
  ["replaced database",{node:"replica-b"}],
  ["changed epoch",{epoch:"14"}],
] as const) test(name+" is refused",async()=>{
  const f=fixture(overrides);
  await assert.rejects(lockReplicaForApply(f.tx,expected),(e:unknown)=>e instanceof SyncStop&&e.status==="refused");
});
for(const [name,overrides] of [["divergent journal",{pending:true}],["missing journal result",{pending:null}]] as const)
 test(name+" stops replication",async()=>{
  const f=fixture(overrides);
  await assert.rejects(lockReplicaForApply(f.tx,expected),(e:unknown)=>e instanceof SyncStop&&e.status==="failed");
});
for(const epoch of ["-1","1.5","9223372036854775808","01",""])
 test("invalid expected epoch "+JSON.stringify(epoch),async()=>{
  const f=fixture({epoch});
  await assert.rejects(lockReplicaForApply(f.tx,{...expected,epoch}),(e:unknown)=>e instanceof SyncStop&&e.status==="refused");
});
test("legacy epoch zero remains valid",async()=>{
  const f=fixture({epoch:"0"});
  await lockReplicaForApply(f.tx,{...expected,epoch:"0"});
});
