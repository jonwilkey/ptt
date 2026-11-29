#!/usr/bin/env bash
# Make the GitHub repo settings match infra/github/settings.yaml (docs/setup.md section 4.1).
# Default is a report (desired vs actual, one row per setting) that changes nothing; it exits
# non-zero when anything is out of date or BLOCKED, so a doctor check can use it. --apply changes.
# Usage: scripts/github-configure.sh [--apply] [--only AREA[,AREA...]]
# Areas: repo, actions, branch, tag-ruleset, environments, workflows (applied in that order).
# Needs gh (logged in, repo admin), python3 with PyYAML, and sops for the environments area.
# Env overrides, for tests: PTT_REPO_ROOT, PTT_SETTINGS, PTT_INVENTORY, PTT_SOPS_FILE.
# Exit codes: 0 up to date or applied, 1 out of date (report), BLOCKED (either mode), or a write/tool failed, 2 bad usage.

set -euo pipefail

here=$(cd -- "$(dirname -- "$0")" && pwd -P)
root=${PTT_REPO_ROOT:-$(cd -- "$here/.." && pwd -P)}
settings=${PTT_SETTINGS:-$root/infra/github/settings.yaml}
inventory=${PTT_INVENTORY:-$root/infra/secrets/github-inventory.yaml}
sops_file=${PTT_SOPS_FILE:-$root/infra/secrets/github.sops.yaml}
usage="usage: $0 [--apply] [--only AREA[,AREA...]]"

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
    -h | --help) sed -n 2,9p "$0"; exit 0 ;;
    *) echo "$usage" >&2; exit 2 ;;
  esac
  shift
done

for tool in gh python3; do
  command -v "$tool" >/dev/null 2>&1 || { echo "missing tool: $tool" >&2; exit 1; }
done

# Only the environments area needs the admin logins from sops.
secrets='{}'
if [ -z "$only" ] || [[ ",$only," == *,environments,* ]]; then
  command -v sops >/dev/null 2>&1 || { echo "missing tool: sops" >&2; exit 1; }
  secrets=$(sops -d --output-type json "$sops_file") || { echo "sops decryption failed" >&2; exit 1; }
fi

repo=$(cd "$root" && gh repo view --json nameWithOwner --jq .nameWithOwner)

args=(--repo "$repo" --settings "$settings" --inventory "$inventory")
[ "$apply" -eq 1 ] && args+=(--apply)
[ -n "$only" ] && args+=(--only "$only")

rc=0
printf '%s' "$secrets" | python3 -I "$here/github-configure.py" "${args[@]}" || rc=$?
exit "$rc"
