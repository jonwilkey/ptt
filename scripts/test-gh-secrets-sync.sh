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

mkdir -p "$tmp/in" "$tmp/bin" "$tmp/root/infra/secrets"
export PTT_REPO_ROOT="$tmp/root"
export PTT_INVENTORY="$tmp/inv.yaml"
export PTT_SOPS_FILE="$tmp/root/infra/secrets/github.sops.yaml"
export FAKE_IN="$tmp/in"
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
VAREMPTY: {kind: variable, scopes: [repository], required: true, source: x}
MLINE: {kind: secret, scopes: [repository], required: true, source: x}
BOOLV: {kind: variable, scopes: [repository], required: true, source: x}
NOENV: {kind: secret, scopes: [release], required: true, source: x}
LOCALV: {kind: secret, scopes: [local], required: false, source: x}
YAML
: >"$tmp/root/infra/secrets/f.sops.txt"

cat >"$tmp/bin/sops" <<'SH'
#!/bin/sh
# sops -d --output-type json <file>   or   sops -d <file>
case "$*" in
  *f.sops.txt*) [ -n "${FAKE_SOPS_FAIL_FILE:-}" ] && exit 1; printf 'FILEVAL-77' ;;
  *) [ -n "${FAKE_SOPS_FAIL_MAIN:-}" ] && exit 1
     printf '{"MLINE":"line one\\nline two\\n\\nline four","BOOLV":true,"FILLED":"SECRETVAL-1","EMPTYREQ":"","EMPTYOPT":"","LOST":" ","MULTI":"MULTIVAL-2","VAR":"VARVAL-3","NOENV":"NOENVVAL-4","LOCALV":"LOCALVAL-5"}' ;;
esac
SH
cat >"$tmp/bin/gh" <<'SH'
#!/bin/sh
echo "$*" >>"$FAKE_LOG"
case "$1 $2" in "secret list"|"variable list") [ -n "${FAKE_GH_FAIL_LIST:-}" ] && exit 1 ;; esac
case "$1 $2" in
  "repo view") echo "example/ptt" ;;
  "api repos/example/ptt/environments") [ -n "${FAKE_GH_FAIL_ENV:-}" ] && exit 1; printf 'production\nmaintenance\n' ;;
  "secret list") case "$*" in *--env*) echo '[]' ;; *) echo '[{"name":"LOST","updatedAt":"x"},{"name":"FILLED","updatedAt":"x"}]' ;; esac ;;
  "variable list") case "$*" in
      *name,value*) printf '[{"name":"VAREMPTY","value":"x"},{"name":"VAR","value":"%s"}]\n' "${FAKE_VAR_VALUE:-VARVAL-3}" ;;
      *) echo '[{"name":"VAREMPTY","updatedAt":"x"}]' ;;
    esac ;;
  "secret set"|"variable set") cat >"$FAKE_IN/$3"; { echo "$*"; cat "$FAKE_IN/$3"; echo "<<end"; } >>"$FAKE_STDIN" ;;
  *) exit 1 ;;
esac
SH
chmod +x "$tmp/bin/sops" "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH"


sync="$here/gh-secrets-sync.sh"

# check <label> <command...>: ok when the command succeeds.
check() {
  local label=$1
  shift
  if "$@"; then ok "$label"; else bad "$label"; fi
}
# shellcheck disable=SC2317,SC2329  # called indirectly through check
has() { printf '%s\n' "$1" | grep -Eq -- "$2"; }
# shellcheck disable=SC2317,SC2329
hasnt() { ! printf '%s\n' "$1" | grep -Eq -- "$2"; }

report=$("$sync" 2>&1)
rc=$?
check "report exits 0 (rc=$rc)" test "$rc" -eq 0
check "report sets nothing" test ! -s "$FAKE_STDIN"
check "filled is ok-to-set" has "$report" 'FILLED +secret +ok-to-set'
check "empty required" has "$report" 'EMPTYREQ +secret +EMPTY \(not in sops\)'
check "missing env wins over optional" has "$report" 'EMPTYOPT .*env missing \(value in sops: no'
check "missing env shows a filled value" has "$report" 'NOENV .*env missing \(value in sops: yes'
check "lost secret detected" has "$report" 'LOST .*EMPTY but present in GitHub; value may be lost'
check "present variable is readable" has "$report" 'VAREMPTY +variable +present in GitHub \(readable: gh variable get VAREMPTY\)'
check "variable is not called lost" hasnt "$report" 'VAREMPTY .*lost'
check "from_file resolved" has "$report" 'FROMFILE .*ok-to-set'
check "same_as resolved" has "$report" 'COPY .*ok-to-set'
check "transient" has "$report" 'TRANS .*transient'
check "local entry" has "$report" 'LOCALV .*local, set in sops'
check "multi-scope listed" has "$report" 'MULTI .*ok-to-set'
check "multi-scope two lines" test "$(printf '%s\n' "$report" | grep -c 'MULTI')" -eq 2
check "grouped by scope with summary" has "$report" '^summary \(report\)'
check "grouped by scope" has "$report" '^== repository'
check "report prints no value" hasnt "$report" 'SECRETVAL|MULTIVAL|VARVAL|FILEVAL|NOENVVAL|LOCALVAL|line one'

