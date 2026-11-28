#!/usr/bin/env bash
# Push GitHub Actions secrets and variables from infra/secrets/github.sops.yaml to GitHub
# (ADR 0015). Default is a report that changes nothing; --apply sets every non-empty value.
# Values travel only through pipes and stdin, never argv or disk, and are never printed.
# --check is report-only and compares with GitHub (secrets: present; variables: equal); it exits 1
# when any row is not in sync (would set, EMPTY, env missing, UNKNOWN, ERROR). Used by doctor.sh.
# Usage: scripts/gh-secrets-sync.sh [--apply | --check] [--only NAME[,NAME...]]
# Needs sops (with the admin age key), gh (logged in, repo admin) and python3 with PyYAML.
# Env overrides, for tests: PTT_REPO_ROOT, PTT_INVENTORY, PTT_SOPS_FILE.
# Exit codes: 0 done/in sync, 1 an --apply set failed, sops/gh failed or --check found drift, 2 usage.

set -euo pipefail

here=$(cd -- "$(dirname -- "$0")" && pwd -P)
root=${PTT_REPO_ROOT:-$(cd -- "$here/.." && pwd -P)}
inventory=${PTT_INVENTORY:-$root/infra/secrets/github-inventory.yaml}
sops_file=${PTT_SOPS_FILE:-$root/infra/secrets/github.sops.yaml}

apply=0
check=0
only=""
while [ $# -gt 0 ]; do
  case "$1" in
    --apply) apply=1 ;;
    --check) check=1 ;;
    --only)
      [ $# -ge 2 ] || { echo "usage: $0 [--apply | --check] [--only NAME[,NAME...]]" >&2; exit 2; }
      only=$2
      shift
      ;;
    -h | --help) sed -n 2,10p "$0"; exit 0 ;;
    *) echo "usage: $0 [--apply | --check] [--only NAME[,NAME...]]" >&2; exit 2 ;;
  esac
  shift
done

[ "$apply" -eq 0 ] || [ "$check" -eq 0 ] || { echo "--apply and --check are exclusive" >&2; exit 2; }

for tool in sops gh python3; do
  command -v "$tool" >/dev/null 2>&1 || { echo "missing tool: $tool" >&2; exit 1; }
done

repo=$(cd "$root" && gh repo view --json nameWithOwner --jq .nameWithOwner)

args=(--repo "$repo" --inventory "$inventory" --root "$root")
[ "$apply" -eq 1 ] && args+=(--apply)
[ "$check" -eq 1 ] && args+=(--check)
[ -n "$only" ] && args+=(--only "$only")

# The decrypted JSON lives only in this pipe. A decryption failure must not look like "all empty".
rc=0
sops -d --output-type json "$sops_file" | python3 -I "$here/gh-secrets-sync.py" "${args[@]}" || rc=$?
exit "$rc"
