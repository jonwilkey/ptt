#!/bin/sh
# Strip production's identity from a restored backup disk (docs/runbooks/restore-drill.md step 3).
# Runs as root inside the rescue ISO on the SCRATCH instance only; "restore-drill.sh rescue" prints
# the console command that downloads and runs it. POSIX sh, idempotent.
# Usage: sh restore-drill-rescue.sh [--auth-key KEY] [--root-password] [--root DIR]
#   --auth-key KEY    install a one-shot systemd unit that joins the tailnet as ptt-drill on first boot
#                     (the key is written to /root/.ptt-drill-authkey, mode 600, and deleted after use).
#                     Without it step 4 of the runbook is manual.
#   --root-password   also run "chroot passwd root" (console login fallback; delete it afterwards)
#   --root DIR        test hook: the disk's root is already mounted at DIR (skips partition discovery)

set -eu

key=""
setpw=0
root=""
while [ $# -gt 0 ]; do
  case "$1" in
    --auth-key)
      [ $# -ge 2 ] || { echo "usage: --auth-key KEY" >&2; exit 2; }
      key=$2
      shift
      ;;
    --root-password) setpw=1 ;;
    --root)
      [ $# -ge 2 ] || { echo "usage: --root DIR" >&2; exit 2; }
      root=$2
      shift
      ;;
    *) echo "usage: sh restore-drill-rescue.sh [--auth-key KEY] [--root-password] [--root DIR]" >&2; exit 2 ;;
  esac
  shift
done

mounted=""
probe=""
cleanup() {
  if [ -n "$probe" ] && [ -d "$probe" ]; then rmdir "$probe" 2>/dev/null || true; fi
  if [ -n "$mounted" ]; then
    umount "$mounted" 2>/dev/null || true
    rmdir "$mounted" 2>/dev/null || true
  fi
}
trap cleanup EXIT

if [ -z "$root" ]; then
  disk=$(lsblk -dnpo NAME,TYPE | awk '$2=="disk"{print $1; exit}')
  [ -n "$disk" ] || { echo "ABORT: no disk found" >&2; exit 1; }
  found=""
  n=0
  for part in $(lsblk -lnpo NAME,TYPE "$disk" | awk '$2=="part"{print $1}'); do
    probe=$(mktemp -d)
    if mount -o ro "$part" "$probe" 2>/dev/null; then
      if [ -e "$probe/opt/ptt/.env" ]; then
        found=$part
        n=$((n + 1))
      fi
      umount "$probe" 2>/dev/null || true
    fi
    rmdir "$probe" 2>/dev/null || true
    probe=""
  done
  if [ "$n" -ne 1 ]; then
    echo "ABORT: expected exactly one partition of $disk holding opt/ptt/.env, found $n" >&2
    exit 1
  fi
  mounted=$(mktemp -d)
  mount "$found" "$mounted"
  root=$mounted
  echo "root partition: $found"
fi
[ -e "$root/opt/ptt/.env" ] || { echo "ABORT: $root/opt/ptt/.env not found" >&2; exit 1; }

# 1. The tailnet identity of production and the tailnet-only sshd listener.
rm -rf "$root/var/lib/tailscale"
rm -f "$root/etc/ssh/sshd_config.d/20-ptt-listen.conf"
echo "removed: tailscale state, sshd listener drop-in"

# 2. The secrets, and the two .env lines that point at them.
if [ -d "$root/opt/ptt/secrets" ]; then
  find "$root/opt/ptt/secrets" -mindepth 1 -delete
fi
sed -i -e 's|^PTTD_FCM_CREDENTIALS_FILE=.*|PTTD_FCM_CREDENTIALS_FILE=|' \
  -e 's|^PTTD_HEALTHCHECKS_PING_KEY_FILE=.*|PTTD_HEALTHCHECKS_PING_KEY_FILE=|' \
  "$root/opt/ptt/.env"
echo "removed: secrets, blanked the FCM and Healthchecks .env lines"

# 3. The nightly snapshot timer.
rm -f "$root/etc/systemd/system/timers.target.wants/ptt-snapshot.timer"

# 4. Docker would restart the production containers: park them.
cdir=$root/var/lib/docker/containers
if [ -d "$cdir" ]; then
  if [ -d "$cdir.parked" ]; then
    find "$cdir" -mindepth 1 -maxdepth 1 -exec mv {} "$cdir.parked/" \;
  else
    mv "$cdir" "$cdir.parked"
  fi
  echo "parked: docker containers"
fi

# 5. Verify.
if grep -E '^PTTD_(FCM_CREDENTIALS_FILE|HEALTHCHECKS_PING_KEY_FILE)=.+' "$root/opt/ptt/.env" >/dev/null; then
  echo "ABORT: a secret path is still set in .env" >&2
  exit 1
fi
for p in var/lib/tailscale etc/ssh/sshd_config.d/20-ptt-listen.conf etc/systemd/system/timers.target.wants/ptt-snapshot.timer; do
  if [ -e "$root/$p" ]; then echo "ABORT: $p still present" >&2; exit 1; fi
done
if [ -d "$root/var/lib/docker/containers" ] && [ -n "$(ls -A "$root/var/lib/docker/containers" 2>/dev/null)" ]; then
  echo "ABORT: docker containers not parked" >&2
  exit 1
fi
echo "verified: identity and secrets are gone"

# 6. Join the tailnet as ptt-drill on first boot (replaces the manual console step 4).
if [ -n "$key" ]; then
  umask 077
  mkdir -p "$root/root"
  printf '%s\n' "$key" >"$root/root/.ptt-drill-authkey"
  chmod 600 "$root/root/.ptt-drill-authkey"
  mkdir -p "$root/etc/systemd/system/multi-user.target.wants"
  cat >"$root/etc/systemd/system/ptt-drill-join.service" <<'UNIT'
[Unit]
Description=Join the tailnet as ptt-drill (one shot)
After=network-online.target tailscaled.service
Wants=network-online.target tailscaled.service
ConditionPathExists=/root/.ptt-drill-authkey

[Service]
Type=oneshot
TimeoutStartSec=5min
ExecStart=/usr/bin/tailscale up --auth-key=file:/root/.ptt-drill-authkey --advertise-tags=tag:ptt-server --hostname=ptt-drill --accept-dns=false
ExecStartPost=/bin/systemctl disable ptt-drill-join.service
ExecStopPost=/bin/rm -f /root/.ptt-drill-authkey
RemainAfterExit=no

[Install]
WantedBy=multi-user.target
UNIT
  ln -sf /etc/systemd/system/ptt-drill-join.service "$root/etc/systemd/system/multi-user.target.wants/ptt-drill-join.service"
  echo "installed: ptt-drill-join.service (runs tailscale up once on first boot, then deletes the key)"
else
  echo "no auth key given: runbook step 4 (tailscale up) is manual"
fi

if [ "$setpw" -eq 1 ]; then
  if [ "$root" = "${mounted:-}" ]; then
    chroot "$root" passwd root
  else
    echo "--root-password needs the real mount; skipped with --root" >&2
  fi
fi

echo
echo "Done. Next: detach the ISO and reboot (on the workstation: scripts/restore-drill.sh boot)."
