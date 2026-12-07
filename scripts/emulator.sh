#!/usr/bin/env bash
# Headless Android emulator helper for verifying app changes locally, built for agents that drive
# the device over adb (UI tree + screenshots). See docs/runbooks/emulator.md.
#
# Usage: scripts/emulator.sh <command> [args]
#   setup [avd]            install the emulator + API 36 image, create the AVD (default ptt-a); idempotent
#   start [avd]            boot headless (reuses a booted device), then adb reverse tcp:8080
#   stop                   adb emu kill and wait for the emulator process to exit
#   install [apk]          adb install -r -g (default android/app/build/outputs/apk/debug/app-debug.apk)
#   launch                 start the app
#   reset-app              pm clear com.example.ptt
#   shot <out.png>         screenshot (FLAG_SECURE screens are black)
#   ui                     compact UI listing: "<text or desc> @<cx>,<cy> [click]"
#   tap [--first] <text>   tap the centre of the node whose text or content-desc equals <text>
#   type <text>            adb shell input text (spaces and shell metacharacters handled)
#   wait-text <text> [s]   poll the UI until the text appears (default 20 s)
#   push key=value...      broadcast a fake push (debug builds) to FakePushReceiver
#   notifications          one line per app notification: tag, channel, importance, fullscreen
# Environment: ANDROID_SERIAL selects a device; ANDROID_HOME locates the SDK (default ~/Android/Sdk);
#   EMULATOR_BOOT_TIMEOUT (default 180 s).
# Exit codes: 0 ok, 1 failure, 2 usage error.

set -euo pipefail

here=$(cd -- "$(dirname -- "$0")" && pwd -P)
root=$(cd -- "$here/.." && pwd -P)
sdk=${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Android/Sdk}}
pkg=com.example.ptt
default_avd=ptt-a
image="system-images;android-36;google_apis;x86_64"
logdir=$root/.scratch/emulator

usage() { sed -n '2,/^# Exit codes/p' "$0" | sed 's/^# \{0,1\}//'; }
die() { echo "error: $*" >&2; exit 1; }

adb_() { adb "$@"; }

