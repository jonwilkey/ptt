#!/usr/bin/env bash
# Test for doctor.sh against fake sops, gh, curl and stub sub-scripts.
# Usage: scripts/test-doctor.sh   (called by scripts/test-scripts.sh)
# Exit codes: 0 all passed, 1 a check failed.

set -u

here=$(cd -- "$(dirname -- "$0")" && pwd -P)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }

KEY="fake value for test"
DOM="prod-host.example.org"
export FAKE_LOG="$tmp/calls.log" FAKE_CURL_STDIN="$tmp/curl-stdin.log"

mkdir -p "$tmp/bin" "$tmp/stubs" "$tmp/root/infra/secrets" "$tmp/home"
# A fake repo root: .sops.yaml plus two sops files whose metadata matches the rules.
cat >"$tmp/root/.sops.yaml" <<'YAML'
creation_rules:
  - path_regex: infra/secrets/github\.sops\.yaml$
    age: age1admin
  - path_regex: infra/secrets/.*\.sops\..*
    age: age1admin,age1host
YAML
cat >"$tmp/root/infra/secrets/github.sops.yaml" <<'YAML'
X: ENC[x]
sops:
    age:
        - recipient: age1admin
YAML
cat >"$tmp/root/infra/secrets/other.sops.json" <<'JSON'
{"X": "ENC[x]", "sops": {"age": [{"recipient": "age1admin"}, {"recipient": "age1host"}]}}
JSON
for f in prod.tfvars boot.tfvars backend.hcl site.yml gradle.properties; do : >"$tmp/home/$f"; done
printf 'ptt.firebase.%s=x\n' project-id app-id api-key sender-id >"$tmp/home/gradle.properties"

export PTT_REPO_ROOT="$tmp/root" PTT_SOPS_FILE="$tmp/root/infra/secrets/github.sops.yaml"
export PTT_DOCTOR_SCRIPTS="$tmp/stubs"
export PTT_PROD_TFVARS="$tmp/home/prod.tfvars" PTT_BOOTSTRAP_TFVARS="$tmp/home/boot.tfvars"
export PTT_BACKEND_HCL="$tmp/home/backend.hcl" PTT_SITE_VARS="$tmp/home/site.yml"
export PTT_GRADLE_PROPERTIES="$tmp/home/gradle.properties"

# Stub sub-scripts: log the call, succeed unless STUB_FAIL names them. Output mimics the real ones.
for s in gh-secrets-sync.sh github-configure.sh rotate-deploy-key.sh; do
  cat >"$tmp/stubs/$s" <<SH
#!/bin/sh
echo "$s \$*" >>"\$FAKE_LOG"
case " \${STUB_FAIL:-} " in *" $s "*)
  case "$s" in
    gh-secrets-sync.sh) echo "summary (check): 5 entries"; echo "2 entries are not in sync" >&2 ;;
    github-configure.sh) echo "3 setting(s) out of date or blocked" ;;
    *) echo "INCONSISTENT: x" ;;
  esac
  exit 1 ;;
esac
case "$s" in
  gh-secrets-sync.sh) echo "summary (check): 5 entries" ;;
  github-configure.sh) echo "all settings up to date" ;;
  *)
    if [ -n "\${STUB_ROT_OUT:-}" ]; then printf '%s\n' "\$STUB_ROT_OUT"; exit 0; fi
    echo "sops DEPLOY_SSH_KEY matches a base_deploy_ssh_keys entry"
    echo "sops DEPLOY_SSH_KEY_NEXT: empty (no rotation pending)"
    if [ -n "\${STUB_PENDING:-}" ]; then echo "rotation pending: run the infra job, then: x finish"; fi ;;
esac
exit 0
SH
  chmod +x "$tmp/stubs/$s"
done
cat >"$tmp/stubs/check-secrets-inventory.py" <<'PY'
import os, sys
open(os.environ["FAKE_LOG"], "a").write("check-secrets-inventory.py\n")
sys.exit(0)
PY

cat >"$tmp/bin/sops" <<SH
#!/bin/sh
echo "sops \$*" >>"\$FAKE_LOG"
[ -n "\${FAKE_SOPS_FAIL:-}" ] && exit 1
case "\$*" in
  *HEALTHCHECKS_API_KEY*) printf '%s' "\${FAKE_HC_KEY-$KEY}" ;;
  *TOFU_RECORD_NAME*) printf '%s' "$DOM" ;;
  *) : ;;
