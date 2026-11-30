#!/usr/bin/env bash
# Local pttd for the emulator loop (fake FCM, http on localhost). State lives in .scratch/dev-server/.
# See docs/runbooks/emulator.md.
#
# Usage: scripts/dev-server.sh <command>
#   start [--fresh]    build pttd from server/, start it detached, wait for /healthz.
#                      --fresh deletes the database first. Refuses if port 8080 is taken.
#   stop               stop the server we started
#   status             running or not, pid, healthz
#   bootstrap <name>   create the first admin; writes the pttenroll1: line to
#                      .scratch/dev-server/enroll-<name>.txt and prints only that path
#   fake-fcm           compact list of recorded fake pushes
#   logs [n]           last n log lines (default 40)
# Exit codes: 0 ok, 1 failure, 2 usage error.

set -euo pipefail

here=$(cd -- "$(dirname -- "$0")" && pwd -P)
root=$(cd -- "$here/.." && pwd -P)
dir=$root/.scratch/dev-server
port=8080
internal=127.0.0.1:9090

usage() { sed -n '2,/^# Exit codes/p' "$0" | sed 's/^# \{0,1\}//'; }
die() { echo "error: $*" >&2; exit 1; }

export PTTD_DB_PATH=$dir/pttd.db
export PTTD_SNAPSHOT_DIR=$dir/snap
export PTTD_FCM_FAKE=true
export PTTD_PUBLIC_URL=http://localhost:$port
export PTTD_LISTEN_ADDR=127.0.0.1:$port
export PTTD_INTERNAL_ADDR=$internal

healthy() { curl -sf "http://localhost:$port/healthz" >/dev/null 2>&1; }

running_pid() {
  local pid
  pid=$(cat "$dir/pid" 2>/dev/null || true)
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then echo "$pid"; fi
}

cmd_start() {
  local fresh=0
  case "${1:-}" in
    --fresh) fresh=1 ;;
    "") ;;
    *) echo "usage: $0 start [--fresh]" >&2; exit 2 ;;
  esac
  if [ -n "$(running_pid)" ]; then
    echo "already running (pid $(running_pid))"
    [ "$fresh" -eq 0 ] && return 0
    cmd_stop
  fi
  if healthy || (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then
    die "something already listens on port $port (not started by this script)"
  fi
  mkdir -p "$dir"
  [ "$fresh" -eq 1 ] && rm -rf "$dir/pttd.db" "$dir/pttd.db-"* "$dir/snap"
  (cd "$root/server" && go build -o "$dir/pttd" ./cmd/pttd) || die "go build failed"
  nohup setsid "$dir/pttd" serve >"$dir/pttd.log" 2>&1 </dev/null &
  echo $! >"$dir/pid"
  local _
  for _ in $(seq 1 30); do
    if healthy; then
      echo "pttd up on http://localhost:$port (pid $(cat "$dir/pid"), log $dir/pttd.log)"
      return 0
    fi
    kill -0 "$(cat "$dir/pid")" 2>/dev/null || break
    sleep 1
  done
  tail -n 20 "$dir/pttd.log" >&2
  die "pttd did not become healthy"
}

cmd_stop() {
  local pid
  pid=$(running_pid)
  if [ -z "$pid" ]; then
    echo "not running"
    return 0
  fi
  kill "$pid" 2>/dev/null || true
  for _ in $(seq 1 20); do
    kill -0 "$pid" 2>/dev/null || { echo "stopped"; rm -f "$dir/pid"; return 0; }
    sleep 0.5
  done
  kill -9 "$pid" 2>/dev/null || true
  rm -f "$dir/pid"
  echo "killed"
}

cmd_status() {
  local pid
  pid=$(running_pid)
  if [ -n "$pid" ]; then
    echo "running pid $pid, healthz $(healthy && echo ok || echo FAIL)"
  else
    echo "not running"
    return 1
  fi
}

cmd_bootstrap() {
  [ $# -eq 1 ] || { echo "usage: $0 bootstrap <name>" >&2; exit 2; }
  [[ $1 =~ ^[A-Za-z0-9_-]+$ ]] || { echo "name must match [A-Za-z0-9_-]+" >&2; exit 2; }
  [ -x "$dir/pttd" ] || die "pttd not built; run '$0 start' first"
  local out line
  out=$("$dir/pttd" admin bootstrap "$1" 2>&1) || { echo "$out" | tail -n 5 >&2; die "bootstrap failed (admin exists? use start --fresh)"; }
  line=$(grep -m1 '^pttenroll1:' <<<"$out" || true)
  [ -n "$line" ] || die "no pttenroll1: line in bootstrap output"
  (umask 077; printf '%s\n' "$line" >"$dir/enroll-$1.txt")
  echo "$dir/enroll-$1.txt"
}

cmd_fake_fcm() {
  local body
  body=$(curl -sf "http://$internal/internal/fake-fcm") || die "cannot reach http://$internal/internal/fake-fcm"
  if command -v jq >/dev/null 2>&1; then
    if [ "$(jq -c 'if type == "array" then length else 1 end' <<<"$body")" = 0 ]; then
      echo "(no fake pushes recorded)"
    else
      jq -c 'if type == "array" then .[] else . end' <<<"$body" | cut -c1-200
    fi
  else
    printf '%s\n' "$body" | cut -c1-2000
  fi
}

cmd_logs() {
  local n=${1:-40}
  [[ $n =~ ^[0-9]+$ ]] || { echo "usage: $0 logs [n]" >&2; exit 2; }
  tail -n "$n" "$dir/pttd.log"
}

[ $# -ge 1 ] || { usage >&2; exit 2; }
cmd=$1
shift
case $cmd in
  -h | --help | help) usage ;;
  start) cmd_start "$@" ;;
  stop) cmd_stop ;;
  status) cmd_status ;;
  bootstrap) cmd_bootstrap "$@" ;;
  fake-fcm) cmd_fake_fcm ;;
  logs) cmd_logs "$@" ;;
  *) echo "unknown command: $cmd" >&2; usage >&2; exit 2 ;;
esac