: >"$FAKE_LOG"
apply=$("$sync" --apply 2>&1)
rc=$?
check "apply exits 0 (rc=$rc)" test "$rc" -eq 0
sets=$(grep -c ' set ' "$FAKE_LOG")
# FILLED, MULTI x2, FROMFILE, COPY, VAR, MLINE, BOOLV = 8; empty, lost, transient, local, missing env skipped.
check "apply sets exactly the eight non-empty values (got $sets)" test "$sets" -eq 8
check "env scope passed" grep -q '^secret set MULTI -R example/ptt --env maintenance' "$FAKE_LOG"
check "variable set" grep -q '^variable set VAR -R example/ptt' "$FAKE_LOG"
check "values go via stdin" grep -q 'FILEVAL-77' "$FAKE_STDIN"
check "skips empty/lost/transient/local/missing env" \
  test "$(grep ' set ' "$FAKE_LOG" | grep -Ec 'EMPTYREQ|LOST|TRANS|LOCALV|NOENV|VAREMPTY')" -eq 0
check "no value in argv" test "$(grep -Ec 'SECRETVAL|MULTIVAL|VARVAL|FILEVAL|line one' "$FAKE_LOG")" -eq 0
check "apply prints no value" hasnt "$apply" 'SECRETVAL|MULTIVAL|VARVAL|FILEVAL|line one'
# Multi-line value: the bytes on gh's stdin equal the input exactly (the script adds no newline).
printf 'line one\nline two\n\nline four' >"$tmp/mline.want"
check "multi-line value round trips byte for byte" cmp -s "$tmp/mline.want" "$FAKE_IN/MLINE"
check "unquoted bool is sent as true" test "$(cat "$FAKE_IN/BOOLV")" = "true"

: >"$FAKE_LOG"
: >"$FAKE_STDIN"
only=$("$sync" --apply --only VAR,COPY 2>&1)
check "--only restricts" test "$(grep -c ' set ' "$FAKE_LOG")" -eq 2
check "--only hides the rest" hasnt "$only" FILLED
"$sync" --only NOPE >/dev/null 2>&1
check "--only unknown name exits 2" test $? -eq 2
"$sync" --bogus >/dev/null 2>&1
check "bad flag exits 2" test $? -eq 2

# Failure handling: a failed gh or sops call must show its own status and exit non-zero.
out=$(FAKE_GH_FAIL_LIST=1 "$sync" 2>&1)
rc=$?
check "gh list failure exits non-zero" test "$rc" -ne 0
check "gh list failure is UNKNOWN, not EMPTY" has "$out" 'EMPTYREQ +secret +UNKNOWN \(gh secret list failed\)'
check "gh list failure on a variable" has "$out" 'VAREMPTY +variable +UNKNOWN \(gh variable list failed\)'
check "gh list failure keeps ok-to-set rows" has "$out" 'FILLED +secret +ok-to-set'

out=$(FAKE_GH_FAIL_ENV=1 "$sync" 2>&1)
rc=$?
check "environments failure exits non-zero" test "$rc" -ne 0
check "environments failure is UNKNOWN, not env missing" has "$out" 'EMPTYOPT .*UNKNOWN \(environments list failed\)'
check "environments failure never says env missing" hasnt "$out" 'env missing'

: >"$FAKE_LOG"
out=$(FAKE_GH_FAIL_ENV=1 FAKE_GH_FAIL_LIST=1 "$sync" --apply 2>&1)
rc=$?
check "apply with gh failures exits non-zero" test "$rc" -ne 0
check "apply still reports the failures" has "$out" 'UNKNOWN'
check "apply still sets repository rows" test "$(grep -c ' set ' "$FAKE_LOG")" -gt 0

out=$(FAKE_SOPS_FAIL_FILE=1 "$sync" 2>&1)
rc=$?
check "from_file sops failure exits non-zero" test "$rc" -ne 0
check "from_file sops failure is ERROR" has "$out" 'FROMFILE .*ERROR \(sops -d infra/secrets/f.sops.txt failed\)'
check "from_file failure leaves other rows alone" hasnt "$out" 'COPY .*ERROR'

out=$(FAKE_SOPS_FAIL_MAIN=1 "$sync" 2>&1)
rc=$?
check "main sops failure exits non-zero" test "$rc" -ne 0
check "main sops failure has a hint, no traceback" has "$out" 'sops -d failed \(no age key'
check "main sops failure prints no traceback" hasnt "$out" 'Traceback'

