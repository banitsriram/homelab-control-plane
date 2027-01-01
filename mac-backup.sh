#!/bin/bash
#
# mac-backup.sh — nightly encrypted backup of the Mac to the homelab server.
# Runs on the Mac through launchd. Needs: restic, a "homelab-backup" host in
# ~/.ssh/config, and the restic password in the login Keychain under the name
# "homelab-backup". The server side is setup-mac-backup.sh.
#
set -uo pipefail
export PATH=/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin
export RESTIC_REPOSITORY=sftp:homelab-backup:/data/repo
SERVER=homelab-backup
HERE="$(cd "$(dirname "$0")" && pwd)"
RESTIC="$(realpath "$(command -v restic)")"
CACHE="$HOME/Library/Caches/restic"; mkdir -p "$CACHE"
T="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$T"' EXIT
start=$SECONDS
caffeinate -i -w $$ &   # no idle sleep while this runs

# restic runs in a macOS sandbox: it can read Projects, write only its cache and $T,
# and talk only SSH. It gets the password through a pipe, never the Keychain itself.
restic() {
  TMPDIR="$T" sandbox-exec -D RESTIC="$RESTIC" -D HOME="$HOME" -D SOURCE="$HOME/Projects" \
    -D CACHE="$CACHE" -D TMP="$T" -f "$HERE/configs/mac-backup.sb" \
    "$RESTIC" --password-file <(security find-generic-password -s homelab-backup -w) "$@"
}

# The server adds this report to its daily mail.
report() {  # OK|FAILED, detail lines on stdin
  { echo "MAC BACKUP: $1"; echo "Last run:      $(date '+%a %d %b, %H:%M'), took $(((SECONDS - start + 59) / 60)) min"; cat; } > "$T/report.txt"
  cat "$T/report.txt"
  { echo "put $T/report.txt report.txt"; [ "$1" = OK ] && echo "put $T/report.txt last-ok"; } |
    sftp -q -b - "$SERVER" >/dev/null
}
fail() { tail -3 "$T/err" | cut -c1-200 | sed "s/^/  /" | { echo "Failed at:     $1"; cat; } | report FAILED; exit 1; }

# After waking, Wi-Fi and Tailscale need a moment. Try for 30 minutes.
for _ in {1..60}; do
  echo pwd | sftp -q -b - "$SERVER" >/dev/null 2>&1 && ok=1 && break
  sleep 30
done
[ "${ok:-}" ] || { echo "$(date) server not reachable"; exit 1; }

restic unlock >/dev/null 2>"$T/err" || fail "opening the backup"

# Skipped folders can all be downloaded or rebuilt. iCloud-only files stay in iCloud.
restic backup --host mac --json --verbose=2 --exclude-caches --exclude-cloud-files \
  -e node_modules -e .venv -e venv -e .next -e __pycache__ -e .turbo -e .gradle \
  -e Pods -e DerivedData -e .DS_Store \
  -e tests/corpus/deep -e tests/fixtures/deep -e perm_denied/locked \
  "$HOME/Projects" > "$T/out" 2>"$T/err"
rc=$?
# 3 = saved, but some files could not be read.
[ $rc -eq 0 ] || [ $rc -eq 3 ] || fail "copying files"

restic forget -q --keep-daily 7 --keep-weekly 4 --keep-monthly 6 --prune 2>"$T/err" >/dev/null || fail "clearing old versions"
if [ "$(date +%u)" = 7 ]; then   # Sundays: re-read part of the backup to catch disk damage
  restic check -q --read-data-subset=5% >/dev/null 2>"$T/err" || fail "the weekly damage check"
fi

{
  jq -r 'select(.message_type == "summary") |
    "Changed:       \(.files_new) new files, \(.files_changed) updated, \((.data_added_packed // .data_added) / 1e6 | floor) MB sent",
    "Protected:     \(.total_files_processed) files, \(.total_bytes_processed / 1e8 | floor / 10) GB"' "$T/out"
  top="$(jq -r --arg h "$HOME/" 'select(.message_type == "verbose_status" and (.action == "new" or .action == "modified") and (.item | endswith("/") | not)) |
    .item | ltrimstr($h) | split("/") | if length > 2 then .[0:2] else .[0:1] end | join("/")' "$T/out" |
    sort | uniq -c | sort -rn | head -5 | awk '{n=$1; sub(/^ *[0-9]+ /, ""); printf "  %s (%s)\n", $0, n}')"
  [ -n "$top" ] && printf 'Most changed:\n%s\n' "$top"
  echo "Versions kept: $(restic snapshots --json | jq length)"
  if [ $rc -eq 3 ]; then echo "Warning:       $(grep -h '"message_type":"error"' "$T/out" "$T/err" | jq -r .item | sort -u | wc -l | tr -d ' ') files could not be read"; fi
} | report OK
