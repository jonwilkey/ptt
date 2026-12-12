#!/usr/bin/env bash
# Tests for the scripts behind weekly-maintenance, nightly-security and renovate-retry: the DST
# gate, the version-label parsing, the base-digest refresh (fake docker), the Healthchecks ping
# (fake curl; the key must never be printed), the issue open/close/reopen decisions, and which
# Renovate PRs get retried or reported stuck (fake gh).
# Runs on any machine with bash, jq and python3; nothing touches the network.

set -euo pipefail
cd "$(dirname "$0")"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fails=0

check() { # check <name> <expected> <actual>
  if [ "$2" = "$3" ]; then echo "ok    $1"; else
    echo "FAIL  $1: expected '$2', got '$3'"
    fails=$((fails + 1))
  fi
}

# --- maintenance-gate.sh: 03:07 Los Angeles across both DST changes (2026: Mar 8, Nov 1) ---
# env -u GITHUB_OUTPUT: in Actions the script writes there instead of stdout.
gate() { env -u GITHUB_OUTPUT EVENT_NAME=schedule SCHEDULE="$1" MAINT_NOW="$2" ./maintenance-gate.sh 2> /dev/null | grep '^run='; }
check "gate: Mon 2026-03-02 (PST) 11:07 fires"      run=true  "$(gate '7 11 * * 1' '2026-03-02 11:02 UTC')"
check "gate: Mon 2026-03-02 (PST) 10:07 skips"      run=false "$(gate '7 10 * * 1' '2026-03-02 10:03 UTC')"
check "gate: Mon 2026-03-09 (PDT) 10:07 fires"      run=true  "$(gate '7 10 * * 1' '2026-03-09 10:05 UTC')"
check "gate: Mon 2026-03-09 (PDT) 11:07 skips"      run=false "$(gate '7 11 * * 1' '2026-03-09 11:01 UTC')"
check "gate: Mon 2026-10-26 (PDT) 10:07 fires"      run=true  "$(gate '7 10 * * 1' '2026-10-26 10:30 UTC')"
check "gate: Mon 2026-10-26 (PDT) 11:07 skips"      run=false "$(gate '7 11 * * 1' '2026-10-26 11:30 UTC')"
check "gate: Mon 2026-11-02 (PST) 11:07 fires"      run=true  "$(gate '7 11 * * 1' '2026-11-02 11:10 UTC')"
check "gate: Mon 2026-11-02 (PST) 10:07 skips"      run=false "$(gate '7 10 * * 1' '2026-11-02 10:10 UTC')"
check "gate: Mon 2027-03-15 (PDT) 10:07 fires"      run=true  "$(gate '7 10 * * 1' '2027-03-15 10:00 UTC')"
check "gate: Mon 2027-11-08 (PST) 11:07 fires"      run=true  "$(gate '7 11 * * 1' '2027-11-08 11:00 UTC')"
check "gate: manual run always proceeds" run=true "$(env -u GITHUB_OUTPUT EVENT_NAME=workflow_dispatch ./maintenance-gate.sh | grep '^run=')"
if EVENT_NAME=schedule SCHEDULE='0 10 * * 1' ./maintenance-gate.sh > /dev/null 2>&1; then
  check "gate: unknown schedule fails" fail ran
else check "gate: unknown schedule fails" fail fail; fi
if EVENT_NAME=push ./maintenance-gate.sh > /dev/null 2>&1; then
  check "gate: other events fail" fail ran
else check "gate: other events fail" fail fail; fi

# --- deployed-release.sh ---
check "label: plain release"  "version=1.2.3 tag=server-v1.2.3"         "$(./deployed-release.sh 1.2.3 | xargs)"
check "label: +maint dropped" "version=1.2.3 tag=server-v1.2.3"         "$(./deployed-release.sh 1.2.3+maint.20261102 | xargs)"
check "label: prerelease kept" "version=1.2.3-rc.1 tag=server-v1.2.3-rc.1" "$(./deployed-release.sh 1.2.3-rc.1+maint.20261109 | xargs)"
for bad in "" dev "1.2" "v1.2.3" "1.2.3+" "1.2.3 +x" "1.2.3+drill.5" "1.2.3+maint" "1.2.3+maint.2026110" "1.2.3+maint.202611021" "1.2.3+maint.20261102+x"; do
  if ./deployed-release.sh "$bad" > /dev/null 2>&1; then check "label: '$bad' rejected" rejected accepted
  else check "label: '$bad' rejected" rejected rejected; fi
