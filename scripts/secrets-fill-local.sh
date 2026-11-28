#!/usr/bin/env bash
# Fill infra/secrets/github.sops.yaml from values already on the admin's machine (ADR 0015):
# tfvars, site.yml, bootstrap's tofu outputs and the Firebase config. Only EMPTY fields are
# filled unless --force. One line per field: set, already set (skipped), source missing: <path>
# or ERROR ...; values are never printed, never in argv, never on disk outside a mktemp dir.
# Usage: scripts/secrets-fill-local.sh [--force] [--only NAME[,NAME...]] [--google-services PATH]
#        [--firebase-package NAME]   (required when google-services.json has several clients)
# PTT_FILL_DEBUG=1 echoes tofu's stderr on failure; HCL diagnostics can quote tfvars source lines,
# so that output may contain values. Use it only on a private terminal.
# Needs sops (admin age key) and python3, plus tofu for the tfvars and ARN fields (a missing tofu
# is an ERROR on those fields only).
# The ARN fields run a read-only `tofu init` + `tofu output` against bootstrap's S3 state with a
# private TF_DATA_DIR; skip them with --only when AWS credentials are not at hand.
# Env overrides, for tests: PTT_REPO_ROOT, PTT_SOPS_FILE, PTT_BOOTSTRAP_TFVARS, PTT_PROD_TFVARS,
# PTT_SITE_VARS, PTT_BACKEND_HCL, PTT_BOOTSTRAP_DIR, PTT_GRADLE_PROPERTIES.
# Exit codes: 0 done (missing sources are not errors), 1 a field failed, 2 bad usage.

set -euo pipefail

here=$(cd -- "$(dirname -- "$0")" && pwd -P)
root=${PTT_REPO_ROOT:-$(cd -- "$here/.." && pwd -P)}
sops_file=${PTT_SOPS_FILE:-$root/infra/secrets/github.sops.yaml}
bootstrap_dir=${PTT_BOOTSTRAP_DIR:-$root/infra/tofu/bootstrap}
bootstrap_tfvars=${PTT_BOOTSTRAP_TFVARS:-$bootstrap_dir/terraform.tfvars}
prod_tfvars=${PTT_PROD_TFVARS:-$root/infra/tofu/prod/terraform.tfvars}
site_vars=${PTT_SITE_VARS:-$root/infra/ansible/inventory/group_vars/prod/site.yml}
backend_hcl=${PTT_BACKEND_HCL:-$root/infra/tofu/backend.hcl}
gradle_properties=${PTT_GRADLE_PROPERTIES:-$HOME/.gradle/gradle.properties}

usage="usage: $0 [--force] [--only NAME[,NAME...]] [--google-services PATH] [--firebase-package NAME]"
force=0
only=""
google_services=""
firebase_package=""
while [ $# -gt 0 ]; do
  case "$1" in
    --force) force=1 ;;
    --only)
      [ $# -ge 2 ] || { echo "$usage" >&2; exit 2; }
      only=$2
      shift
      ;;
    --google-services)
      [ $# -ge 2 ] || { echo "$usage" >&2; exit 2; }
      google_services=$2
      shift
      ;;
    --firebase-package)
      [ $# -ge 2 ] || { echo "$usage" >&2; exit 2; }
      firebase_package=$2
      shift
      ;;
    -h | --help) sed -n '2,/^# Exit codes/p' "$0"; exit 0 ;;
    *) echo "$usage" >&2; exit 2 ;;
  esac
  shift
done

for tool in sops python3; do
  command -v "$tool" >/dev/null 2>&1 || { echo "missing tool: $tool" >&2; exit 1; }
done

args=(--sops-file "$sops_file" --root "$root" --bootstrap-tfvars "$bootstrap_tfvars"
  --prod-tfvars "$prod_tfvars" --site-vars "$site_vars" --backend-hcl "$backend_hcl"
  --bootstrap-dir "$bootstrap_dir" --gradle-properties "$gradle_properties")
[ "$force" -eq 1 ] && args+=(--force)
[ -n "$only" ] && args+=(--only "$only")
[ -n "$google_services" ] && args+=(--google-services "$google_services")
[ -n "$firebase_package" ] && args+=(--firebase-package "$firebase_package")

# The decrypted JSON lives only in this pipe. A decryption failure must not look like "all empty".
rc=0
sops -d --output-type json "$sops_file" | python3 -I "$here/secrets-fill-local.py" "${args[@]}" || rc=$?
exit "$rc"
