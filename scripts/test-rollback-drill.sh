#!/usr/bin/env bash
# Test for rollback-drill.sh against fake gh, ssh, curl and sops.
# Usage: scripts/test-rollback-drill.sh   (called by scripts/test-scripts.sh)
# Exit codes: 0 all passed, 1 a check failed.

set -u

here=$(cd -- "$(dirname -- "$0")" && pwd -P)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }

KEY="fake-hc-key-for-test"
export FAKE_LOG="$tmp/calls.log" FAKE_STDIN="$tmp/stdin.log"
mkdir -p "$tmp/bin" "$tmp/root/infra/secrets"
: >"$tmp/root/infra/secrets/github.sops.yaml"
export PTT_REPO_ROOT="$tmp/root" PTT_SOPS_FILE="$tmp/root/infra/secrets/github.sops.yaml"
export PTT_HC_API_URL="https://hc.example.test/api/v3" PTT_DRILL_POLL=0

cat >"$tmp/bin/sops" <<SH
#!/bin/sh
echo "sops \$*" >>"\$FAKE_LOG"
case "\$*" in
  *HEALTHCHECKS_API_KEY*) printf '%s' "\${FAKE_HC_KEY-$KEY}" ;;
  *TOFU_RECORD_NAME*) printf '%s' "prod-host.example.org" ;;
esac
SH
cat >"$tmp/bin/ssh" <<'SH'
#!/bin/sh
echo "ssh $*" >>"$FAKE_LOG"
case "$*" in
  *"admin status"*) printf '%s' "${FAKE_STATUS-{\"db_ok\":true,\"schema_version\":42,\"binary_schema_version\":42,\"version\":\"1.2.3\",\"active_sessions\":0\}}" ;;
  *"find /data/snapshots"*) printf '%s' "${FAKE_SNAPS-/data/snapshots/restored-pre-migrate-1
}" ;;
  *"find /data -maxdepth"*) printf '%s' "${FAKE_ROLLED-/data/rolled-back-1
}" ;;
esac
SH
cat >"$tmp/bin/gh" <<'SH'
#!/bin/sh
echo "gh $*" >>"$FAKE_LOG"
wf=""; st=""; prev=""
for a in "$@"; do
  [ "$prev" = "--workflow" ] && wf=$a
  [ "$prev" = "--status" ] && st=$a
  prev=$a
