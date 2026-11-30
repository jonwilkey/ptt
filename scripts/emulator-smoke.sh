#!/usr/bin/env bash
# End-to-end smoke test on the local emulator against a fresh local pttd: install, enroll, fake
# urgent page, cancel, screenshot. One PASS/FAIL line per step; exit 0 only if all pass.
# Leaves the emulator running (stop it with scripts/emulator.sh stop).
#
# Usage: scripts/emulator-smoke.sh [--keep-server]
#   --keep-server   leave the dev server running afterwards (default: stop it)
# Environment: PTT_APK (default android/app/build/outputs/apk/debug/app-debug.apk), ANDROID_SERIAL.
# Exit codes: 0 all steps passed, 1 a step failed, 2 usage error.

set -uo pipefail

here=$(cd -- "$(dirname -- "$0")" && pwd -P)
root=$(cd -- "$here/.." && pwd -P)
emu=$here/emulator.sh
srv=$here/dev-server.sh
keep=0
case "${1:-}" in
  --keep-server) keep=1 ;;
  -h | --help) sed -n '2,/^# Exit codes/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  "") ;;
  *) echo "usage: $0 [--keep-server]" >&2; exit 2 ;;
esac

apk=${PTT_APK:-$root/android/app/build/outputs/apk/debug/app-debug.apk}
fail=0
start=$SECONDS
tag=$(cat /proc/sys/kernel/random/uuid)

# shellcheck disable=SC2317,SC2329  # runs from the EXIT trap
cleanup() { [ "$keep" -eq 1 ] || "$srv" stop >/dev/null 2>&1; }

# step <name> <command...>: runs the command, prints PASS/FAIL with its seconds; output goes to a log.
log=$(mktemp)
trap 'rm -f "$log"; cleanup' EXIT
step() {
  local name=$1 t=$SECONDS
  shift
  if "$@" >"$log" 2>&1; then
    echo "PASS $name ($((SECONDS - t))s)"
  else
    echo "FAIL $name ($((SECONDS - t))s)"
    tail -n 8 "$log" | sed 's/^/     /'
    fail=1
  fi
}
# Stop early when a step the rest depends on failed.
need() { [ "$fail" -eq 0 ] || { echo "smoke FAILED after $((SECONDS - start))s"; exit 1; }; }

step "dev-server start --fresh" "$srv" start --fresh; need
step "emulator start" "$emu" start; need
step "install" "$emu" install "$apk"; need
step "reset-app" "$emu" reset-app
step "launch" "$emu" launch
step "wait for enrollment screen" "$emu" wait-text "Pasted QR text (debug)" 30; need
step "bootstrap admin" "$srv" bootstrap smoke; need
code=$(cat "$root/.scratch/dev-server/enroll-smoke.txt")
step "tap code field" "$emu" tap "Pasted QR text (debug)"
step "type code" "$emu" type "$code"
step "hide keyboard" adb shell input keyevent KEYCODE_BACK
sleep 1
step "tap Enroll from pasted text" "$emu" tap "Enroll from pasted text"
step "enrolled (Roster version: 1)" "$emu" wait-text "Roster version: 1" 30; need

# shellcheck disable=SC2317,SC2329  # called through step/poll
notif_has() { "$emu" notifications | grep -q "tag=$tag .*fullscreen=yes"; }
# shellcheck disable=SC2317,SC2329
notif_missed() { "$emu" notifications | grep -q "tag=$tag channel=page_status "; }
# shellcheck disable=SC2317,SC2329
poll() { local _; for _ in $(seq 1 15); do "$@" && return 0; sleep 1; done; return 1; }
step "fake urgent page" "$emu" push type=debug_page level=urgent from_name=Mom page_id="$tag"
step "notification with fullscreen intent" poll notif_has
step "page_cancel" "$emu" push type=page_cancel page_id="$tag" reason=missed
step "urgent notification replaced by page_status (missed)" poll notif_missed
step "screenshot" "$emu" shot "$root/.scratch/emulator/smoke-$(date +%H%M%S).png"

if [ "$fail" -eq 0 ]; then echo "smoke PASSED in $((SECONDS - start))s"; else echo "smoke FAILED in $((SECONDS - start))s"; fi
exit "$fail"
