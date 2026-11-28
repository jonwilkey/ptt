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
echo 'ptt.firebase.project-id=x' >"$tmp/home/gradle.properties"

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
  *) [ -n "\${STUB_PENDING:-}" ] && echo "rotation pending: run the infra job, then: x finish" ;;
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
  *PTT_DOMAIN*) printf '%s' "$DOM" ;;
  *) : ;;
esac
SH
cat >"$tmp/bin/age" <<'SH'
#!/bin/sh
echo "age v1.0"
SH
cat >"$tmp/bin/gh" <<'SH'
#!/bin/sh
echo "gh $*" >>"$FAKE_LOG"
case "$1 $2" in
  "auth status") exit 0 ;;
  "repo view") echo "owner/repo" ;;
  "run list") echo "${FAKE_RUN-completed success}" ;;
  "api repos/owner/repo/releases?per_page=30") echo "server-v1.2.3" ;;
  api*) echo "1.2.3 deployed" ;;
  *) echo "gh version 2.0" ;;
esac
SH
cat >"$tmp/bin/curl" <<'SH'
#!/bin/sh
echo "curl $*" >>"$FAKE_LOG"
for a in "$@"; do last=$a; done
case "$last" in
  *healthchecks.io*)
    cat >"$FAKE_CURL_STDIN"
    printf '{"checks":[{"name":"backup","status":"%s"},{"name":"timer","status":"up"}]}' "${FAKE_HC_STATUS:-up}" ;;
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
if [ "$rc" -eq 0 ] && ! has '^FAIL'; then ok "all green: rc 0"; else bad "all green: rc $rc"; sed -n 1,30p "$tmp/out"; fi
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

run --only github,rotation
if [ "$rc" -eq 0 ] && grep -q '^github-configure.sh' "$FAKE_LOG" && grep -q '^rotate-deploy-key.sh' "$FAKE_LOG" \
  && ! grep -q '^gh-secrets-sync.sh\|^curl\|^sops' "$FAKE_LOG"; then ok "--only limits calls"; else bad "--only limits calls"; fi

run --quick
if [ "$rc" -eq 0 ] && ! grep -q '^curl' "$FAKE_LOG" && has 'skipped by --quick'; then ok "--quick makes no curl calls"; else bad "--quick (rc $rc)"; fi

FAKE_HC_STATUS=down run --only healthchecks
if [ "$rc" -eq 1 ] && grep -q '^FAIL  *healthchecks *backup' "$tmp/out"; then ok "healthchecks down: FAIL"; else bad "healthchecks down"; fi
FAKE_HC_STATUS=paused run --only healthchecks
if [ "$rc" -eq 0 ] && grep -q '^WARN  *healthchecks *backup' "$tmp/out"; then ok "healthchecks paused: WARN"; else bad "healthchecks paused"; fi
FAKE_HC_KEY='' run --only healthchecks
if [ "$rc" -eq 0 ] && grep -q '^SKIP  *healthchecks' "$tmp/out" && has 'sops-prompt.sh HEALTHCHECKS_API_KEY' && ! grep -q '^curl' "$FAKE_LOG"; then ok "empty key: SKIP"; else bad "empty key"; fi

FAKE_HEALTHZ=503 run --only public
if [ "$rc" -eq 1 ] && grep -q '^FAIL  *public' "$tmp/out"; then ok "public non-200: FAIL"; else bad "public non-200"; fi
no_secrets "public"

FAKE_RUN="completed failure" run --only deploy
if [ "$rc" -eq 1 ] && grep -q '^FAIL  *deploy' "$tmp/out"; then ok "failed workflow run: FAIL"; else bad "failed workflow run"; fi
FAKE_RUN="in_progress " run --only deploy
if [ "$rc" -eq 0 ] && has 'latest release server-v1.2.3 is deployed'; then ok "deploy in progress and deployed: OK"; else bad "deploy in progress"; fi
FAKE_RUN="" run --only deploy
if [ "$rc" -eq 0 ] && has 'no runs'; then ok "no runs: SKIP"; else bad "no runs"; fi

FAKE_SOPS_FAIL=1 run --only sops
if [ "$rc" -eq 1 ] && has 'does not decrypt'; then ok "sops decrypt failure: FAIL"; else bad "sops decrypt failure"; fi
echo '        - recipient: age1extra' >>"$tmp/root/infra/secrets/github.sops.yaml"
run --only sops
if [ "$rc" -eq 1 ] && has 'recipients differ'; then ok "recipient mismatch: FAIL"; else bad "recipient mismatch"; fi

rm "$tmp/home/site.yml"
run --only local
if [ "$rc" -eq 0 ] && grep -q '^WARN  *local' "$tmp/out" && has 'ANSIBLE_SITE_VARS'; then ok "missing local file: WARN names sops field"; else bad "missing local file"; fi

run --only nope
if [ "$rc" -eq 2 ]; then ok "unknown check: rc 2"; else bad "unknown check rc $rc"; fi
run --bogus
if [ "$rc" -eq 2 ]; then ok "bad flag: rc 2"; else bad "bad flag rc $rc"; fi
run --help
if [ "$rc" -eq 0 ] && has 'READ-ONLY' && has 'Exit codes'; then ok "--help"; else bad "--help"; fi

exit "$fail"
