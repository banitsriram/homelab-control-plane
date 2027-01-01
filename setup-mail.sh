#!/usr/bin/env bash
#
# setup-mail.sh — turn on alert mail and the daily summary, sent through Gmail to
# yourself. Asks for the address and a Google app password (not your normal
# password); both stay on this machine in root-only files.
#
#   sudo ./setup-mail.sh
#
set -euo pipefail
[ "$(id -u)" -eq 0 ] || { echo "Run with sudo."; exit 1; }
REPO_DIR="$(cd "$(dirname "$0")" && pwd)"
ENV_FILE=/etc/homelab/health.env
umask 077

read -rp "Gmail address: " addr
[[ "$addr" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+$ ]] || { echo "That is not an email address."; exit 1; }
read -rsp "App password (16 letters, hidden): " pass; echo
pass="${pass//[[:space:]]/}"
[[ "$pass" =~ ^[A-Za-z]{16}$ ]] || { echo "An app password is exactly 16 letters. Nothing was changed."; exit 1; }

mkdir -p /etc/homelab
printf 'machine smtp.gmail.com login %s password %s\n' "$addr" "$pass" > /etc/homelab/mail.netrc
touch "$ENV_FILE"
sed -i '/^MAIL_TO=/d' "$ENV_FILE"
[ -z "$(tail -c1 "$ENV_FILE")" ] || echo >> "$ENV_FILE"
echo "MAIL_TO=$addr" >> "$ENV_FILE"
chmod 600 "$ENV_FILE" /etc/homelab/mail.netrc

sed "s#__REPO_DIR__#$REPO_DIR#g" "$REPO_DIR/configs/homelab-daily.service" > /etc/systemd/system/homelab-daily.service
install -m 644 "$REPO_DIR/configs/homelab-daily.timer" /etc/systemd/system/homelab-daily.timer
chmod 644 /etc/systemd/system/homelab-daily.service
systemctl daemon-reload

echo "Sending a test summary..."
if systemctl start homelab-daily.service; then
  systemctl enable --now homelab-daily.timer
  echo "Sent. Check your inbox (and Spam). The daily mail comes at 08:00."
else
  journalctl -t homelab-health -n 3 --no-pager -o cat
  systemctl reset-failed homelab-daily.service
  echo "Not sent. If it says 'Login denied', make a new app password and run this again."
  exit 1
fi
