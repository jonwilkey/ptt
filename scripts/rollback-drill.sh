#!/usr/bin/env bash
# Run and check the production rollback drill (docs/runbooks/rollback-drill.md).
# Usage: scripts/rollback-drill.sh pre   [--state FILE] [--ssh-host HOST]
#        scripts/rollback-drill.sh start [--state FILE] [--ssh-host HOST]
#        scripts/rollback-drill.sh verify [--run ID] [--wait] [--state FILE] [--ssh-host HOST]
#
#   pre     READ-ONLY. Checks that the drill can start: gh login, the deployed release contains the
#           drill build, no infra / rollback-drill / server-release / weekly-maintenance /
#           release-please run active (deploy-prod only runs inside those),
#           production database ok with no active sessions, public /healthz 200. Records version,
#           schema version, time and deployed tag in the state file (default .drill/rollback-state.json,
#           gitignored).
#   start   Runs pre; when nothing FAILs, you must type "break production" (there is no --yes), then
#           dispatches rollback-drill.yml on main, finds the run and stores its id in the state file.
#           PRODUCTION GOES DOWN for minutes once you approve the "production" environment.
#   verify  READ-ONLY. After the run: it finished with success, no missing-snapshot warning, /healthz
#           200, schema and version equal the recorded ones (and the schema is not 99999), the restore
#           marks exist on the host, the ptt-uptime check flipped down and up. Prints TODO rows for what
#           only a person can check, and a drill-log row to paste into the runbook.
#
# Production access is only these fixed read-only ssh commands (the user comes from your ssh config
# for the host: set User there):
#   ssh HOST sudo docker compose -f /opt/ptt/compose.yaml exec -T pttd /pttd admin status --json
#   ssh HOST sudo find /data/snapshots -maxdepth 1 -name 'restored-pre-migrate-*' -newermt TIME
#   ssh HOST sudo find /data -maxdepth 1 -name 'rolled-back-*' -newermt TIME
# HOST defaults to ptt-prod; override with --ssh-host or PTT_SSH_HOST. The Healthchecks.io key
# (HEALTHCHECKS_API_KEY in sops) goes to curl on stdin and is never printed; without it that row is SKIP.
#
# Output: one row per check (OK, WARN, FAIL, SKIP, TODO). Exit codes: 0 no FAIL, 1 at least one FAIL,
# 2 bad usage.
# Env overrides, for tests: PTT_REPO_ROOT, PTT_SOPS_FILE, PTT_SSH_HOST, PTT_HC_API_URL, PTT_DRILL_POLL
# (seconds between polls, default 5).

set -uo pipefail

here=$(cd -- "$(dirname -- "$0")" && pwd -P)
root=${PTT_REPO_ROOT:-$(cd -- "$here/.." && pwd -P)}
sops_file=${PTT_SOPS_FILE:-$root/infra/secrets/github.sops.yaml}
hc_api=${PTT_HC_API_URL:-https://healthchecks.io/api/v3}
host=${PTT_SSH_HOST:-ptt-prod}
state=$root/.drill/rollback-state.json
poll=${PTT_DRILL_POLL:-5}
usage="usage: $0 <pre|start|verify> [--state FILE] [--ssh-host HOST] [--run ID] [--wait]"

[ $# -ge 1 ] || { echo "$usage" >&2; exit 2; }
mode=$1
shift
case "$mode" in pre | start | verify) ;; -h | --help) sed -n 2,28p "$0"; exit 0 ;; *) echo "$usage" >&2; exit 2 ;; esac
run_id=""
wait_run=0
while [ $# -gt 0 ]; do
  case "$1" in
    --state | --ssh-host | --run)
      [ $# -ge 2 ] || { echo "$usage" >&2; exit 2; }
      case "$1" in --state) state=$2 ;; --ssh-host) host=$2 ;; --run) run_id=$2 ;; esac
      shift
      ;;
    --wait) wait_run=1 ;;
    -h | --help) sed -n 2,28p "$0"; exit 0 ;;
    *) echo "$usage" >&2; exit 2 ;;
  esac
  shift
done
if [ "$wait_run" -eq 1 ] && [ "$mode" != verify ]; then echo "$usage" >&2; exit 2; fi
if [ -n "$run_id" ] && ! [[ "$run_id" =~ ^[0-9]+$ ]]; then echo "run id must be a number" >&2; exit 2; fi
if ! [[ "$host" =~ ^[A-Za-z0-9._@-]+$ ]]; then echo "bad ssh host" >&2; exit 2; fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