# A failed set shows gh's first stderr line.
cp "$tmp/bin/gh" "$tmp/bin/gh.real"
cat >"$tmp/bin/gh" <<'SH'
#!/bin/sh
case "$1 $2" in
  "secret set") cat >/dev/null; echo "HTTP 403: forbidden" >&2; echo "second line" >&2; exit 1 ;;
esac
exec "$(dirname "$0")/gh.real" "$@"
SH
chmod +x "$tmp/bin/gh"
out=$("$sync" --apply --only FILLED 2>&1)
rc=$?
check "failed set exits non-zero" test "$rc" -ne 0
check "failed set shows gh's first stderr line" has "$out" 'FAILED \(gh exit 1: HTTP 403: forbidden\)'
check "failed set shows only the first line" hasnt "$out" 'second line'

# A stderr line that echoes one line of a multi-line value is redacted.
cat >"$tmp/bin/gh" <<'SH'
#!/bin/sh
case "$1 $2" in
  "secret set") cat >/dev/null; echo "error: bad value 'line two'" >&2; exit 1 ;;
esac
exec "$(dirname "$0")/gh.real" "$@"
SH
chmod +x "$tmp/bin/gh"
out=$("$sync" --apply --only MLINE 2>&1)
check "stderr echoing part of a value is redacted" has "$out" 'FAILED \(gh exit 1: \[redacted\]\)'
check "redacted stderr shows no value line" hasnt "$out" 'line two'

# --check: report only; exit 1 on anything not in sync.
: >"$FAKE_LOG"; : >"$FAKE_STDIN"
cp "$tmp/bin/gh.real" "$tmp/bin/gh"
out=$("$sync" --check --only FILLED,VAR 2>&1)
rc=$?
check "check: in-sync secret and variable exit 0 (rc=$rc)" test "$rc" -eq 0
check "check: secret present is in sync" has "$out" 'FILLED +secret +in sync'
check "check: variable equal is in sync" has "$out" 'VAR +variable +in sync'
check "check: summary says check" has "$out" '^summary \(check\)'
check "check: sets nothing" test ! -s "$FAKE_STDIN"
# shellcheck disable=SC2016  # the $1 is for the inner bash
check "check: no gh set call" bash -c '! grep -q " set " "$1"' _ "$FAKE_LOG"
check "check: prints no value" hasnt "$out" 'SECRETVAL|VARVAL'
out=$(FAKE_VAR_VALUE=other "$sync" --check --only VAR 2>&1)
rc=$?
check "check: differing variable exits 1 (rc=$rc)" test "$rc" -eq 1
check "check: differing variable would set" has "$out" 'VAR +variable +would set \(differs from GitHub\)'
check "check: differing value not printed" hasnt "$out" 'VARVAL|other'
out=$("$sync" --check --only MULTI 2>&1)
rc=$?
check "check: secret missing in an existing env exits 1 (rc=$rc)" test "$rc" -eq 1
check "check: secret missing would set" has "$out" 'MULTI +secret +would set \(missing in GitHub\)'
out=$("$sync" --check --only EMPTYREQ 2>&1)
check "check: EMPTY required exits 1" test "$?" -eq 1
out=$("$sync" --check --only NOENV 2>&1)
check "check: env missing exits 1" test "$?" -eq 1
out=$("$sync" --check --only LOST 2>&1)
check "check: EMPTY but present exits 1" test "$?" -eq 1
out=$(FAKE_GH_FAIL_LIST=1 "$sync" --check --only FILLED 2>&1)
check "check: gh list failure exits 1" test "$?" -eq 1
check "check: gh list failure is UNKNOWN" has "$out" 'FILLED +secret +UNKNOWN'
out=$(FAKE_SOPS_FAIL_FILE=1 "$sync" --check --only FROMFILE 2>&1)
check "check: sops failure is ERROR, exit 1" test "$?" -eq 1
out=$("$sync" --check --only TRANS,LOCALV,EMPTYOPT 2>&1)
rc=$?
check "check: optional empty row in a missing env is fine (rc=$rc)" test "$rc" -eq 0
out=$("$sync" --check --only NOENV 2>&1)
rc=$?
check "check: required row in a missing env exits 1 (rc=$rc)" test "$rc" -eq 1
out=$("$sync" --check --only VAREMPTY 2>&1)
rc=$?
check "check: variable empty in sops but in GitHub exits 1 (rc=$rc)" test "$rc" -eq 1
check "check: that variable hints at sops-prompt" has "$out" 'gh variable get VAREMPTY \| scripts/sops-prompt.sh VAREMPTY'
out=$("$sync" --check --only TRANS,LOCALV 2>&1)
check "check: transient and local rows are fine" test "$?" -eq 0
out=$("$sync" --check --apply 2>&1)
check "check and apply are exclusive (rc 2)" test "$?" -eq 2
check "help documents --check" has "$("$sync" --help)" '--check'

exit "$fail"
