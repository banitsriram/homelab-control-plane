#!/usr/bin/env bash
#
# setup-mac-backup.sh — make a capped, separate space on this server for the
# Mac's nightly restic backup (see mac-backup.sh). Creates:
#   - an 80 GB disk image mounted at /srv/mac-backup/data: a hard cap, and it only
#     takes real disk space as it fills
#   - a "macbackup" user that can only do file transfer (SFTP), locked into that folder
# Safe to run again; it never touches an existing image.
#
#   sudo ./setup-mac-backup.sh <public-key-file>
#
set -euo pipefail
[ "$(id -u)" -eq 0 ] || { echo "Run with sudo."; exit 1; }
KEY="${1:?usage: sudo ./setup-mac-backup.sh <public-key-file>}"
ssh-keygen -lf "$KEY" >/dev/null || { echo "$KEY is not an SSH public key."; exit 1; }

SIZE=80G
IMG=/srv/mac-backup.img
ROOT=/srv/mac-backup          # SFTP jail: must belong to root
DATA="$ROOT/data"
CONF=/etc/ssh/sshd_config.d/60-macbackup.conf

id macbackup >/dev/null 2>&1 ||
  useradd --system --user-group --no-create-home --home-dir "$ROOT" --shell /usr/sbin/nologin macbackup
usermod -p '*' macbackup      # no password at all; key login only
getent group sshusers >/dev/null && usermod -aG sshusers macbackup

if [ ! -e "$IMG" ]; then
  (umask 077; truncate -s "$SIZE" "$IMG.new")
  mkfs.ext4 -q -m 0 "$IMG.new"
  mv "$IMG.new" "$IMG"
fi
install -d -m 755 -o root -g root "$ROOT"
mkdir -p "$DATA"
grep -q "^$IMG " /etc/fstab ||
  echo "$IMG $DATA ext4 loop,nofail,nodev,nosuid,noexec,discard 0 2" >> /etc/fstab
systemctl daemon-reload
mountpoint -q "$DATA" || mount "$DATA"
chown macbackup:macbackup "$DATA"
chmod 700 "$DATA"
[ -e "$DATA/last-ok" ] || install -m 600 -o macbackup -g macbackup /dev/null "$DATA/last-ok"

install -m 644 -o root -g root "$KEY" /etc/ssh/macbackup.pub
cat > "$CONF" <<CONF_END
# Mac backup account: file transfer only, locked into $ROOT.
Match User macbackup
    AuthorizedKeysFile /etc/ssh/macbackup.pub
    ChrootDirectory $ROOT
    ForceCommand internal-sftp -d /data
    AllowTcpForwarding no
    AllowStreamLocalForwarding no
    PermitTTY no
Match all
CONF_END
if ! sshd -t; then
  rm -f "$CONF"
  echo "SSH settings failed their check, so I removed them. SSH is unchanged."
  exit 1
fi
systemctl reload ssh

echo "BACKUP_SPACE_READY"
df -h "$DATA"
