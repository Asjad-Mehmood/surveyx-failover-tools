#!/usr/bin/env bash
# Read-only diagnosis of intermittent production synchronization failures.
# Output only classifications and timestamps; never raw errors, URLs or row data.
set -Eeuo pipefail
[[ $EUID == 0 ]] || { echo 'Run with sudo'; exit 2; }
[[ -z ${DOCKER_HOST:-} && -z ${DOCKER_CONTEXT:-} && $(docker context show) == default ]]
mapfile -t ids < <(docker ps -q --filter label=com.docker.swarm.service.name=surveyx-digital-ht4x8k)
[[ ${#ids[@]} == 1 ]] || { echo 'STOP: local database container not unique'; exit 2; }
echo '=== Recent local replication runs (sanitized) ==='
docker exec -i -u postgres -e PGOPTIONS='-c default_transaction_read_only=on -c statement_timeout=5000' "${ids[0]}" sh -c 'exec psql -X -w -U "${POSTGRES_USER:-postgres}" -d surveyx_primary -v ON_ERROR_STOP=1 -P pager=off' <<'SQL' || echo 'Local run history could not be read with existing database access.'
SELECT to_char(started_at AT TIME ZONE 'Asia/Karachi','MM-DD HH24:MI:SS') AS pkt,
       status,
       round(extract(epoch FROM finished_at-started_at)) AS seconds,
       transactions AS tx,
       CASE
         WHEN error IS NULL OR error='' THEN '-'
         WHEN error ~* 'source role, identity or epoch changed|target role, identity or epoch changed' THEN 'role/identity/epoch changed'
         WHEN error ~* 'lease lost or expired|another sync run holds the lease' THEN 'sync lease conflict'
         WHEN error ~* 'replica has (changes|[0-9]+ changes) of its own' THEN 'replica divergent journal'
         WHEN error ~* 'without the sync trigger|sync is not installed|table.*differs|no primary key' THEN 'schema/capture mismatch'
         WHEN error ~* 'P1000|authentication failed|password authentication' THEN 'database authentication'
         WHEN error ~* 'P1001|could not resolve|could not translate host|name or service not known|can.t reach database|connection refused|network is unreachable|ENETUNREACH|EAI_AGAIN|ENOTFOUND' THEN 'database connectivity/DNS'
         WHEN error ~* 'P1017|server has closed|connection reset|ECONNRESET|broken pipe|SSL connection has been closed|unexpected EOF' THEN 'database connection dropped'
         WHEN error ~* 'certificate|TLS|SSL error' THEN 'TLS/certificate'
         WHEN error ~* 'P2024|pool.*timeout|too many clients|too many connections|53300' THEN 'connection pool exhausted/timeout'
         WHEN error ~* 'P2028|transaction.*expired|transaction.*closed' THEN 'interactive transaction timeout'
         WHEN error ~* 'P1002|P1008|57014|statement timeout|timed out|timeout|ETIMEDOUT' THEN 'operation timeout'
         WHEN error ~* '40P01|deadlock|P2034|40001|serialization failure' THEN 'deadlock/serialization'
         WHEN error ~* '55P03|lock timeout|could not obtain lock' THEN 'database lock conflict'
         WHEN error ~* '23505|P2002|unique constraint|duplicate key' THEN 'unique constraint'
         WHEN error ~* '23503|P2003|foreign key' THEN 'foreign key constraint'
         WHEN error ~* '42501|permission denied|not permitted' THEN 'database permission'
         WHEN error ~* 'SURVEYX_FENCED|SX001' THEN 'database writer fence'
         WHEN error ~* 'row to update is missing|unknown column' THEN 'replica row/schema mismatch'
         ELSE 'unclassified worker error (raw text withheld)'
       END AS reason
FROM sync.runs ORDER BY id DESC LIMIT 25;
SQL
echo '=== Systemd journal classifications, last two hours ==='
python3 - <<'PY'
import collections, re, subprocess
patterns = [
 ("database_connectivity",r"P1001|could not resolve|could not translate host|can.t reach database|EAI_AGAIN|ENOTFOUND|connection refused|network is unreachable"),
 ("connection_dropped",r"P1017|ECONNRESET|connection reset|broken pipe|unexpected EOF|server has closed"),
 ("database_authentication",r"P1000|authentication failed"),
 ("connection_pool",r"P2024|too many connections|too many clients"),
 ("transaction_timeout",r"P2028|transaction.*expired|transaction.*closed"),
 ("timeout",r"timeout|timed out|ETIMEDOUT"),
 ("lock_or_lease",r"lease lost|holds the lease|lock timeout|55P03|flock|deadlock|40P01"),
 ("schema_or_divergence",r"schema mismatch|table.*differs|diverged|changes of its own|without the sync trigger"),
 ("constraint",r"23505|23503|P2002|P2003|unique constraint|foreign key"),
 ("worker_failed",r"worker_failed"),
 ("database_or_runtime_error",r"database_or_runtime_error"),
 ("systemd_failed",r"Failed to start|Failed with result|status=1/FAILURE"),
]
for unit in ("surveyx-mcp-production-sync.service","surveyx-mcp-backup.service"):
    p=subprocess.run(["journalctl","-u",unit,"--since","2 hours ago","--no-pager","-o","cat"],capture_output=True,text=True,timeout=20)
    counts=collections.Counter()
    for line in p.stdout.splitlines():
        for name,pattern in patterns:
            if re.search(pattern,line,re.I): counts[name]+=1
    print(unit)
    if p.returncode: print("  journal unavailable")
    elif not counts: print("  no recognized diagnostic messages")
    else:
        for k,v in counts.most_common(): print(f"  {k}: {v} matching lines")
PY
echo '=== Existing service states ==='
systemctl show surveyx-mcp-production-sync.timer surveyx-mcp-production-sync.service surveyx-mcp-backup.service -p Id -p ActiveState -p SubState -p Result --no-pager
echo 'Diagnostic only: no service, timer, database role or data changed.'
