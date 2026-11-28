#!/usr/bin/env bash
# Guided two-phase rotation of the CI deploy SSH key (DEPLOY_SSH_KEY), keeping CI able to log in
# at every step. The admin's LOCAL site.yml is edited as text (only the base_deploy_ssh_keys list
# entries; comments and formatting stay) by scripts/rotate-deploy-key.py, which verifies the result
# with PyYAML and writes atomically. The new private key waits in the local-only sops field
# DEPLOY_SSH_KEY_NEXT, so a full gh-secrets-sync.sh --apply cannot push it early.
#   start   generate an ed25519 pair (comment ptt-ci-deploy-<YYYYMMDD>); add the PUBLIC key to
#           base_deploy_ssh_keys next to the old one; store the PRIVATE key in the sops field
#           DEPLOY_SSH_KEY_NEXT; refresh and push ONLY ANSIBLE_SITE_VARS. GitHub keeps the old
#           private key, so deploys still work. Then run the infra workflow (approve the apply
#           first if the plan shows changes, or the ansible job is skipped) and run `finish`.
#           After the push it records GitHub's own updatedAt of the production ANSIBLE_SITE_VARS in
#           the local sops field DEPLOY_SSH_KEY_NEXT_PUSHED_AT. If the push fails, nothing is
#           recorded and `finish` refuses: redo it with `start --resume`.
#   finish  refuses unless DEPLOY_SSH_KEY_NEXT_PUSHED_AT is set, production ANSIBLE_SITE_VARS is not
#           older than it, sops ANSIBLE_SITE_VARS holds the new public key, and (unless
#           --i-ran-site-yml, for a site.yml run from a laptop) the infra "ansible (site.yml)" job
#           ended with conclusion success in a run on main whose job started at least 60 s after
#           PUSHED_AT
#           (skipped does not count). Then: copy NEXT to DEPLOY_SSH_KEY
#           in sops, push it, drop every base_deploy_ssh_keys entry but the newest ptt-ci-deploy-*
#           one, refresh and push ANSIBLE_SITE_VARS, and empty DEPLOY_SSH_KEY_NEXT_PUSHED_AT and then
#           DEPLOY_SSH_KEY_NEXT (last). A failure
#           part-way is re-runnable: finish resumes. Run the infra ansible job once more afterwards
#           (it logs in with the new key and removes the old public key from the server).
#   status  list the entries (comment, fingerprint), whether sops DEPLOY_SSH_KEY / _NEXT match one,
#           and whether a rotation is pending (NEXT set and a dated entry present).
# Usage: scripts/rotate-deploy-key.sh start [--yes] [--resume] | finish [--i-ran-site-yml] | status
#   --yes               start: replace a stale DEPLOY_SSH_KEY_NEXT that has no matching site.yml entry
#   --resume            start only: redo the refresh/push of a rotation whose first push failed
#                       (and record DEPLOY_SSH_KEY_NEXT_PUSHED_AT)
#   --i-ran-site-yml    finish: overrides only the green-run check (warns; the PUSHED_AT checks
#                       stay); use only after site.yml succeeded on the server with both
#                       keys, e.g. run from a laptop
# keep-newest drops EVERY entry that is not a ptt-ci-deploy-<date> one (an extra or hand-added key
# included), and status lists any second deploy key as an extra entry; remove keys you want to
# keep from the list only if they belong in base_admin_users[].ssh_keys instead.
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

usage="usage: $0 start [--yes] [--resume] | finish [--i-ran-site-yml] | status"
[ $# -ge 1 ] || { echo "$usage" >&2; exit 2; }
cmd=$1
shift
yes=0
resume=0
override=0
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
  finish)
    for a in "$@"; do
      case "$a" in
        --i-ran-site-yml) override=1 ;;
        *) echo "$usage" >&2; exit 2 ;;
      esac
    done
    ;;
  status) [ $# -eq 0 ] || { echo "$usage" >&2; exit 2; } ;;
  *) echo "$usage" >&2; exit 2 ;;
esac

die() { echo "rotate-deploy-key: $*" >&2; exit 1; }
for tool in sops python3 ssh-keygen; do
  command -v "$tool" >/dev/null 2>&1 || die "missing tool: $tool"
done
[ "$cmd" = status ] || command -v gh >/dev/null 2>&1 || die "missing tool: gh"
[ -f "$site_vars" ] || die "site.yml not found: $site_vars"

tmp=$(mktemp -d)
chmod 700 "$tmp"
trap 'rm -rf "$tmp"' EXIT

