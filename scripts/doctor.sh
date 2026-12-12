#!/usr/bin/env bash
# One read-only health report for the admin: a table with one row per check (OK, WARN, FAIL, SKIP).
# Usage: scripts/doctor.sh [--only CHECK[,CHECK...]] [--quick] [--help]
#
# READ-ONLY: it writes no GitHub settings or secrets, runs no tofu or ssh, and writes files only in
# a temp dir that is removed on exit. It never prints secret values (the production domain is shown
# as "production"). Needs the admin age key for sops. Network checks use gh, curl and healthchecks.io.
#
# Checks (the --only names):
#   tools         sops, age, gh (authenticated), python3 + PyYAML, tofu, ansible, shellcheck, with versions
#   sops          every infra/secrets/*.sops.* decrypts; recipients match .sops.yaml; the secrets inventory is consistent
#   secrets       GitHub secrets and variables match sops (gh-secrets-sync.sh --check)
#   github        repository settings match infra/github/settings.yaml (github-configure.sh, report mode)
#   rotation      a deploy-key rotation is not left pending (rotate-deploy-key.sh status)
#   local         the gitignored local config files exist (tfvars, backend.hcl, ansible site.yml, gradle.properties)
#   deploy        the latest server-v* release is the deployed image; latest runs of the scheduled workflows
#   public        production /healthz answers 200 (skipped by --quick)
#   healthchecks  every Healthchecks.io check is up (needs HEALTHCHECKS_API_KEY in sops; skipped by --quick)
#
# --quick skips the checks that reach hosts other than GitHub (public, healthchecks); it still
# contacts GitHub's hosts (api.github.com, ghcr.io).
# Exit codes: 0 no FAIL (WARN and SKIP are fine), 1 at least one FAIL, 2 bad usage.
# Env overrides, for tests: PTT_REPO_ROOT, PTT_SOPS_FILE, PTT_DOCTOR_SCRIPTS (directory holding the
# sub-scripts), PTT_PROD_TFVARS, PTT_BOOTSTRAP_TFVARS, PTT_SITE_VARS, PTT_BACKEND_HCL, PTT_GRADLE_PROPERTIES.

# The check_* functions are called as "check_$c".
# shellcheck disable=SC2317,SC2329
set -uo pipefail

here=$(cd -- "$(dirname -- "$0")" && pwd -P)
root=${PTT_REPO_ROOT:-$(cd -- "$here/.." && pwd -P)}
scripts=${PTT_DOCTOR_SCRIPTS:-$here}
secrets_dir=$root/infra/secrets
# In a linked git worktree the admin's gitignored files live in the main checkout.
local_root=$root
linked=0
if [ -z "${PTT_REPO_ROOT:-}" ]; then
  gitdir=$(cd -- "$root" && git rev-parse --absolute-git-dir 2>/dev/null)
  commondir=$(cd -- "$root" && cd -- "$(git rev-parse --git-common-dir 2>/dev/null)" 2>/dev/null && pwd -P)
  if [ -n "$gitdir" ] && [ -n "$commondir" ] && [ "$(cd -- "$gitdir" && pwd -P)" != "$commondir" ]; then
    local_root=$(dirname -- "$commondir")
    linked=1
  fi
fi
sops_file=${PTT_SOPS_FILE:-$secrets_dir/github.sops.yaml}
bootstrap_tfvars=${PTT_BOOTSTRAP_TFVARS:-$local_root/infra/tofu/bootstrap/terraform.tfvars}
prod_tfvars=${PTT_PROD_TFVARS:-$local_root/infra/tofu/prod/terraform.tfvars}
site_vars=${PTT_SITE_VARS:-$local_root/infra/ansible/inventory/group_vars/prod/site.yml}
backend_hcl=${PTT_BACKEND_HCL:-$local_root/infra/tofu/backend.hcl}
gradle_properties=${PTT_GRADLE_PROPERTIES:-$HOME/.gradle/gradle.properties}

all_checks=(tools sops secrets github rotation local deploy public healthchecks)
usage="usage: $0 [--only CHECK[,CHECK...]] [--quick] [--help]"
only=""
quick=0
while [ $# -gt 0 ]; do
  case "$1" in
    --only)
      [ $# -ge 2 ] || { echo "$usage" >&2; exit 2; }
      only=$2
      shift
      ;;
    --quick) quick=1 ;;
    -h | --help)
      sed -n 2,26p "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) echo "$usage" >&2; exit 2 ;;
  esac
  shift
done

