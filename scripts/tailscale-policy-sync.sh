#!/usr/bin/env bash
# Keep the Tailscale tailnet policy equal to infra/tailscale/policy.hujson (runbook
# infra-bootstrap.md section 5). The file is the WHOLE policy; --apply replaces the live one.
# A string element exactly "${FIELD}" in an array expands to the comma-split values of the local
# sops field FIELD (an inventory entry with scopes: [local]); an empty field or an unknown
# ${...} is an error. Comments survive into the pushed policy.
# Default is a report: prints OK, or a unified diff (live -> file, pretty JSON; it may show login
# names) and exits 1 on drift. --apply validates the file with the API (policy tests included),
# then replaces the policy with If-Match on the ETag just read (HTTP 412: the console was edited
# since the read; exit 1, no retry). --pull PATH writes the live policy to PATH (refuses to
# overwrite) with each login from TAILSCALE_ADMIN_LOGINS replaced by the placeholder.
# Needs sops (fields TAILSCALE_OAUTH_CLIENT_ID, TAILSCALE_OAUTH_SECRET, TAILSCALE_ADMIN_LOGINS)
# and python3 with PyYAML. The OAuth secret and token never reach argv or output.
# Usage: scripts/tailscale-policy-sync.sh [--apply | --pull PATH]
# Env overrides, for tests: PTT_REPO_ROOT, PTT_SOPS_FILE, PTT_TS_POLICY, PTT_TS_INVENTORY,
# PTT_TS_API_URL.
# Exit codes: 0 up to date or applied, 1 drift (report) or a request failed, 2 bad usage.

set -euo pipefail

here=$(cd -- "$(dirname -- "$0")" && pwd -P)
root=${PTT_REPO_ROOT:-$(cd -- "$here/.." && pwd -P)}
usage="usage: $0 [--apply | --pull PATH]"

mode=report
pull_path=""
while [ $# -gt 0 ]; do
  case "$1" in
    --apply) mode=apply ;;
    --pull)
      [ $# -ge 2 ] || { echo "$usage" >&2; exit 2; }
      mode=pull
      pull_path=$2
      shift
      ;;
    -h | --help) sed -n 2,17p "$0"; exit 0 ;;
    *) echo "$usage" >&2; exit 2 ;;
  esac
  shift
done

for tool in sops python3; do
  command -v "$tool" >/dev/null 2>&1 || { echo "missing tool: $tool" >&2; exit 1; }
done

args=(
  --mode "$mode"
  --policy "${PTT_TS_POLICY:-$root/infra/tailscale/policy.hujson}"
  --inventory "${PTT_TS_INVENTORY:-$root/infra/secrets/github-inventory.yaml}"
  --sops-file "${PTT_SOPS_FILE:-$root/infra/secrets/github.sops.yaml}"
  --api "${PTT_TS_API_URL:-https://api.tailscale.com}"
)
[ -n "$pull_path" ] && args+=(--pull-path "$pull_path")

rc=0
python3 -I "$here/tailscale-policy-sync.py" "${args[@]}" || rc=$?
exit "$rc"
