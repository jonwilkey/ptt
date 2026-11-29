#!/usr/bin/env bash
# Automate the Vultr backup restore drill (docs/runbooks/restore-drill.md: the whole procedure).
# Usage: scripts/restore-drill.sh <prepare|up|rescue|boot|status|check|down> [--state FILE] [--ssh-host HOST]
#                                 [--drill-host HOST] [--iso-id ID] [--full] [--root-password] [--yes]
#
#   prepare  READ-ONLY except the state file and a new Tailscale auth key. Checks tools and sops fields,
#            finds the production instance and its newest backup (WARN over 25 h old, FAIL if none),
#            records reference values over ssh (device count and a hash of the sorted device lines,
#            schema version, snapshot names), creates the one-shot auth key, starts the drill clock.
#   up       Creates a firewall group (no rules) and a scratch instance labelled ptt-drill, attaches a
#            rescue ISO, waits for it to mount, then restores the backup onto the scratch instance.
#   rescue   Prints the short console command that downloads restore-drill-rescue.sh from the pushed
#            origin/main commit and checks its sha256. --full prints the whole script instead;
#            --root-password adds the console password fallback.
#   boot     Type "boot ptt-drill": detaches the ISO and reboots the scratch instance.
#   status   READ-ONLY. Scratch instance, ISO, firewall group, ptt-drill device; FAIL on a second
#            ptt-prod device (the restored disk booted with production's identity).
#   check    Over ssh to the SCRATCH host only (--drill-host / PTT_DRILL_HOST, default ptt-drill; refuses
#            ptt-prod or the --ssh-host). First proves the node is Tailscale HostName ptt-drill, then
#            that the identity is stripped, the data matches prepare's reference values, and pttd alone
#            starts healthy with no FCM/Healthchecks attempts. Prints the drill-log row. Never starts Caddy.
#   down     Type "destroy ptt-drill" (or --yes): deletes the scratch instance, firewall group, the
#            ptt-drill device and the auth key, then checks production is untouched.
#
# Only GET calls touch production. Every write targets an id this script created and recorded in the
# state file (default .drill/restore-state.json, mode 600), after a re-GET that checks the label is
# ptt-drill and the id is not production's. Keys go to curl on stdin and are never printed.
# Tailscale: the OAuth client needs the extra scopes auth_keys (tag:ptt-server) and devices:core
# (write) for the auth key and the device delete; without them those steps are TODO rows.
# Output: one row per check (OK, WARN, FAIL, SKIP, TODO). Exit codes: 0 no FAIL, 1 any FAIL, 2 usage.
# Env overrides, for tests: PTT_REPO_ROOT, PTT_SOPS_FILE, PTT_PROD_TFVARS, PTT_SSH_HOST, PTT_DRILL_POLL
# (5), PTT_DRILL_TIMEOUT (300), PTT_DRILL_RESTORE_TIMEOUT (1800), PTT_DRILL_SETTLE (60),
# PTT_DRILL_HOST (ptt-drill), PTT_DRILL_CHECK_TIMEOUT (60),
# PTT_VULTR_API_URL, PTT_TS_API_URL, PTT_HC_API_URL.

set -uo pipefail

here=$(cd -- "$(dirname -- "$0")" && pwd -P)
case "${1:-}" in
  -h | --help) sed -n 2,35p "$0"; exit 0 ;;
  prepare | up | rescue | boot | check | down | status) ;;
  *) echo "usage: $0 <prepare|up|rescue|boot|status|check|down> [options] (see --help)" >&2; exit 2 ;;
esac
exec python3 -I "$here/restore-drill.py" "$@"
