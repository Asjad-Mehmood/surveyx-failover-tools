#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
[[ $EUID == 0 ]] || exit 2
[[ -z ${DOCKER_HOST:-} && -z ${DOCKER_CONTEXT:-} && $(docker context show) == default ]] || exit 2
root=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
base=sha256:77dfaee45b3d0b40f8eddcc3cd63a57faec7a3e0472375263679a56e68bbef74
service=surveyx-digital-kml-webiste-main-wqylij
exec 9>/run/lock/surveyx-worker-stage.lock
flock -n 9
mapfile -t tasks < <(docker ps -q --filter "label=com.docker.swarm.service.name=$service")
[[ ${#tasks[@]} == 1 && $(docker inspect --format '{{.Image}}' "${tasks[0]}") == "$base" ]]
for pair in 'worker-hardening.patch.json 9491b2d9056aaaf900ca23813ec74bb52aac898b' 'tests/sync-worker-guards.test.ts 62a62e6d5a2dbba8c85fe6bf36581dbbde77a957' 'tests/sync.db.test.ts 17adc12102076ef3a8d01ea9ed789e837553f4ce'; do
 read -r f hash <<< "$pair"
 [[ $(git hash-object "$root/$f") == "$hash" ]]
done
work=$(mktemp -d)
pg= runner= passed=false
tag=surveyx-worker-candidate:031060a-$(date -u +%Y%m%d%H%M%S)-$$
basetag=surveyx-worker-stage-base:$$
cleanup(){
 [[ -z $runner ]] || docker rm -fv "$runner" >/dev/null 2>&1 || true
 [[ -z $pg ]] || docker rm -fv "$pg" >/dev/null 2>&1 || true
 docker image rm "$basetag" >/dev/null 2>&1 || true
 [[ $passed == true ]] || docker image rm "$tag" >/dev/null 2>&1 || true
 rm -rf "$work"
}
trap cleanup EXIT
docker image inspect postgres:18 >/dev/null
docker run --rm --pull=never --network none --entrypoint cat "$base" /app/lib/sync/worker.ts > "$work/original.ts"
python3 - "$work" "$root/worker-hardening.patch.json" <<'PY'
import pathlib,hashlib,json,sys
w=pathlib.Path(sys.argv[1]); p=json.loads(pathlib.Path(sys.argv[2]).read_text())
def blob(b): return hashlib.sha1(f"blob {len(b)}\0".encode()+b).hexdigest()
raw=(w/'original.ts').read_bytes()
assert blob(raw)==p['base_blob']=='67a895065bcc54300f28cb634635f535c3d61f07','baseline worker differs'
lines=raw.decode().split('\n')
for c in reversed(p['changes']):
 lines[c['start']:c['start']+c['remove']]=c['insert']
out='\n'.join(lines).encode()
assert blob(out)==p['result_blob']=='031060a20594a53b3eba6bb6d83bdb9af5158095'
(w/'worker.ts').write_bytes(out)
print('PASS: exact reviewed candidate reconstructed')
PY
for pair in 'lib/sync/install.ts 74dc60342934f64218562a7a80a7e2ccd51954e4' 'scripts/sync-run.ts 48eb0ff7ea1e73dd6cd6c27ad785b54f12cd252b' 'tsconfig.json d795e25d7cde002d8f5b30ddeabbfed6a3f83a47'; do
 read -r f hash <<< "$pair"
 actual=$(docker run --rm --pull=never --network none --entrypoint cat "$base" "/app/$f" | git hash-object --stdin)
 [[ $actual == "$hash" ]] || { echo "STOP: runtime dependency differs: $f"; exit 2; }
done
docker tag "$base" "$basetag"
printf 'FROM %s\nCOPY --chown=node:node worker.ts /app/lib/sync/worker.ts\n' "$basetag" > "$work/Dockerfile"
DOCKER_BUILDKIT=0 docker build --pull=false --network none -t "$tag" "$work"
candidate=$(docker image inspect --format '{{.Id}}' "$tag")
[[ $(docker run --rm --pull=never --network none --entrypoint cat "$candidate" /app/lib/sync/worker.ts | git hash-object --stdin) == 031060a20594a53b3eba6bb6d83bdb9af5158095 ]]
python3 - "$base" "$candidate" <<'PY'
import json,subprocess,sys
a,b=json.loads(subprocess.check_output(['docker','image','inspect',*sys.argv[1:]]))
assert {k:v for k,v in a['Config'].items() if k!='Image'}=={k:v for k,v in b['Config'].items() if k!='Image'},'runtime config differs'
PY
pg=$(docker run -d --pull=never --network none --label surveyx.worker-candidate-test=true -e POSTGRES_HOST_AUTH_METHOD=trust -e POSTGRES_DB=postgres postgres:18 -c listen_addresses=127.0.0.1)
ready=false
for ((i=0;i<60;i++)); do
 if docker exec "$pg" pg_isready -h 127.0.0.1 -U postgres -d postgres >/dev/null 2>&1; then ready=true; break; fi
 sleep 1
done
[[ $ready == true && $(docker inspect --format '{{.HostConfig.NetworkMode}}' "$pg") == none ]]
runner=$(docker create --pull=never --network "container:$pg" --workdir /app --entrypoint node --env NODE_ENV=test --env TSX_TSCONFIG_PATH=/app/tsconfig.json --env SYNC_TEST_ADMIN_URL=postgresql://postgres@127.0.0.1:5432/postgres --mount "type=bind,src=$root/tests,dst=/app/tests,readonly" "$candidate" --conditions=react-server --import tsx --test tests/sync-worker-guards.test.ts tests/sync.db.test.ts)
docker start -a "$runner"
[[ $(docker inspect --format '{{.State.ExitCode}}' "$runner") == 0 ]]
mapfile -t tasks < <(docker ps -q --filter "label=com.docker.swarm.service.name=$service")
[[ ${#tasks[@]} == 1 && $(docker inspect --format '{{.Image}}' "${tasks[0]}") == "$base" ]]
passed=true
printf 'PASS: candidate tests; production unchanged.\nBASE_IMAGE=%s\nCANDIDATE_IMAGE=%s\nCANDIDATE_TAG=%s\n' "$base" "$candidate" "$tag"
echo 'HOLD: production release and hard fencing not performed.'
