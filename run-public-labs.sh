#!/usr/bin/env bash
# Standalone public lab runner. No private checkout, credentials or production role changes.
set -Eeuo pipefail
umask 077
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
[[ $EUID == 0 ]] || { echo 'Run with sudo'; exit 2; }
[[ -z ${DOCKER_HOST:-} && -z ${DOCKER_CONTEXT:-} && $(docker context show) == default ]] || exit 2
docker image inspect postgres:18 >/dev/null
for f in lab/run-postgres-lab.sh lab/run-checkpoint-store-lab.sh; do bash -n "$f"; done
echo '== Isolated lease tests =='
bash lab/run-postgres-lab.sh
echo '== Isolated checkpoint receipt tests =='
bash lab/run-checkpoint-store-lab.sh
echo '== Existing service status (read only) =='
for unit in surveyx-writer-heartbeat.timer surveyx-mcp-production-sync.timer surveyx-local-primary-backup.timer; do
 printf '%s: ' "$unit"; systemctl is-active "$unit" || true
done
echo 'PASS: public standalone lab preparation.'
echo 'HOLD: private replication candidate, production hard fencing and automatic activation are not performed.'