recovery="scripts/secrets-fill-local.sh --force --only ANSIBLE_SITE_VARS && scripts/gh-secrets-sync.sh --apply --only ANSIBLE_SITE_VARS"

entries() { python3 -I "$helper" list "$site_vars"; }
# Newest dated entry comment (ptt-ci-deploy-YYYYMMDD), or empty.
newest_dated() { entries | cut -f1 | grep -E '^ptt-ci-deploy-[0-9]{8}$' | sort | tail -n 1 || true; }
entry_count() { entries | wc -l; }

# Public key line ("type blob") of the entry with the given comment.
pub_of() { entries | awk -F'\t' -v c="$1" '$1 == c { print $2 }' | tail -n 1; }

# sops_field NAME FILE: write the field to FILE (0600); empty when the field is absent.
# Fails when sops cannot decrypt.
sops_field() {
  (
    umask 077
    sops -d --output-type json "$sops_file" 2>/dev/null | python3 -I -c '
import json, sys
v = json.load(sys.stdin).get(sys.argv[1], "")
sys.stdout.write(v if isinstance(v, str) else "")' "$1" >"$2"
  )
}

# sops_pub NAME: public half ("type blob") of that sops field; empty when unset or unreadable.
sops_pub() {
  local k="$tmp/sops-key"
  sops_field "$1" "$k" 2>/dev/null || { rm -f "$k"; return 0; }
  if [ -s "$k" ] && chmod 600 "$k"; then
    ssh-keygen -y -f "$k" 2>/dev/null | awk '{ print $1, $2 }' || true
  fi
  rm -f "$k"
}

# Set a sops field from stdin text (JSON-encoded so newlines survive; nothing printed).
sops_put() {
  python3 -I -c '
import json, sys
sys.stdout.write(json.dumps(sys.stdin.read()))' | sops set --value-stdin "$sops_file" "[\"$1\"]" >/dev/null 2>&1
}

# Run a sync/fill command, print its rows (no values), die with $2 when it fails.
run_show() {
  local msg=$1 out
  shift
  out=$("$@" 2>&1) || { printf '%s\n' "$out"; die "$msg"; }
  printf '%s\n' "$out"
  if printf '%s\n' "$out" | grep -q 'env missing'; then
    echo "NOTE: an environment is missing (see rows above). Once the 'maintenance' environment exists," >&2
    echo "      sync DEPLOY_SSH_KEY and TS_OAUTH_* there: scripts/gh-secrets-sync.sh --apply" >&2
  fi
}

# refill_and_push_site_vars start|finish: the argument only selects the retry advice.
refill_and_push_site_vars() {
  local retry="re-run finish, which resumes"
  [ "$1" = finish ] || retry="run: $0 start --resume"
  run_show "refreshing ANSIBLE_SITE_VARS in sops failed (site.yml is updated; recover with: $recovery; or $retry)" \
    "$here/secrets-fill-local.sh" --force --only ANSIBLE_SITE_VARS
  run_show "pushing ANSIBLE_SITE_VARS failed (site.yml and sops are updated; recover with: $recovery; or $retry)" \
    "$here/gh-secrets-sync.sh" --apply --only ANSIBLE_SITE_VARS
  echo "ANSIBLE_SITE_VARS pushed to GitHub"
}

# GitHub repo (owner/name) of the checkout, resolved once; every gh read below passes -R "$repo".
repo=""
ensure_repo() {
  [ -n "$repo" ] && return 0
  repo=$(cd "$root" && gh repo view --json nameWithOwner -q .nameWithOwner) ||
    die "cannot resolve the GitHub repository with gh (logged in?)"
  [ -n "$repo" ] || die "cannot resolve the GitHub repository with gh"
}

# GitHub's own updatedAt of the production ANSIBLE_SITE_VARS (not the laptop clock); fails quietly.
site_vars_updated_at() {
  local secs
  ensure_repo
  secs=$(gh secret list -R "$repo" --env production --json name,updatedAt 2>/dev/null) || return 1
  printf '%s' "$secs" | python3 -I "$helper" updated-at - ANSIBLE_SITE_VARS
}