done

# --- check-expected-previous.sh: weekly must not overwrite a production that changed under it ---
d1=sha256:$(printf '1%.0s' {1..64}) d2=sha256:$(printf '2%.0s' {1..64})
exp() { ./check-expected-previous.sh "$@" > /dev/null 2>&1 && echo ok || echo changed; }
check "expect: unset allows anything"        ok      "$(exp '' "ghcr.io/o/r/pttd@$d1")"
check "expect: unset allows first deploy"    ok      "$(exp '' '')"
check "expect: same digest"                  ok      "$(exp "ghcr.io/o/r/pttd@$d1" "ghcr.io/o/r/pttd@$d1")"
check "expect: same digest, other spelling"  ok      "$(exp "ghcr.io/o/r/pttd@$d1" "GHCR.io/o/r/pttd@$d1")"
check "expect: different digest fails"       changed "$(exp "ghcr.io/o/r/pttd@$d1" "ghcr.io/o/r/pttd@$d2")"
check "expect: nothing deployed fails"       changed "$(exp "ghcr.io/o/r/pttd@$d1" '')"
check "expect: tag-only actual fails"        changed "$(exp "ghcr.io/o/r/pttd@$d1" 'ghcr.io/o/r/pttd:1.2.3')"
check "expect: malformed expectation fails"  changed "$(exp 'ghcr.io/o/r/pttd:deployed' "ghcr.io/o/r/pttd@$d1")"
check "expect: message names the problem" 1 "$(./check-expected-previous.sh "ghcr.io/o/r/pttd@$d1" "ghcr.io/o/r/pttd@$d2" 2>&1 | grep -c 'production changed since this run resolved it' || true)"

# --- refresh-base-digests.sh with a fake docker ---
old1=sha256:$(printf 'a%.0s' {1..64}) new1=sha256:$(printf 'b%.0s' {1..64}) same=sha256:$(printf 'c%.0s' {1..64})
mkdir -p "$tmp/bin"
cat > "$tmp/bin/docker" <<FAKE
#!/usr/bin/env bash
# docker buildx imagetools inspect <ref> --format ...
case "\$4" in
  golang:1.27.3-trixie) echo '{"digest":"$new1"}' ;;
  gcr.io/distroless/static-debian13:nonroot) echo '{"digest":"$same"}' ;;
  *) echo '{"digest":"garbage"}' ;;
esac
FAKE
chmod +x "$tmp/bin/docker"
cat > "$tmp/Dockerfile" <<DF
# syntax=docker/dockerfile:1
ARG VERSION=dev
FROM golang:1.27.3-trixie@$old1 AS build
RUN echo golang:1.27.3-trixie@$old1
FROM gcr.io/distroless/static-debian13:nonroot@$same
COPY --from=build /x /x
DF
out="$(PATH="$tmp/bin:$PATH" ./refresh-base-digests.sh "$tmp/Dockerfile")"
check "refresh: golang digest moved"   1 "$(grep -c "^FROM golang:1.27.3-trixie@$new1 AS build" "$tmp/Dockerfile")"
check "refresh: only FROM-pinned text replaced elsewhere too" 0 "$(grep -c "$old1" "$tmp/Dockerfile")"
check "refresh: distroless unchanged"  1 "$(grep -c "^FROM gcr.io/distroless/static-debian13:nonroot@$same\$" "$tmp/Dockerfile")"
check "refresh: other lines untouched" 1 "$(grep -c '^COPY --from=build /x /x$' "$tmp/Dockerfile")"
check "refresh: report" "refreshed unchanged" "$(awk '{print $1}' <<< "$out" | xargs)"
cp "$tmp/Dockerfile" "$tmp/Dockerfile.before"
printf 'FROM alpine:3@sha256:%s\n' "$old1" > "$tmp/bad"
if PATH="$tmp/bin:$PATH" ./refresh-base-digests.sh "$tmp/bad" > /dev/null 2>&1; then
  check "refresh: unresolvable digest fails" fail ran
