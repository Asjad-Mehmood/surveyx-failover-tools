#!/usr/bin/env bash
# Phase 2: stage a weekly independent Neon logical backup schedule.
# Do not activate it or remove any current schedule until final recovery verification.
set -Eeuo pipefail
umask 077
[[ $EUID == 0 ]] || { echo "Run with sudo"; exit 1; }
SERVICE=surveyx-mcp-backup.service
TIMER=surveyx-neon-weekly-backup.timer
DEST=/etc/systemd/system/$TIMER
STATE=/var/lib/surveyx-backup-policy
die(){ echo "STOP: $*" >&2; exit 1; }
[[ $(systemctl show "$SERVICE" -p LoadState --value) == loaded ]] || die "existing Neon backup service not found"
[[ $(systemctl is-enabled surveyx-local-physical-backup.timer) == enabled ]] || die "Phase 1 hourly backup timer not enabled"
systemctl is-active --quiet surveyx-local-physical-backup.timer || die "Phase 1 hourly backup timer not active"
[[ ! -L $STATE && ! -L $DEST ]] || die "unexpected symlink"
install -d -m 0700 -o root -g root "$STATE"
exec 9>/run/lock/surveyx-backup-policy.lock
flock -n 9 || die "another backup policy operation running"
oldstate=$(systemctl is-enabled "$TIMER" 2>/dev/null || true)
[[ $oldstate != enabled && $oldstate != enabled-runtime ]] || die "weekly timer already enabled; do not overwrite an active policy"
if systemctl is-active --quiet "$TIMER"; then die "weekly timer already active"; fi
tmp=$(mktemp "$STATE/.weekly.XXXXXXXX")
trap 'rm -f -- "$tmp"' EXIT
cat > "$tmp" <<'UNIT'
[Unit]
Description=SurveyX weekly independent Neon logical archive
[Timer]
OnCalendar=Sun *-*-* 03:00:00 Asia/Karachi
Persistent=true
RandomizedDelaySec=0
Unit=surveyx-mcp-backup.service
[Install]
WantedBy=timers.target
UNIT
if [[ -e $DEST ]] && ! cmp -s "$tmp" "$DEST"; then
  die "an unexpected weekly timer definition already exists"
fi
install -m 0644 -o root -g root "$tmp" "$DEST"
systemctl daemon-reload
# Inventory systemd timers that point directly to the known Neon service.
# Save only timer names and status, never service arguments or environment.
inventory=$(mktemp "$STATE/.inventory.XXXXXXXX")
{
  printf 'recorded_utc=%s\n' "$(date -u +%FT%TZ)"
  printf 'weekly_timer=%s\n' "$TIMER"
  printf 'weekly_schedule=Sunday 03:00 Asia/Karachi\n'
  printf 'weekly_activation=deferred_until_final_verification\n'
  echo '=== Existing timers directly invoking the Neon backup service ==='
  while read -r name rest; do
    [[ $name == *.timer && $name != "$TIMER" ]] || continue
    target=$(systemctl show "$name" -p Unit --value 2>/dev/null || true)
    if [[ $target == "$SERVICE" ]]; then
      printf '%s: %s / %s\n' "$name" "$(systemctl is-enabled "$name" 2>/dev/null || true)" "$(systemctl is-active "$name" 2>/dev/null || true)"
    fi
  done < <(systemctl list-unit-files --type=timer --no-legend --no-pager)
  echo '=== Possible separate cron backup schedules (commands withheld) ==='
  python3 - <<'PY'
from pathlib import Path
import re
paths=[Path('/etc/crontab'),*Path('/etc/cron.d').glob('*'),*Path('/var/spool/cron/crontabs').glob('*')]
match=re.compile(r'(?i)(surveyx.{0,60}backup|backup.{0,60}surveyx|neon.{0,60}backup|backup.{0,60}neon|pg_dump)')
for p in paths:
    if not p.is_file() or p.is_symlink():
        continue
    try:
        for line in p.read_text(errors='replace').splitlines():
            line=line.strip()
            if not line or line.startswith('#') or not match.search(line):
                continue
            fields=line.split()
            if fields[0].startswith('@') and fields[0] in ('@daily','@weekly','@monthly','@hourly','@reboot','@yearly','@annually','@midnight'):
                print(str(p)+': '+fields[0])
            elif len(fields)>=6 and all(re.fullmatch(r'[0-9*/,\-]+',v) for v in fields[:5]):
                print(str(p)+': '+' '.join(fields[:5]))
            else:
                print(str(p)+': custom schedule (review required)')
    except OSError:
        print(str(p)+': unreadable (review required)')
PY
  echo '=== Additional periodic backup script names (review required) ==='
  for dir in /etc/cron.hourly /etc/cron.daily /etc/cron.weekly /etc/cron.monthly; do
    [[ -d $dir ]] || continue
    find "$dir" -maxdepth 1 -type f \( -iname '*backup*' -o -iname '*neon*' -o -iname '*surveyx*' \) -printf '%p\n'
  done
} > "$inventory"
chmod 0600 "$inventory"
mv -T "$inventory" "$STATE/phase2-inventory"
cat "$STATE/phase2-inventory"
echo "PHASE 2 STAGED: weekly Neon backup timer installed but NOT enabled."
echo "All existing backup schedules, archives, running jobs, and writer settings preserved."
echo "Final verification must identify the existing remote backup trigger before replacing it."