if [ -n "$only" ]; then
  IFS=, read -r -a wanted <<<"$only"
  for w in "${wanted[@]}"; do
    known=0
    for c in "${all_checks[@]}"; do
      if [ "$w" = "$c" ]; then known=1; fi
    done
    if [ "$known" -eq 0 ]; then
      echo "unknown check '$w'; checks: ${all_checks[*]}" >&2
      exit 2
    fi
  done
fi

want() {
  [ -z "$only" ] && return 0
  local w
  for w in "${wanted[@]}"; do
    if [ "$w" = "$1" ]; then return 0; fi
  done
  return 1
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
rows=()
row() { rows+=("$1|$2|$3"); }

# First line of a command's output, or nothing.
first_line() { "$@" 2>&1 | head -n 1; }

# One field of the sops file, to stdout; never echoed by doctor itself.
sops_get() { sops -d --extract "[\"$1\"]" "$sops_file" 2>/dev/null; }

# ---- tools -----------------------------------------------------------------------------------
check_tools() {
  local t v
  for t in sops age; do
    if command -v "$t" >/dev/null 2>&1; then
      v=$(first_line "$t" --version)
      row OK tools "$t: ${v:-present}"
    else
      row FAIL tools "$t: not installed"
    fi
  done
  # Only scripts/test-scripts.sh needs shellcheck, so its absence is a WARN.
  if command -v shellcheck >/dev/null 2>&1; then
    v=$(shellcheck --version 2>&1 | sed -n 's/^version: //p')
    row OK tools "shellcheck: ${v:-present}"
  else
    row WARN tools "shellcheck: not installed (needed by scripts/test-scripts.sh)"
  fi
  if command -v gh >/dev/null 2>&1; then
    v=$(first_line gh --version)
    if gh auth status >/dev/null 2>&1; then
      row OK tools "gh: ${v:-present}, authenticated"
    else
      row FAIL tools "gh: not authenticated (run: gh auth login)"
    fi
  else
    row FAIL tools "gh: not installed"
  fi
  if command -v python3 >/dev/null 2>&1; then
    v=$(python3 -I -c 'import sys, yaml; print("python " + sys.version.split()[0] + ", PyYAML " + yaml.__version__)' 2>/dev/null)
    if [ -n "$v" ]; then
      row OK tools "python3: $v"
    else
      row FAIL tools "python3: PyYAML missing (pip install pyyaml)"
    fi
  else
    row FAIL tools "python3: not installed"
  fi
  for t in tofu ansible; do
    if command -v "$t" >/dev/null 2>&1; then
      if [ "$t" = tofu ]; then v=$(first_line tofu version); else v=$(first_line ansible --version); fi
      row OK tools "$t: ${v:-present}"
    else
      row WARN tools "$t: not installed (needed for infra work only)"
    fi
  done
}

# ---- sops ------------------------------------------------------------------------------------
check_sops() {
  local f name flags bad=0 n=0 out
  if ! command -v sops >/dev/null 2>&1; then
    row FAIL sops "sops not installed"
    return
  fi
  for f in "$secrets_dir"/*.sops.*; do
    [ -f "$f" ] || continue
    name=$(basename "$f")
    n=$((n + 1))
    flags=()
    case "$name" in *.sops.txt) flags=(--input-type binary --output-type binary) ;; esac
    if sops -d "${flags[@]}" "$f" >/dev/null 2>&1; then
      :
    else
      row FAIL sops "$name does not decrypt with the admin key"
      bad=1
    fi
  done
  if [ "$n" -eq 0 ]; then
    row FAIL sops "no infra/secrets/*.sops.* files found"
    return
  fi
  if [ "$bad" -eq 0 ]; then row OK sops "$n files decrypt with the admin key"; fi
  if out=$(python3 -I "$here/doctor-recipients.py" "$root" 2>&1); then
    row OK sops "recipients match .sops.yaml"
  else
    row FAIL sops "$(grep '^bad' <<<"$out" | head -n 3 | tr '\n' ';')"
  fi
  if out=$(python3 -I "$scripts/check-secrets-inventory.py" 2>&1); then
    row OK sops "secrets inventory is consistent"
  else
    row FAIL sops "secrets inventory check failed: $(tail -n 1 <<<"$out")"
  fi
}

# ---- secrets, github, rotation ---------------------------------------------------------------
check_secrets() {
  local out rc=0 total bad
  out=$("$scripts/gh-secrets-sync.sh" --check 2>&1) || rc=$?
  total=$(sed -n 's/^summary (check): \([0-9]*\) entries.*/\1/p' <<<"$out" | head -n 1)
  bad=$(sed -n 's/^\([0-9]*\) entries are not in sync.*/\1/p' <<<"$out" | head -n 1)
  if [ "$rc" -eq 0 ]; then
    row OK secrets "${total:-all} entries in sync with sops"
  elif [ -n "$bad" ]; then
    row FAIL secrets "$bad of ${total:-?} entries not in sync; run scripts/gh-secrets-sync.sh for detail"
  else
    row FAIL secrets "gh-secrets-sync.sh --check failed (rc $rc); run scripts/gh-secrets-sync.sh for detail"
  fi
}

check_github() {
  local out rc=0 n
  out=$("$scripts/github-configure.sh" 2>&1) || rc=$?
  n=$(sed -n 's/^\([0-9]*\) setting(s) out of date or blocked.*/\1/p' <<<"$out" | head -n 1)
  if [ "$rc" -eq 0 ]; then
    row OK github "all settings up to date"
  elif [ -n "$n" ]; then
    row FAIL github "$n setting(s) out of date or blocked; run scripts/github-configure.sh for detail"
  else
    row FAIL github "github-configure.sh failed (rc $rc); run it for detail"
  fi
}

check_rotation() {
  local out rc=0 n=0
  out=$(PTT_SITE_VARS="$site_vars" "$scripts/rotate-deploy-key.sh" status 2>&1) || rc=$?
  if grep -q 'site\.yml not found' <<<"$out"; then
    row WARN rotation "site.yml missing (see local)"
    return
  fi
  if grep -q '^INCONSISTENT:' <<<"$out"; then
    row FAIL rotation "deploy-key rotation state is inconsistent; run scripts/rotate-deploy-key.sh status"
    n=$((n + 1))
  fi
  if grep -q '^sops DEPLOY_SSH_KEY matches NO base_deploy_ssh_keys entry' <<<"$out"; then
    row FAIL rotation "sops DEPLOY_SSH_KEY matches no base_deploy_ssh_keys entry; run scripts/rotate-deploy-key.sh status"
    n=$((n + 1))
  fi
  if grep -q '^sops DEPLOY_SSH_KEY: empty' <<<"$out"; then
    row FAIL rotation "sops DEPLOY_SSH_KEY is empty or unreadable; run scripts/rotate-deploy-key.sh status"
    n=$((n + 1))
  fi
  if grep -q '^rotation pending:' <<<"$out"; then
    row WARN rotation "rotation pending: run the infra job, then scripts/rotate-deploy-key.sh finish"
    n=$((n + 1))
  fi
  if grep -q '^extra entries:' <<<"$out"; then
    row WARN rotation "extra base_deploy_ssh_keys entries and no rotation pending; see scripts/rotate-deploy-key.sh status"
    n=$((n + 1))
  fi
  if [ "$n" -eq 0 ]; then
    if [ "$rc" -ne 0 ]; then
      row FAIL rotation "rotate-deploy-key.sh status failed (rc $rc); run it for detail"
    else
      row OK rotation "no rotation pending"
    fi
  fi
}

# ---- local -----------------------------------------------------------------------------------
check_local() {
  local missing=0 spec file field miss k
  for spec in \
    "$bootstrap_tfvars|TOFU_STATE_BUCKET" \
    "$prod_tfvars|TOFU_ZONE_NAME, TOFU_RECORD_NAME, TOFU_ADMIN_USERS" \
    "$backend_hcl|TOFU_STATE_BUCKET" \
    "$site_vars|ANSIBLE_SITE_VARS"; do
    file=${spec%%|*}
    field=${spec#*|}
    if [ ! -f "$file" ]; then
      row WARN local "${file#"$local_root"/} missing; its values are in sops field(s): $field; recreate it from them with sops --decrypt --extract '[\"FIELD\"]' infra/secrets/github.sops.yaml (docs/runbooks/operations.md, VPS lost; secrets-fill-local.sh copies the other way)"
      missing=1
    fi
  done
  if [ ! -f "$gradle_properties" ]; then
    row WARN local "gradle.properties missing; Firebase values are in sops: PTT_FIREBASE_* (only needed to build the app)"
    missing=1
  else
    miss=""
    for k in project-id app-id api-key sender-id; do
      if ! grep -q "^ptt\\.firebase\\.${k}[[:space:]]*[=:]" "$gradle_properties"; then
        miss="$miss PTT_FIREBASE_$(tr 'a-z-' 'A-Z_' <<<"$k")"
      fi
    done
    if [ -n "$miss" ]; then
      row WARN local "gradle.properties lacks ptt.firebase.* keys; values are in sops:$miss (add them with sops --decrypt --extract '[\"FIELD\"]' infra/secrets/github.sops.yaml)"
      missing=1
    fi
  fi
  if [ "$missing" -eq 0 ]; then row OK local "local config files present"; fi
}

# ---- deploy ----------------------------------------------------------------------------------
# ghcr_digest PATH TAG prints the manifest digest of an image tag
# (anonymous pull token; the token goes to curl on stdin, never in argv). Fails when the lookup fails.
ghcr_digest() {
  local path=$1 tag=$2 hdr
  hdr=$(printf 'header = "Authorization: Bearer %s"\n' "$ghcr_token" |
    curl -fsSI --max-time 10 -K - \
      -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json' \
      "https://ghcr.io/v2/$path/manifests/$tag" 2>/dev/null) || return 1
  tr -d '\r' <<<"$hdr" | awk 'tolower($1) == "docker-content-digest:" { print $2; exit }' | grep .
}

# ghcr_latest_maint PATH VER prints the newest weekly-maintenance tag of release VER
# (VER-maint.YYYYMMDD, see weekly-maintenance.yml). Fails when the lookup fails or there is none.
ghcr_latest_maint() {
  local path=$1 ver=$2
  printf 'header = "Authorization: Bearer %s"\n' "$ghcr_token" |
    curl -fsS --max-time 10 -K - "https://ghcr.io/v2/$path/tags/list?n=10000" 2>/dev/null |
    python3 -I -c '
import json, re, sys
pat = re.compile(re.escape(sys.argv[1]) + r"-maint\.[0-9]{8}")
tags = sorted(t for t in json.load(sys.stdin).get("tags") or [] if pat.fullmatch(t))
if not tags:
    sys.exit(1)
print(tags[-1])' "$ver" 2>/dev/null
}

check_deploy() {
  local repo owner name latest ver wf out path ddeployed dver maint
  repo=$(cd -- "$root" && gh repo view --json nameWithOwner --jq .nameWithOwner 2>/dev/null)
  if [ -z "$repo" ]; then
    row FAIL deploy "cannot read the repository with gh"
    return
  fi
  owner=${repo%%/*}
  name=${repo#*/}
  latest=$(gh api "repos/$repo/releases?per_page=30" \
    --jq '[.[] | select((.draft | not) and (.tag_name | startswith("server-v"))) | .tag_name][0] // empty' 2>/dev/null)
  if [ -z "$latest" ]; then
    row SKIP deploy "no server-v* release yet"
  else
    ver=${latest#server-v}
    path=$(printf '%s/%s/pttd' "$owner" "$name" | tr '[:upper:]' '[:lower:]')
    ghcr_token=$(curl -fsS --max-time 10 "https://ghcr.io/token?scope=repository:$path:pull" 2>/dev/null |
      python3 -I -c 'import json, sys; print(json.load(sys.stdin)["token"])' 2>/dev/null)
    if [ -z "$ghcr_token" ]; then
      row WARN deploy "latest release $latest; cannot get an anonymous ghcr.io token to compare images"
    elif ddeployed=$(ghcr_digest "$path" deployed) && dver=$(ghcr_digest "$path" "$ver"); then
      if [ "$ddeployed" = "$dver" ]; then
        row OK deploy "latest release $latest is deployed"
      elif maint=$(ghcr_latest_maint "$path" "$ver"); then
        # weekly-maintenance rebuilt this release; it tags the image before deploying it.
        if [ "$(ghcr_digest "$path" "$maint")" = "$ddeployed" ]; then
          row OK deploy "latest release $latest is deployed (weekly rebuild $maint)"
        else
          row WARN deploy "$latest weekly rebuild $maint not deployed yet"
        fi
      else
        row WARN deploy "$latest not deployed yet"
      fi
    else
      row WARN deploy "latest release $latest; cannot look up the 'deployed' or $ver image on ghcr.io"
    fi
  fi
  for wf in server-release weekly-maintenance nightly-security renovate-retry infra; do
    if ! out=$(gh run list -R "$repo" --workflow "$wf.yml" -L 1 --json status,conclusion \
      --jq '.[0] | select(. != null) | .status + " " + (.conclusion // "")' 2>/dev/null); then
      row WARN deploy "$wf: cannot list runs"
      continue
    fi
    case "$out" in
      "") row SKIP deploy "$wf: no runs" ;;
      "completed success") row OK deploy "$wf: last run succeeded" ;;
      "completed failure" | "completed timed_out" | "completed startup_failure") row FAIL deploy "$wf: last run ${out#completed }" ;;
      completed*) row WARN deploy "$wf: last run ${out#completed }" ;;
      "waiting "*) row WARN deploy "$wf: waiting for approval" ;;
      *) row OK deploy "$wf: run in progress" ;;
    esac
  done
}

