#!/usr/bin/env bash
# Test for gh-secrets-sync.sh against a fake gh and a fake sops on PATH and a synthetic inventory.
# Usage: scripts/test-gh-secrets-sync.sh   (called by scripts/test-scripts.sh)
# Exit codes: 0 all passed, 1 a check failed.

set -u

here=$(cd -- "$(dirname -- "$0")" && pwd -P)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }

mkdir -p "$tmp/bin" "$tmp/root/infra/secrets"
export PTT_REPO_ROOT="$tmp/root"
export PTT_INVENTORY="$tmp/inv.yaml"
export PTT_SOPS_FILE="$tmp/root/infra/secrets/github.sops.yaml"
export FAKE_LOG="$tmp/gh.log" FAKE_STDIN="$tmp/gh.stdin"
: >"$PTT_SOPS_FILE"

# Synthetic inventory. FILLED/MULTI/VAR have values, LOST is empty but present in GitHub.
cat >"$PTT_INVENTORY" <<'YAML'
FILLED: {kind: secret, scopes: [repository], required: true, source: x}
EMPTYREQ: {kind: secret, scopes: [repository], required: true, source: x}
EMPTYOPT: {kind: secret, scopes: [release], required: false, source: x}
LOST: {kind: secret, scopes: [repository], required: true, source: x}
MULTI: {kind: secret, scopes: [production, maintenance], required: true, source: x}
FROMFILE: {kind: secret, scopes: [repository], required: true, from_file: infra/secrets/f.sops.txt, source: x}
COPY: {kind: secret, scopes: [production], required: true, same_as: FILLED, source: x}
TRANS: {kind: secret, scopes: [production], required: false, store: none, source: x}
VAR: {kind: variable, scopes: [repository], required: true, source: x}
NOENV: {kind: secret, scopes: [release], required: true, source: x}
LOCALV: {kind: secret, scopes: [local], required: false, source: x}
YAML
: >"$tmp/root/infra/secrets/f.sops.txt"

cat >"$tmp/bin/sops" <<'SH'
#!/bin/sh
# sops -d --output-type json <file>   or   sops -d <file>
case "$*" in
  *f.sops.txt*) printf 'FILEVAL-77' ;;
  *) printf '{"FILLED":"SECRETVAL-1","EMPTYREQ":"","EMPTYOPT":"","LOST":" ","MULTI":"MULTIVAL-2","VAR":"VARVAL-3","NOENV":"NOENVVAL-4","LOCALV":"LOCALVAL-5"}' ;;
esac
SH
cat >"$tmp/bin/gh" <<'SH'
#!/bin/sh
echo "$*" >>"$FAKE_LOG"
case "$1 $2" in
  "repo view") echo "example/ptt" ;;
  "api repos/example/ptt/environments") printf 'production\nmaintenance\n' ;;
  "secret list") case "$*" in *--env*) echo '[]' ;; *) echo '[{"name":"LOST","updatedAt":"x"}]' ;; esac ;;
  "variable list") echo '[]' ;;
  "secret set"|"variable set") { echo "$*"; cat; echo; } >>"$FAKE_STDIN" ;;
  *) exit 1 ;;
esac
SH
chmod +x "$tmp/bin/sops" "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH"

sync="$here/gh-secrets-sync.sh"
report=$("$sync" 2>&1); rc=$?
[ "$rc" -eq 0 ] && ok "report exits 0" || bad "report exits $rc"
[ ! -s "$FAKE_STDIN" ] && ok "report sets nothing" || bad "report called set"
echo "$report" | grep -Eq 'FILLED +secret +ok-to-set' && ok "filled is ok-to-set" || bad "filled"
echo "$report" | grep -Eq 'EMPTYREQ +secret +EMPTY \(not in sops\)' && ok "empty required" || bad "empty required"
echo "$report" | grep -Eq 'EMPTYOPT .*env missing' && ok "missing env wins over optional" || bad "missing env"
echo "$report" | grep -Eq 'LOST .*present in GitHub' && ok "lost value detected" || bad "lost value"
echo "$report" | grep -Eq 'FROMFILE .*ok-to-set' && ok "from_file resolved" || bad "from_file"
echo "$report" | grep -Eq 'COPY .*ok-to-set' && ok "same_as resolved" || bad "same_as"
echo "$report" | grep -Eq 'TRANS .*transient' && ok "transient" || bad "transient"
echo "$report" | grep -Eq 'LOCALV .*local, set in sops' && ok "local entry" || bad "local"
echo "$report" | grep -Eq 'MULTI .*ok-to-set' && ok "multi-scope listed" || bad "multi"
[ "$(echo "$report" | grep -c 'MULTI')" -eq 2 ] && ok "multi-scope two lines" || bad "multi lines"
echo "$report" | grep -q '^== repository' && echo "$report" | grep -q '^summary (report)' \
  && ok "grouped by scope with summary" || bad "grouping"
if echo "$report" | grep -Eq 'SECRETVAL|MULTIVAL|VARVAL|FILEVAL|NOENVVAL|LOCALVAL'; then
  bad "report leaked a value"; else ok "report prints no value"; fi

: >"$FAKE_LOG"
apply=$("$sync" --apply 2>&1); rc=$?
[ "$rc" -eq 0 ] && ok "apply exits 0" || bad "apply exits $rc"
sets=$(grep -c ' set ' "$FAKE_LOG")
# FILLED, MULTI x2, FROMFILE, COPY, VAR = 6; empty, lost, transient, local, missing env skipped.
[ "$sets" -eq 6 ] && ok "apply sets exactly the six non-empty values" || bad "apply set $sets, want 6"
grep -q '^secret set MULTI -R example/ptt --env maintenance' "$FAKE_LOG" && ok "env scope passed" || bad "env scope"
grep -q '^variable set VAR -R example/ptt' "$FAKE_LOG" && ok "variable set" || bad "variable set"
grep -q 'FILEVAL-77' "$FAKE_STDIN" && grep -q 'SECRETVAL-1' "$FAKE_STDIN" && ok "values go via stdin" || bad "stdin values"
grep -Eq 'EMPTYREQ|LOST|TRANS|LOCALV|NOENV' <(grep ' set ' "$FAKE_LOG") && bad "set an entry it must skip" || ok "skips empty/lost/transient/local/missing env"
if grep -Eq 'SECRETVAL|MULTIVAL|VARVAL|FILEVAL' "$FAKE_LOG"; then bad "value in argv"; else ok "no value in argv"; fi
if echo "$apply" | grep -Eq 'SECRETVAL|MULTIVAL|VARVAL|FILEVAL'; then bad "apply leaked a value"; else ok "apply prints no value"; fi

: >"$FAKE_LOG"; : >"$FAKE_STDIN"
only=$("$sync" --apply --only VAR,COPY 2>&1)
[ "$(grep -c ' set ' "$FAKE_LOG")" -eq 2 ] && ! echo "$only" | grep -q FILLED && ok "--only restricts" || bad "--only"
"$sync" --only NOPE >/dev/null 2>&1; [ $? -eq 2 ] && ok "--only unknown name exits 2" || bad "--only unknown"
"$sync" --bogus >/dev/null 2>&1; [ $? -eq 2 ] && ok "bad flag exits 2" || bad "bad flag"

exit "$fail"
