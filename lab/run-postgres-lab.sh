#!/usr/bin/env bash
# Disposable PostgreSQL 18 lab only. No production endpoints, host volumes, or exposed ports.
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
image=postgres:18
cid=
cleanup() {
  if [[ -n "$cid" ]]; then docker rm -f -v "$cid" >/dev/null || true; fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
# The default Docker daemon is required; reject a caller-selected remote daemon.
if [[ -n "${DOCKER_HOST:-}" || -n "${DOCKER_CONTEXT:-}" ]]; then
  echo "Use the local Docker daemon without an override" >&2; exit 2
fi
[[ "$(docker context show)" == default ]] || { echo "Use default local Docker context" >&2; exit 2; }
cid="$(docker run -d --network none --label surveyx.offline-lease-lab=true \
  -e POSTGRES_HOST_AUTH_METHOD=trust -e POSTGRES_DB=surveyx_offline_lease_lab "$image")"
[[ "$cid" =~ ^[0-9a-f]{64}$ ]] || { echo "Unexpected container id" >&2; exit 1; }
ready=false
for ((i=0;i<60;i++)); do
  # TCP loopback readiness avoids the image's temporary init-only Unix socket.
  if docker exec "$cid" pg_isready -h 127.0.0.1 -U postgres -d surveyx_offline_lease_lab >/dev/null 2>&1; then
    ready=true; break
  fi
  sleep 1
done
if [[ "$ready" != true ]]; then
  echo "Disposable PostgreSQL never became ready" >&2; exit 1
fi
docker cp writer-lease.lab.sql "$cid:/tmp/writer-lease.lab.sql"
docker cp writer-lease.test.sql "$cid:/tmp/writer-lease.test.sql"
docker exec "$cid" psql -X -U postgres -d surveyx_offline_lease_lab -f /tmp/writer-lease.test.sql
echo "PASS: disposable PostgreSQL lease assertions (not production certification)"