# ---- public ----------------------------------------------------------------------------------
check_public() {
  local domain code
  if ! command -v sops >/dev/null 2>&1; then
    row FAIL public "sops not installed"
    return
  fi
  # PTT_DOMAIN is same_as TOFU_RECORD_NAME in the inventory and never stored itself.
  domain=$(sops_get TOFU_RECORD_NAME)
  if [ -z "$domain" ]; then
    row SKIP public "no domain in sops (TOFU_RECORD_NAME); fill it with scripts/secrets-fill-local.sh"
    return
  fi
  code=$(curl -fsS --max-time 10 -o /dev/null -w '%{http_code}' "https://$domain/healthz" 2>/dev/null)
  if [ "$code" = 200 ]; then
    row OK public "production /healthz: 200"
  else
    row FAIL public "production /healthz: not 200 (${code:-no response})"
  fi
}

# ---- healthchecks ----------------------------------------------------------------------------
check_healthchecks() {
  local key code crc=0 status name n=0
  if ! command -v sops >/dev/null 2>&1; then
    row FAIL healthchecks "sops not installed"
    return
  fi
  key=$(sops_get HEALTHCHECKS_API_KEY)
  if [ -z "$key" ]; then
    row SKIP healthchecks "no API key; fill it with: scripts/sops-prompt.sh HEALTHCHECKS_API_KEY"
    return
  fi
  # The key goes to curl on stdin as a config line, never in argv.
  code=$(printf 'header = "X-Api-Key: %s"\n' "$key" |
    curl -sS --max-time 10 -K - -o "$tmp/hc.json" -w '%{http_code}' "https://healthchecks.io/api/v3/checks/" 2>/dev/null) || crc=$?
  key=""
  case "$code" in
    200) ;;
    401)
      row FAIL healthchecks "HTTP 401: key rejected (use the project's API key or read-only API key from Project Settings > API Access)"
      return
      ;;
    "" | 000)
      row FAIL healthchecks "no response (curl rc $crc)"
      return
      ;;
    *)
      row FAIL healthchecks "HTTP $code"
      return
      ;;
  esac
  local list
  list=$(python3 -I -c '
import json, sys
for c in json.load(sys.stdin).get("checks", []):
    print(c.get("status", "?") + "\t" + str(c.get("name") or c.get("unique_key") or "?"))
' <"$tmp/hc.json" 2>/dev/null) || {
    row FAIL healthchecks "unexpected API response"
    return
  }
  while IFS=$'\t' read -r status name; do
    [ -n "$status" ] || continue
    n=$((n + 1))
    case "$status" in
      up | grace | new) row OK healthchecks "$name: $status" ;;
      down) row FAIL healthchecks "$name: down" ;;
      paused) row WARN healthchecks "$name: paused" ;;
      *) row WARN healthchecks "$name: unknown status '$status'" ;;
    esac
  done <<<"$list"
  if [ "$n" -eq 0 ]; then row WARN healthchecks "the project has no checks"; fi
}

# ---- run -------------------------------------------------------------------------------------
if [ "$linked" -eq 1 ] && { want local || want rotation || want sops || want secrets || want healthchecks; }; then
  row WARN local "doctor running from a linked worktree; local and rotation read the main checkout's gitignored files; sops, secrets and healthchecks use this worktree's committed sops files"
fi
for c in "${all_checks[@]}"; do
  want "$c" || continue
  case "$c" in
    public | healthchecks)
      if [ "$quick" -eq 1 ]; then
        row SKIP "$c" "skipped by --quick"
        continue
      fi
      ;;
  esac
  "check_$c"
done

fails=0
warns=0
printf '%-6s %-13s %s\n' STATUS CHECK DETAIL
for r in "${rows[@]}"; do
  st=${r%%|*}
  rest=${r#*|}
  printf '%-6s %-13s %s\n' "$st" "${rest%%|*}" "${rest#*|}"
  if [ "$st" = FAIL ]; then fails=$((fails + 1)); fi
  if [ "$st" = WARN ]; then warns=$((warns + 1)); fi
done
echo
echo "$fails FAIL, $warns WARN"
if [ "$fails" -gt 0 ]; then exit 1; fi
exit 0
