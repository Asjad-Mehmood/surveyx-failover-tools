#!/usr/bin/env bash
# Disposable checkpoint integration tests; never connects to production.
set -Eeuo pipefail
umask 077
[[ $EUID == 0 && -z ${DOCKER_HOST:-} && -z ${DOCKER_CONTEXT:-} && $(docker context show) == default ]]
root=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
image=sha256:21b12ff43dc03c047b8bc40c35034bbaea809a11ca6fc814d09050b5538b8845
[[ $(git hash-object "$root/checkpoint-shadow.ts") == 6706013cd5b383a0264fca850bb824624b5eead7 ]]
[[ $(git hash-object "$root/checkpoint-shadow.test.ts") == fc2d0fd5104ab7750102ecd21f81511aa443aad8 ]]
docker image inspect "$image" postgres:18 >/dev/null
[[ $(docker run --rm --pull=never --network none --entrypoint cat "$image" /app/lib/sync/worker.ts | git hash-object --stdin) == 031060a20594a53b3eba6bb6d83bdb9af5158095 ]]
pg= runner=
cleanup(){ [[ -z $runner ]] || docker rm -fv "$runner" >/dev/null 2>&1 || true; [[ -z $pg ]] || docker rm -fv "$pg" >/dev/null 2>&1 || true; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
pg=$(docker run -d --pull=never --network none --label surveyx.checkpoint-integration=true -e POSTGRES_HOST_AUTH_METHOD=trust -e POSTGRES_DB=postgres postgres:18 -c listen_addresses=127.0.0.1)
ready=false
for ((i=0;i<60;i++)); do
 if docker exec "$pg" pg_isready -h 127.0.0.1 -U postgres -d postgres >/dev/null 2>&1; then ready=true; break; fi
 sleep 1
done
[[ $ready == true && $(docker inspect --format '{{.HostConfig.NetworkMode}}' "$pg") == none ]]
runner=$(docker create --pull=never --network "container:$pg" --workdir /app --entrypoint node --env NODE_ENV=test --env TSX_TSCONFIG_PATH=/app/tsconfig.json --env SYNC_TEST_ADMIN_URL=postgresql://postgres@127.0.0.1:5432/postgres --mount "type=bind,src=$root,dst=/app/checkpoint-lab,readonly" "$image" --conditions=react-server --import tsx --test /app/checkpoint-lab/checkpoint-shadow.test.ts)
docker start -a "$runner"
[[ $(docker inspect --format '{{.State.ExitCode}}' "$runner") == 0 ]]
echo 'PASS: isolated checkpoint integration; production unchanged.'
echo 'HOLD: production checkpoint installation, hard fencing and promotion remain unverified.'
