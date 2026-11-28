#!/usr/bin/env bash
# Test for sops-prompt.sh: the real sops with a throwaway age key on a synthetic file and inventory.
# Needs sops, age-keygen and python3; skips (exit 0) when one is missing. CI's script job has no
# sops, so this runs there as a skip: it is a local check (run it before pushing).
# Usage: scripts/test-sops-prompt.sh   (called by scripts/test-scripts.sh)
# Exit codes: 0 all passed or skipped, 1 a check failed.

set -u

here=$(cd -- "$(dirname -- "$0")" && pwd -P)
for t in sops age-keygen python3; do
  command -v "$t" >/dev/null 2>&1 || { echo "skip sops-prompt tests ($t not installed)"; exit 0; }
done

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

age-keygen -o "$tmp/key.txt" >/dev/null 2>&1
pub=$(age-keygen -y "$tmp/key.txt")
export SOPS_AGE_KEY_FILE="$tmp/key.txt"
export PTT_INVENTORY="$tmp/inv.yaml"
export PTT_SOPS_FILE="$tmp/github.sops.yaml"
cat >"$PTT_INVENTORY" <<'YAML'
ONE: {kind: secret, scopes: [repository], required: true, source: x}
TWO: {kind: secret, scopes: [repository], required: true, source: x}
KEEP: {kind: secret, scopes: [repository], required: true, source: x}
KEY: {kind: secret, scopes: [production], required: true, multiline: true, source: x}
FROMFILE: {kind: secret, scopes: [repository], required: true, from_file: f.txt, source: x}
COPY: {kind: secret, scopes: [production], required: true, same_as: ONE, source: x}
TRANS: {kind: secret, scopes: [production], required: false, store: none, source: x}
YAML
cat >"$tmp/plain.yaml" <<'YAML'
ONE: ""
TWO: ""
KEEP: "old-value"
KEY: ""
YAML
sops -e --config /dev/null --age "$pub" --input-type yaml --output-type yaml "$tmp/plain.yaml" >"$PTT_SOPS_FILE"
get() {
  sops -d --output-type json "$PTT_SOPS_FILE" | python3 -I -c '
import json, sys
sys.stdout.write(json.load(sys.stdin)[sys.argv[1]])' "$1"
}
prompt() { "$here/sops-prompt.sh" "$@"; }

# Two names, piped input: one line each.
out=$(printf 'first-secret\nsecond-secret\n' | prompt ONE TWO 2>&1); rc=$?
check "two names stored" test "$rc" -eq 0 -a "$(get ONE)" = first-secret -a "$(get TWO)" = second-secret
check "output never shows the value" test -z "$(printf '%s' "$out" | grep -E 'first-secret|second-secret')"

# Trailing whitespace stripped, with a warning that does not show the value.
out=$(printf 'y\npadded-value \t  \n' | prompt ONE 2>&1); rc=$?
check "replace answered y, whitespace stripped" test "$rc" -eq 0 -a "$(get ONE)" = padded-value
check "strip warning shown" test -n "$(printf '%s' "$out" | grep stripped)"
check "strip warning hides the value" test -z "$(printf '%s' "$out" | grep padded-value)"

# Already set: default answer keeps the old value.
printf 'n\nnew-value\n' | prompt KEEP >/dev/null 2>&1
check "replace? n keeps the old value" test "$(get KEEP)" = old-value
printf '\nnew-value\n' | prompt KEEP >/dev/null 2>&1
check "replace? empty answer keeps the old value" test "$(get KEEP)" = old-value
printf 'y\nnew-value\n' | prompt KEEP >/dev/null 2>&1
check "replace? y replaces" test "$(get KEEP)" = new-value

# Empty input refused, field unchanged.
printf 'y\n   \n' | prompt TWO >/dev/null 2>&1; rc=$?
check "empty input refused" test "$rc" -eq 1 -a "$(get TWO)" = second-secret

# Multi-line: ends at a lone '.', trailing blanks stripped, final newline kept.
printf 'line one  \nline two\n\n.\nignored\n' | prompt KEY >/dev/null 2>&1
check "multiline value ends at ." test "$(get KEY | od -An -c | tr -d ' \n')" = "$(printf 'line one\nline two\n' | od -An -c | tr -d ' \n')"
printf 'y\nonly\nthis' | prompt KEY >/dev/null 2>&1
check "multiline ends at EOF" test "$(get KEY)" = "$(printf 'only\nthis\n')"

# Refusals: unknown, from_file, same_as, transient; nothing prompted or changed.
for n in NOPE FROMFILE COPY TRANS; do
  printf 'x\n' | prompt "$n" >/dev/null 2>&1; rc=$?
  check "refuses $n" test "$rc" -eq 1
done
printf 'x\n' | prompt ONE NOPE >/dev/null 2>&1
check "bad name in the list changes nothing" test "$(get ONE)" = padded-value
prompt >/dev/null 2>&1; rc=$?
check "no names is a usage error" test "$rc" -eq 2

exit "$fail"
