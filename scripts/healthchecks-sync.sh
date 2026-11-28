#!/usr/bin/env bash
# Make the Healthchecks.io checks match infra/healthchecks/checks.yaml (runbook healthchecks-setup.md).
# Default is a report (one row per check and field: OK, CREATE, UPDATE field: actual -> desired,
# EXTRA for a project check not in the file) that changes nothing; it exits non-zero when anything
# differs, so a doctor check can use it. --apply creates missing checks and updates differing ones
# (full desired field set, by uuid); it never deletes or pauses, and a second run writes nothing.
# Needs a read-write project API key (scripts/sops-prompt.sh HEALTHCHECKS_API_KEY); a read-only
# key can report but not --apply. Needs sops, python3 with PyYAML.
# Usage: scripts/healthchecks-sync.sh [--apply] [--only SLUG[,SLUG...]]
# Env overrides, for tests: PTT_REPO_ROOT, PTT_HC_CHECKS, PTT_SOPS_FILE, PTT_HC_API_URL.
# Exit codes: 0 up to date or applied, 1 out of date (report) or a request failed, 2 bad usage.

set -euo pipefail

here=$(cd -- "$(dirname -- "$0")" && pwd -P)
root=${PTT_REPO_ROOT:-$(cd -- "$here/.." && pwd -P)}
checks=${PTT_HC_CHECKS:-$root/infra/healthchecks/checks.yaml}
sops_file=${PTT_SOPS_FILE:-$root/infra/secrets/github.sops.yaml}
api=${PTT_HC_API_URL:-https://healthchecks.io/api/v3}
usage="usage: $0 [--apply] [--only SLUG[,SLUG...]]"

apply=0
only=""
while [ $# -gt 0 ]; do
  case "$1" in
    --apply) apply=1 ;;
    --only)
      [ $# -ge 2 ] || { echo "$usage" >&2; exit 2; }
      only=$2
      shift
      ;;
    -h | --help) sed -n 2,11p "$0"; exit 0 ;;
    *) echo "$usage" >&2; exit 2 ;;
  esac
  shift
done

for tool in sops python3; do
  command -v "$tool" >/dev/null 2>&1 || { echo "missing tool: $tool" >&2; exit 1; }
done

key=$(sops -d --extract '["HEALTHCHECKS_API_KEY"]' "$sops_file" 2>/dev/null) || key=""
if [ -z "$key" ]; then
  echo "no HEALTHCHECKS_API_KEY; fill it with: scripts/sops-prompt.sh HEALTHCHECKS_API_KEY" >&2
  exit 1
fi

args=(--checks "$checks" --api "$api")
[ "$apply" -eq 1 ] && args+=(--apply)
[ -n "$only" ] && args+=(--only "$only")

# The key goes to the helper on stdin, never in argv.
rc=0
printf '%s\n' "$key" | python3 -I "$here/healthchecks-sync.py" "${args[@]}" || rc=$?
exit "$rc"