else check "refresh: unresolvable digest fails" fail fail; fi
check "refresh: failed run leaves the file alone" 1 "$(grep -c "$old1" "$tmp/bad")"
printf 'FROM scratch\n' > "$tmp/none"
if PATH="$tmp/bin:$PATH" ./refresh-base-digests.sh "$tmp/none" > /dev/null 2>&1; then
  check "refresh: no pinned FROM fails" fail ran
else check "refresh: no pinned FROM fails" fail fail; fi

# --- hc-ping.sh with a fake curl: the URL goes in on stdin and the key must never be printed ---
cat > "$tmp/bin/curl" <<'FAKE'
#!/usr/bin/env bash
cat > "$CURL_LOG.stdin"
printf '%s\n' "$*" > "$CURL_LOG.args"
[ -z "${CURL_FAIL:-}" ]
FAKE
chmod +x "$tmp/bin/curl"
export CURL_LOG="$tmp/curl"
ping_out="$(PATH="$tmp/bin:$PATH" HC_PING_KEY=SECRETKEY123 ./hc-ping.sh ptt-weekly ok "run ok" 2>&1)"
check "ping: ok URL" 'url = "https://hc-ping.com/SECRETKEY123/ptt-weekly"' "$(cat "$tmp/curl.stdin")"
check "ping: output never has the key" 0 "$(grep -c SECRETKEY123 <<< "$ping_out" || true)"
check "ping: key not in the arguments" 0 "$(grep -c SECRETKEY123 "$tmp/curl.args" || true)"
PATH="$tmp/bin:$PATH" HC_PING_KEY=SECRETKEY123 ./hc-ping.sh ptt-security fail "boom" > /dev/null 2>&1
check "ping: fail URL" 'url = "https://hc-ping.com/SECRETKEY123/ptt-security/fail"' "$(cat "$tmp/curl.stdin")"
ping_out="$(CURL_FAIL=1 PATH="$tmp/bin:$PATH" HC_PING_KEY=SECRETKEY123 ./hc-ping.sh ptt-weekly fail "x" 2>&1)"
check "ping: failure warns, no key"  0 "$(grep -c SECRETKEY123 <<< "$ping_out" || true)"
check "ping: failure warns" 1 "$(grep -c '::warning::' <<< "$ping_out")"
check "ping: no key skips" 1 "$(env -u HC_PING_KEY PATH="$tmp/bin:$PATH" ./hc-ping.sh ptt-weekly ok 2>&1 | grep -c 'is not set')"
if HC_PING_KEY=k ./hc-ping.sh 'bad/slug' ok > /dev/null 2>&1; then check "ping: bad slug" rejected accepted
else check "ping: bad slug" rejected rejected; fi

# --- renovate-retry.sh with a fake gh: which PRs get the rebase/retry box ticked, which are stuck ---
rr="$tmp/rr" && mkdir -p "$rr/bin"
cat > "$rr/bin/gh" <<'FAKE'
#!/usr/bin/env bash
case "$1 $2" in
  "pr list") cat "$RR/prs.json" ;;
  "pr view") cat "$RR/body.$3" ;;
  # gh api -X PATCH repos/<r>/pulls/<n> -F body=@<file>
  "api -X") [ "$3 $5" = "PATCH -F" ] && [ "${6#body=@}" != "$6" ] && cp "${6#body=@}" "$RR/edited.${4##*/}" ;;
  "api "*) sha="${2#*/compare/}" && cat "$RR/behind.${sha%%...*}" ;;
  *) exit 1 ;;
