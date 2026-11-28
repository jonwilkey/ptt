#!/usr/bin/env bash
# Test for rotate-deploy-key.sh (and rotate-deploy-key.py). Uses the real sops with a throwaway age
# key on a synthetic file, a sample site.yml derived from the .example file (with comments), and a
# fake gh on PATH that logs every call and the stdin of `secret set`. Needs sops, age-keygen,
# ssh-keygen and python3 with PyYAML; skips (exit 0) when one is missing. CI's script job has no
# sops, so this runs there as a skip: it is a local check (run it before pushing).
# Usage: scripts/test-rotate-deploy-key.sh   (called by scripts/test-scripts.sh)
# Exit codes: 0 all passed or skipped, 1 a check failed.

set -u

here=$(cd -- "$(dirname -- "$0")" && pwd -P)
for t in sops age-keygen ssh-keygen python3 gh; do
  command -v "$t" >/dev/null 2>&1 || { echo "skip rotate-deploy-key tests ($t not installed)"; exit 0; }
done
python3 -I -c 'import yaml' 2>/dev/null || { echo "skip rotate-deploy-key tests (PyYAML missing)"; exit 0; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }
check() {
  local label=$1
  shift
  if "$@"; then ok "$label"; else bad "$label"; fi
}
# shellcheck disable=SC2317,SC2329  # called indirectly through check
has() { printf '%s\n' "$1" | grep -Eq -- "$2"; }
# shellcheck disable=SC2317,SC2329
hasnt() { ! printf '%s\n' "$1" | grep -Eq -- "$2"; }
# shellcheck disable=SC2317,SC2329
same() { [ "$1" = "$2" ]; }

age-keygen -o "$tmp/key.txt" >/dev/null 2>&1
pub=$(age-keygen -y "$tmp/key.txt")
export SOPS_AGE_KEY_FILE="$tmp/key.txt"
mkdir -p "$tmp/root/infra/secrets" "$tmp/bin" "$tmp/in"
export PTT_REPO_ROOT="$tmp/root"
export PTT_SOPS_FILE="$tmp/root/infra/secrets/github.sops.yaml"
export PTT_SITE_VARS="$tmp/site.yml"
export FAKE_LOG="$tmp/gh.log" FAKE_IN="$tmp/in"
cat >"$tmp/root/infra/secrets/github-inventory.yaml" <<'YAML'
ANSIBLE_SITE_VARS: {kind: secret, scopes: [production], required: true, multiline: true, source: x}
DEPLOY_SSH_KEY: {kind: secret, scopes: [production, maintenance], required: true, multiline: true, source: x}
YAML

cat >"$tmp/bin/gh" <<'SH'
#!/bin/sh
echo "$*" >>"$FAKE_LOG"
case "$1 $2" in
  "repo view") echo "example/ptt" ;;
  "api repos/example/ptt/environments") printf 'production\nmaintenance\n' ;;
  "secret list") echo '[]' ;;
  "variable list") echo '[]' ;;
  "secret set") [ -n "${FAKE_GH_FAIL_SET:-}" ] && { echo "HTTP 403" >&2; exit 1; }
    cat >"$FAKE_IN/$3.$(date +%s%N)" ;;
  *) exit 1 ;;
esac
SH
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH"

old=$(ssh-keygen -q -t ed25519 -N '' -C old-ci-key -f "$tmp/old" >/dev/null && awk '{print $1, $2}' "$tmp/old.pub")
oldpriv=$(cat "$tmp/old")
export PTT_ROTATE_DATE=20991231

cat >"$tmp/site.orig" <<YAML
---
# Sample derived from site.yml.example; the comments must survive the edits.
ptt_domain: ptt.example.com   # trailing comment

base_admin_users:
  - name: alice
    ssh_keys:
      - ssh-ed25519 AAAA...replace-me... alice@laptop

# Public half of the CI deploy key (the private half is a GitHub Actions secret).
base_deploy_ssh_keys:
  - $old ptt-ci-deploy

