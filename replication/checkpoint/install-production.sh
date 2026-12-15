#!/usr/bin/env bash
# Owner-run production shadow checkpoint installation. No lab test suites.
# No writer switch, schema migration, credentials export or promotion certificate.
set -Eeuo pipefail
umask 077
[[ $EUID == 0 ]] || { echo 'Run with sudo'; exit 2; }
[[ -z ${DOCKER_HOST:-} && -z ${DOCKER_CONTEXT:-} && $(docker context show) == default ]] || exit 2
base=sha256:21b12ff43dc03c047b8bc40c35034bbaea809a11ca6fc814d09050b5538b8845
candidate=
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
service=surveyx-digital-kml-webiste-main-wqylij
tag=surveyx-checkpoint-shadow:$(date -u +%Y%m%d%H%M%S)-$$
basetag=surveyx-checkpoint-build-base:$$
timer=surveyx-mcp-production-sync.timer
sync=surveyx-mcp-production-sync.service
guard=/usr/local/lib/surveyx-mcp/admin-sync.py
guard_hash=7d0b63e78ee3af91901912d30149a4d53d88041e04bfe0f1150ec3b98c9a7b1e
lock=/run/lock/surveyx-production-operation.lock
# Serialize this installer as well as participating production operations.
exec 8>/run/lock/surveyx-worker-release.lock
flock -n 8 || { echo 'Another release is running'; exit 2; }
[[ -f $guard && $(sha256sum "$guard" | cut -d ' ' -f 1) == "$guard_hash" ]] || { echo 'STOP: installed guard changed'; exit 2; }
[[ -f $lock && ! -L $lock ]] || { echo 'STOP: operation lock missing or unexpected'; exit 2; }
# Use the actual installed unit identified by the owner's service inventory.
preflight=surveyx-mcp-production-check.service
for unit in "$preflight" "$sync"; do
 [[ $(systemctl show "$unit" -p LoadState --value) == loaded ]] || { echo "STOP: missing unit $unit"; exit 2; }
 [[ $(systemctl show "$unit" -p ExecStart --value) == *"$guard"* ]] || { echo "STOP: guard mismatch for $unit"; exit 2; }
done
echo "Verified preflight unit: $preflight"
[[ $(docker node ls --format '{{.ID}}' | wc -l) == 1 ]]
[[ $(docker service inspect --format '{{.Spec.Mode.Replicated.Replicas}}' "$service") == 1 ]]
[[ $(git hash-object "$root/checkpoint-live.ts") == c31ab84b51a5a1ca01c65f8c4a8654b8e74a6ff3 ]] || { echo 'STOP: checkpoint source changed'; exit 2; }
docker image inspect "$base" >/dev/null
work=$(mktemp -d)
build_cleanup(){
 docker image rm "$basetag" >/dev/null 2>&1 || true
 rm -rf -- "$work"
}
trap build_cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
docker run --rm --pull=never --network none --entrypoint cat "$base" /app/lib/sync/worker.ts > "$work/worker.ts"
[[ $(git hash-object "$work/worker.ts") == 031060a20594a53b3eba6bb6d83bdb9af5158095 ]] || { echo 'STOP: deployed worker is not the reviewed version'; exit 2; }
[[ $(docker run --rm --pull=never --network none --entrypoint cat "$base" /app/scripts/sync-run.ts | git hash-object --stdin) == 48eb0ff7ea1e73dd6cd6c27ad785b54f12cd252b ]]
cp -- "$root/checkpoint-live.ts" "$work/checkpoint-live.ts"
python3 - "$work/worker.ts" <<'PY'
from pathlib import Path
import sys
p=Path(sys.argv[1])
s=p.read_text()
old='import { SYNC_SCHEMA_VERSION } from "@/lib/sync/install";'
assert s.count(old)==1
s=s.replace(old,old+'\nimport { recordProductionShadow } from "@/lib/sync/checkpoint-live";',1)
old='''      // Retention growth must be monitored until checkpoint-based GC is implemented.
    },{timeout:120_000,maxWait:10_000});
  } catch (err) {'''
new='''      // Retention growth must be monitored until checkpoint-based GC is implemented.
    },{timeout:120_000,maxWait:10_000});
    // Observe only the normal local-writer replication path while its lease is held.
    // This never certifies source coverage or changes the sync success/failure status.
    if (process.env.SYNC_ENABLED === "true" && sm === "writer" && fpa.size === 69 && runId) {
      try {
        const rows = await source.$queryRawUnsafe<{db:string}[]>("SELECT current_database() AS db");
        if (rows[0]?.db === "surveyx_primary") {
          await recordProductionShadow(source,target,{
            sourceDb:"surveyx_primary",sourceNode,targetNode,sourceEpoch,targetEpoch,
            holder,runId,tables:69
          });
        }
      } catch {
        // Observation unavailable. The previous receipt is not fresh evidence.
      }
    }
  } catch (err) {'''
