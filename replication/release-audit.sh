#!/usr/bin/env bash
# Read-only production release audit. Does not change images, credentials, roles or timers.
set -Eeuo pipefail
umask 077
[[ $EUID == 0 ]] || { echo 'Run with sudo'; exit 2; }
[[ -z ${DOCKER_HOST:-} && -z ${DOCKER_CONTEXT:-} && $(docker context show) == default ]] || exit 2
[[ $# == 1 && $1 =~ ^sha256:[a-f0-9]{64}$ ]] || { echo 'Provide the tested candidate image ID'; exit 2; }
base=sha256:77dfaee45b3d0b40f8eddcc3cd63a57faec7a3e0472375263679a56e68bbef74
candidate=$1
service=surveyx-digital-kml-webiste-main-wqylij
mapfile -t tasks < <(docker ps -q --filter "label=com.docker.swarm.service.name=$service")
[[ ${#tasks[@]} == 1 && $(docker inspect --format '{{.Image}}' "${tasks[0]}") == "$base" ]] || { echo 'STOP: production baseline differs'; exit 2; }
docker image inspect "$base" "$candidate" >/dev/null
actual=$(docker run --rm --pull=never --network none --entrypoint cat "$candidate" /app/lib/sync/worker.ts | git hash-object --stdin)
[[ $actual == 031060a20594a53b3eba6bb6d83bdb9af5158095 ]] || { echo 'STOP: candidate worker differs'; exit 2; }
python3 - "$base" "$candidate" <<'PY'
import hashlib,json,pathlib,re,subprocess,sys
base,candidate=sys.argv[1:]
old,new=json.loads(subprocess.check_output(['docker','image','inspect',base,candidate]))
assert old['Id']==base and new['Id']==candidate and base!=candidate
assert {k:v for k,v in old['Config'].items() if k!='Image'}=={k:v for k,v in new['Config'].items() if k!='Image'},'Runtime config differs'
a=old['RootFS']['Layers'];b=new['RootFS']['Layers']
assert b[:len(a)]==a and len(b)==len(a)+1,'Unexpected candidate filesystem layers'
print('PASS: exact candidate worker, base layers and runtime configuration')
print('BASE_IMAGE='+base);print('CANDIDATE_IMAGE='+candidate)
# Read only fixed systemd metadata. Do not print full unit arguments or raw script contents.
units=('surveyx-mcp-production-sync.service','surveyx-mcp-production-preflight.service')
paths=set()
for unit in units:
 print(unit)
 for prop in ('ActiveState','Result','FragmentPath'):
  val=subprocess.check_output(['systemctl','show',unit,'-p',prop,'--value'],text=True).strip()
  print(' ',prop+':',val)
 raw=subprocess.check_output(['systemctl','show',unit,'-p','ExecStart','--value'],text=True)
 for p in re.findall(r'/(?:usr/local|opt|etc/surveyx[^/\s]*)/[A-Za-z0-9_./-]+',raw):
  if p.startswith('/etc/') and not p.endswith(('.py','.sh')): continue
  f=pathlib.Path(p)
  if f.is_file() and f.stat().st_size<=524288: paths.add(f)
 if not paths: print('  no script path resolved')
for f in sorted(paths):
 data=f.read_bytes()
 print('GUARD_SCRIPT',f,'sha256='+hashlib.sha256(data).hexdigest())
 print('  exact_base_pin:',base.encode() in data,'candidate_pin:',candidate.encode() in data)
 for marker in (b'approved',b'release',b'flock',b'docker exec',b'docker run',b'image_id',b'expected_image'):
  print(' ',marker.decode()+':',marker.lower() in data.lower())
 # Only path-shaped release/guard references, never values or environment contents.
 for path in sorted(set(re.findall(rb'/(?:etc|var/lib|run|usr/local|opt)/[A-Za-z0-9_./-]+',data))):
  if re.search(rb'(?:release|approv|lock|guard)',path,re.I) and not re.search(rb'(?:token|secret|credential|password|key)',path,re.I):
   print('  release_ref:',path.decode())
print('HOLD: no production service update, no release approval changed.')
PY
echo 'Existing timers:'
for unit in surveyx-writer-heartbeat.timer surveyx-mcp-production-sync.timer surveyx-local-primary-backup.timer; do
 printf '%s: ' "$unit"; systemctl is-active "$unit" || true
done
echo 'PASS: release audit complete; share the sanitized output only.'
