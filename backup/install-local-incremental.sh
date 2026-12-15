#!/usr/bin/env bash
# Local PostgreSQL 18 full + incremental physical backups, with no WAN transfer.
# No writer changes; no existing backup timers or archives are modified.
set -Eeuo pipefail
umask 077
ROOT=/var/backups/surveyx-local-physical
BIN=/usr/local/sbin/surveyx-local-physical-backup
UNIT=surveyx-local-physical-backup
CONF=/etc/surveyx-local-physical-backup.conf
RECEIPT="$ROOT/latest-verified"
HEALTH_UNIT=surveyx-local-physical-health
STAGE=
die(){ echo "STOP: $*" >&2; exit 1; }
[[ $EUID == 0 ]] || die "run with sudo"
[[ -z ${DOCKER_HOST:-} && -z ${DOCKER_CONTEXT:-} ]] || die "remote Docker context refused"
[[ $(docker context show) == default ]] || die "non-default Docker context refused"
secure_root(){
  [[ ! -L $ROOT ]] || die "backup directory is a symlink"
  install -d -m 0700 -o root -g root "$ROOT"
  [[ $(stat -c '%u:%a' "$ROOT") == 0:700 ]] || die "unsafe backup directory"
}
db(){
  docker exec -u postgres "$CID" sh -c '
    unset PGHOSTADDR PGSERVICE PGSERVICEFILE PGOPTIONS
    export PGCONNECT_TIMEOUT=5
    exec psql -X -w -h /var/run/postgresql -p 5432 -U "${POSTGRES_USER:-postgres}" -d postgres -At -v ON_ERROR_STOP=1 -c "$1"
  ' sh "$1"
}
discover(){
  [[ ${SURVEYX_PG_SERVICE:-} =~ ^[a-zA-Z0-9_.-]+$ ]] || die "missing or invalid service name"
  mapfile -t ids < <(docker ps -q --filter "label=com.docker.swarm.service.name=$SURVEYX_PG_SERVICE")
  [[ ${#ids[@]} == 1 ]] || die "expected exactly one running local PostgreSQL container"
  CID=${ids[0]}
  IMAGE=$(docker inspect --format '{{.Image}}' "$CID")
  [[ $IMAGE =~ ^sha256:[a-f0-9]{64}$ ]] || die "unexpected image ID"
  local version
  version=$(db "SHOW server_version_num")
  [[ $version =~ ^18[0-9]{4}$ ]] || die "PostgreSQL 18 required"
  [[ $(db "SELECT current_setting('is_superuser')") == on ]] || die "local maintenance role unavailable"
  [[ $(db "SELECT count(*) FROM pg_tablespace WHERE spcname NOT IN ('pg_default','pg_global')") == 0 ]] || die "custom tablespaces require a tailored backup plan"
  [[ $(db "SHOW wal_level") != minimal ]] || die "wal_level=minimal is incompatible with incremental backups"
  [[ $(db "SELECT count(*) FROM pg_database WHERE datname='surveyx_primary'") == 1 ]] || die "expected SurveyX local database missing"
  docker exec -u postgres "$CID" sh -ec 'pg_basebackup --version; pg_verifybackup --version; pg_combinebackup --version'
}
enable_summaries(){
  [[ $(db "SELECT context FROM pg_settings WHERE name='summarize_wal'") == sighup ]] || die "WAL summarization requires an unexpected configuration change"
  if [[ $(db "SHOW summarize_wal") != on ]]; then
    db "ALTER SYSTEM SET summarize_wal = 'on'" >/dev/null
    [[ $(db "SELECT pg_reload_conf()") == t ]] || die "configuration reload failed"
    for i in {1..10}; do
      [[ $(db "SHOW summarize_wal") == on ]] && break
      sleep 1
    done
  fi
  [[ $(db "SHOW summarize_wal") == on ]] || die "WAL summarization did not activate"
}
run_backup(){
  secure_root
  exec 9>/run/lock/surveyx-local-physical-backup.lock
  flock -n 9 || die "another local physical backup is running"
  discover
  [[ $(db "SHOW summarize_wal") == on ]] || die "WAL summarization is disabled"
  # Reserve space for both the transient container copy and host copy.
  local size free tmpfree group base target manifest kind stamp reserve retention
  reserve=${SURVEYX_BACKUP_RESERVE_GIB:-10}
  retention=${SURVEYX_BACKUP_RETENTION_DAYS:-30}
  [[ $reserve =~ ^[0-9]{1,3}$ && $retention =~ ^[0-9]{1,3}$ ]] || die "invalid backup policy"
  (( reserve >= 8 && retention >= 30 )) || die "backup policy below minimum"
  size=$(docker exec -u postgres "$CID" sh -ec 'du -sb "$PGDATA" | cut -f1')
  free=$(df -PB1 "$ROOT" | awk 'NR==2{print $4}')
  tmpfree=$(docker exec -u postgres "$CID" sh -ec 'df -PB1 /tmp | awk "NR==2{print \$4}"')
  [[ $size =~ ^[0-9]+$ && $free =~ ^[0-9]+$ && $tmpfree =~ ^[0-9]+$ ]] || die "could not measure storage"
  (( free > 2*size + reserve*1073741824 && tmpfree > size + 4294967296 )) || die "insufficient disk reserve; no archives deleted"
  group="$ROOT/$(TZ=Asia/Karachi date +%F)"
  [[ ! -L $group ]] || die "backup group is a symlink"
  if [[ ! -d $group ]]; then
    mkdir -m 0700 "$group"
    touch "$group/.surveyx-managed"
  fi
  [[ -f $group/.surveyx-managed ]] || die "unmanaged backup group"
  base="$group/full"
  stamp=$(date -u +%Y%m%dT%H%M%SZ)
  if [[ -d $base ]]; then
    [[ -f $base/backup_manifest && -f $group/.full-verified ]] || die "daily base is not verified"
    target="$group/inc-$stamp"
    manifest="$base/backup_manifest"
    kind=incremental
  else
    target="$base"
    manifest=/dev/null
    kind=full
  fi
  [[ ! -e $target && ! -L $target ]] || die "target already exists"
  STAGE=$(mktemp -d "$group/.partial.XXXXXXXX")
  # Global staging path remains available to the EXIT trap on a failed run.
  trap '[[ -z $STAGE ]] || rm -rf -- "$STAGE"' EXIT
  trap 'exit 1' HUP INT TERM
  echo "Starting local $kind backup (no Neon download)"
  # Use the existing local Unix socket. No passwords, DSNs, or database rows are printed.
  docker exec -i -u postgres "$CID" sh -ceu '
    unset PGHOSTADDR PGSERVICE PGSERVICEFILE PGOPTIONS
    export PGCONNECT_TIMEOUT=5
    tmp=$(mktemp -d /tmp/surveyx-physical.XXXXXXXX)
    trap "rm -rf -- \"$tmp\"" EXIT
    trap "exit 1" HUP INT TERM
    kind=$1
    set -- --host=/var/run/postgresql --port=5432 --username="${POSTGRES_USER:-postgres}" --no-password --format=plain --wal-method=stream --checkpoint=spread --manifest-checksums=SHA256 --pgdata="$tmp/data"
    if [ "$kind" = incremental ]; then
      cat > "$tmp/parent.json"
      set -- "$@" --incremental="$tmp/parent.json"
    fi
    pg_basebackup "$@" >&2
    [ -z "$(find "$tmp/data" -type l -print -quit)" ] || { echo "Unexpected symlink in backup" >&2; exit 1; }
    tar -C "$tmp/data" -cf - .
  ' sh "$kind" < "$manifest" | tar --no-same-owner --no-same-permissions -xf - -C "$STAGE"
  [[ -f $STAGE/backup_manifest && -f $STAGE/PG_VERSION ]] || die "incomplete backup"
  docker run --rm --pull=never --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
    --mount "type=bind,source=$STAGE,target=/backup,readonly" \
    --entrypoint pg_verifybackup "$IMAGE" /backup
  if [[ $kind == incremental ]]; then
    docker run --rm --pull=never --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
      --mount "type=bind,source=$base,target=/base,readonly" \
      --mount "type=bind,source=$STAGE,target=/incremental,readonly" \
      --entrypoint pg_combinebackup "$IMAGE" --dry-run -o /unused /base /incremental
  fi
  sync -f "$STAGE"
  mv -T -- "$STAGE" "$target"
  STAGE=
  if [[ $kind == full ]]; then touch "$group/.full-verified"; fi
  sync -f "$group"
  local receipt_tmp
  receipt_tmp=$(mktemp "$ROOT/.receipt.XXXXXXXX")
  printf 'verified_utc=%s\nverified_epoch=%s\nkind=%s\narchive=%s\nbytes=%s\nmanifest_sha256=%s\n' \
    "$(date -u +%FT%TZ)" "$(date +%s)" "$kind" "${target#"$ROOT"/}" \
    "$(du -sb "$target" | cut -f1)" "$(sha256sum "$target/backup_manifest" | cut -d " " -f1)" > "$receipt_tmp"
  sync -f "$receipt_tmp"
  mv -T "$receipt_tmp" "$RECEIPT"
  sync -f "$ROOT"
  echo "BACKUP VERIFIED: $kind $(du -sh "$target" | cut -f1)"
  # Retain complete daily groups. Every incremental depends only on its own day's full.
  local cutoff g
  cutoff=$(TZ=Asia/Karachi date -d "$retention days ago" +%F)
  for g in "$ROOT"/20??-??-??; do
    [[ -d $g && ! -L $g && -f $g/.surveyx-managed && -f $g/.full-verified ]] || continue
    [[ ${g##*/} =~ ^20[0-9]{2}-[0-9]{2}-[0-9]{2}$ && ${g##*/} < $cutoff ]] || continue
    [[ $g != "$group" ]] || continue
    rm -rf -- "$g"
  done
}
install_health(){
  cat > "/etc/systemd/system/$HEALTH_UNIT.service" <<EOF
[Unit]
Description=SurveyX local backup freshness and disk monitor
[Service]
Type=oneshot
EnvironmentFile=$CONF
ExecStart=$BIN health
UMask=0077
TimeoutStartSec=30s
EOF
  cat > "/etc/systemd/system/$HEALTH_UNIT.timer" <<EOF
[Unit]
Description=Check SurveyX backup freshness every five minutes
[Timer]
OnCalendar=*:0/5
Persistent=true
Unit=$HEALTH_UNIT.service
[Install]
WantedBy=timers.target
EOF
}
health(){
  [[ -d $ROOT && ! -L $ROOT ]] || die "backup root missing"
  [[ $(systemctl is-enabled "$UNIT.timer") == enabled ]] || die "backup timer disabled"
  systemctl is-active --quiet "$UNIT.timer" || die "backup timer not active"
  local epoch now age free reserve
  reserve=${SURVEYX_BACKUP_RESERVE_GIB:-10}
  [[ $reserve =~ ^[0-9]{1,3}$ ]] || die "invalid disk reserve"
  free=$(df -PB1 "$ROOT" | awk 'NR==2{print $4}')
  (( free > reserve*1073741824 )) || die "backup disk reserve exhausted"
  if [[ ! -f $RECEIPT ]]; then
    echo "PENDING: first scheduled run using receipt-enabled version"
    exit 0
  fi
  epoch=$(sed -n 's/^verified_epoch=//p' "$RECEIPT")
  [[ $epoch =~ ^[0-9]{1,12}$ ]] || die "invalid receipt timestamp"
  now=$(date +%s)
  age=$((now-epoch))
  (( age >= 0 && age <= 9000 )) || die "latest verified local archive stale ($age seconds)"
  if [[ $(systemctl show "$UNIT.service" -p ActiveState --value) == failed ]]; then
    die "latest backup service failed; prior archive retained"
  fi
  echo "LOCAL BACKUP HEALTHY: last verified archive age $age seconds"
}
upgrade(){
  # Upgrade only; never request a backup, change writer state, or restart PostgreSQL.
  [[ -f $BIN && ! -L $BIN && -f $CONF && ! -L $CONF ]] || die "existing local backup installation required"
  [[ $(stat -c '%u:%a' "$CONF") == 0:600 ]] || die "unsafe configuration"
  [[ $(systemctl is-enabled "$UNIT.timer") == enabled ]] || die "existing hourly timer is not enabled"
  exec 9>/run/lock/surveyx-local-physical-backup.lock
  flock -n 9 || die "backup running; leave it untouched and retry upgrade after completion"
  [[ $(systemctl show "$UNIT.service" -p ActiveState --value) =~ ^(inactive|failed)$ ]] || die "backup service busy"
  secure_root
  local tmp
  tmp=$(mktemp /usr/local/sbin/.surveyx-local-physical.XXXXXXXX)
  install -m 0750 -o root -g root "$(realpath "$0")" "$tmp"
  bash -n "$tmp"
  # Preserve one previous installed version for rollback.
  if [[ ! -e $BIN.previous ]]; then install -m 0750 -o root -g root "$BIN" "$BIN.previous"; fi
  mv -T "$tmp" "$BIN"
  # The defaults retain 30 complete daily chains and reserve at least 10 GiB.
  install_health
  systemctl daemon-reload
  systemctl enable --now "$HEALTH_UNIT.timer"
  echo "PHASE 1 CONFIGURED: hourly local backups, daily full, 30-day retention, 10 GiB reserve, five-minute health monitoring."
  echo "No backup or recovery test started; existing Neon, AI, and local logical schedules untouched."
}
case ${1:-} in
  install)
    [[ ${2:-} =~ ^[a-zA-Z0-9_.-]+$ ]] || die "usage: install SWARM_POSTGRES_SERVICE"
    export SURVEYX_PG_SERVICE=$2
    secure_root
    discover
    enable_summaries
    install -m 0750 -o root -g root "$(realpath "$0")" "$BIN"
    printf 'SURVEYX_PG_SERVICE=%s\n' "$SURVEYX_PG_SERVICE" > "$CONF"
    chmod 0600 "$CONF"
    cat > "/etc/systemd/system/$UNIT.service" <<EOF
[Unit]
Description=SurveyX local physical PostgreSQL backup
After=docker.service
Requires=docker.service
[Service]
Type=oneshot
EnvironmentFile=$CONF
ExecStart=$BIN run
TimeoutStartSec=2h
Nice=10
UMask=0077
EOF
    cat > "/etc/systemd/system/$UNIT.timer" <<EOF
[Unit]
Description=Hourly local PostgreSQL backup (daily full)
[Timer]
OnCalendar=hourly
Persistent=true
Unit=$UNIT.service
[Install]
WantedBy=timers.target
EOF
    install_health
    systemctl daemon-reload
    systemctl enable --now "$UNIT.timer" "$HEALTH_UNIT.timer"
    systemctl start --no-block "$UNIT.service"
    echo "INSTALLED: first local full backup requested. Check $BIN status."
    ;;
  upgrade)
    upgrade
    ;;
  health)
    health
    ;;
  run)
    run_backup
    ;;
  status)
    systemctl show "$UNIT.service" "$UNIT.timer" -p Id -p ActiveState -p SubState -p Result --no-pager
    if [[ -d $ROOT ]]; then
      find "$ROOT" -mindepth 2 -maxdepth 2 -type d \( -name full -o -name 'inc-*' \) -printf '%TY-%Tm-%Td %TH:%TM %p\n' | sort | tail -10
      du -sh "$ROOT"
    fi
    [[ ! -f $RECEIPT ]] || cat "$RECEIPT"
    systemctl show "$HEALTH_UNIT.timer" "$HEALTH_UNIT.service" -p Id -p ActiveState -p Result --no-pager
    journalctl -u "$UNIT.service" -n 12 --no-pager -o cat
    ;;
  *)
    die "usage: install SWARM_POSTGRES_SERVICE | upgrade | run | health | status"
    ;;
esac