# After a successful push in start: remember when GitHub stored it. `finish` needs a green run
# that started after this, so a failed push can never be mistaken for a pushed one. $1 is the
# updatedAt read BEFORE the push (empty if none); the new value must be strictly later, else a
# stale read-back would record the previous push time. Retries, then asks for --resume.
record_pushed_at() {
  local before="$1" t="" i
  for i in 1 2 3; do
    if t=$(site_vars_updated_at) && [[ "$t" > "$before" ]]; then
      break
    fi
    t=""
    [ "$i" -lt 3 ] && sleep "${PTT_ROTATE_SLEEP:-2}"
  done
  [ -n "$t" ] ||
    die "ANSIBLE_SITE_VARS was pushed but GitHub does not show a newer updatedAt than before ($before); run: $0 start --resume"
  printf '%s' "$t" | sops_put DEPLOY_SSH_KEY_NEXT_PUSHED_AT ||
    die "storing DEPLOY_SSH_KEY_NEXT_PUSHED_AT in sops failed; run: $0 start --resume"
  echo "sops DEPLOY_SSH_KEY_NEXT_PUSHED_AT: $t"
}

infra_hint() {
  cat <<'HINT'
Run the infra workflow's "ansible (site.yml)" job (workflow_dispatch on main; the production
environment needs your approval; vars.ANSIBLE_ENABLED must be 'true'):
  gh workflow run infra.yml --ref main
then approve it in the Actions UI and wait for it to be green. If the plan shows changes, the
"tofu apply (prod)" job must be approved FIRST, otherwise the ansible job is skipped and `finish`
refuses.
HINT
}

