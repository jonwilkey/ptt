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
mkdir -p "$tmp/root/infra/secrets" "$tmp/bin" "$tmp/in" "$tmp/views"
export PTT_REPO_ROOT="$tmp/root"
export PTT_SOPS_FILE="$tmp/root/infra/secrets/github.sops.yaml"
export PTT_SITE_VARS="$tmp/site.yml"
export FAKE_LOG="$tmp/gh.log" FAKE_IN="$tmp/in" FAKE_VIEWS="$tmp/views"
export FAKE_PROD_SECRETS="$tmp/prod-secrets.json" FAKE_RUNS="$tmp/runs.json" FAKE_ENVS="$tmp/envs.txt"
cat >"$tmp/root/infra/secrets/github-inventory.yaml" <<'YAML'
ANSIBLE_SITE_VARS: {kind: secret, scopes: [production], required: true, multiline: true, source: x}
DEPLOY_SSH_KEY: {kind: secret, scopes: [production, maintenance], required: true, multiline: true, source: x}
DEPLOY_SSH_KEY_NEXT: {kind: secret, scopes: [local], required: false, multiline: true, source: x}
DEPLOY_SSH_KEY_NEXT_PUSHED_AT: {kind: secret, scopes: [local], required: false, source: x}
YAML

# Fake gh: logs every call. FAKE_GH_FAIL_NAME makes `secret set` of that name fail (FAKE_GH_FAIL_SET:
# every name). secret list --json name,updatedAt, run list and run view read the FAKE_* files. A
# successful `secret set ANSIBLE_SITE_VARS` bumps its updatedAt to 10:30:00Z (between T and after_t).
cat >"$tmp/bin/gh" <<'SH'
#!/bin/sh
echo "$*" >>"$FAKE_LOG"
case "$1 $2" in
  "repo view") echo "example/ptt" ;;
  "api repos/example/ptt/environments") cat "$FAKE_ENVS" ;;
  "secret list") case "$*" in *updatedAt*) cat "$FAKE_PROD_SECRETS" ;; *) echo '[]' ;; esac ;;
  "variable list") echo '[]' ;;
  "run list") cat "$FAKE_RUNS" ;;
  "run view") cat "$FAKE_VIEWS/$3.json" || exit 1 ;;
  "secret set")
    [ -n "${FAKE_GH_FAIL_SET:-}" ] && { echo "HTTP 403" >&2; exit 1; }
    [ "$3" = "${FAKE_GH_FAIL_NAME:-}" ] && { echo "HTTP 500" >&2; exit 1; }
    cat >"$FAKE_IN/$3.$(date +%s%N)"
    [ -n "${FAKE_GH_NO_BUMP:-}" ] && exit 0
    [ "$3" = ANSIBLE_SITE_VARS ] && sed -i -E 's/("name":"ANSIBLE_SITE_VARS","updatedAt":")[^"]*/\12030-01-01T10:30:00Z/' "$FAKE_PROD_SECRETS"
    exit 0 ;;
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
T=2030-01-01T10:00:00Z
before_t=2030-01-01T09:00:00Z
after_t=2030-01-01T11:00:00Z
enc() { sops -e --config /dev/null --age "$pub" --input-type yaml --output-type yaml "$1" >"$PTT_SOPS_FILE"; }
# Each reset points the fakes at new directories (no file deletion needed).
seq_n=0
newin() { seq_n=$((seq_n + 1)); FAKE_IN="$tmp/in.$seq_n"; mkdir -p "$FAKE_IN"; export FAKE_IN; }
fresh() {
  enc "$tmp/plain.yaml"
  cp "$tmp/site.orig" "$PTT_SITE_VARS"
  : >"$FAKE_LOG"
  newin
  FAKE_VIEWS="$tmp/views.$seq_n"; mkdir -p "$FAKE_VIEWS"; export FAKE_VIEWS
  printf 'production\nmaintenance\n' >"$FAKE_ENVS"
  printf '[{"name":"ANSIBLE_SITE_VARS","updatedAt":"%s"},{"name":"DEPLOY_SSH_KEY","updatedAt":"%s"}]\n' "$T" "$before_t" >"$FAKE_PROD_SECRETS"
  echo '[]' >"$FAKE_RUNS"
}
# setrun UPDATED CONCLUSION [JOB_STARTED]: one infra run (id 101) updated at UPDATED whose ansible
# job has that conclusion and started at JOB_STARTED (default UPDATED).
setrun() {
  printf '[{"databaseId":101,"updatedAt":"%s","headSha":"abc"}]\n' "$1" >"$FAKE_RUNS"
  printf '{"jobs":[{"name":"tofu plan (prod)","conclusion":"success","startedAt":"%s"},{"name":"ansible (site.yml)","conclusion":"%s","startedAt":"%s"}]}\n' "${3:-$1}" "$2" "${3:-$1}" >"$FAKE_VIEWS/101.json"
}
get() {
  sops -d --output-type json "$PTT_SOPS_FILE" | python3 -I -c '
import json, sys
sys.stdout.write(json.load(sys.stdin).get(sys.argv[1], ""))' "$1"
}
setnext() {
  python3 -I -c '
import json, sys
sys.stdout.write(json.dumps(open(sys.argv[1]).read()))' "$1" | sops set --value-stdin "$PTT_SOPS_FILE" '["DEPLOY_SSH_KEY_NEXT"]'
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
get DEPLOY_SSH_KEY_NEXT >"$tmp/newpriv"
chmod 600 "$tmp/newpriv"
newpub=$(ssh-keygen -y -f "$tmp/newpriv" | awk '{print $1, $2}')
check "start: NEXT private key matches the new public entry" grep -qF "$newpub ptt-ci-deploy-20991231" "$PTT_SITE_VARS"
check "start: PUSHED_AT is GitHub's updatedAt after the push" same "$(get DEPLOY_SSH_KEY_NEXT_PUSHED_AT)" 2030-01-01T10:30:00Z
check "start: sops DEPLOY_SSH_KEY untouched (empty)" same "$(get DEPLOY_SSH_KEY)" ""
check "start: only ANSIBLE_SITE_VARS pushed" same "$(pushed)" "ANSIBLE_SITE_VARS "
check "start: sops ANSIBLE_SITE_VARS is the edited site.yml" same "$(get ANSIBLE_SITE_VARS)" "$(cat "$PTT_SITE_VARS")"
check "start: output has no key material" hasnt "$out" 'BEGIN OPENSSH|AAAAC3'
check "start: hint has the infra command" has "$out" 'gh workflow run infra.yml --ref main'
check "start: hint says approve the apply first" has "$out" 'FIRST'
check "start: prints the sync rows" has "$out" 'ANSIBLE_SITE_VARS'
check "start: no temp files left" same "$(find "$tmp" -maxdepth 1 -name '.site.yml.*' | wc -l)" 0
grep -v ' ptt-ci-deploy-20991231$' "$PTT_SITE_VARS" >"$tmp/minus"
check "start: comments and other lines byte-identical" cmp -s "$tmp/minus" "$tmp/site.orig"
st=$("$rot" status 2>&1)
check "status: NEXT matches" has "$st" 'matches sops DEPLOY_SSH_KEY_NEXT'
check "status: DEPLOY_SSH_KEY empty" has "$st" 'sops DEPLOY_SSH_KEY: empty'
check "status: says rotation pending" has "$st" 'rotation pending'

# ---- refusals -----------------------------------------------------------------------------------
out=$("$rot" start 2>&1); rc=$?
check "second start refused while pending" test "$rc" -eq 1
check "second start says already pending" has "$out" 'already pending'
fresh
cp "$PTT_SITE_VARS" "$tmp/before"
out=$("$rot" finish 2>&1); rc=$?
check "finish refused without a pending rotation" test "$rc" -eq 1
check "finish refusal changes nothing" cmp -s "$tmp/before" "$PTT_SITE_VARS"
check "finish refusal pushes nothing" same "$(pushed)" ""
"$rot" bogus >/dev/null 2>&1; rc=$?
check "bad usage exits 2" test "$rc" -eq 2
# A non-empty DEPLOY_SSH_KEY no longer matters at start.
printf 'ANSIBLE_SITE_VARS: ""\nDEPLOY_SSH_KEY: "something"\n' >"$tmp/plain2.yaml"
enc "$tmp/plain2.yaml"
out=$("$rot" start 2>&1); rc=$?
check "start works with a non-empty DEPLOY_SSH_KEY" test "$rc" -eq 0
check "start left DEPLOY_SSH_KEY alone" same "$(get DEPLOY_SSH_KEY)" "something"
# NEXT set but no dated entry: inconsistent.
fresh
setnext "$tmp/newpriv"
out=$("$rot" finish 2>&1); rc=$?
check "finish refuses NEXT without a dated entry" test "$rc" -eq 1
check "inconsistent message" has "$out" 'inconsistent'
check "inconsistent: nothing pushed" same "$(pushed)" ""
check "status flags INCONSISTENT" has "$("$rot" status 2>&1)" 'INCONSISTENT'
out=$("$rot" start 2>&1); rc=$?
check "start refuses a stale NEXT without --yes" test "$rc" -eq 1
check "stale refusal mentions --yes" has "$out" '--yes'
out=$("$rot" start --yes 2>&1); rc=$?
check "start --yes replaces a stale NEXT" test "$rc" -eq 0
# Dated entry but NEXT empty: finish refuses, status shows the extra entries.
echo '""' | sops set --value-stdin "$PTT_SOPS_FILE" '["DEPLOY_SSH_KEY_NEXT"]'
out=$("$rot" finish 2>&1); rc=$?
check "finish refuses a dated entry without NEXT" test "$rc" -eq 1
check "dated-only: says no pending rotation" has "$out" 'no pending rotation'
st=$("$rot" status 2>&1)
check "status reports extra entries" has "$st" 'extra entries: '
check "status: NEXT empty" has "$st" 'DEPLOY_SSH_KEY_NEXT: empty'
# NEXT that does not match the dated entry.
fresh
"$rot" start >/dev/null 2>&1
ssh-keygen -q -t ed25519 -N '' -f "$tmp/other" >/dev/null
setnext "$tmp/other"
setrun "$after_t" success
: >"$FAKE_LOG"
out=$("$rot" finish 2>&1); rc=$?
check "finish refuses a mismatching NEXT" test "$rc" -eq 1
check "mismatch: says does not match" has "$out" 'does not match'
check "mismatch: site.yml still 2 keys" same "$(nkeys)" 2
check "mismatch: nothing pushed" same "$(pushed)" ""

# ---- finish: the GitHub check (B1) ------------------------------------------------------------
# refuse_case LABEL [CREATED CONCLUSION]
refuse_case() {
  fresh
  "$rot" start >/dev/null 2>&1
  [ $# -gt 1 ] && setrun "$2" "$3" "${4:-}"
  : >"$FAKE_LOG"
  cp "$PTT_SITE_VARS" "$tmp/before"
  out=$("$rot" finish 2>&1); rc=$?
  check "$1: refused" test "$rc" -eq 1
  check "$1: says refusing" has "$out" 'refusing to finish'
  check "$1: gives the exact command" has "$out" 'gh workflow run infra.yml --ref main'
  check "$1: mentions the override" has "$out" '--i-ran-site-yml'
  check "$1: nothing pushed" same "$(pushed)" ""
  check "$1: site.yml untouched" cmp -s "$tmp/before" "$PTT_SITE_VARS"
  check "$1: sops DEPLOY_SSH_KEY still empty" same "$(get DEPLOY_SSH_KEY)" ""
  check "$1: NEXT still set" test -n "$(get DEPLOY_SSH_KEY_NEXT)"
}
refuse_case "no run at all"
refuse_case "skipped job" "$after_t" skipped
refuse_case "failed job" "$after_t" failure
refuse_case "run older than the secret push" "$before_t" success
refuse_case "green run after the old T but before the push" 2030-01-01T10:15:00Z success
refuse_case "run updated after the push but job started before it" "$after_t" success 2030-01-01T10:15:00Z
refuse_case "job started 30 s after the push" "$after_t" success 2030-01-01T10:30:30Z
refuse_case "job started exactly at the push" "$after_t" success 2030-01-01T10:30:00Z

# A job that started 61 s after the push is accepted.
fresh
"$rot" start >/dev/null 2>&1
setrun "$after_t" success 2030-01-01T10:31:01Z
out=$("$rot" finish 2>&1); rc=$?
check "job started 61 s after the push: accepted (rc=$rc)" test "$rc" -eq 0

# A gh that does not bump updatedAt after the set: start dies, nothing recorded, finish refuses.
fresh
export PTT_ROTATE_SLEEP=0
out=$(FAKE_GH_NO_BUMP=1 "$rot" start 2>&1); rc=$?
check "stale updatedAt: start exits 1" test "$rc" -eq 1
check "stale updatedAt: says start --resume" has "$out" 'start --resume'
check "stale updatedAt: PUSHED_AT stays empty" same "$(get DEPLOY_SSH_KEY_NEXT_PUSHED_AT)" ""
out=$("$rot" finish 2>&1); rc=$?
check "stale updatedAt: finish refused" test "$rc" -eq 1

# ---- finish: success --------------------------------------------------------------------------
fresh
"$rot" start >/dev/null 2>&1
setrun "$after_t" success
: >"$FAKE_LOG"
newin
get DEPLOY_SSH_KEY_NEXT >"$tmp/nextpriv"
out=$("$rot" finish 2>&1); rc=$?
check "finish exits 0 (rc=$rc)" test "$rc" -eq 0
check "finish: site.yml has 1 key" same "$(nkeys)" 1
check "finish: the kept key is the new one" grep -q ' ptt-ci-deploy-20991231$' "$PTT_SITE_VARS"
check "finish: old entry removed" hasnt "$(cat "$PTT_SITE_VARS")" 'ptt-ci-deploy$'
check "finish: both pushed" same "$(pushed)" "ANSIBLE_SITE_VARS DEPLOY_SSH_KEY "
check "finish: DEPLOY_SSH_KEY pushed first" same "$(grep -E '^secret set ' "$FAKE_LOG" | awk '{print $3}' | head -n 1)" DEPLOY_SSH_KEY
f=$(find "$FAKE_IN" -name 'DEPLOY_SSH_KEY.*' | head -n 1)
check "finish: pushed private key is the old NEXT" same "$(cat "$f")" "$(cat "$tmp/nextpriv")"
check "finish: sops DEPLOY_SSH_KEY is the old NEXT" same "$(get DEPLOY_SSH_KEY)" "$(cat "$tmp/nextpriv")"
check "finish: pushed key is not the old one" test "$(cat "$f")" != "$oldpriv"
check "finish: NEXT emptied" same "$(get DEPLOY_SSH_KEY_NEXT)" ""
check "finish: PUSHED_AT emptied" same "$(get DEPLOY_SSH_KEY_NEXT_PUSHED_AT)" ""
check "finish: gh reads pass -R" test "$(grep -cE '^(secret list|run list|run view 101) .*-R example/ptt' "$FAKE_LOG")" -ge 3
check "finish: sops ANSIBLE_SITE_VARS matches the file" same "$(get ANSIBLE_SITE_VARS)" "$(cat "$PTT_SITE_VARS")"
check "finish: comments preserved" grep -q 'Public half of the CI deploy key' "$PTT_SITE_VARS"
check "finish: other lines preserved" grep -q '^other_key: keep-me' "$PTT_SITE_VARS"
check "finish: says NEW key" has "$out" 'NEW key'
out=$("$rot" finish 2>&1); rc=$?
check "second finish refused" test "$rc" -eq 1
st=$("$rot" status 2>&1)
check "status after finish: matches an entry" has "$st" 'matches a base_deploy_ssh_keys entry'
check "status after finish: no rotation pending" has "$st" 'no rotation pending'
check "status after finish: no extras" hasnt "$st" 'extra entries'

# Override: no run on GitHub, --i-ran-site-yml proceeds with a warning.
fresh
"$rot" start >/dev/null 2>&1
: >"$FAKE_LOG"
out=$("$rot" finish --i-ran-site-yml 2>&1); rc=$?
check "override: finish exits 0 (rc=$rc)" test "$rc" -eq 0
check "override: prints a warning" has "$out" 'WARNING'
check "override: both pushed" same "$(pushed)" "ANSIBLE_SITE_VARS DEPLOY_SSH_KEY "
check "override: 1 key left" same "$(nkeys)" 1

# ---- B1: a failed start push must not let a routine green run pass the gate ---------------------
fresh
setrun 2030-01-01T10:15:00Z success   # green run after the old T, before the (future) push
out=$(FAKE_GH_FAIL_NAME=ANSIBLE_SITE_VARS "$rot" start 2>&1); rc=$?
check "B1: start with a failing push exits 1" test "$rc" -eq 1
check "B1: start failure says start --resume" has "$out" 'start --resume'
check "B1: start failure does not say re-run finish" hasnt "$out" 're-run finish|just re-run'
check "B1: PUSHED_AT not recorded" same "$(get DEPLOY_SSH_KEY_NEXT_PUSHED_AT)" ""
: >"$FAKE_LOG"
out=$("$rot" finish 2>&1); rc=$?
check "B1: finish refused" test "$rc" -eq 1
check "B1: refusal points to start --resume" has "$out" 'start --resume'
check "B1: nothing pushed" same "$(pushed)" ""
check "B1: DEPLOY_SSH_KEY still empty" same "$(get DEPLOY_SSH_KEY)" ""
out=$("$rot" start --resume 2>&1); rc=$?
check "B1: start --resume succeeds (rc=$rc)" test "$rc" -eq 0
check "B1: resume records PUSHED_AT" same "$(get DEPLOY_SSH_KEY_NEXT_PUSHED_AT)" 2030-01-01T10:30:00Z
out=$("$rot" finish 2>&1); rc=$?
check "B1: the old green run still does not pass" test "$rc" -eq 1
setrun "$after_t" success
out=$("$rot" finish 2>&1); rc=$?
check "B1: a later green run lets finish proceed (rc=$rc)" test "$rc" -eq 0
check "B1: PUSHED_AT and NEXT emptied" same "$(get DEPLOY_SSH_KEY_NEXT_PUSHED_AT)$(get DEPLOY_SSH_KEY_NEXT)" ""
# NEXT set, PUSHED_AT set, but sops ANSIBLE_SITE_VARS lost the new key: refused.
fresh
"$rot" start >/dev/null 2>&1
setrun "$after_t" success
echo '""' | sops set --value-stdin "$PTT_SOPS_FILE" '["ANSIBLE_SITE_VARS"]'
out=$("$rot" finish 2>&1); rc=$?
check "B1: finish refuses when sops ANSIBLE_SITE_VARS lacks the new key" test "$rc" -eq 1
check "B1: ... and points to start --resume" has "$out" 'start --resume'
# T older than PUSHED_AT (the production secret was replaced by something older): refused.
fresh
"$rot" start >/dev/null 2>&1
setrun "$after_t" success
printf '[{"name":"ANSIBLE_SITE_VARS","updatedAt":"%s"}]\n' "$before_t" >"$FAKE_PROD_SECRETS"
out=$("$rot" finish 2>&1); rc=$?
check "B1: finish refuses when T < PUSHED_AT" test "$rc" -eq 1

# ---- N-d: a symlinked site.yml stays a symlink -------------------------------------------------
fresh
cp "$tmp/site.orig" "$tmp/real-site.yml"
rm -f "$tmp/link-site.yml"
ln -s "$tmp/real-site.yml" "$tmp/link-site.yml"
PTT_SITE_VARS="$tmp/link-site.yml"
out=$("$rot" start 2>&1); rc=$?
check "symlink: start exits 0 (rc=$rc)" test "$rc" -eq 0
check "symlink: site.yml is still a symlink" test -L "$tmp/link-site.yml"
check "symlink: the target was updated" grep -q ' ptt-ci-deploy-20991231$' "$tmp/real-site.yml"
PTT_SITE_VARS="$tmp/site.yml"

# ---- failures ---------------------------------------------------------------------------------
fresh
out=$(FAKE_GH_FAIL_SET=1 "$rot" start 2>&1); rc=$?
check "gh failure stops start" test "$rc" -eq 1
check "gh failure message names the step" has "$out" 'pushing ANSIBLE_SITE_VARS failed'
out=$("$rot" start --resume 2>&1); rc=$?
check "start --resume redoes the push (rc=$rc)" test "$rc" -eq 0
check "resume pushed ANSIBLE_SITE_VARS" has "$(pushed)" 'ANSIBLE_SITE_VARS'
check "resume leaves 2 keys" same "$(nkeys)" 2
# A flow-style list must not be edited.
fresh
printf 'base_deploy_ssh_keys: [a, b]\n' >"$PTT_SITE_VARS"
cp "$PTT_SITE_VARS" "$tmp/before"
out=$("$rot" start 2>&1); rc=$?
check "flow-style list refused" test "$rc" -eq 1
check "flow-style file untouched" cmp -s "$tmp/before" "$PTT_SITE_VARS"
check "flow-style: nothing pushed" same "$(pushed)" ""
check "flow-style: no NEXT stored" same "$(get DEPLOY_SSH_KEY_NEXT)" ""

# finish failing after the DEPLOY_SSH_KEY push and keep-newest (ANSIBLE_SITE_VARS push fails).
fresh
"$rot" start >/dev/null 2>&1
setrun "$after_t" success
get DEPLOY_SSH_KEY_NEXT >"$tmp/nextpriv"
: >"$FAKE_LOG"
out=$(FAKE_GH_FAIL_NAME=ANSIBLE_SITE_VARS "$rot" finish 2>&1); rc=$?
check "partial finish: fails" test "$rc" -eq 1
check "partial finish: exact recovery command" has "$out" 'scripts/secrets-fill-local.sh --force --only ANSIBLE_SITE_VARS && scripts/gh-secrets-sync.sh --apply --only ANSIBLE_SITE_VARS'
check "partial finish: DEPLOY_SSH_KEY was pushed" has "$(pushed)" 'DEPLOY_SSH_KEY'
check "partial finish: site.yml already has 1 key" same "$(nkeys)" 1
check "partial finish: NEXT still set" same "$(get DEPLOY_SSH_KEY_NEXT)" "$(cat "$tmp/nextpriv")"
# Re-run: the green run is gone, yet finish resumes (DEPLOY_SSH_KEY already holds the key).
echo '[]' >"$FAKE_RUNS"
: >"$FAKE_LOG"
out=$("$rot" finish 2>&1); rc=$?
check "partial finish: re-run succeeds (rc=$rc)" test "$rc" -eq 0
check "partial finish: re-run says resuming" has "$out" 'resuming'
check "partial finish: re-run pushes ANSIBLE_SITE_VARS" has "$(pushed)" 'ANSIBLE_SITE_VARS'
check "partial finish: NEXT emptied at the end" same "$(get DEPLOY_SSH_KEY_NEXT)" ""
check "partial finish: sops ANSIBLE_SITE_VARS matches" same "$(get ANSIBLE_SITE_VARS)" "$(cat "$PTT_SITE_VARS")"

# finish failing at the DEPLOY_SSH_KEY push: re-runnable.
fresh
"$rot" start >/dev/null 2>&1
setrun "$after_t" success
out=$(FAKE_GH_FAIL_NAME=DEPLOY_SSH_KEY "$rot" finish 2>&1); rc=$?
check "DEPLOY_SSH_KEY push failure: fails" test "$rc" -eq 1
check "DEPLOY_SSH_KEY push failure: site.yml still 2 keys" same "$(nkeys)" 2
out=$("$rot" finish 2>&1); rc=$?
check "DEPLOY_SSH_KEY push failure: re-run succeeds (rc=$rc)" test "$rc" -eq 0
check "DEPLOY_SSH_KEY push failure: 1 key after" same "$(nkeys)" 1

# Only the production environment exists: rows shown and the reminder printed.
fresh
printf 'production\n' >"$FAKE_ENVS"
out=$("$rot" start 2>&1); rc=$?
check "production-only: start exits 0 (rc=$rc)" test "$rc" -eq 0
setrun "$after_t" success
out=$("$rot" finish 2>&1); rc=$?
check "production-only: finish exits 0 (rc=$rc)" test "$rc" -eq 0
check "production-only: maintenance reminder" has "$out" 'maintenance'
check "production-only: reminder names the secrets" has "$out" 'TS_OAUTH_'
check "production-only: DEPLOY_SSH_KEY still pushed" has "$(pushed)" 'DEPLOY_SSH_KEY'

# ---- site.yml shapes --------------------------------------------------------------------------
fresh
sed 's/$/\r/' "$tmp/site.orig" >"$PTT_SITE_VARS"
cp "$PTT_SITE_VARS" "$tmp/before"
out=$("$rot" start 2>&1); rc=$?
check "CRLF: start refused" test "$rc" -eq 1
check "CRLF: says CRLF line endings" has "$out" 'CRLF line endings'
check "CRLF: file untouched" cmp -s "$tmp/before" "$PTT_SITE_VARS"
check "CRLF: nothing pushed" same "$(pushed)" ""
check "CRLF: no NEXT stored" same "$(get DEPLOY_SSH_KEY_NEXT)" ""
# Zero-indent list items are valid YAML and supported.
fresh
cat >"$PTT_SITE_VARS" <<YAML
---
other_key: keep-me
base_deploy_ssh_keys:
- $old ptt-ci-deploy
# trailing comment
YAML
out=$("$rot" start 2>&1); rc=$?
check "zero-indent: start exits 0 (rc=$rc)" test "$rc" -eq 0
check "zero-indent: 2 keys" same "$(nkeys)" 2
check "zero-indent: new item has no indent" grep -q '^- ssh-ed25519 .* ptt-ci-deploy-20991231$' "$PTT_SITE_VARS"
setrun "$after_t" success
out=$("$rot" finish 2>&1); rc=$?
check "zero-indent: finish exits 0 (rc=$rc)" test "$rc" -eq 0
check "zero-indent: 1 key left" same "$(nkeys)" 1
check "zero-indent: trailing comment kept" grep -q '^# trailing comment' "$PTT_SITE_VARS"

[ "$fail" -eq 0 ] && echo "rotate-deploy-key tests passed"
exit "$fail"