rows=()
row() { rows+=("$1|$2|$3"); }
py() { python3 -I "$here/rollback-drill.py" "$@"; }
sops_get() { sops -d --extract "[\"$1\"]" "$sops_file" 2>/dev/null; }
kv() { sed -n "s/^$2=//p" <<<"$1" | head -n 1; }
nfails() { local r n=0; for r in "${rows[@]}"; do if [ "${r%%|*}" = FAIL ]; then n=$((n + 1)); fi; done; echo "$n"; }

finish() {
  local r st rest warns=0 fails=0
  printf '%-6s %-9s %s\n' STATUS CHECK DETAIL
  for r in "${rows[@]}"; do
    st=${r%%|*}
    rest=${r#*|}
    printf '%-6s %-9s %s\n' "$st" "${rest%%|*}" "${rest#*|}"
    if [ "$st" = FAIL ]; then fails=$((fails + 1)); fi
    if [ "$st" = WARN ]; then warns=$((warns + 1)); fi
  done
  echo
  echo "$fails FAIL, $warns WARN"
  if [ "$fails" -gt 0 ]; then return 1; fi
  return 0
}

# ssh_run CMD...: one fixed read-only command on the production host.
ssh_run() { ssh -o BatchMode=yes -o ConnectTimeout=15 "$host" "$@"; }

prod_status() {
  ssh_run sudo docker compose -f /opt/ptt/compose.yaml exec -T pttd /pttd admin status --json 2>/dev/null |
    py status 2>/dev/null
}

# ghcr_get PATH [-L]: GET from ghcr.io with the anonymous pull token (on stdin, not in argv).
ghcr_get() {
  printf 'header = "Authorization: Bearer %s"\n' "$ghcr_token" |
    curl -fsS --max-time 20 -K - \
      -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json' \
      ${2:+"$2"} "https://ghcr.io/v2/$ghcr_path/$1" 2>/dev/null
}

check_healthz() {
  local code
  code=$(curl -fsS --max-time 10 -o /dev/null -w '%{http_code}' "https://$domain/healthz" 2>/dev/null)
  if [ "$code" = 200 ]; then
    row OK healthz "production /healthz: 200"
  else
    row FAIL healthz "production /healthz: not 200 (${code:-no response})"
  fi
}

resolve() {
  if ! gh auth status >/dev/null 2>&1; then
    row FAIL gh "gh is not authenticated (gh auth login)"
    return 1
  fi
  repo=$(cd -- "$root" && gh repo view --json nameWithOwner --jq .nameWithOwner 2>/dev/null)
  if [ -z "$repo" ]; then
    row FAIL gh "cannot read the repository with gh"
    return 1
  fi
  row OK gh "authenticated; repository resolved"
  if ! command -v sops >/dev/null 2>&1; then
    row FAIL domain "sops not installed"
    return 1
  fi
  domain=$(sops_get TOFU_RECORD_NAME)
  if [ -z "$domain" ]; then
    row FAIL domain "no domain in sops (TOFU_RECORD_NAME)"
    return 1
  fi
}

# The deployed release must contain the drill build: the rule of rollback-drill.yml.
check_release() {
  local m d kind digest ver f dockerfile
  ghcr_path=$(printf '%s' "$repo" | tr '[:upper:]' '[:lower:]')/pttd
  ghcr_token=$(curl -fsS --max-time 10 "https://ghcr.io/token?scope=repository:$ghcr_path:pull" 2>/dev/null |
    python3 -I -c 'import json, sys; print(json.load(sys.stdin)["token"])' 2>/dev/null)
  if [ -z "$ghcr_token" ]; then
    row FAIL release "cannot get an anonymous ghcr.io token"
    return
  fi
  m=$(ghcr_get manifests/deployed) || m=""
  if [ -z "$m" ]; then
    row FAIL release "pttd:deployed does not exist. Deploy a release through deploy-prod.yml first (or seed the tag; docs/setup.md)."
    return
  fi
  d=$(py manifest <<<"$m") || d=""
  kind=${d%% *}
  digest=${d#* }
  if [ "$kind" = child ]; then
    m=$(ghcr_get "manifests/$digest") || m=""
    d=$(py manifest <<<"$m") || d=""
    kind=${d%% *}
    digest=${d#* }
  fi
  if [ "$kind" != config ]; then
    row FAIL release "cannot read the deployed image manifest"
    return
  fi
  ver=$(ghcr_get "blobs/$digest" -L | py label) || ver=""
  if [ -z "$ver" ] || [ "$ver" = bad-label ]; then
    row FAIL release "The deployed image's version label is not a release version."
    return
  fi
  tag=server-v$ver
  for f in server/internal/db/drill/99999_drill.sql server/internal/db/drill.go server/internal/app/drill.go; do
    if ! gh api "repos/$repo/contents/$f?ref=$tag" --jq .type >/dev/null 2>&1; then
      row FAIL release "$tag has no $f: deploy a release that contains the drill build first."
      return
    fi
  done
  dockerfile=$(gh api -H 'Accept: application/vnd.github.raw' "repos/$repo/contents/server/Dockerfile?ref=$tag" 2>/dev/null)
  if ! grep -q '^ARG GO_TAGS=' <<<"$dockerfile"; then
    row FAIL release "$tag's Dockerfile has no GO_TAGS: deploy a release that contains the drill build first."
    return
  fi
  row OK release "production runs $tag, which contains the drill build"
}

check_busy() {
  local list busy
  # deploy-prod is workflow_call only: its jobs belong to its callers' runs, so list the callers.
  if ! list=$(gh run list -R "$repo" -L 50 --json workflowName,status 2>/dev/null) ||
    ! busy=$(py busy infra rollback-drill server-release weekly-maintenance release-please <<<"$list"); then
    row FAIL runs "cannot list the workflow runs"
    return
  fi
  if [ -n "$busy" ]; then
    row FAIL runs "not idle: $busy; wait for them to finish"
  else
    row OK runs "no infra, rollback-drill, server-release, weekly-maintenance or release-please run active"
  fi
}

check_prod_before() {
  local s
  s=$(prod_status)
  if [ -z "$s" ]; then
    row FAIL prod "cannot read 'admin status --json' over ssh ($host)"
    return
  fi
  pre_version=$(kv "$s" version)
  pre_schema=$(kv "$s" schema)
  if [ "$(kv "$s" db_ok)" != 1 ]; then
    row FAIL prod "database is not ok"
  elif [ "$pre_schema" = 99999 ]; then
    row FAIL prod "schema version is already 99999"
  elif [ "$(kv "$s" sessions)" != 0 ]; then
    row FAIL prod "$(kv "$s" sessions) active session(s): wait until a phone is not mid-session"
  else
    row OK prod "database ok; active sessions 0; version $pre_version, schema $pre_schema"
  fi
}

do_pre() {
  resolve || return 0
  check_release
  check_busy
  check_prod_before
  check_healthz
  if [ "$(nfails)" -eq 0 ]; then
    py state-set "$state" "version=$pre_version" "schema=$pre_schema" \
      "pre_time=$(date -u +%Y-%m-%dT%H:%M:%SZ)" "tag=$tag" "run_id="
    row OK state "recorded version, schema, time and tag in $state"
  fi
}

# ---- start -----------------------------------------------------------------------------------
do_start() {
  local phrase since n id me
  do_pre
  if [ "$(nfails)" -ne 0 ]; then
    finish
    echo "not starting: fix the FAIL rows first" >&2
    exit 1
  fi
  finish
  echo
  echo "This takes production DOWN for several minutes once you approve the 'production' environment." >&2
  printf 'Type "break production" to dispatch the drill: ' >&2
  IFS= read -r phrase || phrase=""
  if [ "$phrase" != "break production" ]; then
    echo "not confirmed; nothing was dispatched" >&2
    exit 1
  fi
  me=$(gh api user --jq .login 2>/dev/null) || me=""
  if [ -z "$me" ]; then
    echo "cannot read the gh login; nothing was dispatched" >&2
    exit 1
  fi
  since=$(date -u -d '-30 seconds' +%Y-%m-%dT%H:%M:%SZ)
  if ! gh workflow run rollback-drill.yml -R "$repo" --ref main -f confirm='break production' >/dev/null; then
    echo "gh workflow run failed" >&2
    exit 1
  fi
  id=""
  for n in 1 2 3 4 5 6; do
    # Our dispatch: workflow_dispatch on main by this user; the oldest run since the dispatch.
    id=$(gh run list -R "$repo" --workflow rollback-drill.yml --event workflow_dispatch --branch main \
      --user "$me" -L 10 --json databaseId,createdAt 2>/dev/null | py pick-run "$since") || id=""
    if [ -n "$id" ]; then break; fi
    if [ "$n" -lt 6 ]; then sleep "$poll"; fi
  done
  if [ -z "$id" ]; then
    echo "dispatched, but the new run was not found: see 'gh run list --workflow rollback-drill.yml', then verify --run ID" >&2
    exit 1
  fi
  py state-set "$state" "run_id=$id" "dispatched=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "Run $id: https://github.com/$repo/actions/runs/$id"
  echo "Next: approve the 'production' environment (Review deployments) once the family is told,"
  echo "then, after 10 to 15 minutes: scripts/rollback-drill.sh verify --wait"
  exit 0
}

# ---- verify ----------------------------------------------------------------------------------
check_marks() {
  local when=$1 snaps rolled ns nr
  if ! [[ "$when" =~ ^[0-9T:Z-]+$ ]]; then
    row FAIL marks "bad run start time"
    return
  fi
  if ! snaps=$(ssh_run sudo find /data/snapshots -maxdepth 1 -name "'restored-pre-migrate-*'" -newermt "'$when'" 2>/dev/null) ||
    ! rolled=$(ssh_run sudo find /data -maxdepth 1 -name "'rolled-back-*'" -newermt "'$when'" 2>/dev/null); then
    row FAIL marks "cannot read the host marks over ssh ($host)"
    return
  fi
  ns=$(grep -c . <<<"$snaps")
  nr=$(grep -c . <<<"$rolled")
  if [ "$ns" -eq 1 ] && [ "$nr" -ge 1 ]; then
    row OK marks "1 restored-pre-migrate-* snapshot and $nr rolled-back-* dir(s) newer than the run start"
  else
    row FAIL marks "want exactly 1 restored-pre-migrate-* snapshot and at least 1 rolled-back-* dir newer than the run start; found $ns and $nr"
  fi
}

check_hc() {
  local key code ident epoch crc=0 res
  key=$(sops_get HEALTHCHECKS_API_KEY)
  if [ -z "$key" ]; then
    row SKIP hc "no HEALTHCHECKS_API_KEY in sops (scripts/sops-prompt.sh HEALTHCHECKS_API_KEY)"
    return
  fi
  code=$(printf 'header = "X-Api-Key: %s"\n' "$key" |
    curl -sS --max-time 10 -K - -o "$tmp/hc.json" -w '%{http_code}' "$hc_api/checks/" 2>/dev/null) || crc=$?
  if [ "$code" != 200 ]; then
    key=""
    row FAIL hc "Healthchecks API: HTTP ${code:-none} (curl rc $crc)"
    return
  fi
  ident=$(py find-check ptt-uptime <"$tmp/hc.json") || ident=""
  if [ -z "$ident" ]; then
    key=""
    row FAIL hc "no ptt-uptime check found"
    return
  fi
  epoch=$(date -u -d "$run_created" +%s)
  crc=0
  code=$(printf 'header = "X-Api-Key: %s"\n' "$key" |
    curl -sS --max-time 10 -K - -o "$tmp/flips.json" -w '%{http_code}' "$hc_api/checks/$ident/flips/?start=$epoch" 2>/dev/null) || crc=$?
  key=""
  if [ "$code" != 200 ]; then
    row FAIL hc "flips: HTTP ${code:-none} (curl rc $crc)"
    return
  fi
  res=$(py flips "$run_created" <"$tmp/flips.json") || res=""
  case "$res" in
    ok) row OK hc "ptt-uptime went down and back up since the run start" ;;
    nodown) row FAIL hc "ptt-uptime has no down flip since the run start: the outage was not seen" ;;
    noup) row FAIL hc "ptt-uptime went down but has no up flip yet: not recovered, or the flip is late; rerun verify" ;;
    *) row FAIL hc "cannot read the ptt-uptime flips" ;;
  esac
}