done
case "$1 $2" in
  "auth status") exit 0 ;;
  "repo view") echo "owner/repo" ;;
  "workflow run") exit 0 ;;
  "run watch") exit 0 ;;
  "run list")
    case "$*" in
      *workflowName*) echo "${FAKE_BUSY_JSON:-[]}"; exit 0 ;;
    esac
    if [ -n "${FAKE_NO_RUN:-}" ]; then echo '[]'
    elif [ -n "${FAKE_RUNS_JSON:-}" ]; then echo "$FAKE_RUNS_JSON"
    else echo '[{"databaseId":777,"createdAt":"2099-01-01T00:00:00Z"}]'; fi ;;
  "run view")
    if [ -n "${FAKE_RUN_ONCE:-}" ] && [ ! -e "$FAKE_RUN_ONCE" ]; then
      : >"$FAKE_RUN_ONCE"
      echo '{"status":"in_progress","conclusion":null,"createdAt":"2026-11-28T10:00:00Z","updatedAt":"2026-11-28T10:01:00Z","url":"https://example.com/run"}'
    else
      echo "${FAKE_RUN_JSON:-{\"status\":\"completed\",\"conclusion\":\"success\",\"createdAt\":\"2026-11-28T10:00:00Z\",\"updatedAt\":\"2026-11-28T10:12:00Z\",\"url\":\"https://example.com/run\"\}}"
    fi ;;
  api*)
    case "$*" in
      */contents/*) [ -n "${FAKE_NO_DRILL:-}" ] && exit 1
        case "$*" in *Dockerfile*) echo "ARG GO_TAGS=" ;; *) echo file ;; esac ;;
      "api user"*) echo me ;;
      *jobs*) echo '{"jobs":[{"id":11,"name":"build the drill image","started_at":"2026-11-28T10:00:10Z","completed_at":"2026-11-28T10:03:00Z"},{"id":12,"name":"deploy / deploy (production)","started_at":"2026-11-28T10:04:00Z","completed_at":"2026-11-28T10:11:00Z"}]}' ;;
      *annotations*) [ -n "${FAKE_ANN_FAIL:-}" ] && exit 1
        echo "${FAKE_ANN:-[]}" ;;
    esac ;;
esac
SH
cat >"$tmp/bin/curl" <<'SH'
#!/bin/sh
echo "curl $*" >>"$FAKE_LOG"
out=""; prev=""
for a in "$@"; do
  [ "$prev" = "-o" ] && out=$a
  prev=$a
  last=$a
done
case "$*" in *"-K -"*) cat >>"$FAKE_STDIN" ;; esac
case "$last" in
  *ghcr.io/token*) printf '{"token":"fake-ghcr-token"}' ;;
  *manifests/deployed) printf '{"config":{"digest":"sha256:cfg"}}' ;;
  *blobs/*) printf '{"config":{"Labels":{"org.opencontainers.image.version":"1.2.3"}}}' ;;
  *healthz) printf '200' ;;
  */checks/) printf '{"checks":[{"name":"ptt-uptime","uuid":"u-1"}]}' >"$out"; printf '200' ;;
  */flips/*) if [ -n "${FAKE_FLIPS+x}" ]; then printf "%s" "$FAKE_FLIPS" >"$out"; else printf "%s" '{"flips":[{"timestamp":"2026-11-28T10:09:00+00:00","up":1},{"timestamp":"2026-11-28T10:05:00+00:00","up":0}]}' >"$out"; fi; printf 200 ;;
esac
SH
chmod +x "$tmp/bin/"*
export PATH="$tmp/bin:$PATH"

n=0
# t NAME STATE_MODE ARGS...: runs the script into $tmp/out; STATE_MODE is "state" or "nostate".
t() {
  local mode=$1
  shift
  : >"$FAKE_LOG"
  : >"$FAKE_STDIN"
  rm -f "$tmp/state.json" "$tmp/once"
  if [ "$mode" = state ]; then
    printf '{"version":"1.2.3","schema":"42","run_id":"777"}\n' >"$tmp/state.json"
  fi
  "$here/rollback-drill.sh" "$@" --state "$tmp/state.json" >"$tmp/out" 2>&1 <"${STDIN_FILE:-/dev/null}"
  rc=$?
}
expect() { # NAME RC PATTERN
  n=$((n + 1))
  if [ "$rc" -eq "$2" ] && grep -q -- "$3" "$tmp/out"; then ok "$1"; else bad "$1 (rc $rc, want $2, pattern $3)"; sed 's/^/  | /' "$tmp/out" | head -n 12; fi
}
stateval() { python3 -I "$here/rollback-drill.py" state-get "$tmp/state.json" "$1"; }

t nostate pre
expect "pre happy path" 0 "0 FAIL"
if [ "$(stateval version)/$(stateval schema)/$(stateval tag)" = "1.2.3/42/server-v1.2.3" ]; then ok "pre writes state"; else bad "pre writes state"; fi
FAKE_STATUS='{"db_ok":true,"schema_version":42,"version":"1.2.3","active_sessions":2}' t nostate pre
expect "pre FAIL on active sessions" 1 "FAIL  *prod.*wait"
if [ ! -e "$tmp/state.json" ]; then ok "no state written on FAIL"; else bad "no state written on FAIL"; fi
FAKE_NO_DRILL=1 t nostate pre
expect "pre FAIL release without drill build" 1 "FAIL  *release.*drill build"
FAKE_BUSY_JSON='[{"workflowName":"weekly-maintenance","status":"in_progress"}]' t nostate pre
expect "pre FAIL weekly-maintenance in progress" 1 "FAIL  *runs.*weekly-maintenance"
FAKE_BUSY_JSON='[{"workflowName":"infra","status":"queued"}]' t nostate pre
expect "pre FAIL run queued" 1 "FAIL  *runs.*infra"
FAKE_BUSY_JSON='[{"workflowName":"release-please","status":"waiting"}]' t nostate pre
expect "pre FAIL release-please waiting" 1 "FAIL  *runs.*release-please"
FAKE_BUSY_JSON='[{"workflowName":"infra","status":"completed"},{"workflowName":"other","status":"in_progress"}]' t nostate pre
expect "pre ignores completed and unrelated runs" 0 "0 FAIL"

STDIN_FILE=/dev/null t nostate start
expect "start refuses without the phrase" 1 "not confirmed"
if ! grep -q 'workflow run' "$FAKE_LOG"; then ok "start dispatched nothing"; else bad "start dispatched nothing"; fi
printf 'yes\n' >"$tmp/yes"
STDIN_FILE="$tmp/yes" t nostate start
expect "start refuses a wrong phrase" 1 "not confirmed"
printf 'break production\n' >"$tmp/phrase"
STDIN_FILE="$tmp/phrase" t nostate start
expect "start dispatches and prints the run" 0 "actions/runs/777"
if [ "$(stateval run_id)" = 777 ] && grep -q "workflow run rollback-drill.yml.*confirm=break production" "$FAKE_LOG"; then ok "start records the run id"; else bad "start records the run id"; fi
if grep -q 'run list.*--event workflow_dispatch.*--branch main.*--user me' "$FAKE_LOG"; then ok "start filters the run lookup"; else bad "start filters the run lookup"; fi
FAKE_RUNS_JSON='[{"databaseId":901,"createdAt":"2099-01-01T00:05:00Z"},{"databaseId":888,"createdAt":"2099-01-01T00:00:00Z"},{"databaseId":700,"createdAt":"2000-01-01T00:00:00Z"}]' STDIN_FILE="$tmp/phrase" t nostate start
if [ "$(stateval run_id)" = 888 ]; then ok "start picks the oldest run after dispatch"; else bad "start picks the oldest run after dispatch"; fi
FAKE_NO_RUN=1 STDIN_FILE="$tmp/phrase" t nostate start
expect "start reports a run it cannot find" 1 "not found"
FAKE_NO_DRILL=1 STDIN_FILE="$tmp/phrase" t nostate start
if ! grep -q 'workflow run' "$FAKE_LOG"; then ok "start does not dispatch after a FAIL"; else bad "start does not dispatch after a FAIL"; fi

t state verify
expect "verify happy path" 0 "0 FAIL"
expect "verify prints the drill-log row" 0 '^| 2026-11-28 | 777 | success; 7 min;'
expect "verify prints TODO rows" 0 "TODO.*emails"
RUNJ='{"status":"completed","conclusion":"failure","createdAt":"2026-11-28T10:00:00Z","updatedAt":"2026-11-28T10:12:00Z","url":"u"}'
FAKE_RUN_JSON=$RUNJ t state verify
expect "verify FAIL on conclusion failure" 1 "FAIL  *run.*failure"
FAKE_STATUS='{"db_ok":true,"schema_version":99999,"version":"1.2.3"}' t state verify
expect "verify FAIL on schema 99999" 1 "FAIL  *prod.*99999"
FAKE_STATUS='{"db_ok":true,"schema_version":41,"version":"1.2.3"}' t state verify
expect "verify FAIL on schema mismatch" 1 "FAIL  *prod.*schema version 41"
FAKE_STATUS='{"db_ok":true,"schema_version":42,"version":"1.2.4"}' t state verify
expect "verify FAIL on version mismatch" 1 "FAIL  *prod.*version 1.2.4"
FAKE_SNAPS='' t state verify
expect "verify FAIL on missing restored snapshot" 1 "FAIL  *marks"
FAKE_ROLLED='' t state verify
expect "verify FAIL on missing rolled-back dir" 1 "FAIL  *marks"
FAKE_ANN='[{"message":"NO PRE-MIGRATION SNAPSHOT: x"}]' t state verify
expect "verify FAIL on missing-snapshot annotation" 1 "FAIL  *annots"
FAKE_FLIPS='[{"timestamp":"2026-11-28T10:05:00+00:00","up":1}]' t state verify
expect "verify FAIL without an HC down flip" 1 "FAIL  *hc.*no down flip"
FAKE_FLIPS='[{"timestamp":"2026-11-28T10:05:00+00:00","up":0}]' t state verify
expect "verify FAIL with a down flip but no up flip" 1 "FAIL  *hc.*no up flip"
FAKE_FLIPS='[{"timestamp":"2026-11-28T10:05:00+00:00","up":0},{"timestamp":"2026-11-28T10:09:00+00:00","up":1}]' t state verify
expect "verify OK with a bare flips list (documented shape)" 0 "OK  *hc"
FAKE_FLIPS='{"error":"x"}' t state verify
expect "verify FAIL (no traceback) on an unexpected flips body" 1 "FAIL  *hc  *cannot read the ptt-uptime flips"
FAKE_ANN_FAIL=1 t state verify
expect "verify WARN when annotations cannot be read" 0 "WARN  *annots.*cannot read annotations for job 11"
FAKE_RUN_JSON='{"status":"in_progress","conclusion":null,"createdAt":"2026-11-28T10:00:00Z","updatedAt":"2026-11-28T10:01:00Z","url":"u"}' t state verify
expect "verify still running" 1 "still running, rerun verify later"
FAKE_RUN_ONCE="$tmp/once" t state verify --wait
expect "verify --wait watches then passes" 0 "0 FAIL"
expect "verify --wait says it is waiting" 0 "waiting for run 777 .approve production"
FAKE_HC_KEY='' t state verify
expect "verify SKIP HC without a key" 0 "SKIP  *hc"
t nostate verify --run 777
expect "verify without state WARNs and does not compare" 0 "WARN  *prod.*no recorded state"
FAKE_STATUS='{"db_ok":true,"schema_version":99999,"version":"1.2.3"}' t nostate verify --run 777
expect "verify without state still FAILs on 99999" 1 "FAIL  *prod.*99999"
t nostate verify
expect "verify without a run id is a usage error" 2 "no run id"

t nostate bogus
expect "bad mode is a usage error" 2 "usage"
t nostate pre --wait
expect "--wait outside verify is a usage error" 2 "usage"

# The HC key goes to curl on stdin only: never in any fake's argv (all runs above wrote to the log last).
: >"$FAKE_LOG"
t state verify
if grep -q "$KEY" "$FAKE_LOG"; then bad "HC key leaked into argv"; else ok "HC key never in argv"; fi
if grep -q "$KEY" "$FAKE_STDIN"; then ok "HC key reached curl on stdin"; else bad "HC key reached curl on stdin"; fi
if grep -q "$KEY" "$tmp/out"; then bad "HC key printed"; else ok "HC key not printed"; fi
if grep -E '^ssh ' "$FAKE_LOG" | grep -qvE 'sudo (docker compose -f /opt/ptt/compose.yaml exec -T pttd /pttd admin status --json|find /data)'; then bad "ssh runs only the fixed commands"; else ok "ssh runs only the fixed commands"; fi

echo "$n expectations"
exit "$fail"