esac
SH
cat >"$tmp/bin/age" <<'SH'
#!/bin/sh
echo "age v1.0"
SH
# CI's runner may have no shellcheck on PATH; the all-green run must not depend on the host.
cat >"$tmp/bin/shellcheck" <<'SH'
#!/bin/sh
printf 'ShellCheck - shell script analysis tool\nversion: 0.0.1\n'
SH
printf '#!/bin/sh\necho "OpenTofu v0.0.1"\n' >"$tmp/bin/tofu"
printf '#!/bin/sh\necho "ansible [core 0.0.1]"\n' >"$tmp/bin/ansible"
cat >"$tmp/bin/gh" <<'SH'
#!/bin/sh
echo "gh $*" >>"$FAKE_LOG"
case "$1 $2" in
  "auth status") exit 0 ;;
  "repo view") echo "owner/repo" ;;
  "run list") [ -n "${FAKE_RUN_FAIL:-}" ] && exit 1; echo "${FAKE_RUN-completed success}" ;;
  "api repos/owner/repo/releases?per_page=30") echo "server-v1.2.3" ;;
  api*) echo "1.2.3 deployed" ;;
  *) echo "gh version 2.0" ;;
esac
SH
cat >"$tmp/bin/curl" <<'SH'
#!/bin/sh
echo "curl $*" >>"$FAKE_LOG"
out=""
prev=""
for a in "$@"; do
  [ "$prev" = "-o" ] && out=$a
  prev=$a
  last=$a
done
case "$last" in
  *ghcr.io/token*)
    [ -n "${FAKE_TOKEN_FAIL:-}" ] && exit 22
    printf '{"token":"fake-ghcr-token"}' ;;
  *ghcr.io/v2/*/manifests/*)
    cat >"$FAKE_CURL_STDIN.ghcr"
    case "$last" in
      */manifests/deployed) d=${FAKE_DIG_DEPLOYED:-sha256:aaa} ;;
      */manifests/*-maint.*) d=${FAKE_DIG_MAINT:-sha256:mmm} ;;
      *) d=${FAKE_DIG_VER:-sha256:aaa} ;;
    esac
    printf 'HTTP/2 200\r\nContent-Type: x\r\nDocker-Content-Digest: %s\r\n\r\n' "$d" ;;
  *ghcr.io/v2/*/tags/list*)
    cat >"$FAKE_CURL_STDIN.tags"
    [ -n "${FAKE_TAGS_FAIL:-}" ] && exit 22
    printf '{"name":"x","tags":%s}' "${FAKE_TAGS:-[\"1.2.3\",\"deployed\"]}" ;;
  *healthchecks.io*)
    cat >"$FAKE_CURL_STDIN"
    code=${FAKE_HC_CODE:-200}
    [ "$code" = 000 ] && exit 7
    printf '{"checks":[{"name":"backup","status":"%s"},{"name":"timer","status":"up"}]}' "${FAKE_HC_STATUS:-up}" >"$out"
    printf '%s' "$code" ;;
  *) printf '%s' "${FAKE_HEALTHZ:-200}" ;;