# Former admins to delete.
# base_admin_users_removed: [carol]
other_key: keep-me
YAML
cat >"$tmp/plain.yaml" <<'YAML'
ANSIBLE_SITE_VARS: ""
DEPLOY_SSH_KEY: ""
YAML
fresh() {
  sops -e --config /dev/null --age "$pub" --input-type yaml --output-type yaml "$tmp/plain.yaml" >"$PTT_SOPS_FILE"
  cp "$tmp/site.orig" "$PTT_SITE_VARS"
  : >"$FAKE_LOG"
  rm -f "$FAKE_IN"/*
}
get() {
  sops -d --output-type json "$PTT_SOPS_FILE" | python3 -I -c '
import json, sys
sys.stdout.write(json.load(sys.stdin)[sys.argv[1]])' "$1"
}
nkeys() { python3 -I -c '
import sys, yaml
print(len(yaml.safe_load(open(sys.argv[1]))["base_deploy_ssh_keys"]))' "$PTT_SITE_VARS"; }
pushed() { grep -E '^secret set ' "$FAKE_LOG" | awk '{print $3}' | sort -u | tr '\n' ' '; }
rot="$here/rotate-deploy-key.sh"

# ---- start ----------------------------------------------------------------------------------
fresh
out=$("$rot" start 2>&1); rc=$?
check "start exits 0 (rc=$rc)" test "$rc" -eq 0
check "start: site.yml has 2 keys" same "$(nkeys)" 2
check "start: new entry has the dated comment" grep -q ' ptt-ci-deploy-20991231$' "$PTT_SITE_VARS"
check "start: old entry kept" grep -qF "$old ptt-ci-deploy" "$PTT_SITE_VARS"
get DEPLOY_SSH_KEY >"$tmp/newpriv"; chmod 600 "$tmp/newpriv"
newpub=$(ssh-keygen -y -f "$tmp/newpriv" | awk '{print $1, $2}')
check "start: sops private key matches the new public key" grep -qF "$newpub ptt-ci-deploy-20991231" "$PTT_SITE_VARS"
check "start: only ANSIBLE_SITE_VARS pushed" same "$(pushed)" "ANSIBLE_SITE_VARS "
check "start: sops ANSIBLE_SITE_VARS is the edited site.yml" same "$(get ANSIBLE_SITE_VARS)" "$(cat "$PTT_SITE_VARS")"
check "start: output has no key material" hasnt "$out" 'BEGIN OPENSSH|AAAAC3'
check "start: output points at the infra workflow" has "$out" 'gh workflow run infra'
# Comments and other keys survive: the file minus the one added line equals the original.
grep -v ' ptt-ci-deploy-20991231$' "$PTT_SITE_VARS" >"$tmp/minus"
check "start: comments and other lines byte-identical" cmp -s "$tmp/minus" "$tmp/site.orig"
st=$("$rot" status 2>&1)
check "status: lists both entries" has "$st" 'ptt-ci-deploy-20991231 +SHA256:'
check "status: sops key matches" has "$st" 'matches sops DEPLOY_SSH_KEY'
check "status: says rotation pending" has "$st" 'rotation pending'

# ---- refusals ---------------------------------------------------------------------------------
out=$("$rot" start 2>&1); rc=$?
check "second start refused while pending" test "$rc" -eq 1
check "second start names the pending rotation" has "$out" 'already pending'
fresh
cp "$PTT_SITE_VARS" "$tmp/before"
out=$("$rot" finish 2>&1); rc=$?
check "finish refused without a pending rotation" test "$rc" -eq 1
check "finish refusal changes nothing" cmp -s "$tmp/before" "$PTT_SITE_VARS"
check "finish refusal pushes nothing" same "$(pushed)" ""
# A non-empty DEPLOY_SSH_KEY needs --yes.
printf 'ANSIBLE_SITE_VARS: ""\nDEPLOY_SSH_KEY: "something"\n' >"$tmp/plain2.yaml"
sops -e --config /dev/null --age "$pub" --input-type yaml --output-type yaml "$tmp/plain2.yaml" >"$PTT_SOPS_FILE"
out=$("$rot" start 2>&1); rc=$?
check "start refused when DEPLOY_SSH_KEY is set (no --yes)" test "$rc" -eq 1
check "refusal mentions --yes" has "$out" '--yes'
check "refusal leaves site.yml alone" cmp -s "$tmp/before" "$PTT_SITE_VARS"
out=$("$rot" start --yes 2>&1); rc=$?
check "start --yes replaces it" test "$rc" -eq 0
check "bad usage exits 2" test "$("$rot" bogus >/dev/null 2>&1; echo $?)" -eq 2

# ---- finish -----------------------------------------------------------------------------------
fresh
"$rot" start >/dev/null 2>&1
: >"$FAKE_LOG"
rm -f "$FAKE_IN"/*
out=$("$rot" finish 2>&1); rc=$?
check "finish exits 0 (rc=$rc)" test "$rc" -eq 0
check "finish: site.yml has 1 key" same "$(nkeys)" 1
check "finish: the kept key is the new one" grep -q ' ptt-ci-deploy-20991231$' "$PTT_SITE_VARS"
check "finish: old entry removed" hasnt "$(cat "$PTT_SITE_VARS")" 'old-ci-key|ptt-ci-deploy$'
check "finish: DEPLOY_SSH_KEY and ANSIBLE_SITE_VARS pushed" same "$(pushed)" "ANSIBLE_SITE_VARS DEPLOY_SSH_KEY "
f=$(find "$FAKE_IN" -name 'DEPLOY_SSH_KEY.*' | head -n 1)
check "finish: pushed private key is the sops one" same "$(cat "$f")" "$(get DEPLOY_SSH_KEY)"
check "finish: pushed key is not the old one" test "$(cat "$f")" != "$oldpriv"
check "finish: sops ANSIBLE_SITE_VARS matches the file" same "$(get ANSIBLE_SITE_VARS)" "$(cat "$PTT_SITE_VARS")"
check "finish: comments preserved" grep -q 'Public half of the CI deploy key' "$PTT_SITE_VARS"
check "finish: other lines preserved" grep -q '^other_key: keep-me' "$PTT_SITE_VARS"
check "finish: admin_users keys untouched" grep -q 'alice@laptop' "$PTT_SITE_VARS"
check "finish: tells to run infra again" has "$out" 'NEW key'
out=$("$rot" finish 2>&1); rc=$?
check "second finish refused" test "$rc" -eq 1
check "status after finish: single match" has "$("$rot" status 2>&1)" 'matches a base_deploy_ssh_keys entry'

# ---- failures ---------------------------------------------------------------------------------
fresh
out=$(FAKE_GH_FAIL_SET=1 "$rot" start 2>&1); rc=$?
check "gh failure stops start" test "$rc" -eq 1
check "gh failure message names the step" has "$out" 'pushing ANSIBLE_SITE_VARS failed'
out=$("$rot" start --resume 2>&1); rc=$?
check "start --resume redoes the push" test "$rc" -eq 0
check "resume pushed ANSIBLE_SITE_VARS" has "$(pushed)" 'ANSIBLE_SITE_VARS'
check "resume leaves 2 keys" same "$(nkeys)" 2
# A broken list must not be edited, and the file is left as it was.
fresh
printf 'base_deploy_ssh_keys: [a, b]\n' >"$PTT_SITE_VARS"
cp "$PTT_SITE_VARS" "$tmp/before"
out=$("$rot" start 2>&1); rc=$?
check "flow-style list refused" test "$rc" -eq 1
check "flow-style file untouched" cmp -s "$tmp/before" "$PTT_SITE_VARS"
check "flow-style: nothing pushed" same "$(pushed)" ""
# sops key that does not match: finish refuses.
fresh
"$rot" start >/dev/null 2>&1
ssh-keygen -q -t ed25519 -N '' -f "$tmp/other" >/dev/null
python3 -I -c '
import json, sys
sys.stdout.write(json.dumps(open(sys.argv[1]).read()))' "$tmp/other" | sops set --value-stdin "$PTT_SOPS_FILE" '["DEPLOY_SSH_KEY"]'
out=$("$rot" finish 2>&1); rc=$?
check "finish refuses a mismatching sops key" test "$rc" -eq 1
check "mismatch: site.yml still 2 keys" same "$(nkeys)" 2

[ "$fail" -eq 0 ] && echo "rotate-deploy-key tests passed"
exit "$fail"
