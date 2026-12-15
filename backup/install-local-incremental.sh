#!/usr/bin/env bash
# Local PostgreSQL 18 full + incremental physical backups, with no WAN transfer.
# No writer changes; no existing backup timers or archives are modified.
set -Eeuo pipefail
umask 077
ROOT=/var/backups/surveyx-local-physical
BIN=/usr/local/sbin/surveyx-local-physical-backup
UNIT=surveyx-local-physical-backup
CONF=/etc/surveyx-local-physical-backup.conf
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
  local size free tmpfree group base target partial manifest kind stamp
  size=$(docker exec -u postgres "$CID" sh -ec 'du -sb "$PGDATA" | cut -f1')
  free=$(df -PB1 "$ROOT" | awk 'NR==2{print $4}')
  tmpfree=$(docker exec -u postgres "$CID" sh -ec 'df -PB1 /tmp | awk "NR==2{print \$4}"')
  [[ $size =~ ^[0-9]+$ && $free =~ ^[0-9]+$ && $tmpfree =~ ^[0-9]+$ ]] || die "could not measure storage"
  (( free > 2*size + 8589934592 && tmpfree > size + 4294967296 )) || die "insufficient disk reserve; no archives deleted"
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
  partial=$(mktemp -d "$group/.partial.XXXXXXXX")
  # The only cleanup target is this invocation's newly created staging directory.
  trap '[[ -z ${partial:-} ]] || rm -rf -- "$partial"' EXIT
  # Keep staging cleanup in function scope even on an ERR or signal.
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
  ' sh "$kind" < "$manifest" | tar --no-same-owner --no-same-permissions -xf - -C "$partial"
  [[ -f $partial/backup_manifest && -f $partial/PG_VERSION ]] || die "incomplete backup"
  docker run --rm --pull=never --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
    --mount "type=bind,source=$partial,target=/backup,readonly" \
    --entrypoint pg_verifybackup "$IMAGE" /backup
  if [[ $kind == incremental ]]; then
    docker run --rm --pull=never --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
      --mount "type=bind,source=$base,target=/base,readonly" \
      --mount "type=bind,source=$partial,target=/incremental,readonly" \
      --entrypoint pg_combinebackup "$IMAGE" --dry-run -o /unused /base /incremental
  fi
  sync -f "$partial"
  mv -T -- "$partial" "$target"
  partial=
  if [[ $kind == full ]]; then touch "$group/.full-verified"; fi
  sync -f "$group"
  echo "BACKUP VERIFIED: $kind $(du -sh "$target" | cut -f1)"
  # Retain complete daily groups. Every incremental depends only on its own day's full.
  local cutoff g
  cutoff=$(TZ=Asia/Karachi date -d '30 days ago' +%F)
  for g in "$ROOT"/20??-??-??; do
    [[ -d $g && ! -L $g && -f $g/.surveyx-managed && -f $g/.full-verified ]] || continue
    [[ ${g##*/} =~ ^20[0-9]{2}-[0-9]{2}-[0-9]{2}$ && ${g##*/} < $cutoff ]] || continue
    [[ $g != "$group" ]] || continue
    rm -rf -- "$g"
  done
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
    systemctl daemon-reload
    systemctl enable --now "$UNIT.timer"
    systemctl start --no-block "$UNIT.service"
    echo "INSTALLED: first local full backup requested. Check $BIN status."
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
    journalctl -u "$UNIT.service" -n 12 --no-pager -o cat
    ;;
  *)
    die "usage: install SWARM_POSTGRES_SERVICE | run | status"
    ;;
esac
