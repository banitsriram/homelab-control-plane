#!/usr/bin/env bash
#
# healthcheck.sh — probe the node and its workloads, push an alert if something
# is wrong. Driven by a systemd timer (see configs/homelab-health.timer), but
# runnable by hand too. Always exits 0 so a transient blip doesn't mark the
# unit failed — real problems go out as an ntfy push and to syslog.
#
#   ./healthcheck.sh                       # log-only
#   NTFY_URL=https://ntfy.sh/topic ./healthcheck.sh
#   ./healthcheck.sh --daily               # mail a summary (needs MAIL_TO)
#
# The workload check reads Docker's own healthchecks (Kairos backend + caddy,
# redis, …), so it needs no per-app URLs or ports. Set KAIROS_URL for an extra
# explicit HTTP probe if you want one.
#
set -uo pipefail

NTFY_URL="${NTFY_URL:-}"                        # blank = syslog only
KAIROS_URL="${KAIROS_URL:-}"                    # optional extra HTTP probe
DISK_THRESHOLD="${DISK_THRESHOLD:-90}"          # percent
MAIL_TO="${MAIL_TO:-}"                          # blank = no mail; see setup-mail.sh
MAIL_NETRC="${MAIL_NETRC:-/etc/homelab/mail.netrc}"
MAIL_STATE="${MAIL_STATE:-/run/homelab-health.mailed}"
MAC_BACKUP="${MAC_BACKUP:-/srv/mac-backup/data}"  # see setup-mac-backup.sh
HOST="$(hostname)"

# Mail yourself through Gmail. The app password stays in a root-only netrc file.
send_mail() {  # subject, body
  printf 'From: Homelab <%s>\r\nTo: %s\r\nSubject: %s\r\nDate: %s\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n%s\r\n' \
    "$MAIL_TO" "$MAIL_TO" "$1" "$(date -R)" "$2" |
    curl -fsS --max-time 60 --netrc-file "$MAIL_NETRC" --url smtps://smtp.gmail.com:465 \
      --mail-from "$MAIL_TO" --mail-rcpt "$MAIL_TO" -T - 2>&1 | logger -t homelab-health
  return "${PIPESTATUS[1]}"
}

problems=()

# Root disk usage.
disk="$(df --output=pcent / | tail -1 | tr -dc '0-9')"
[ "${disk:-0}" -ge "$DISK_THRESHOLD" ] && problems+=("disk ${disk}% ≥ ${DISK_THRESHOLD}%")

# Charger unplugged or socket dead: an always-on laptop should never be on battery.
if [ "$(cat /sys/class/power_supply/AC/online 2>/dev/null)" = 0 ]; then
  problems+=("on battery ($(cat /sys/class/power_supply/BAT0/capacity 2>/dev/null)%), check the charger")
fi

# Docker daemon + any container reporting unhealthy.
if command -v docker >/dev/null; then
  if docker info >/dev/null 2>&1; then
    unhealthy="$(docker ps --filter health=unhealthy --format '{{.Names}}' | paste -sd, -)"
    [ -n "$unhealthy" ] && problems+=("unhealthy containers: $unhealthy")
  else
    problems+=("docker daemon down")
  fi
fi

# Optional explicit HTTP probe (-k: Kairos uses Caddy's internal TLS).
if [ -n "$KAIROS_URL" ]; then
  curl -fksS --max-time 5 "$KAIROS_URL" >/dev/null 2>&1 \
    || problems+=("Kairos not responding at $KAIROS_URL")
fi

# Any systemd service that failed.
failed="$(systemctl --failed --plain --no-legend 2>/dev/null | awk '{print $1}' | paste -sd, -)"
[ -n "$failed" ] && problems+=("failed services: $failed")

# Tailscale link.
if command -v tailscale >/dev/null; then
  tailscale status >/dev/null 2>&1 || problems+=("tailscale down")
fi

# Nightly Mac backup: last run failed, none worked for 2 days, or its space is filling up.
if [ -d "$MAC_BACKUP" ]; then
  head -1 "$MAC_BACKUP/report.txt" 2>/dev/null | grep -q FAILED && problems+=("Mac backup failed")
  [ -n "$(find "$MAC_BACKUP/last-ok" -mmin -2880 2>/dev/null)" ] || problems+=("no good Mac backup in 2 days")
  full="$(df --output=pcent "$MAC_BACKUP" | tail -1 | tr -dc '0-9')"
  [ "${full:-0}" -ge 85 ] && problems+=("Mac backup space ${full}% full")
fi

if [ "${1:-}" = "--daily" ]; then
  status="all OK"
  [ "${#problems[@]}" -gt 0 ] && status="${#problems[@]} problem(s)"
  body="$(
    echo "Status: $status"
    [ "${#problems[@]}" -gt 0 ] && printf -- '- %s\n' "${problems[@]}"
    echo
    echo "Up:       $(uptime -p | sed 's/^up //')"
    echo "Disk:     ${disk}% used, $(df -h --output=avail / | tail -1 | tr -d ' ') free"
    echo "Memory:   $(free -h | awk '/^Mem/{print $7 " free of " $2}')"
    echo "Battery:  $(cat /sys/class/power_supply/BAT0/capacity 2>/dev/null)% ($(cat /sys/class/power_supply/BAT0/status 2>/dev/null))"
    for z in /sys/class/thermal/thermal_zone*; do
      [ "$(cat "$z/type")" = x86_pkg_temp ] && echo "CPU temp: $(($(cat "$z/temp") / 1000))C"
    done
    echo "Updates:  $(apt list --upgradable 2>/dev/null | grep -c upgradable) waiting"
    [ -e /var/run/reboot-required ] && echo "Restart:  needed to finish updates"
    if [ -f "$MAC_BACKUP/report.txt" ]; then
      echo
      head -c 4000 "$MAC_BACKUP/report.txt"
      df -h --output=used,size,avail "$MAC_BACKUP" | awk 'NR == 2 {print "Backup space:  " $1 " of " $2 " used, " $3 " left"}'
    fi
    echo
    echo "If this mail stops arriving, the server is off or offline."
  )"
  if [ -z "$MAIL_TO" ]; then echo "$body"; exit 0; fi
  send_mail "Homelab daily: $status" "$body"
  exit
fi

# Mail only when the set of problems changes, not every 5 minutes. Digits are
# ignored so a falling battery percentage is still the same problem. The state is
# saved only after a successful send, so mail that fails offline is retried.
if [ -n "$MAIL_TO" ]; then
  now="$(printf '%s\n' "${problems[@]}" | tr -d '0-9')"
  if [ "$now" != "$(cat "$MAIL_STATE" 2>/dev/null)" ]; then
    if [ "${#problems[@]}" -gt 0 ]; then
      send_mail "Homelab ALERT: ${#problems[@]} problem(s)" "$(printf -- '- %s\n' "${problems[@]}")"
    else
      send_mail "Homelab OK again" "All checks pass again."
    fi && printf '%s' "$now" > "$MAIL_STATE"
  fi
fi

if [ "${#problems[@]}" -eq 0 ]; then
  logger -t homelab-health "ok"
  exit 0
fi

msg="⚠️ ${HOST}: $(IFS='; '; echo "${problems[*]}")"
logger -t homelab-health "$msg"
[ -n "$NTFY_URL" ] && curl -fsS -H "Title: Homelab alert" -d "$msg" "$NTFY_URL" >/dev/null 2>&1 || true
exit 0