esac
FAKE
chmod +x "$rr/bin/gh"
export RR="$rr"
day=86400 now=1797076800 # 2026-12-12T12:00:00Z
pr() { # pr <number> <age days> <rollup json> -> one PR object
  jq -n --argjson n "$1" --arg c "$(date -u -d "@$((now - $2 * day))" +%Y-%m-%dT%H:%M:%SZ)" --argjson r "$3" \
    '{number: $n, title: "chore(deps): update thing \($n)", createdAt: $c, headRefOid: "sha\($n)", baseRefName: "main", statusCheckRollup: $r}'
}
fail='[{"__typename":"CheckRun","status":"COMPLETED","conclusion":"SUCCESS"},{"__typename":"CheckRun","status":"COMPLETED","conclusion":"FAILURE"}]'
running='[{"__typename":"CheckRun","status":"IN_PROGRESS","conclusion":""},{"__typename":"CheckRun","status":"COMPLETED","conclusion":"FAILURE"}]'
green='[{"__typename":"CheckRun","status":"COMPLETED","conclusion":"SUCCESS"},{"__typename":"StatusContext","state":"PENDING"}]'
status_err='[{"__typename":"StatusContext","state":"ERROR"}]'
{ pr 1 1 "$fail"; pr 2 3 "$fail"; pr 3 1 "$fail"; pr 4 1 "$running"; pr 5 9 "$green"; pr 6 8 "$fail"; pr 7 1 "$status_err"; } | jq -s . > "$rr/prs.json"
printf '3\n' > "$rr/behind.sha1"; printf '0\n' > "$rr/behind.sha2"; printf '0\n' > "$rr/behind.sha3"
printf '2\n' > "$rr/behind.sha6"; printf '1\n' > "$rr/behind.sha7"
printf 'Update.\n\n---\n\n - [ ] <!-- rebase-check -->If you want to rebase/retry this PR, check this box\n' > "$rr/body.1"
printf 'Update.\n\n - [x] <!-- rebase-check -->If you want to rebase/retry this PR, check this box\n' > "$rr/body.6"
printf 'Edited by hand.\n' > "$rr/body.7"
retry() { PATH="$rr/bin:$tmp/bin:$PATH" GH_REPO=o/r RENOVATE_RETRY_NOW=$now RUN_URL=https://example.com/run HC_PING_KEY=K ./renovate-retry.sh "$@" 2>&1; }
rr_out="$(retry --dry-run)"
check "retry: dry run edits nothing" 0 "$(find "$rr" -name 'edited.*' | wc -l)"
check "retry: dry run would tick #1" 1 "$(grep -c '^#1: .*would tick' <<< "$rr_out")"
check "retry: dry run does not ping" 1 "$(grep -c '^Would ping ptt-renovate fail' <<< "$rr_out")"
: > "$tmp/curl.stdin"
rr_out="$(retry)"
check "retry: ticks #1 (failing, behind)" " - [x] <!-- rebase-check -->If you want to rebase/retry this PR, check this box" "$(tail -n 1 "$rr/edited.1")"
check "retry: #1 body otherwise unchanged" "$(head -n 4 "$rr/body.1")" "$(head -n 4 "$rr/edited.1")"
check "retry: edits only #1" "edited.1" "$(cd "$rr" && ls edited.*)"
check "retry: #4 still running is left alone" 1 "$(grep -c '^#4: CI running' <<< "$rr_out")"
check "retry: #6 already ticked" 1 "$(grep -c '^#6: .*already requested' <<< "$rr_out")"
check "retry: #7 no checkbox warns" 1 "$(grep -c '::warning::#7: .*no rebase/retry checkbox' <<< "$rr_out")"
check "retry: pings ptt-renovate/fail" 'url = "https://hc-ping.com/K/ptt-renovate/fail"' "$(cat "$tmp/curl.stdin")"
check "retry: stuck = #2 (on main, 3 d) and #6 (8 d)" "#2 #6" "$(grep -o '#[0-9] chore' "$tmp/curl.args" | cut -d' ' -f1 | xargs)"
check "retry: body has the run URL" 1 "$(grep -c 'https://example.com/run' "$tmp/curl.args")"
jq '[.[] | select(.number == 1 or .number == 3 or .number == 5)]' "$rr/prs.json" > "$rr/p" && mv "$rr/p" "$rr/prs.json"
retry > /dev/null
check "retry: nothing stuck pings ok" 'url = "https://hc-ping.com/K/ptt-renovate"' "$(cat "$tmp/curl.stdin")"

# --- nightly-security.py ---
if python3 -I nightly-security-test.py > "$tmp/py.out" 2>&1; then
  echo "ok    nightly-security.py ($(tail -n 1 "$tmp/py.out"))"
else
  cat "$tmp/py.out"
  fails=$((fails + 1))
fi

if [ "$fails" -ne 0 ]; then
  echo "$fails check(s) failed."
  exit 1
fi
echo "All scheduled-workflow script tests passed."