esac
SH
chmod +x "$tmp/bin"/*
export PATH="$tmp/bin:$PATH"

run() { : >"$FAKE_LOG"; "$here/doctor.sh" "$@" >"$tmp/out" 2>&1; rc=$?; }
has() { grep -q -- "$1" "$tmp/out"; }
no_secrets() {
  if grep -q "$KEY" "$tmp/out" "$FAKE_LOG" || grep -q "$DOM" "$tmp/out"; then bad "$1: secret or domain leaked"; else ok "$1: no key or domain in output or argv"; fi
}

run
if [ "$rc" -eq 0 ] && ! has '^FAIL' && ! has '^WARN' && grep -q '^OK  *rotation' "$tmp/out"; then ok "all green: rc 0, rotation OK"; else bad "all green: rc $rc"; sed -n 1,30p "$tmp/out"; fi
if has 'production /healthz: 200'; then ok "public row"; else bad "public row"; fi
no_secrets "all green"
if grep -q "X-Api-Key: $KEY" "$FAKE_CURL_STDIN"; then ok "key sent on stdin"; else bad "key not sent on stdin"; fi
if grep -q '^curl .*-K -' "$FAKE_LOG"; then ok "curl uses -K -"; else bad "curl does not use -K -"; fi

STUB_FAIL="github-configure.sh" run
if [ "$rc" -eq 1 ] && grep -q '^FAIL  *github' "$tmp/out" && has '3 setting'; then ok "failing sub-script: FAIL row, rc 1"; else bad "failing sub-script rc $rc"; fi
STUB_FAIL="gh-secrets-sync.sh" run --only secrets
if [ "$rc" -eq 1 ] && has '2 of 5 entries not in sync' && has 'scripts/gh-secrets-sync.sh'; then ok "secrets FAIL names the command"; else bad "secrets FAIL row"; fi
STUB_PENDING=1 run --only rotation
if [ "$rc" -eq 0 ] && grep -q '^WARN  *rotation' "$tmp/out" && has 'rotate-deploy-key.sh finish'; then ok "pending rotation: WARN"; else bad "pending rotation"; fi

# Other rotation status lines map to rows.
rot() { STUB_ROT_OUT="$2" run --only rotation; if [ "$rc" -eq "$3" ] && grep -q "^$1  *rotation" "$tmp/out"; then ok "rotation: $4"; else bad "rotation: $4 (rc $rc)"; fi; }
rot FAIL "INCONSISTENT: x" 1 "INCONSISTENT FAIL"
rot FAIL "sops DEPLOY_SSH_KEY matches NO base_deploy_ssh_keys entry" 1 "no match FAIL"
rot FAIL "sops DEPLOY_SSH_KEY: empty" 1 "empty key FAIL"
rot WARN "extra entries: 1" 0 "extra entries WARN"
rot WARN "die: site.yml not found: x" 0 "site.yml missing WARN"
if has 'site.yml missing (see local)'; then ok "site.yml missing text"; else bad "site.yml missing text"; fi

run --only github,rotation
if [ "$rc" -eq 0 ] && grep -q '^github-configure.sh' "$FAKE_LOG" && grep -q '^rotate-deploy-key.sh' "$FAKE_LOG" \
  && ! grep -q '^gh-secrets-sync.sh\|^curl\|^sops' "$FAKE_LOG"; then ok "--only limits calls"; else bad "--only limits calls"; fi

run --quick
if [ "$rc" -eq 0 ] && ! grep -q '^curl.*\(healthchecks.io\|/healthz\)' "$FAKE_LOG" && has 'skipped by --quick'; then ok "--quick skips the non-GitHub curl calls"; else bad "--quick (rc $rc)"; fi

FAKE_HC_STATUS=down run --only healthchecks
if [ "$rc" -eq 1 ] && grep -q '^FAIL  *healthchecks *backup' "$tmp/out"; then ok "healthchecks down: FAIL"; else bad "healthchecks down"; fi
FAKE_HC_STATUS=paused run --only healthchecks
if [ "$rc" -eq 0 ] && grep -q '^WARN  *healthchecks *backup' "$tmp/out"; then ok "healthchecks paused: WARN"; else bad "healthchecks paused"; fi
FAKE_HC_CODE=401 run --only healthchecks
if [ "$rc" -eq 1 ] && grep -q '^FAIL  *healthchecks.*HTTP 401: key rejected' "$tmp/out" && ! has "$KEY"; then ok "healthchecks 401: FAIL names 401, key absent"; else bad "healthchecks 401"; fi
FAKE_HC_CODE=500 run --only healthchecks
if [ "$rc" -eq 1 ] && has 'HTTP 500'; then ok "healthchecks 500: FAIL"; else bad "healthchecks 500"; fi
FAKE_HC_CODE=000 run --only healthchecks
if [ "$rc" -eq 1 ] && has 'no response (curl rc 7)'; then ok "healthchecks no response: FAIL"; else bad "healthchecks no response"; fi
no_secrets "healthchecks errors"
FAKE_HC_KEY='' run --only healthchecks
if [ "$rc" -eq 0 ] && grep -q '^SKIP  *healthchecks' "$tmp/out" && has 'sops-prompt.sh HEALTHCHECKS_API_KEY' && ! grep -q '^curl' "$FAKE_LOG"; then ok "empty key: SKIP"; else bad "empty key"; fi

FAKE_HEALTHZ=503 run --only public
if [ "$rc" -eq 1 ] && grep -q '^FAIL  *public' "$tmp/out"; then ok "public non-200: FAIL"; else bad "public non-200"; fi
no_secrets "public"

FAKE_RUN="completed failure" run --only deploy
if [ "$rc" -eq 1 ] && grep -q '^FAIL  *deploy' "$tmp/out"; then ok "failed workflow run: FAIL"; else bad "failed workflow run"; fi
FAKE_RUN="in_progress " run --only deploy
if [ "$rc" -eq 0 ] && has 'latest release server-v1.2.3 is deployed'; then ok "deploy in progress and deployed: OK"; else bad "deploy in progress"; fi
FAKE_RUN="waiting " run --only deploy
if [ "$rc" -eq 0 ] && grep -q '^WARN *deploy.*waiting for approval' "$tmp/out"; then ok "waiting run: WARN"; else bad "waiting run"; fi
FAKE_RUN="" run --only deploy
if [ "$rc" -eq 0 ] && has 'no runs'; then ok "no runs: SKIP"; else bad "no runs"; fi
FAKE_RUN_FAIL=1 run --only deploy
if [ "$rc" -eq 0 ] && has 'server-release: cannot list runs' && grep -q '^WARN  *deploy' "$tmp/out"; then ok "gh run list failure: WARN"; else bad "gh run list failure"; fi
if grep -q '^gh run list -R owner/repo' "$FAKE_LOG"; then ok "run list uses -R"; else bad "run list lacks -R"; fi
FAKE_DIG_VER=sha256:bbb run --only deploy
if [ "$rc" -eq 0 ] && has 'server-v1.2.3 not deployed yet'; then ok "digest differs: WARN"; else bad "digest differs"; fi
maint_tags='["1.2.3","1.2.3-maint.20261116","1.2.3-maint.20261123","1.2.30-maint.20261130","1.2.3-maint.202612319","1.2.3-maint.2026123x","deployed"]'
FAKE_DIG_VER=sha256:bbb FAKE_DIG_MAINT=sha256:aaa FAKE_TAGS=$maint_tags run --only deploy
if [ "$rc" -eq 0 ] && has 'server-v1.2.3 is deployed (weekly rebuild 1.2.3-maint.20261123)'; then ok "weekly rebuild deployed: OK, newest maint tag of this version"; else bad "weekly rebuild deployed"; fi
if grep -q 'Bearer fake-ghcr-token' "$FAKE_CURL_STDIN.tags" && ! grep -q 'fake-ghcr-token' "$FAKE_LOG"; then ok "tags/list token via stdin, not argv"; else bad "tags/list token handling"; fi
FAKE_DIG_VER=sha256:bbb FAKE_DIG_MAINT=sha256:ccc FAKE_TAGS=$maint_tags run --only deploy
if [ "$rc" -eq 0 ] && has 'server-v1.2.3 weekly rebuild 1.2.3-maint.20261123 not deployed yet'; then ok "maint digest differs: WARN names the rebuild"; else bad "maint digest differs"; fi
FAKE_DIG_VER=sha256:bbb FAKE_DIG_MAINT=sha256:aaa FAKE_TAGS_FAIL=1 run --only deploy
if [ "$rc" -eq 0 ] && has 'server-v1.2.3 not deployed yet'; then ok "tags/list failure: WARN"; else bad "tags/list failure"; fi
FAKE_TOKEN_FAIL=1 run --only deploy
if [ "$rc" -eq 0 ] && grep -q '^WARN  *deploy.*ghcr.io token' "$tmp/out"; then ok "ghcr token failure: WARN"; else bad "ghcr token failure"; fi
run --only deploy
if grep -q 'Bearer fake-ghcr-token' "$FAKE_CURL_STDIN.ghcr" && ! grep -q 'fake-ghcr-token' "$FAKE_LOG"; then ok "ghcr token via stdin, not argv"; else bad "ghcr token handling"; fi
if ! grep -q 'packages' "$FAKE_LOG"; then ok "no packages API"; else bad "packages API still used"; fi

FAKE_SOPS_FAIL=1 run --only sops
if [ "$rc" -eq 1 ] && has 'does not decrypt'; then ok "sops decrypt failure: FAIL"; else bad "sops decrypt failure"; fi
echo '        - recipient: age1extra' >>"$tmp/root/infra/secrets/github.sops.yaml"
run --only sops
if [ "$rc" -eq 1 ] && has 'recipients differ'; then ok "recipient mismatch: FAIL"; else bad "recipient mismatch"; fi

printf 'ptt.firebase.%s=x\n' project-id app-id >"$tmp/home/gradle.properties"
run --only local
if has 'PTT_FIREBASE_API_KEY' && has 'PTT_FIREBASE_SENDER_ID' && ! has 'PTT_FIREBASE_APP_ID'; then ok "gradle: names the missing firebase fields"; else bad "gradle missing fields"; fi
FAKE_SOPS_FAIL='' run --only public
if has 'production /healthz: 200' && grep -q 'TOFU_RECORD_NAME' "$FAKE_LOG"; then ok "domain read from TOFU_RECORD_NAME"; else bad "domain source"; fi
rm "$tmp/home/site.yml"
run --only local
if [ "$rc" -eq 0 ] && grep -q '^WARN  *local' "$tmp/out" && has 'ANSIBLE_SITE_VARS'; then ok "missing local file: WARN names sops field"; else bad "missing local file"; fi

# sops missing: FAIL rows (PATH without the fake sops).
mkdir "$tmp/nosops"
for f in age gh curl; do ln -s "$tmp/bin/$f" "$tmp/nosops/$f"; done
for c in public healthchecks; do
  : >"$FAKE_LOG"
  PATH="$tmp/nosops:/usr/bin:/bin" "$here/doctor.sh" --only "$c" >"$tmp/out" 2>&1; rc=$?
  if [ "$rc" -eq 1 ] && has 'sops not installed'; then ok "$c: sops missing FAIL"; else bad "$c: sops missing (rc $rc)"; fi
done

# Linked worktree: with PTT_REPO_ROOT unset, local and rotation read the main checkout.
mkdir -p "$tmp/main/scripts" "$tmp/main/infra/tofu/prod"
git -C "$tmp/main" init -q
git -C "$tmp/main" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m init
git -C "$tmp/main" worktree add -q "$tmp/wt" -b wt-branch 2>/dev/null
mkdir -p "$tmp/wt/scripts"
cp "$here/doctor.sh" "$tmp/wt/scripts/doctor.sh"
echo 'x = 1' >"$tmp/main/infra/tofu/prod/terraform.tfvars"
lw() { : >"$FAKE_LOG"; env -u PTT_REPO_ROOT -u PTT_PROD_TFVARS -u PTT_SITE_VARS -u PTT_BOOTSTRAP_TFVARS -u PTT_BACKEND_HCL \
  PTT_SOPS_FILE="$PTT_SOPS_FILE" "$1/scripts/doctor.sh" --only local,rotation >"$tmp/out" 2>&1; rc=$?; }
cp "$here/doctor.sh" "$tmp/main/scripts/doctor.sh"
lw "$tmp/wt"
if grep -q "sops, secrets and healthchecks use this worktree's committed sops files\$" "$tmp/out" && has "infra/tofu/bootstrap/terraform.tfvars missing" && ! has "prod/terraform.tfvars missing" && ! has "$tmp/wt/infra"; then ok "linked worktree: WARN row, main checkout paths used"; else bad "linked worktree row"; fi
lw "$tmp/main"
if ! has 'linked worktree'; then ok "main checkout: no worktree row"; else bad "main checkout shows worktree row"; fi

run --only nope
if [ "$rc" -eq 2 ]; then ok "unknown check: rc 2"; else bad "unknown check rc $rc"; fi
run --bogus
if [ "$rc" -eq 2 ]; then ok "bad flag: rc 2"; else bad "bad flag rc $rc"; fi
run --help
if [ "$rc" -eq 0 ] && has 'READ-ONLY' && has 'Exit codes'; then ok "--help"; else bad "--help"; fi

exit "$fail"
