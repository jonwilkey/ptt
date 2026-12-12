#!/usr/bin/env bash
# renovate-retry's only step (docs/operations.md, "renovate-retry"; ADR 0021). renovate.json sets
# rebaseWhen=conflicted, so Renovate never rebases a PR just because main moved, and a PR that
# failed because of something fixed later on main stays red. For each open Renovate PR whose CI
# has failed while main has commits the PR lacks, this ticks Renovate's rebase/retry checkbox in
# the PR body; Renovate sees the edit, rebases the PR onto main and CI reruns.
#
# A failing PR is stuck when it was opened more than STUCK_DAYS ago and is already on current main
# (a retry cannot help), or when it was opened more than GIVE_UP_DAYS ago (daily retries have not
# helped). The run pings the ptt-renovate Healthchecks.io check: ok when nothing is stuck, fail
# with the stuck PRs otherwise. A PR still running CI is left alone.
#
#   renovate-retry.sh [--dry-run]    --dry-run: read only; print what it would tick and ping.
#
# Env: GH_REPO (owner/name; default GITHUB_REPOSITORY, then the current gh repository),
#      HC_PING_KEY (for hc-ping.sh), RUN_URL (appended to the ping body),
#      RENOVATE_RETRY_NOW (tests only: epoch seconds to treat as "now").
# Needs gh (pull-requests: write to edit PR bodies) and jq.

set -euo pipefail

STUCK_DAYS=2
GIVE_UP_DAYS=7
unticked=' - [ ] <!-- rebase-check -->'
ticked=' - [x] <!-- rebase-check -->'

dry_run=false
case "${1:-}" in
  "") ;;
  --dry-run) dry_run=true ;;
  *)
    echo "::error::usage: renovate-retry.sh [--dry-run]"
    exit 1
    ;;
esac

here="$(cd "$(dirname "$0")" && pwd)"
repo="${GH_REPO:-${GITHUB_REPOSITORY:-}}"
if [ -z "$repo" ]; then
  repo="$(gh repo view --json nameWithOwner --jq .nameWithOwner)"
fi
now="${RENOVATE_RETRY_NOW:-$(date +%s)}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# One TSV line per open Renovate PR: number, created (epoch), head sha, base branch, CI state,
# title. CI state: "running" if any check run has not completed (a retry would cancel it), else
# "failing" if any check run or commit status failed, else "ok". Pending commit statuses do not
# count as running: a status nobody resolves would otherwise block retries forever.
gh pr list --repo "$repo" --author app/renovate --state open --limit 200 \
  --json number,title,createdAt,headRefOid,baseRefName,statusCheckRollup |
  jq -r '
    def failed:
      (.__typename == "CheckRun" and .status == "COMPLETED"
        and (.conclusion | IN("FAILURE", "TIMED_OUT", "CANCELLED", "STARTUP_FAILURE")))
      or (.__typename == "StatusContext" and (.state | IN("FAILURE", "ERROR")));
    def running: .__typename == "CheckRun" and .status != "COMPLETED";
    .[] | (.statusCheckRollup // []) as $c
    | (if any($c[]; running) then "running" elif any($c[]; failed) then "failing" else "ok" end) as $s
    | [.number, (.createdAt | fromdateiso8601), .headRefOid, .baseRefName, $s,
       (.title | gsub("[\t\r\n]"; " "))]
    | @tsv' > "$tmp/prs.tsv"

stuck=()
while IFS=$'\t' read -r number created head base state title; do
  if [ "$state" != failing ]; then
    echo "#${number}: CI ${state}, nothing to do."
    continue
  fi
  age_days=$(((now - created) / 86400))
  # Commits on the base branch that the PR head does not have.
  behind="$(gh api "repos/${repo}/compare/${head}...${base}" --jq .ahead_by)"
  if [[ ! "$behind" =~ ^[0-9]+$ ]]; then
    echo "::error::#${number}: could not compare ${head} with ${base}."
    exit 1
  fi

  if [ "$behind" -gt 0 ]; then
    body="$(gh pr view "$number" --repo "$repo" --json body --jq .body)"
    if [[ "$body" == *"$unticked"* ]]; then
      if [ "$dry_run" = true ]; then
        echo "#${number}: failing, ${behind} commit(s) behind ${base}: would tick rebase/retry."
      else
        printf '%s\n' "${body/"$unticked"/"$ticked"}" > "$tmp/body.md"
        # REST, not `gh pr edit`: its GraphQL path also queries classic Projects, which fails
        # under GITHUB_TOKEN. With -F, "@file" sends the file's contents as the value.
        gh api -X PATCH "repos/${repo}/pulls/${number}" -F body=@"$tmp/body.md" > /dev/null
        echo "#${number}: failing, ${behind} commit(s) behind ${base}: ticked rebase/retry."
      fi
    elif [[ "$body" == *"$ticked"* ]]; then
      echo "#${number}: failing, behind ${base}: rebase/retry already requested."
    else
      echo "::warning::#${number}: failing, behind ${base}, but its body has no rebase/retry checkbox."
    fi
  else
    echo "#${number}: failing on current ${base}."
  fi

  if { [ "$behind" -eq 0 ] && [ "$age_days" -ge "$STUCK_DAYS" ]; } || [ "$age_days" -ge "$GIVE_UP_DAYS" ]; then
    stuck+=("#${number} ${title} (open ${age_days} d)")
  fi
done < "$tmp/prs.tsv"

run="${RUN_URL:+ ${RUN_URL}}"
if [ "${#stuck[@]}" -eq 0 ]; then
  status=ok
  msg="renovate-retry: no stuck Renovate PRs.${run}"
else
  status=fail
  list="$(printf '%s; ' "${stuck[@]}")"
  msg="renovate-retry: ${#stuck[@]} Renovate PR(s) still failing after a retry on current main or for ${GIVE_UP_DAYS} days; a person must fix or close them: ${list%; }.${run}"
  for s in "${stuck[@]}"; do echo "::warning::Stuck: ${s}"; done
fi

if [ "$dry_run" = true ]; then
  echo "Would ping ptt-renovate ${status}: ${msg}"
else
  echo "Pinging ptt-renovate ${status}: ${msg}"
  "$here/hc-ping.sh" ptt-renovate "$status" "$msg"
fi
