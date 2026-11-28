#!/usr/bin/env bash
# Type secret values into infra/secrets/github.sops.yaml (ADR 0015) without a clipboard, shell
# history or argv: the admin's tool for any console-issued secret (Tailscale OAuth client, Vultr
# or Hetzner keys, ...). Push them to GitHub afterwards with scripts/gh-secrets-sync.sh.
# Usage: scripts/sops-prompt.sh NAME [NAME...]
# Each NAME must be an inventory entry (infra/secrets/github-inventory.yaml) that is stored in
# github.sops.yaml: transient (store: none), from_file and same_as entries are refused.
# Input: read from the terminal with echo off. A single line, except for entries the inventory marks
# `multiline: true` (keys, files): then type or paste lines and finish with a line holding only a
# single "." (or end of input, Ctrl-D). When stdin is not a terminal (tests, pipes) echo is not
# touched and input is read as is.
# Trailing whitespace is stripped from every line (a pasted trailing space once broke the CI age
# key); the script then warns that it did, without showing the value. Empty input is refused. If the
# field is already non-empty it asks "replace? [y/N]" first (the next input line when piped).
# Values never reach argv, stdout, stderr or disk: they go to `sops set --value-stdin` through pipes.
# Needs sops (admin age key) and python3 with PyYAML.
# Env overrides, for tests: PTT_REPO_ROOT, PTT_INVENTORY, PTT_SOPS_FILE.
# Exit codes: 0 all given names stored or kept, 1 a name failed, 2 bad usage.

set -euo pipefail

here=$(cd -- "$(dirname -- "$0")" && pwd -P)
root=${PTT_REPO_ROOT:-$(cd -- "$here/.." && pwd -P)}
inventory=${PTT_INVENTORY:-$root/infra/secrets/github-inventory.yaml}
sops_file=${PTT_SOPS_FILE:-$root/infra/secrets/github.sops.yaml}

usage="usage: $0 NAME [NAME...]"
case "${1:-}" in
  -h | --help) sed -n '2,/^# Exit codes/p' "$0"; exit 0 ;;
  "" | -*) echo "$usage" >&2; exit 2 ;;
esac

for tool in sops python3; do
  command -v "$tool" >/dev/null 2>&1 || { echo "missing tool: $tool" >&2; exit 1; }
done

# kind NAME: prints "single" or "multiline" for a storable entry; otherwise a message on stderr, rc 1.
kind() {
  python3 -I - "$inventory" "$1" <<'PY'
import sys, yaml
with open(sys.argv[1]) as f:
    inv = yaml.safe_load(f)
name = sys.argv[2]
e = inv.get(name)
if e is None:
    sys.exit(f"{name}: not in the inventory")
if e.get("store") == "none":
    sys.exit(f"{name}: transient (store: none), never stored")
if "from_file" in e:
    sys.exit(f"{name}: comes from a file ({e['from_file']}), not a field")
if "same_as" in e:
    sys.exit(f"{name}: copy of {e['same_as']}; set that one instead")
print("multiline" if e.get("multiline") else "single")
PY
}

# is_set NAME: rc 0 when the sops field is non-empty; rc 1 empty or absent; rc 2 sops failed.
is_set() {
  local out
  out=$(sops -d --output-type json "$sops_file" | python3 -I -c '
import json, sys
v = json.load(sys.stdin).get(sys.argv[1])
print("set" if v is not None and (not isinstance(v, str) or v.strip()) else "empty")
' "$1") || return 2
  [ "$out" = set ]
}

# Validate every name before asking for anything.
declare -A mode
for name in "$@"; do
  m=$(kind "$name") || exit 1
  mode[$name]=$m
done

tty_in=0
[ -t 0 ] && tty_in=1

# read_line: one input line into $line (echo off on a terminal). rc 1 at EOF without data.
read_line() {
  line=""
  if [ "$tty_in" -eq 1 ]; then
    IFS= read -rs line || { echo >&2; return 1; }
    echo >&2
  else
    IFS= read -r line || [ -n "$line" ] || return 1
  fi
}

rc=0
for name in "$@"; do
  state=0
  is_set "$name" || state=$?
  if [ "$state" -eq 2 ]; then
    echo "$name: ERROR (sops -d failed)" >&2
    exit 1
  fi
  if [ "$state" -eq 0 ]; then
    echo -n "$name is already set; replace? [y/N] " >&2
    answer=n
    IFS= read -r answer || answer=n
    case "$answer" in
      y | Y | yes | YES) ;;
      *) echo "$name: kept" >&2; continue ;;
    esac
  fi

  value=""
  if [ "${mode[$name]}" = multiline ]; then
    echo "$name: enter the value; finish with a line holding only '.' (or Ctrl-D)" >&2
    while read_line; do
      [ "$line" = "." ] && break
      value+="$line"$'\n'
    done
  else
    echo -n "$name: " >&2
    read_line || true
    value=$line
  fi

  # Clean in python: strip trailing whitespace on every line (CR included), drop trailing blank
  # lines, end multi-line values with one newline. Exit 10 = something was stripped, 11 = empty.
  # Prints the JSON-encoded value for sops; nothing else leaves it.
  crc=0
  encoded=$(printf '%s' "$value" | python3 -I -c '
import json, sys
raw = sys.stdin.read()
lines = [l.rstrip() for l in raw.split("\n")]
while lines and not lines[-1]:
    lines.pop()
if not lines:
    sys.exit(11)
multi = sys.argv[1] == "multiline"
text = "\n".join(lines) + ("\n" if multi else "")
sys.stdout.write(json.dumps(text))
orig = raw[:-1] if multi and raw.endswith("\n") else raw
sys.exit(10 if "\n".join(lines) != orig else 0)' "${mode[$name]}") || crc=$?
  case "$crc" in
    0) ;;
    10) echo "$name: warning: trailing whitespace or blank lines were stripped" >&2 ;;
    11) echo "$name: ERROR empty input, nothing stored" >&2; rc=1; continue ;;
    *) echo "$name: ERROR cleaning the value failed" >&2; rc=1; continue ;;
  esac

  if printf '%s' "$encoded" | sops set --value-stdin "$sops_file" "[\"$name\"]" >/dev/null 2>&1; then
    echo "$name: stored in sops" >&2
  else
    echo "$name: ERROR sops set failed" >&2
    rc=1
  fi
done
exit "$rc"