assert s.count(old)==1
p.write_text(s.replace(old,new,1))
PY
worker_hash=$(git hash-object "$work/worker.ts")
docker tag "$base" "$basetag"
printf 'FROM %s\nCOPY --chown=node:node worker.ts checkpoint-live.ts /app/lib/sync/\n' "$basetag" > "$work/Dockerfile"
DOCKER_BUILDKIT=0 docker build --pull=false --network none -t "$tag" "$work"
candidate=$(docker image inspect --format '{{.Id}}' "$tag")
[[ $candidate != "$base" ]]
[[ $(docker run --rm --pull=never --network none --entrypoint cat "$candidate" /app/lib/sync/worker.ts | git hash-object --stdin) == "$worker_hash" ]]
[[ $(docker run --rm --pull=never --network none --entrypoint cat "$candidate" /app/lib/sync/checkpoint-live.ts | git hash-object --stdin) == c31ab84b51a5a1ca01c65f8c4a8654b8e74a6ff3 ]]
echo "Built checkpoint image: $candidate"
build_cleanup
trap - EXIT INT TERM
python3 - "$base" "$candidate" <<'PY'
import json,subprocess,sys
a,b=json.loads(subprocess.check_output(['docker','image','inspect',*sys.argv[1:]]))
assert {k:v for k,v in a['Config'].items() if k!='Image'}=={k:v for k,v in b['Config'].items() if k!='Image'}
x,y=a['RootFS']['Layers'],b['RootFS']['Layers']
assert y[:len(x)]==x and len(y)==len(x)+1
PY
task(){
 local want=$1 ids=()
 mapfile -t ids < <(docker ps -q --no-trunc --filter "label=com.docker.swarm.service.name=$service")
 [[ ${#ids[@]} == 1 && $(docker inspect --format '{{.Image}}' "${ids[0]}") == "$want" ]] || return 1
 printf '%s\n' "${ids[0]}"
}
check_writer(){
 local id
 id=$(task "$1") || return 1
 docker exec -i --workdir /app "$id" node --input-type=module - <<'JS'
import {PrismaClient} from '@prisma/client';
const db=new PrismaClient({log:[]});
try{
 const u=new URL(process.env.WRITER_CONTROL_URL);
 if(u.protocol!=='https:'||u.hostname!=='writer-authority.surveyxdigital.com'||u.username||u.password||u.port||!process.env.WRITER_CONTROL_TOKEN) throw Error();
 const r=await fetch(new URL('/state',u),{headers:{Authorization:'Bearer '+process.env.WRITER_CONTROL_TOKEN},redirect:'error',signal:AbortSignal.timeout(10000)});
 if(!r.ok) throw Error();
 const a=await r.json();
 if(a.state!=='LOCAL_ACTIVE'||a.writer!=='local'||a.epoch!==13) throw Error();
 const rows=await db.$transaction(async tx=>{
  await tx.$executeRawUnsafe('SET TRANSACTION READ ONLY');
  return tx.$queryRawUnsafe("SELECT current_database() AS db,max(value) FILTER(WHERE key='mode') AS mode,max(value) FILTER(WHERE key='epoch') AS epoch FROM sync.meta");
 },{maxWait:3000,timeout:8000});
 if(rows[0]?.db!=='surveyx_primary'||rows[0]?.mode!=='writer'||rows[0]?.epoch!=='13') throw Error();
 console.log('PASS: local writer, epoch 13, database read-only verification');
}catch{console.error('Writer verification failed');process.exitCode=1}
finally{await db.$disconnect()}
JS
}
marker_id(){
 local id
 id=$(task "$1") || return 1
 docker exec -i --workdir /app "$id" node --input-type=module - <<'JS'
import {PrismaClient} from '@prisma/client';
const db=new PrismaClient({log:[]});
try {
 const rows=await db.$transaction(async t=>{
  await t.$executeRawUnsafe('SET TRANSACTION READ ONLY');
  await t.$executeRawUnsafe("SET LOCAL statement_timeout='3s'");
  return t.$queryRawUnsafe("SELECT key,value FROM sync.meta WHERE key IN ('node','epoch','mode','checkpoint_shadow_readback_v1')");
 },{timeout:5000,maxWait:2000});
 const m=Object.fromEntries(rows.map(x=>[x.key,x.value]));
 if(!m.checkpoint_shadow_readback_v1){console.log('none');}
 else{
  const r=JSON.parse(m.checkpoint_shadow_readback_v1);
  if(r.format!==1||r.sourceNode!==m.node||r.writerEpoch!==m.epoch||m.mode!=='writer'||r.tables!==69||r.journalEmptyObserved!==true||r.promotionCertified!==false||r.sourceCoverageCertified!==false||r.fenceCertified!==false||typeof r.id!=='string'||!/^[a-f0-9-]{36}$/.test(r.id))throw Error();
  console.log(r.id);
 }
} catch {console.error('Checkpoint readback not available');process.exitCode=1;}
finally{await db.$disconnect()}
JS
}
guarded(){
 local unit=$1
 systemctl start "$unit" && [[ $(systemctl show "$unit" -p Result --value) == success && $(systemctl show "$unit" -p ExecMainStatus --value) == 0 ]]
}
wait_idle(){
 local unit=$1
 for ((i=0;i<120;i++)); do
  case "$(systemctl show "$unit" -p ActiveState --value)" in inactive|failed) return 0;; esac
  sleep 1
 done
 return 1
}
wait_task(){
 local want=$1
 for ((i=0;i<120;i++)); do
  local state
  state=$(docker service inspect --format '{{if .UpdateStatus}}{{.UpdateStatus.State}}{{end}}' "$service")
  if [[ $state == completed || $state == rollback_completed ]]; then
   if task "$want" >/dev/null && check_writer "$want"; then return 0; fi
  fi
  case "$state" in paused|rollback_paused) return 1;; esac
  sleep 2
 done
 return 1
}
public_ready(){
 for host in surveyxdigital.com www.surveyxdigital.com admin.surveyxdigital.com auth.surveyxdigital.com dashboard.surveyxdigital.com community.surveyxdigital.com blog.surveyxdigital.com support.surveyxdigital.com ai.surveyxdigital.com; do
  local code
  code=$(curl -fsS --connect-timeout 8 --max-time 15 -o /dev/null -w '%{http_code}' "https://$host/api/health/ready") || return 1
  [[ $code == 200 ]] || return 1
  printf '%s HTTP %s\n' "$host" "$code"
 done
}
# Restore the existing timer on all verified outcomes; never stop a running job.
systemctl is-active --quiet "$timer"
task "$base" >/dev/null
check_writer "$base"
before_marker=$(marker_id "$base") || before_marker=unavailable
changed=false
verified=false
lockheld=false
old_spec=
cleanup(){
 local rc=$?
 trap - EXIT INT TERM
 set +e
 if [[ $changed == true && $verified != true ]]; then
  echo 'RELEASE FAILED: checking whether original service can be restored safely.'
  if [[ $lockheld != true ]]; then
   if flock -w 120 9; then lockheld=true; fi
  fi
  if [[ $lockheld == true ]]; then
   if task "$base" >/dev/null && check_writer "$base"; then
    echo 'Original image is already active.'
    changed=false
   elif task "$candidate" >/dev/null && check_writer "$candidate" && [[ $(docker service inspect --format '{{.PreviousSpec.TaskTemplate.ContainerSpec.Image}}' "$service") == "$old_spec" ]]; then
    docker service rollback --detach=true "$service"
    if wait_task "$base"; then changed=false; fi
   else
    echo 'HOLD: task or authority is uncertain; no blind rollback.'
   fi
  fi
 fi
 [[ $lockheld != true ]] || flock -u 9
 if [[ $verified == true || $changed == false ]]; then
  if ! systemctl start "$timer"; then echo 'WARNING: restart the sync timer manually'; rc=1; fi
 else
  echo 'HOLD: sync timer stopped pending operator recovery. Do not force a database role switch.'
  rc=1
 fi
 exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
systemctl stop "$timer"
wait_idle "$sync"
wait_idle "$preflight"
guarded "$preflight"
guarded "$sync"
# Reuse the installed guard's common lock; do not replace the lock inode.
exec 9<>"$lock"
flock -w 120 9
lockheld=true
check_writer "$base"
old_spec=$(docker service inspect --format '{{.Spec.TaskTemplate.ContainerSpec.Image}}' "$service")
[[ -n $old_spec && $(docker image inspect --format '{{.Id}}' "$tag") == "$candidate" ]]
# Protect original local image from normal dangling-image pruning.
docker tag "$base" surveyx-worker-rollback:21b12ff43dc0
changed=true
docker service update --detach=true --no-resolve-image --image "$tag" "$service"
wait_task "$candidate"
public_ready
flock -u 9
lockheld=false
# Existing services enforce their own approval and lock. If either rejects,
# never modify its config to force acceptance; cleanup attempts rollback.
guarded "$preflight"
guarded "$sync"
check_writer "$candidate"
public_ready
systemctl start surveyx-writer-heartbeat.service
[[ $(systemctl show surveyx-writer-heartbeat.service -p Result --value) == success ]]
verified=true
after_marker=$(marker_id "$candidate") || after_marker=unavailable
echo 'PASS: production checkpoint hook installed; existing guarded preflight and sync completed.'
if [[ $before_marker != unavailable && $after_marker != unavailable && $after_marker != none && $after_marker != "$before_marker" ]]; then
 echo 'CHECKPOINT_SHADOW=NEW_STANDBY_RECEIPT_READBACK_RECORDED'
else
 echo 'CHECKPOINT_SHADOW=FIRST_NEW_RECEIPT_NOT_CONFIRMED'
 echo 'The hook is installed; normal sync continues. No stale marker is treated as new evidence.'
fi
echo 'SOURCE_COVERAGE_CERTIFIED=NO'
echo 'HARD_FENCE_CERTIFIED=NO'
echo 'AUTOMATIC_PROMOTION=OFF'
echo 'AUTOMATIC_FAILBACK=OFF'
echo 'Preserve this local image change in the private Dokploy source before rebuilding.'

