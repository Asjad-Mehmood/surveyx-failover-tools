#!/usr/bin/env bash
# Reconstruct and start a disposable local backup copy; no writer changes.
set -Eeuo pipefail
umask 077
ROOT=/var/backups/surveyx-local-physical
CONF=/etc/surveyx-local-physical-backup.conf
die(){ echo "STOP: $*" >&2; exit 1; }
[[ $EUID == 0 ]] || die "run with sudo"
[[ -z ${DOCKER_HOST:-} && -z ${DOCKER_CONTEXT:-} && $(docker context show) == default ]] || die "local Docker required"
[[ -d $ROOT && ! -L $ROOT && $(stat -c '%u:%a' "$ROOT") == 0:700 ]] || die "unsafe backup root"
[[ -f $CONF && ! -L $CONF && $(stat -c '%u:%a' "$CONF") == 0:600 ]] || die "missing private backup configuration"
service=$(sed -n 's/^SURVEYX_PG_SERVICE=//p' "$CONF")
[[ $service =~ ^[a-zA-Z0-9_.-]+$ ]] || die "invalid service configuration"
exec 9>/run/lock/surveyx-local-physical-backup.lock
flock -w 120 9 || die "another physical backup is running"
mapfile -t ids < <(docker ps -q --filter "label=com.docker.swarm.service.name=$service")
[[ ${#ids[@]} == 1 ]] || die "expected one running local PostgreSQL container"
cid=${ids[0]}
image=$(docker inspect --format '{{.Image}}' "$cid")
[[ $image =~ ^sha256:[a-f0-9]{64}$ ]] || die "unexpected PostgreSQL image"
uid=$(docker exec -u postgres "$cid" id -u)
gid=$(docker exec -u postgres "$cid" id -g)
dbuser=$(docker exec -u postgres "$cid" sh -c 'printf "%s" "${POSTGRES_USER:-postgres}"')
[[ $uid =~ ^[0-9]+$ && $gid =~ ^[0-9]+$ && $uid != 0 && $dbuser =~ ^[a-zA-Z_][a-zA-Z0-9_-]*$ ]] || die "unexpected local restore identity"
# Each incremental is based directly on its daily full, not on the previous incremental.
inc=$(find "$ROOT" -mindepth 2 -maxdepth 2 -type d -name 'inc-20*' -print | LC_ALL=C sort | tail -1)
[[ -n $inc ]] || die "no completed incremental backup"
group=$(dirname "$inc")
base="$group/full"
[[ -f $group/.surveyx-managed && -f $group/.full-verified && -d $base && ! -L $base && -f $base/backup_manifest && -f $inc/backup_manifest ]] || die "incomplete backup pair"
[[ ${group##*/} =~ ^20[0-9]{2}-[0-9]{2}-[0-9]{2}$ && ! -L $group ]] || die "unexpected backup group"
[[ -z $(find "$base" "$inc" -type l -print -quit) ]] || die "unexpected symlink in archive"
size=$(du -sb "$base" | cut -f1)
free=$(df -PB1 "$ROOT" | awk 'NR==2{print $4}')
(( free > 2*size + 4294967296 )) || die "insufficient restore staging space"
work=$(mktemp -d "$ROOT/.restore.XXXXXXXX")
name="surveyx-restore-$(basename "$work" | cut -d. -f3)"
cleanup(){
  docker rm -f "$name" >/dev/null 2>&1 || true
  rm -rf -- "$work"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
common=(--rm --pull=never --network none --read-only --cap-drop ALL --security-opt no-new-privileges --cpus=1 --memory=1g)
echo "Combining verified local full and incremental archives"
docker run "${common[@]}" \
  --mount "type=bind,source=$base,target=/base,readonly" \
  --mount "type=bind,source=$inc,target=/incremental,readonly" \
  --mount "type=bind,source=$work,target=/work" \
  --entrypoint pg_combinebackup "$image" -o /work/data /base /incremental
docker run "${common[@]}" \
  --mount "type=bind,source=$work/data,target=/backup,readonly" \
  --entrypoint pg_verifybackup "$image" /backup
echo "COMBINED BACKUP VERIFIED"
# The original archives remain read-only. The following edits affect the temporary copy only.
[[ -d $work/data && ! -L $work/data && -z $(find "$work/data" -type l -print -quit) ]] || die "unexpected reconstructed backup layout"
[[ ! -e $work/data/standby.signal && ! -e $work/data/recovery.signal ]] || die "unexpected recovery signal; inspect restore configuration"
# Obtain recovery resource minima from the restored control file, not live configuration.
control=$(docker run "${common[@]}" -e LC_ALL=C --mount "type=bind,source=$work/data,target=/backup,readonly" --entrypoint pg_controldata "$image" /backup)
setting(){ local value; value=$(printf '%s\n' "$control" | awk -F: -v k="$1" '$1==k {gsub(/[[:space:]]/,"",$2);print $2}'); [[ $value =~ ^[0-9]+$ ]] || die "missing control-file setting: $1"; printf '%s\n' "$value"; }
connections=$(setting 'max_connections setting')
workers=$(setting 'max_worker_processes setting')
senders=$(setting 'max_wal_senders setting')
prepared=$(setting 'max_prepared_xacts setting')
locks=$(setting 'max_locks_per_xact setting')
(( connections <= 500 && workers <= 64 && senders <= 64 && prepared <= 200 && locks <= 512 )) || die "restore exceeds safe resource limits"
# Do not execute copied production configuration, archive commands, or extensions.
: > "$work/data/postgresql.auto.conf"
cat > "$work/isolated.conf" <<EOF
data_directory='/work/data'
hba_file='/work/isolated.hba'
ident_file='/work/isolated.ident'
listen_addresses=''
unix_socket_directories='/tmp'
port=5432
shared_buffers='64MB'
max_connections=$connections
max_worker_processes=$workers
max_wal_senders=$senders
max_prepared_transactions=$prepared
max_locks_per_transaction=$locks
wal_level=replica
archive_mode=off
restore_command=''
primary_conninfo=''
shared_preload_libraries=''
max_logical_replication_workers=0
default_transaction_read_only=on
logging_collector=off
EOF
printf 'local all all trust\n' > "$work/isolated.hba"
: > "$work/isolated.ident"
chown -R "$uid:$gid" "$work"
chmod 0700 "$work/data"
echo "Starting isolated recovered PostgreSQL (no external network, no published port)"
docker run "${common[@]}" --name "$name" --user "$uid:$gid" --shm-size=128m \
  --tmpfs /tmp:rw,nosuid,nodev,mode=1777 \
  --mount "type=bind,source=$work,target=/work" \
  -e "RESTORE_USER=$dbuser" --entrypoint sh "$image" -ec '
    trap "pg_ctl -D /work/data -m fast -w stop >/dev/null 2>&1 || true" EXIT
    pg_ctl -D /work/data -l /work/recovery.log -o "-c config_file=/work/isolated.conf" -w -t 120 start >/dev/null
    psqlr(){ psql -X -w -h /tmp -p 5432 -U "$RESTORE_USER" -d surveyx_primary -v ON_ERROR_STOP=1 -At "$@"; }
    [ "$(psqlr -c "SELECT pg_is_in_recovery()")" = f ] || { echo "Recovery incomplete"; exit 1; }
    n=$(psqlr -c "SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='\''public'\'' AND c.relkind IN ('\''r'\'','\''p'\'')")
    [ "$n" -ge 69 ] || { echo "Unexpected public table count: $n"; exit 1; }
    psqlr >/dev/null <<'"'"'SQL'"'"'
SELECT format('SELECT count(*) FROM %I.%I;', n.nspname,c.relname)
FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
WHERE n.nspname='public' AND c.relkind IN ('r','p')
ORDER BY c.relname
\gexec
SQL
    echo "RECOVERY VERIFIED: $n public tables readable"
  '
# Save only a non-secret recovery receipt, not data, for later local review.
receipt=$(mktemp "$ROOT/.receipt.XXXXXXXX")
printf 'verified_utc=%s\nfull=%s\nincremental=%s\n' "$(date -u +%FT%TZ)" "${group##*/}/full" "${group##*/}/${inc##*/}" > "$receipt"
mv -T "$receipt" "$ROOT/last-recovery-verified"
echo "=== Existing backup timers (read-only) ==="
systemctl list-timers --all --no-pager | grep -Ei 'backup|NEXT' || true
echo "=== Backup cron schedules (command contents withheld) ==="
python3 - <<'PY'
import pathlib, re, subprocess
def scan(label, body):
    for line in body.splitlines():
        line=line.strip()
        if not line or line.startswith("#") or not re.search(r"(?i)(backup|pg_dump)",line):
            continue
        fields=line.split()
        if line.startswith("@"):
            print(label, fields[0])
        elif len(fields)>=6 and all(re.fullmatch(r"[0-9*/,\-]+",x) for x in fields[:5]):
            print(label, " ".join(fields[:5]))
for p in [pathlib.Path("/etc/crontab"),*pathlib.Path("/etc/cron.d").glob("*")]:
    if p.is_file():
        try: scan(str(p),p.read_text(errors="replace"))
        except OSError: pass
for p in pathlib.Path("/var/spool/cron/crontabs").glob("*"):
    if p.is_file():
        try: scan("user cron: "+p.name,p.read_text(errors="replace"))
        except OSError: pass
PY
echo "Existing schedules unchanged; temporary restore is removed on exit."
