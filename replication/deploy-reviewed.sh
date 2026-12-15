#!/usr/bin/env bash
# Owner-run, single-node controlled website image rollout. No database role changes.
# Preserves the installed guard and original Swarm service specification for rollback.
set -Eeuo pipefail
umask 077
[[ $EUID == 0 ]] || { echo 'Run with sudo'; exit 2; }
[[ -z ${DOCKER_HOST:-} && -z ${DOCKER_CONTEXT:-} && $(docker context show) == default ]] || exit 2
base=sha256:77dfaee45b3d0b40f8eddcc3cd63a57faec7a3e0472375263679a56e68bbef74
candidate=sha256:21b12ff43dc03c047b8bc40c35034bbaea809a11ca6fc814d09050b5538b8845
service=surveyx-digital-kml-webiste-main-wqylij
tag=surveyx-worker-candidate:031060a-20261215145530-672080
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
# Discover the actual installed preflight unit, rather than guessing its name.
# Only a unique loaded SurveyX preflight unit invoking the reviewed guard is accepted.
mapfile -t preflight_candidates < <(
 {
  systemctl list-unit-files --type=service --no-legend --no-pager 'surveyx*' 
  systemctl list-units --all --type=service --plain --no-legend --no-pager 'surveyx*'
 } | awk '{print $1}' | grep -E '^surveyx[-A-Za-z0-9_.]*preflight[-A-Za-z0-9_.]*\.service[[ $(docker node ls --format '{{.ID}}' | wc -l) == 1 ]]
[[ $(docker service inspect --format '{{.Spec.Mode.Replicated.Replicas}}' "$service") == 1 ]]
[[ $(docker image inspect --format '{{.Id}}' "$tag") == "$candidate" ]]
docker image inspect "$base" "$candidate" >/dev/null
[[ $(docker run --rm --pull=never --network none --entrypoint cat "$candidate" /app/lib/sync/worker.ts | git hash-object --stdin) == 031060a20594a53b3eba6bb6d83bdb9af5158095 ]]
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
# Run only with existing production timer active, and restore that state on all
# verified outcomes. Never disable it or clear a lease. Stop the timer, not jobs.
systemctl is-active --quiet "$timer"
task "$base" >/dev/null
check_writer "$base"
systemctl stop "$timer"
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
docker tag "$base" surveyx-worker-rollback:77dfaee45b3d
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
echo 'PASS: production candidate rollout and existing guarded preflight/sync.'
echo 'AUTOMATIC_PROMOTION=OFF'
echo 'AUTOMATIC_FAILBACK=OFF'
echo 'The local Swarm image change is not a Dokploy source release; preserve and reconcile it before future rebuilds.'
 | sort -u || true
)
matches=()
for unit in "${preflight_candidates[@]}"; do
 [[ $(systemctl show "$unit" -p LoadState --value) == loaded ]] || continue
 raw=$(systemctl show "$unit" -p ExecStart --value)
 if [[ $raw == *"$guard"* ]]; then matches+=("$unit"); fi
done
if [[ ${#matches[@]} != 1 ]]; then
 echo 'STOP: unable to uniquely identify the installed guarded preflight service.'
 printf 'Discovered preflight unit: %s\n' "${preflight_candidates[@]}"
 systemctl list-unit-files --type=service --no-legend --no-pager 'surveyx*' | awk '{print $1}'
 exit 2
fi
preflight=${matches[0]}
[[ $(systemctl show "$sync" -p LoadState --value) == loaded ]] || { echo 'STOP: sync service missing'; exit 2; }
[[ $(systemctl show "$sync" -p ExecStart --value) == *"$guard"* ]] || { echo 'STOP: sync guard mismatch'; exit 2; }
echo "Verified preflight unit: $preflight"
[[ $(docker node ls --format '{{.ID}}' | wc -l) == 1 ]]
[[ $(docker service inspect --format '{{.Spec.Mode.Replicated.Replicas}}' "$service") == 1 ]]
[[ $(docker image inspect --format '{{.Id}}' "$tag") == "$candidate" ]]
docker image inspect "$base" "$candidate" >/dev/null
[[ $(docker run --rm --pull=never --network none --entrypoint cat "$candidate" /app/lib/sync/worker.ts | git hash-object --stdin) == 031060a20594a53b3eba6bb6d83bdb9af5158095 ]]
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
# Run only with existing production timer active, and restore that state on all
# verified outcomes. Never disable it or clear a lease. Stop the timer, not jobs.
systemctl is-active --quiet "$timer"
task "$base" >/dev/null
check_writer "$base"
systemctl stop "$timer"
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
docker tag "$base" surveyx-worker-rollback:77dfaee45b3d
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
echo 'PASS: production candidate rollout and existing guarded preflight/sync.'
echo 'AUTOMATIC_PROMOTION=OFF'
echo 'AUTOMATIC_FAILBACK=OFF'
echo 'The local Swarm image change is not a Dokploy source release; preserve and reconcile it before future rebuilds.'
