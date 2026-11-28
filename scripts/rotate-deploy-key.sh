#!/usr/bin/env bash
# Guided two-phase rotation of the CI deploy SSH key (DEPLOY_SSH_KEY), keeping CI able to log in
# at every step. The admin's LOCAL site.yml is edited as text (only the base_deploy_ssh_keys list
# entries; comments and formatting stay) by scripts/rotate-deploy-key.py, which verifies the result
# with PyYAML and restores the file on failure.
#   start   generate an ed25519 pair (comment ptt-ci-deploy-<YYYYMMDD>); add the PUBLIC key to
#           base_deploy_ssh_keys next to the old one; store the PRIVATE key in the sops field
#           DEPLOY_SSH_KEY; refresh and push ONLY ANSIBLE_SITE_VARS. GitHub keeps the old private
#           key, so deploys still work. Then run the infra workflow's ansible job (it installs both
#           public keys on the server) and run `finish`.
#   finish  push DEPLOY_SSH_KEY; drop every base_deploy_ssh_keys entry but the newest
#           ptt-ci-deploy-* one; refresh and push ANSIBLE_SITE_VARS. Then run the infra ansible job
#           once more: it logs in with the NEW key and removes the old public key.
#   status  list the entries (comment, fingerprint) and say whether sops DEPLOY_SSH_KEY matches one.
# Usage: scripts/rotate-deploy-key.sh start [--yes] [--resume] | finish | status
#   --yes     replace a non-empty DEPLOY_SSH_KEY in sops (start)
#   --resume  start only: redo the sops/refresh/push steps of a rotation whose first run failed
# Values are never printed, never in argv, never on disk outside a 0700 mktemp dir (EXIT trap).
# Needs sops (admin age key), gh (logged in), ssh-keygen, python3 with PyYAML.
# Env overrides, for tests: PTT_REPO_ROOT, PTT_SOPS_FILE, PTT_SITE_VARS, PTT_ROTATE_DATE (YYYYMMDD).
# Exit codes: 0 done, 1 refused or a step failed, 2 bad usage.

set -euo pipefail

here=$(cd -- "$(dirname -- "$0")" && pwd -P)
root=${PTT_REPO_ROOT:-$(cd -- "$here/.." && pwd -P)}
sops_file=${PTT_SOPS_FILE:-$root/infra/secrets/github.sops.yaml}
site_vars=${PTT_SITE_VARS:-$root/infra/ansible/inventory/group_vars/prod/site.yml}
helper=$here/rotate-deploy-key.py

usage="usage: $0 start [--yes] [--resume] | finish | status"
[ $# -ge 1 ] || { echo "$usage" >&2; exit 2; }
cmd=$1
shift
yes=0
resume=0
case "$cmd" in
  -h | --help) sed -n '2,/^# Exit codes/p' "$0"; exit 0 ;;
  start)
    for a in "$@"; do
      case "$a" in
        --yes) yes=1 ;;
        --resume) resume=1 ;;
        *) echo "$usage" >&2; exit 2 ;;
      esac
    done
    ;;
  finish | status) [ $# -eq 0 ] || { echo "$usage" >&2; exit 2; } ;;
  *) echo "$usage" >&2; exit 2 ;;
esac

die() { echo "rotate-deploy-key: $*" >&2; exit 1; }
for tool in sops python3 ssh-keygen; do
  command -v "$tool" >/dev/null 2>&1 || die "missing tool: $tool"
done
[ "$cmd" = status ] || command -v gh >/dev/null 2>&1 || die "missing tool: gh"
[ -f "$site_vars" ] || die "site.yml not found: $site_vars"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

entries() { python3 -I "$helper" list "$site_vars"; }
# Newest dated entry comment (ptt-ci-deploy-YYYYMMDD), or empty.
newest_dated() { entries | cut -f1 | grep -E '^ptt-ci-deploy-[0-9]{8}$' | sort | tail -n 1 || true; }
entry_count() { entries | wc -l; }
# Pending rotation: a dated entry plus at least one other entry.
pending() { [ -n "$(newest_dated)" ] && [ "$(entry_count)" -gt 1 ]; }

# Public key line ("type blob") of the entry with the given comment.
pub_of() { entries | awk -F'\t' -v c="$1" '$1 == c { print $2 }' | tail -n 1; }

# Public half ("type blob") of the sops DEPLOY_SSH_KEY, empty when unset or unreadable.
sops_pub() {
  local k="$tmp/sops-key"
  (umask 077; sops -d --extract '["DEPLOY_SSH_KEY"]' "$sops_file" >"$k" 2>/dev/null) || { rm -f "$k"; return 0; }
  [ -s "$k" ] && chmod 600 "$k" && ssh-keygen -y -f "$k" 2>/dev/null | awk '{ print $1, $2 }' || true
  rm -f "$k"
}

refill_and_push_site_vars() {
  "$here/secrets-fill-local.sh" --force --only ANSIBLE_SITE_VARS >/dev/null ||
    die "refreshing ANSIBLE_SITE_VARS in sops failed"
  "$here/gh-secrets-sync.sh" --apply --only ANSIBLE_SITE_VARS >/dev/null ||
    die "pushing ANSIBLE_SITE_VARS failed (site.yml and sops are updated; re-run: scripts/gh-secrets-sync.sh --apply --only ANSIBLE_SITE_VARS)"
  echo "ANSIBLE_SITE_VARS pushed to GitHub"
}