do_verify() {
  local info st concl run_end url ann annerr jobs j s ver schema want_v want_s dur
  [ -n "$run_id" ] || run_id=$(py state-get "$state" run_id)
  if [ -z "$run_id" ]; then
    echo "no run id: pass --run ID (or run start first)" >&2
    exit 2
  fi
  resolve || { finish; exit 1; }
  info=$(gh run view "$run_id" -R "$repo" --json status,conclusion,createdAt,updatedAt,url 2>/dev/null | py runinfo) || info=""
  if [ -z "$info" ]; then
    row FAIL run "cannot read run $run_id"
    finish
    exit 1
  fi
  read -r st concl run_created run_end url <<<"$info"
  if [ "$st" != completed ] && [ "$wait_run" -eq 1 ]; then
    echo "waiting for run $run_id (approve production if you haven't)..." >&2
    gh run watch "$run_id" -R "$repo" >/dev/null 2>&1
    info=$(gh run view "$run_id" -R "$repo" --json status,conclusion,createdAt,updatedAt,url 2>/dev/null | py runinfo) || info=""
    read -r st concl run_created run_end url <<<"$info"
  fi
  if [ "$st" != completed ]; then
    row FAIL run "run $run_id is $st, still running, rerun verify later ($url)"
    finish
    exit 1
  fi
  if [ "$concl" = success ]; then
    row OK run "run $run_id concluded success"
  else
    row FAIL run "run $run_id concluded $concl ($url)"
  fi

  # The deploy scripts emit ::warning:: annotations in capitals when no snapshot could be restored.
  ann=none
  annerr=""
  gh api "repos/$repo/actions/runs/$run_id/jobs?per_page=100" >"$tmp/jobs.json" 2>/dev/null || : >"$tmp/jobs.json"
  jobs=$(py jobids <"$tmp/jobs.json" 2>/dev/null) || jobs=""
  if [ -z "$jobs" ]; then
    row WARN annots "cannot list the run's jobs; read the run summary for a missing-snapshot warning"
  else
    for j in $jobs; do
      if ! s=$(gh api "repos/$repo/check-runs/$j/annotations?per_page=100" 2>/dev/null | py annotations) || [ -z "$s" ] || [ "$s" = error ]; then
        annerr="$annerr $j"
        continue
      fi
      if [ "$s" = snapshot ]; then ann=snapshot; break; fi
      if [ "$s" = unknown ]; then ann=unknown; fi
    done
    if [ "$ann" = snapshot ]; then
      row FAIL annots "a job warns that NO PRE-MIGRATION SNAPSHOT existed: only the image was rolled back"
    elif [ -n "$annerr" ]; then
      row WARN annots "cannot read annotations for job$annerr; read the run summary"
    elif [ "$ann" = unknown ]; then
      row WARN annots "a job warns it could not tell whether the deploy migrated; read the run summary"
    else
      row OK annots "no missing-snapshot warning in the run's annotations"
    fi
  fi

  check_healthz

  s=$(prod_status)
  if [ -z "$s" ]; then
    row FAIL prod "cannot read 'admin status --json' over ssh ($host)"
  else
    ver=$(kv "$s" version)
    schema=$(kv "$s" schema)
    want_v=$(py state-get "$state" version)
    want_s=$(py state-get "$state" schema)
    if [ "$(kv "$s" db_ok)" != 1 ]; then
      row FAIL prod "database is not ok"
    elif [ "$schema" = 99999 ]; then
      row FAIL prod "schema version is 99999: the restore did not happen; treat as an incident"
    elif [ -z "$want_s" ]; then
      row WARN prod "no recorded state in $state: not comparing; now version $ver, schema $schema"
    elif [ "$schema" != "$want_s" ]; then
      row FAIL prod "schema version $schema, recorded $want_s"
    elif [ "$ver" != "$want_v" ]; then
      row FAIL prod "version $ver, recorded $want_v"
    else
      row OK prod "database ok; version $ver and schema $schema equal the recorded values"
    fi
  fi

  check_marks "$run_created"
  check_hc
  row TODO emails "every admin received the ptt-uptime down email (and up, if their integration notifies on up)"
  row TODO phone "an enrolled phone still works (send a page, or Test alert)"
  finish
  # shellcheck disable=SC2181
  if [ $? -eq 0 ]; then
    if dur=$(py jobspan <"$tmp/jobs.json" 2>/dev/null); then
      dur="$dur min"
    else
      dur="$(py minutes "$run_created" "$run_end") min incl. approval wait"
    fi
    echo
    echo "Drill log row (docs/runbooks/rollback-drill.md):"
    echo "| ${run_created%%T*} | $run_id | success; $dur; rolled back to $ver, schema $schema |"
    exit 0
  fi
  exit 1
}

case "$mode" in
  pre)
    do_pre
    finish
    exit $?
    ;;
  start) do_start ;;
  verify) do_verify ;;
esac