booted() {
  [ "$(adb_ shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ]
}

# Prints "text<TAB>cx<TAB>cy<TAB>click" per node with text or content-desc.
ui_nodes() {
  # A failed dump can still exit 0 and leave the previous file, so remove it first.
  adb_ shell rm -f /sdcard/ui.xml
  adb_ shell uiautomator dump /sdcard/ui.xml >/dev/null 2>&1 || die "uiautomator dump failed"
  adb_ shell test -f /sdcard/ui.xml || die "uiautomator dump produced no file"
  adb_ exec-out cat /sdcard/ui.xml | python3 -I -c '
import re, sys, xml.etree.ElementTree as ET
data = sys.stdin.read()
root = ET.fromstring(data[data.index("<"):])
for n in root.iter("node"):
    t = n.get("text") or n.get("content-desc") or ""
    if not t:
        continue
    if n.get("password") == "true":
        t = "<hidden>"
    m = re.match(r"\[(\d+),(\d+)\]\[(\d+),(\d+)\]", n.get("bounds", ""))
    if not m:
        continue
    x1, y1, x2, y2 = map(int, m.groups())
    t = re.sub(r"[\t\r\n]+", " ", t)
    print("%s\t%d\t%d\t%s" % (t, (x1 + x2) // 2, (y1 + y2) // 2, "click" if n.get("clickable") == "true" else ""))
'
}

cmd_setup() {
  local avd=${1:-$default_avd}
  if ! [ -r /dev/kvm ] || ! [ -w /dev/kvm ]; then
    echo "/dev/kvm is not readable and writable. Add yourself to the kvm group:" >&2
    echo "  sudo usermod -aG kvm \$USER   then, on WSL, run 'wsl --shutdown' from Windows and reopen the shell" >&2
    exit 1
  fi
  local sdkmanager=$sdk/cmdline-tools/latest/bin/sdkmanager
  [ -x "$sdkmanager" ] || sdkmanager=$(command -v sdkmanager || true)
  [ -n "$sdkmanager" ] || die "sdkmanager not found under $sdk/cmdline-tools"
  # API 36, not 37: the API 37 image cannot run headless (SurfaceFlinger crash-loops and screencap
  # asserts under every GPU mode), API 36 works with swiftshader_indirect.
  yes | "$sdkmanager" --install emulator "$image" >/dev/null || true
  # cmdline-tools 24 (the Android CLI wrapper) lists packages with / instead of ;
  "$sdkmanager" --list_installed 2>/dev/null | grep -qE "system-images[;/]android-36[;/]google_apis[;/]x86_64" \
    || die "system image did not install"
  if ! "$sdk/cmdline-tools/latest/bin/avdmanager" list avd -c 2>/dev/null | grep -qx "$avd"; then
    echo no | "$sdk/cmdline-tools/latest/bin/avdmanager" create avd -n "$avd" -k "$image" -d pixel_7 >/dev/null
    echo "created AVD $avd"
  fi
  local cfg=$HOME/.android/avd/$avd.avd/config.ini
  [ -f "$cfg" ] || die "missing $cfg"
  local kv k v
  for kv in hw.ramSize=2048 hw.keyboard=yes; do
    k=${kv%%=*} v=${kv#*=}
    if grep -q "^$k=" "$cfg"; then
      sed -i "s/^$k=.*/$k=$v/" "$cfg"
    else
      echo "$k=$v" >>"$cfg"
    fi
  done
  echo "ok: AVD $avd ready (API 36, 2048 MB, keyboard)"
}

cmd_start() {
  local avd=${1:-$default_avd}
  if booted; then
    echo "device already booted; redoing adb reverse"
  else
    local avail_kb
    avail_kb=$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo)
    if [ "${avail_kb:-0}" -lt 4194304 ]; then
      echo "warning: MemAvailable $((avail_kb / 1024)) MB < 4 GB; stop Gradle daemons (scripts/stop-daemons.sh)" >&2
    fi
    mkdir -p "$logdir"
    local log=$logdir/$avd.log
    nohup setsid "$sdk/emulator/emulator" -avd "$avd" -no-window -no-snapshot -no-boot-anim \
      -gpu swiftshader_indirect -memory 2048 >"$log" 2>&1 </dev/null &
    local pid=$!
    local timeout=${EMULATOR_BOOT_TIMEOUT:-180} t=0
    # Poll instead of a bare `adb wait-for-device` (no timeout, hangs if the emulator died).
    until booted; do
      if ! kill -0 "$pid" 2>/dev/null; then
        echo "emulator exited during boot; log tail:" >&2
        tail -n 20 "$log" >&2
        exit 1
      fi
      if [ "$t" -ge "$timeout" ]; then
        echo "boot timed out after ${timeout}s; log tail:" >&2
        tail -n 20 "$log" >&2
        exit 1
      fi
      sleep 2
      t=$((t + 2))
    done
    echo "booted in ~${t}s (log $log)"
  fi
  adb_ reverse tcp:8080 tcp:8080 >/dev/null
  echo "adb reverse tcp:8080 set"
}

cmd_stop() {
  local name i
  name=$(adb_ emu avd name 2>/dev/null | head -n 1 | tr -d '\r' || true)
  adb_ emu kill >/dev/null 2>&1 || true
  for i in $(seq 1 60); do
    # The [q] trick keeps pgrep from matching its own command line.
    if ! pgrep -f "[q]emu-system.*-avd ${name:-.*}( |\$)" >/dev/null 2>&1; then
      echo "emulator stopped"
      return 0
    fi
    sleep 1
  done
  die "emulator process still running after 60 s"
}

cmd_install() {
  local apk=${1:-$root/android/app/build/outputs/apk/debug/app-debug.apk}
  [ -f "$apk" ] || die "APK not found: $apk (build it with './gradlew :app:assembleDebug' in android/)"
  adb_ install -r -g "$apk" 2>&1 | tail -n 2
}

cmd_reset_app() {
  adb_ shell pm clear "$pkg"
  # pm clear revokes runtime permissions; without this no notification is ever posted.
  adb_ shell pm grant "$pkg" android.permission.POST_NOTIFICATIONS
}

cmd_launch() {
  adb_ shell monkey -p "$pkg" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
  echo "launched $pkg"
}

cmd_shot() {
  [ $# -eq 1 ] || { echo "usage: $0 shot <out.png>" >&2; exit 2; }
  mkdir -p "$(dirname -- "$1")"
  adb_ exec-out screencap -p >"$1"
  if [ "$(head -c 4 "$1" | od -An -tx1 | tr -d ' \n')" != 89504e47 ]; then
    echo "screencap did not produce a PNG; output was:" >&2
    head -c 300 "$1" | tr -d '\0' >&2
    echo >&2
    rm -f "$1"
    exit 1
  fi
  echo "$1 ($(wc -c <"$1") bytes). Note: FLAG_SECURE screens (loading, enrollment, Add device) capture black; use 'ui'."
}

cmd_ui() {
  ui_nodes | awk -F'\t' '{ printf "%s @%s,%s%s\n", $1, $2, $3, ($4 == "click" ? " [click]" : "") }'
}

cmd_tap() {
  local first=0
  if [ "${1:-}" = "--first" ]; then first=1; shift; fi
  [ $# -eq 1 ] || { echo "usage: $0 tap [--first] <text>" >&2; exit 2; }
  local want=$1 nodes matches n
  nodes=$(ui_nodes)
  matches=$(W=$want awk -F'\t' '$1 == ENVIRON["W"] { print $2, $3 }' <<<"$nodes")
  n=$(grep -c . <<<"$matches" || true)
  if [ "$n" -eq 0 ]; then
    echo "no node with text or description \"$want\"; visible:" >&2
    cut -f1 <<<"$nodes" | head -n 40 | sed 's/^/  /' >&2
    exit 1
  fi
  if [ "$n" -gt 1 ] && [ "$first" -eq 0 ]; then
    echo "$n nodes match \"$want\" (use --first); at: $(tr '\n' ';' <<<"$matches")" >&2
    exit 1
  fi
  local x y
  read -r x y <<<"$(head -n 1 <<<"$matches")"
  adb_ shell input tap "$x" "$y"
  echo "tapped \"$want\" @$x,$y"
}

cmd_type() {
  [ $# -ge 1 ] || { echo "usage: $0 type <text>" >&2; exit 2; }
  local s="$*" out="" i c
  for ((i = 0; i < ${#s}; i++)); do
    c=${s:i:1}
    case $c in
      ' ') out+='%s' ;;
      [A-Za-z0-9._~:/@,+=-]) out+=$c ;;
      *) out+="\\$c" ;;
    esac
  done
  # adb joins args into one remote shell line, so the escapes above survive exactly once.
  adb_ shell input text "$out"
}

cmd_wait_text() {
  [ $# -ge 1 ] || { echo "usage: $0 wait-text <text> [timeout_s]" >&2; exit 2; }
  local want=$1 timeout=${2:-20} t=0
  while :; do
    if ui_nodes 2>/dev/null | W=$want awk -F'\t' '$1 == ENVIRON["W"] { f = 1 } END { exit !f }'; then
      echo "found \"$want\""
      return 0
    fi
    if [ "$t" -ge "$timeout" ]; then
      echo "timed out after ${timeout}s waiting for \"$want\"" >&2
      return 1
    fi
    sleep 1
    t=$((t + 1))
  done
}

cmd_push() {
  [ $# -ge 1 ] || { echo "usage: $0 push key=value..." >&2; exit 2; }
  local args=() kv out
  for kv in "$@"; do
    [[ $kv == *=* ]] || { echo "bad pair (want key=value): $kv" >&2; exit 2; }
    # adb joins args into one remote shell line, so quote each value for that shell.
    args+=(--es "$(printf %q "${kv%%=*}")" "$(printf %q "${kv#*=}")")
  done
  out=$(adb_ shell am broadcast -a com.example.ptt.debug.FAKE_PUSH -n "$pkg/.push.FakePushReceiver" "${args[@]}" 2>&1) || true
  if ! grep -q 'Broadcast completed' <<<"$out"; then
    echo "$out" | tail -n 5 >&2
    die "broadcast failed"
  fi
  grep -E 'Broadcast completed|Error|Exception' <<<"$out"
}

cmd_notifications() {
  adb_ shell dumpsys notification --noredact | python3 -I -c '
import re, sys
text = sys.stdin.read()
for rec in re.split(r"(?=NotificationRecord\()", text)[1:]:
    if " pkg=com.example.ptt " not in rec.split("\n", 1)[0]:
        continue
    tag = re.search(r"\btag=(\S+)", rec.split("\n", 1)[0])
    if tag and "Aggregate_" in tag.group(1):
        continue
    ch = re.search(r"channel=(\S+)", rec)
    imp = re.search(r"\bimportance=(\d+)", rec)
    fs = re.search(r"fullScreenIntent=(\S+)", rec, re.I)
    full = "yes" if fs and fs.group(1) != "null" else "no"
    print("tag=%s channel=%s importance=%s fullscreen=%s" % (
        tag.group(1) if tag else "-", ch.group(1) if ch else "-", imp.group(1) if imp else "-", full))
'
}

[ $# -ge 1 ] || { usage >&2; exit 2; }
cmd=$1
shift
case $cmd in
  -h | --help | help) usage ;;
  setup) cmd_setup "$@" ;;
  start) cmd_start "$@" ;;
  stop) cmd_stop ;;
  install) cmd_install "$@" ;;
  launch) cmd_launch ;;
  reset-app) cmd_reset_app ;;
  shot) cmd_shot "$@" ;;
  ui) cmd_ui ;;
  tap) cmd_tap "$@" ;;
  type) cmd_type "$@" ;;
  wait-text) cmd_wait_text "$@" ;;
  push) cmd_push "$@" ;;
  notifications) cmd_notifications ;;
  *) echo "unknown command: $cmd" >&2; usage >&2; exit 2 ;;
esac