infra_hint() {
  cat <<'HINT'
Run the infra workflow's "ansible (site.yml)" job (workflow_dispatch on main; the production
environment needs your approval; vars.ANSIBLE_ENABLED must be 'true'):
  gh workflow run infra --ref main
then approve it in the Actions UI and wait for it to be green.
HINT
}

case "$cmd" in
  status)
    mapfile -t lines < <(entries)
    spub=$(sops_pub)
    match=0
    for l in "${lines[@]}"; do
      c=${l%%$'\t'*}
      b=${l#*$'\t'}
      printf '%s\n' "$b" >"$tmp/pub"
      fp=$(ssh-keygen -lf "$tmp/pub" 2>/dev/null | awk '{ print $2 }') || fp="?"
      mark=""
      if [ -n "$spub" ] && [ "$spub" = "$b" ]; then mark="  <- matches sops DEPLOY_SSH_KEY"; match=1; fi
      echo "$c  ${fp:-?}$mark"
    done
    if [ -z "$spub" ]; then
      echo "sops DEPLOY_SSH_KEY: empty or unreadable"
    elif [ "$match" -eq 1 ]; then
      echo "sops DEPLOY_SSH_KEY matches a base_deploy_ssh_keys entry"
    else
      echo "sops DEPLOY_SSH_KEY matches NO base_deploy_ssh_keys entry"
    fi
    if pending; then echo "rotation pending: run the infra job, then: $0 finish"; fi
    ;;

  start)
    if pending; then
      if [ "$resume" -eq 1 ]; then
        c=$(newest_dated)
        [ -n "$(sops_pub)" ] && [ "$(sops_pub)" = "$(pub_of "$c")" ] ||
          die "--resume: sops DEPLOY_SSH_KEY does not match the pending entry $c; fix by hand (see status)"
        refill_and_push_site_vars
        infra_hint
        echo "then run: $0 finish"
        exit 0
      fi
      die "a rotation is already pending ($(newest_dated)); run the infra job and '$0 finish', or '$0 start --resume' to redo the push"
    fi
    [ "$resume" -eq 0 ] || die "--resume: no pending rotation"

    stamp=${PTT_ROTATE_DATE:-$(date +%Y%m%d)}
    comment="ptt-ci-deploy-$stamp"
    [ "$(pub_of "$comment")" = "" ] || die "site.yml already has an entry $comment; remove it or wait a day"

    cur=$(sops -d --extract '["DEPLOY_SSH_KEY"]' "$sops_file" 2>/dev/null | wc -c) ||
      die "cannot read DEPLOY_SSH_KEY from sops (is the admin age key available?)"
    if [ "$cur" -gt 1 ] && [ "$yes" -ne 1 ]; then
      die "sops DEPLOY_SSH_KEY is already set; re-run with --yes to replace it"
    fi

    chmod 700 "$tmp"
    ssh-keygen -q -t ed25519 -N '' -C "$comment" -f "$tmp/key" >/dev/null || die "ssh-keygen failed"
    newpub=$(awk '{ print $1, $2, $3 }' "$tmp/key.pub")

    cp -p "$site_vars" "$tmp/site.yml.bak"
    python3 -I "$helper" add "$site_vars" "$newpub" || die "editing site.yml failed (file left as it was)"
    echo "site.yml: added $comment (old entry kept)"

    if ! python3 -I -c '
import json, sys
sys.stdout.write(json.dumps(sys.stdin.read()))' <"$tmp/key" | sops set --value-stdin "$sops_file" '["DEPLOY_SSH_KEY"]' >/dev/null 2>&1; then
      cp -p "$tmp/site.yml.bak" "$site_vars"
      die "storing the private key in sops failed; site.yml restored"
    fi
    echo "sops DEPLOY_SSH_KEY: new private key stored"
    rm -f "$tmp/key"

    refill_and_push_site_vars
    echo
    echo "GitHub still holds the OLD private key, so deploys keep working."
    infra_hint
    echo "then run: $0 finish"
    ;;

  finish)
    pending || die "no pending rotation (need a ptt-ci-deploy-<date> entry plus an older one in base_deploy_ssh_keys)"
    c=$(newest_dated)
    [ -n "$(sops_pub)" ] && [ "$(sops_pub)" = "$(pub_of "$c")" ] ||
      die "sops DEPLOY_SSH_KEY does not match $c; do not finish (see: $0 status)"
    "$here/gh-secrets-sync.sh" --apply --only DEPLOY_SSH_KEY >/dev/null ||
      die "pushing DEPLOY_SSH_KEY failed; re-run finish"
    echo "DEPLOY_SSH_KEY pushed to GitHub (the new key)"
    cp -p "$site_vars" "$tmp/site.yml.bak"
    python3 -I "$helper" keep-newest "$site_vars" || die "editing site.yml failed (file left as it was)"
    echo "site.yml: kept only $c"
    refill_and_push_site_vars
    echo
    echo "Now run the infra ansible job once more: it logs in with the NEW key and removes the old"
    echo "public key from the server. Confirm it is green."
    infra_hint
    ;;
esac