# B1: finish only proceeds when the new public key was pushed in ANSIBLE_SITE_VARS (recorded in
# PUSHED_AT, GitHub's time) and the server has had a green ansible run since. Sets pushed_at.
require_pushed() {
  local f="$tmp/pushed-at" t blob
  sops_field DEPLOY_SSH_KEY_NEXT_PUSHED_AT "$f" || die "cannot read sops (is the admin age key available?)"
  pushed_at=$(tr -d '[:space:]' <"$f")
  rm -f "$f"
  [ -n "$pushed_at" ] ||
    die "refusing to finish: no record that ANSIBLE_SITE_VARS with the new key was pushed (DEPLOY_SSH_KEY_NEXT_PUSHED_AT is empty); run: $0 start --resume"
  t=$(site_vars_updated_at) ||
    die "cannot tell when ANSIBLE_SITE_VARS was last pushed to production (gh logged in? environment exists?); run: $0 start --resume"
  if [[ "$t" < "$pushed_at" ]]; then
    die "refusing to finish: production ANSIBLE_SITE_VARS ($t) is older than the recorded push ($pushed_at); run: $0 start --resume"
  fi
  blob=${next_pub#* }
  sops_field ANSIBLE_SITE_VARS "$f" || die "cannot read ANSIBLE_SITE_VARS from sops"
  if ! grep -qF -- "$blob" "$f"; then
    rm -f "$f"
    die "refusing to finish: sops ANSIBLE_SITE_VARS does not contain the new public key; run: $0 start --resume"
  fi
  rm -f "$f"
}

require_green_ansible() {
  if [ "$override" -eq 1 ]; then
    echo "WARNING: --i-ran-site-yml: skipping the GitHub check. If site.yml did not succeed with BOTH" >&2
    echo "         keys on the server, pushing the new key locks CI out of SSH." >&2
    return 0
  fi
  local runs ids id view
  ensure_repo
  runs=$(gh run list -R "$repo" --workflow infra.yml --branch main --json databaseId,updatedAt,headSha -L 20) ||
    die "cannot list infra.yml runs with gh"
  ids=$(printf '%s' "$runs" | python3 -I "$helper" runs-after - "$pushed_at") || die "cannot read the infra.yml run list"
  for id in $ids; do
    view=$(gh run view "$id" -R "$repo" --json jobs 2>/dev/null) || continue
    if printf '%s' "$view" | python3 -I "$helper" job-green - "$pushed_at"; then
      echo "infra run $id: ansible (site.yml) succeeded in a job started after ANSIBLE_SITE_VARS was pushed ($pushed_at)"
      return 0
    fi
  done
  {
    echo "rotate-deploy-key: refusing to finish: no infra.yml run on main has a successful"
    echo "'ansible (site.yml)' job that started after $pushed_at (a skipped job does not count). Pushing"
    echo "the new key now would lock CI out of the server. Run:"
    echo "  gh workflow run infra.yml --ref main"
    echo "approve the production environment (if the plan shows changes, approve the apply first or"
    echo "ansible is skipped), wait for ansible (site.yml) to be green, then re-run: $0 finish"
    echo "If you ran site.yml from a laptop with both keys, re-run: $0 finish --i-ran-site-yml"
  } >&2
  exit 1
}

# Common state: sets next_pub (empty when DEPLOY_SSH_KEY_NEXT is empty/absent) and dated.
load_state() {
  local f="$tmp/next-key"
  sops_field DEPLOY_SSH_KEY_NEXT "$f" || die "cannot read sops (is the admin age key available?)"
  next_pub=""
  if [ -s "$f" ]; then
    chmod 600 "$f"
    next_pub=$(ssh-keygen -y -f "$f" 2>/dev/null | awk '{ print $1, $2 }') ||
      die "sops DEPLOY_SSH_KEY_NEXT is not a valid private key"
    [ -n "$next_pub" ] || die "sops DEPLOY_SSH_KEY_NEXT is not a valid private key"
  fi
  rm -f "$f"
  dated=$(newest_dated)
}

# Refuse when only one half of "NEXT set + dated entry" holds. Echo nothing; return 0 = pending.
is_pending() {
  if [ -n "$next_pub" ] && [ -z "$dated" ]; then
    die "sops DEPLOY_SSH_KEY_NEXT is set but site.yml has no ptt-ci-deploy-<date> entry (inconsistent); 'start --yes' replaces it"
  fi
  [ -n "$next_pub" ] && [ -n "$dated" ]
}

case "$cmd" in
  status)
    load_state
    mapfile -t lines < <(entries)
    dpub=$(sops_pub DEPLOY_SSH_KEY)
    dmatch=0
    for l in "${lines[@]}"; do
      c=${l%%$'\t'*}
      b=${l#*$'\t'}
      printf '%s\n' "$b" >"$tmp/pub"
      fp=$(ssh-keygen -lf "$tmp/pub" 2>/dev/null | awk '{ print $2 }') || fp="?"
      mark=""
      if [ -n "$dpub" ] && [ "$dpub" = "$b" ]; then mark="$mark  <- matches sops DEPLOY_SSH_KEY"; dmatch=1; fi
      if [ -n "$next_pub" ] && [ "$next_pub" = "$b" ]; then mark="$mark  <- matches sops DEPLOY_SSH_KEY_NEXT"; fi
      echo "$c  ${fp:-?}$mark"
    done
    if [ -z "$dpub" ]; then
      echo "sops DEPLOY_SSH_KEY: empty or unreadable"
    elif [ "$dmatch" -eq 1 ]; then
      echo "sops DEPLOY_SSH_KEY matches a base_deploy_ssh_keys entry"
    else
      echo "sops DEPLOY_SSH_KEY matches NO base_deploy_ssh_keys entry"
    fi
    if [ -z "$next_pub" ]; then
      echo "sops DEPLOY_SSH_KEY_NEXT: empty (no rotation pending)"
    else
      echo "sops DEPLOY_SSH_KEY_NEXT: set"
    fi
    if [ -n "$next_pub" ] && [ -z "$dated" ]; then
      echo "INCONSISTENT: DEPLOY_SSH_KEY_NEXT is set but site.yml has no ptt-ci-deploy-<date> entry"
    elif [ -n "$next_pub" ]; then
      echo "rotation pending: run the infra job, then: $0 finish"
    fi
    if [ "${#lines[@]}" -gt 1 ] && [ -z "$next_pub" ]; then
      echo "extra entries: ${#lines[@]} base_deploy_ssh_keys entries and no rotation pending; a later 'finish' would drop all but the newest dated one"
    fi
    ;;

  start)
    load_state
    if [ -n "$next_pub" ] && [ -n "$dated" ]; then
      if [ "$resume" -eq 1 ]; then
        [ "$next_pub" = "$(pub_of "$dated")" ] ||
          die "--resume: sops DEPLOY_SSH_KEY_NEXT does not match the pending entry $dated; fix by hand (see status)"
        before=$(site_vars_updated_at) || before=""
        refill_and_push_site_vars start
        record_pushed_at "$before"
        infra_hint
        echo "then run: $0 finish"
        exit 0
      fi
      die "a rotation is already pending ($dated); run the infra job and '$0 finish', or '$0 start --resume' to redo the push"
    fi
    [ "$resume" -eq 0 ] || die "--resume: no pending rotation"
    if [ -n "$next_pub" ] && [ "$yes" -ne 1 ]; then
      die "sops DEPLOY_SSH_KEY_NEXT is already set; re-run with --yes to replace it"
    fi

    stamp=${PTT_ROTATE_DATE:-$(date +%Y%m%d)}
    comment="ptt-ci-deploy-$stamp"
    [ "$(pub_of "$comment")" = "" ] || die "site.yml already has an entry $comment; remove it or wait a day"

    ssh-keygen -q -t ed25519 -N '' -C "$comment" -f "$tmp/key" >/dev/null || die "ssh-keygen failed"
    newpub=$(awk '{ print $1, $2, $3 }' "$tmp/key.pub")

    cp -p "$site_vars" "$tmp/site.yml.bak"
    python3 -I "$helper" add "$site_vars" "$newpub" || {
      cp -p "$tmp/site.yml.bak" "$site_vars"
      die "editing site.yml failed (file restored)"
    }
    echo "site.yml: added $comment (old entry kept)"

    if ! printf '' | sops_put DEPLOY_SSH_KEY_NEXT_PUSHED_AT; then
      cp -p "$tmp/site.yml.bak" "$site_vars"
      die "clearing DEPLOY_SSH_KEY_NEXT_PUSHED_AT in sops failed; site.yml restored"
    fi
    if ! sops_put DEPLOY_SSH_KEY_NEXT <"$tmp/key"; then
      cp -p "$tmp/site.yml.bak" "$site_vars"
      die "storing the private key in sops failed; site.yml restored"
    fi
    echo "sops DEPLOY_SSH_KEY_NEXT: new private key stored (DEPLOY_SSH_KEY is untouched)"
    rm -f "$tmp/key"

    before=$(site_vars_updated_at) || before=""
    refill_and_push_site_vars start
    record_pushed_at "$before"
    echo
    echo "GitHub still holds the OLD private key, so deploys keep working."
    infra_hint
    echo "then run: $0 finish"
    ;;

  finish)
    load_state
    is_pending || die "no pending rotation (need DEPLOY_SSH_KEY_NEXT in sops and a ptt-ci-deploy-<date> entry in base_deploy_ssh_keys)"
    [ "$next_pub" = "$(pub_of "$dated")" ] ||
      die "sops DEPLOY_SSH_KEY_NEXT does not match $dated; do not finish (see: $0 status)"

    # A re-run after a part-way failure: sops DEPLOY_SSH_KEY already holds NEXT, which only
    # happens after the check below passed once.
    if [ "$(sops_pub DEPLOY_SSH_KEY)" = "$next_pub" ]; then
      echo "sops DEPLOY_SSH_KEY already holds the new key: resuming an earlier finish"
    else
      require_pushed
      require_green_ansible
      sops_field DEPLOY_SSH_KEY_NEXT "$tmp/next-key" || die "cannot read DEPLOY_SSH_KEY_NEXT from sops"
      sops_put DEPLOY_SSH_KEY <"$tmp/next-key" || die "copying NEXT to DEPLOY_SSH_KEY in sops failed; nothing was pushed"
      rm -f "$tmp/next-key"
      echo "sops DEPLOY_SSH_KEY: set to the new key"
    fi

    run_show "pushing DEPLOY_SSH_KEY failed; re-run finish" \
      "$here/gh-secrets-sync.sh" --apply --only DEPLOY_SSH_KEY
    echo "DEPLOY_SSH_KEY pushed to GitHub (the new key)"

    cp -p "$site_vars" "$tmp/site.yml.bak"
    python3 -I "$helper" keep-newest "$site_vars" || {
      cp -p "$tmp/site.yml.bak" "$site_vars"
      die "editing site.yml failed (file restored); DEPLOY_SSH_KEY is already pushed, re-run finish"
    }
    echo "site.yml: kept only $dated"
    refill_and_push_site_vars finish
    # PUSHED_AT first, NEXT last: NEXT still set keeps the rotation pending (and finish resumable).
    echo '""' | sops set --value-stdin "$sops_file" '["DEPLOY_SSH_KEY_NEXT_PUSHED_AT"]' >/dev/null 2>&1 ||
      die "emptying DEPLOY_SSH_KEY_NEXT_PUSHED_AT in sops failed; re-run finish (it resumes)"
    echo '""' | sops set --value-stdin "$sops_file" '["DEPLOY_SSH_KEY_NEXT"]' >/dev/null 2>&1 ||
      die "emptying DEPLOY_SSH_KEY_NEXT in sops failed; re-run finish (it resumes)"
    echo "sops DEPLOY_SSH_KEY_NEXT: emptied"
    echo
    echo "Now run the infra ansible job once more: it logs in with the NEW key and removes the old"
    echo "public key from the server. Confirm it is green."
    infra_hint
    ;;
esac
