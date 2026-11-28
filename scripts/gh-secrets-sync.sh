#!/usr/bin/env bash
# Push GitHub Actions secrets and variables from infra/secrets/github.sops.yaml to GitHub
# (ADR 0015). Default is a report that changes nothing; --apply sets every non-empty value.
# Values travel only through pipes and stdin, never argv or disk, and are never printed.
# Usage: scripts/gh-secrets-sync.sh [--apply] [--only NAME[,NAME...]]
# Needs sops (with the admin age key), gh (logged in, repo admin) and python3 with PyYAML.
# Env overrides, for tests: PTT_REPO_ROOT, PTT_INVENTORY, PTT_SOPS_FILE.
# Exit codes: 0 done, 1 an --apply set failed or sops/gh failed, 2 bad usage.

set -euo pipefail

here=$(cd -- "$(dirname -- "$0")" && pwd -P)
root=${PTT_REPO_ROOT:-$(cd -- "$here/.." && pwd -P)}
inventory=${PTT_INVENTORY:-$root/infra/secrets/github-inventory.yaml}
sops_file=${PTT_SOPS_FILE:-$root/infra/secrets/github.sops.yaml}

apply=0
only=""
while [ $# -gt 0 ]; do
  case "$1" in
    --apply) apply=1 ;;
    --only)
      [ $# -ge 2 ] || { echo "usage: $0 [--apply] [--only NAME[,NAME...]]" >&2; exit 2; }
      only=$2
      shift
      ;;
    -h | --help) sed -n 2,8p "$0"; exit 0 ;;
    *) echo "usage: $0 [--apply] [--only NAME[,NAME...]]" >&2; exit 2 ;;
  esac
  shift
done

for tool in sops gh python3; do
  command -v "$tool" >/dev/null 2>&1 || { echo "missing tool: $tool" >&2; exit 1; }
done

repo=$(cd "$root" && gh repo view --json nameWithOwner --jq .nameWithOwner)

args=(--repo "$repo" --inventory "$inventory" --root "$root")
[ "$apply" -eq 1 ] && args+=(--apply)
[ -n "$only" ] && args+=(--only "$only")

# The decrypted JSON lives only in this pipe. A decryption failure must not look like "all empty".
rc=0
sops -d --output-type json "$sops_file" | python3 -I "$here/gh-secrets-sync.py" "${args[@]}" || rc=$?
exit "$rc"
