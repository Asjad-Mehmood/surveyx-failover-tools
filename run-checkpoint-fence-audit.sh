#!/usr/bin/env bash
# Production readiness audit and isolated checkpoint/lease rehearsals.
# No production writer change, no lease certification, no service restart.
set -Eeuo pipefail
umask 077
[[ $EUID == 0 ]] || { echo 'Run with sudo'; exit 2; }
root=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$root"
bash -n replication/checkpoint/run-tests.sh
bash replication/checkpoint/run-tests.sh
bash -n run-public-labs.sh
bash run-public-labs.sh
echo '=== Production status (read only) ==='
for unit in surveyx-writer-heartbeat.timer surveyx-mcp-production-sync.timer surveyx-local-primary-backup.timer; do
 systemctl is-active "$unit"
done
service=surveyx-digital-kml-webiste-main-wqylij
mapfile -t ids < <(docker ps -q --filter "label=com.docker.swarm.service.name=$service")
[[ ${#ids[@]} == 1 ]]
[[ $(docker inspect --format '{{.Image}}' "${ids[0]}") == sha256:21b12ff43dc03c047b8bc40c35034bbaea809a11ca6fc814d09050b5538b8845 ]]
docker exec -i --workdir /app "${ids[0]}" node --input-type=module - <<'JS'
import {PrismaClient} from '@prisma/client';
const db=new PrismaClient({log:[]});
try {
 const facts=await db.$transaction(async t=>{
  await t.$executeRawUnsafe('SET TRANSACTION READ ONLY');
  return t.$queryRawUnsafe("SELECT current_database() AS db,current_setting('max_prepared_transactions') AS max_prepared_transactions,current_setting('transaction_timeout',true) AS transaction_timeout,EXISTS(SELECT 1 FROM pg_prepared_xacts WHERE database=current_database()) AS prepared, (SELECT rolsuper FROM pg_roles WHERE rolname=current_user) AS app_superuser, (SELECT count(*)::int FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='public' AND c.relkind IN ('r','p') AND pg_has_role(c.relowner,'USAGE')) AS accessible_owner_tables");
 });
 if(facts[0]?.db!=='surveyx_primary')throw Error();
 console.log(JSON.stringify(facts[0]));
} catch { console.error('Read-only fencing audit failed');process.exitCode=1; }
finally{await db.$disconnect()}
JS
echo 'PASS: isolated rehearsals and read-only production audit.'
echo 'HOLD: live checkpoint hook not installed; independent hard fence not established.'
echo 'AUTOMATIC_PROMOTION=OFF'
echo 'AUTOMATIC_FAILBACK=OFF'
