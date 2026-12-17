#!/usr/bin/env bash
# ci-retry's only step (docs/operations.md, "ci-retry"; ADR 0026), also called by renovate-retry.
# CI fails often on an upstream registry that refused or dropped a request: Docker Hub or Maven
# Central answering 429, a 5xx, a reset connection. Rerunning the failed jobs fixes those, and
# nothing else reran them. This reads the log of every failed job of one `ci` run and reruns the
# failed jobs only when every one of them matches a TRANSIENT_PATTERNS signature. A run with any
# other failure (a test, a lint, a flaky test) is left red for a person.
#
#   ci-retry.sh <run-id> [--max-attempts N] [--wait SECONDS] [--dry-run]
#     --max-attempts: rerun only while the run's attempt number is below N (default 3).
#     --wait: sleep this long before the rerun (default 0).
#     --dry-run: read only; report what it would do.
#
# Prints one line, "run <id>: <decision>", and exits with:
#   0  reran the failed jobs (with --dry-run: would rerun; nothing changed)
#   10 not transient: a failed job's log matches no transient signature (left red)
#   11 attempts exhausted: the run's attempt number is at least N
#   12 nothing to rerun: run not completed, conclusion not failure, or no failed job
#   1  usage or API error
#
# Env: GH_REPO (owner/name; default GITHUB_REPOSITORY, then the current gh repository).
# Needs gh (actions: write to read logs and rerun jobs) and jq. Never runs code from the run.

set -euo pipefail

# Signatures of a failure that is upstream's, not the change's: extended regexes, matched
# case-insensitively against each failed job's log (`gh run view --log-failed`). Keep the list
# conservative: a false "transient" costs a rerun (up to the cap), a false "real" costs a person.
# Never add a 404, a missing version, or a bare "Could not resolve": a missing artifact stays
# missing. Each pattern needs a case in scheduled-test.sh.
TRANSIENT_PATTERNS=(
  # HTTP 429. Docker Hub: "429 Too Many Requests", "toomanyrequests: ..."; Gradle: "Received
  # status code 429 from server: Too Many Requests".
  '429 Too Many Requests'
  'status code 429'
  'toomanyrequests'
  'rate limit exceeded'
  # 5xx from a registry or download (Gradle: "Received status code 503 from server").
  'status code 50[0234]'
  '50[234] (Bad Gateway|Service Unavailable|Gateway Time-?out)'
  # Dropped or stalled connections (Go, Java and Node spellings).
  'connection reset by peer'
  'i/o timeout'
  'TLS handshake timeout'
  'ETIMEDOUT'
  'ECONNRESET'
  'Read timed out'
  # Refused only for a Go HTTPS fetch ('Get "https://...": dial tcp ...: connection refused'). A
  # refused local connection is a test or a service that did not start: real.
  '"https://[^"]*": dial tcp [^ ]*: connect: connection refused'
)

usage() {
  echo "::error::usage: ci-retry.sh <run-id> [--max-attempts N] [--wait SECONDS] [--dry-run]" >&2
  exit 1
}

run_id="" max_attempts=3 wait_s=0 dry_run=false
while [ $# -gt 0 ]; do
  case "$1" in
    --max-attempts)
      [ $# -ge 2 ] || usage
      max_attempts="$2"
      shift 2
      ;;
    --wait)
      [ $# -ge 2 ] || usage
      wait_s="$2"
      shift 2
      ;;
    --dry-run)
      dry_run=true
      shift
      ;;
    -*) usage ;;
    *)
      [ -z "$run_id" ] || usage
      run_id="$1"
      shift
      ;;
  esac
done
if [[ ! "$run_id" =~ ^[0-9]+$ || ! "$max_attempts" =~ ^[1-9][0-9]*$ || ! "$wait_s" =~ ^[0-9]+$ ]]; then
  usage
fi

repo="${GH_REPO:-${GITHUB_REPOSITORY:-}}"
if [ -z "$repo" ]; then
  repo="$(gh repo view --json nameWithOwner --jq .nameWithOwner)"
fi
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

api_error() {
  echo "::error::run ${run_id}: $1" >&2
  exit 1
}

gh run view "$run_id" --repo "$repo" --json status,conclusion,attempt,jobs > "$tmp/run.json" ||
  api_error "could not read the run."
status="$(jq -r '.status // ""' "$tmp/run.json")"
conclusion="$(jq -r '.conclusion // ""' "$tmp/run.json")"
attempt="$(jq -r '.attempt // ""' "$tmp/run.json")"
[[ "$attempt" =~ ^[0-9]+$ ]] || api_error "the run has no attempt number."

if [ "$status" != completed ]; then
  echo "run ${run_id}: ${status}, not completed; nothing to rerun."
  exit 12
fi
if [ "$conclusion" != failure ]; then
  echo "run ${run_id}: concluded ${conclusion:-without a conclusion}, not failure; nothing to rerun."
  exit 12
fi
# One TSV line per failed job of the latest attempt: id, name.
jq -r '.jobs[] | select(.conclusion == "failure" or .conclusion == "timed_out")
  | [.databaseId, (.name | gsub("[\t\r\n]"; " "))] | @tsv' "$tmp/run.json" > "$tmp/failed.tsv"
if [ ! -s "$tmp/failed.tsv" ]; then
  echo "run ${run_id}: no job failed or timed out; nothing to rerun."
  exit 12
fi
if [ "$attempt" -ge "$max_attempts" ]; then
  echo "run ${run_id}: attempt ${attempt} of at most ${max_attempts}; attempts exhausted, left red."
  exit 11
fi

# The first signature each failed job's log matches; any job matching none is a real failure.
causes=()
while IFS=$'\t' read -r job_id job_name; do
  # To a file, not a pipe: grep -q would close the pipe early and fail gh under pipefail.
  gh run view --repo "$repo" --job "$job_id" --log-failed > "$tmp/job.log" ||
    api_error "could not read the log of job ${job_name}."
  cause=""
  for pattern in "${TRANSIENT_PATTERNS[@]}"; do
    cause="$(grep -oiE -m 1 -- "$pattern" "$tmp/job.log" | sed -n 1p || true)"
    [ -z "$cause" ] || break
  done
  if [ -z "$cause" ]; then
    echo "run ${run_id}: job ${job_name} failed for a reason that is not transient; left red."
    exit 10
  fi
  causes+=("${job_name} (${cause})")
done < "$tmp/failed.tsv"

list="$(printf '%s, ' "${causes[@]}")"
list="${list%, }"
next=$((attempt + 1))
if [ "$dry_run" = true ]; then
  echo "run ${run_id}: transient failure in ${list}; would rerun the failed jobs as attempt ${next} of ${max_attempts} after ${wait_s} s."
  exit 0
fi
sleep "$wait_s"
gh run rerun "$run_id" --repo "$repo" --failed > /dev/null || api_error "could not rerun the failed jobs."
echo "run ${run_id}: transient failure in ${list}; reran the failed jobs as attempt ${next} of ${max_attempts}."
