#!/usr/bin/env bash
# Tests for the scripts behind weekly-maintenance, nightly-security, ci-retry and renovate-retry:
# the DST gate, the version-label parsing, the base-digest refresh (fake docker), the Healthchecks
# ping (fake curl; the key must never be printed), the Ansible Galaxy install's retries (fake
# ansible-galaxy and sleep), the issue open/close/reopen decisions, which failed ci runs count as
# transient and get rerun, and which Renovate PRs get retried or reported stuck (fake gh).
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

# --- galaxy-install.sh with a fake ansible-galaxy (fails GI_FAILS times with exit code 5) and sleep ---
gi="$tmp/gi" && mkdir -p "$gi/bin"
cat > "$gi/bin/ansible-galaxy" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GI/calls"
[ "$(wc -l < "$GI/calls")" -gt "$GI_FAILS" ] || exit 5
FAKE
cat > "$gi/bin/sleep" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$GI/slept"
FAKE
chmod +x "$gi/bin/ansible-galaxy" "$gi/bin/sleep"
galaxy() { # galaxy <failures> [args]: prints "<exit code> <calls> <sleeps>"; output in $gi/out
  local code=0 fails_first="$1"
  shift
  : > "$gi/calls" && : > "$gi/slept"
  GI="$gi" GI_FAILS="$fails_first" PATH="$gi/bin:$PATH" ./galaxy-install.sh "$@" > "$gi/out" 2>&1 || code=$?
  echo "$code $(wc -l < "$gi/calls") $(paste -sd/ "$gi/slept")"
}
check "galaxy: first try works" "0 1 " "$(galaxy 0)"
check "galaxy: default requirements file" "collection install -r requirements.yml" "$(cat "$gi/calls")"
check "galaxy: no annotation on success" 0 "$(grep -c '^::' "$gi/out" || true)"
check "galaxy: fails once, then works" "0 2 15" "$(galaxy 1)"
check "galaxy: one warning, no error" "1 0" "$(grep -c '^::warning::' "$gi/out") $(grep -c '^::error::' "$gi/out" || true)"
check "galaxy: gives up after 4 with the exit code" "5 4 15/30/60" "$(galaxy 9)"
check "galaxy: three warnings, one error" "3 1" "$(grep -c '^::warning::' "$gi/out") $(grep -c '^::error::' "$gi/out")"
check "galaxy: requirements argument" "0 1 " "$(galaxy 0 other/req.yml)"
check "galaxy: requirements argument passed on" "collection install -r other/req.yml" "$(cat "$gi/calls")"

# --- ci-retry.sh with a fake gh: which failed ci runs are transient and get their failed jobs rerun ---
cr="$tmp/cr" && mkdir -p "$cr/bin"
cat > "$cr/bin/gh" <<'FAKE'
#!/usr/bin/env bash
case "$1 $2" in
  # gh run view --repo <r> --job <id> --log-failed | gh run view <id> --repo <r> --json ...
  "run view") if [ "$3" = --repo ]; then cat "$CR/log.$6"; else cat "$CR/run.$3.json"; fi ;;
  "run rerun") printf '%s\n' "$*" >> "$CR/reruns" ;;
  # gh run list --repo <r> --workflow ci.yml --commit <sha> --limit 1 --json ...
  "run list") [ "$7" = --commit ] && { cat "$CR/runs.$8" 2> /dev/null || echo '[]'; } ;;
  *) exit 1 ;;
esac
FAKE
cat > "$cr/bin/sleep" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$CR/slept"
# CR_RACE=<run id>: someone else reruns that run while ci-retry.sh waits.
if [ -n "${CR_RACE:-}" ]; then
  jq '.status = "in_progress" | .attempt += 1' "$CR/run.$CR_RACE.json" > "$CR/race" && mv "$CR/race" "$CR/run.$CR_RACE.json"
fi
FAKE
chmod +x "$cr/bin/gh" "$cr/bin/sleep"
export CR="$cr"
cr_run() { # cr_run <id> <status> <conclusion> <attempt> <job conclusion>... (job ids <id>1, <id>2, ...)
  local id="$1" st="$2" co="$3" at="$4" i=0 jobs='[]'
  shift 4
  for c in "$@"; do
    i=$((i + 1))
    jobs="$(jq -c --argjson j "$id$i" --arg c "$c" '. + [{databaseId: $j, name: "job \($j)", conclusion: $c}]' <<< "$jobs")"
  done
  jq -n --arg s "$st" --arg c "$co" --argjson a "$at" --argjson j "$jobs" \
    '{status: $s, conclusion: $c, attempt: $a, jobs: ([{databaseId: 1, name: "ok", conclusion: "success"}] + $j)}' > "$cr/run.$id.json"
}
cr_log() { # cr_log <job id> <line>...
  local id="$1" line
  shift
  for line in "$@"; do printf 'job %s\tstep\t2026-12-15T05:07:49.4667429Z %s\n' "$id" "$line"; done > "$cr/log.$id"
}
ci_retry() { # ci_retry <args>: prints the exit code; output in $cr/out
  local code=0
  rm -f "$cr/reruns" "$cr/slept"
  PATH="$cr/bin:$PATH" GH_REPO=o/r ./ci-retry.sh "$@" > "$cr/out" 2>&1 || code=$?
  echo "$code"
}
docker429='ERROR: failed to fetch oauth token: unexpected status from POST request to https://auth.docker.io/token: 429 Too Many Requests'
gradle429='      > Could not GET '\''https://repo.maven.apache.org/maven2/x/y/1/y-1.pom'\''. Received status code 429 from server: Too Many Requests'
cr_run 101 completed failure 1 failure && cr_log 1011 "$docker429"
check "ci-retry: Docker Hub 429 reruns" 0 "$(ci_retry 101 --wait 0)"
check "ci-retry: reruns only the failed jobs" "run rerun 101 --repo o/r --failed" "$(cat "$cr/reruns")"
check "ci-retry: says why" 1 "$(grep -c '^run 101: transient failure in job 1011 (https://auth.docker.io/token: 429 Too Many Requests); reran the failed jobs as attempt 2 of 3\.$' "$cr/out")"
check "ci-retry: waits as told" 0 "$(cat "$cr/slept" 2> /dev/null)"
cr_run 102 completed failure 2 failure && cr_log 1021 "$gradle429"
check "ci-retry: Gradle Maven 429 reruns" 0 "$(ci_retry 102 --wait 120)"
check "ci-retry: waits 120 s" 120 "$(cat "$cr/slept" 2> /dev/null)"
check "ci-retry: attempt 3 of 3" 1 "$(grep -c 'as attempt 3 of 3' "$cr/out")"
cr_run 103 completed failure 1 failure failure && cr_log 1031 "$docker429" && cr_log 1032 '--- FAIL: TestX (0.21s)'
check "ci-retry: one real failure among transient ones: 10" 10 "$(ci_retry 103)"
check "ci-retry: real failure not rerun" 0 "$(cat "$cr/reruns" 2> /dev/null | wc -l)"
check "ci-retry: names the real failure" 1 "$(grep -c '^run 103: job job 1032 failed for a reason that is not transient' "$cr/out")"
cr_run 104 completed failure 3 failure && cr_log 1041 "$docker429"
check "ci-retry: attempt 3 with max 3: 11" 11 "$(ci_retry 104 --max-attempts 3)"
check "ci-retry: exhausted not rerun" 0 "$(cat "$cr/reruns" 2> /dev/null | wc -l)"
check "ci-retry: attempt 3 with max 6 reruns" 0 "$(ci_retry 104 --max-attempts 6)"
cr_run 105 completed success 1
check "ci-retry: success: 12" 12 "$(ci_retry 105)"
cr_run 106 in_progress "" 1
check "ci-retry: still running: 12" 12 "$(ci_retry 106)"
cr_run 107 completed failure 1 cancelled
check "ci-retry: no failed job: 12" 12 "$(ci_retry 107)"
cr_run 108 completed failure 1 timed_out && cr_log 1081 'dial tcp 140.82.112.3:443: i/o timeout'
check "ci-retry: timed-out job with i/o timeout reruns" 0 "$(ci_retry 108)"
check "ci-retry: dry run: 0" 0 "$(ci_retry 101 --dry-run --wait 60)"
check "ci-retry: dry run reruns nothing" 0 "$(cat "$cr/reruns" 2> /dev/null | wc -l)"
check "ci-retry: dry run does not wait" 0 "$(cat "$cr/slept" 2> /dev/null | wc -l)"
check "ci-retry: dry run says would" 1 "$(grep -c 'would rerun the failed jobs as attempt 2 of 3 after 60 s' "$cr/out")"
check "ci-retry: unknown run is an API error" 1 "$(ci_retry 999)"
check "ci-retry: no run id is a usage error" 1 "$(ci_retry --dry-run)"
check "ci-retry: bad --max-attempts is a usage error" 1 "$(ci_retry 101 --max-attempts 0)"
# One line per signature that must count as transient, then lines that must not.
while IFS= read -r line; do
  cr_run 110 completed failure 1 failure && cr_log 1101 "$line"
  check "ci-retry: transient: $line" 0 "$(ci_retry 110 --dry-run)"
done <<'LINES'
toomanyrequests: You have reached your unauthenticated pull rate limit.
API rate limit exceeded for installation ID 1.
Could not GET 'https://dl.google.com/x.pom'. Received status code 503 from server: Service Unavailable
unexpected status from GET request to https://registry-1.docker.io/v2/: 502 Bad Gateway
error: RPC failed; HTTP 504 Gateway Time-out
read tcp 10.1.0.4:40000->104.16.1.1:443: read: connection reset by peer
net/http: TLS handshake timeout
Could not GET 'https://plugins.gradle.org/x.pom'. Read timed out
curl: (22) The requested URL returned error: 429
- Plugin Repositories (could not resolve plugin artifact 'org.jetbrains.kotlin.plugin.compose:org.jetbrains.kotlin.plugin.compose.gradle.plugin:2.5.0')
Get "https://proxy.golang.org/x/@v/list": dial tcp 142.250.1.1:443: connect: connection refused
[ERROR]: Error when finding available api versions from default (https://galaxy.ansible.com) (HTTP Code: 503, Message: Service Unavailable)
LINES
while IFS= read -r line; do
  cr_run 111 completed failure 1 failure && cr_log 1111 "$line"
  check "ci-retry: real: $line" 10 "$(ci_retry 111 --dry-run)"
done <<'LINES'
--- FAIL: TestSessionEnd (0.21s)
Could not resolve com.example:lib:1.0. Could not GET 'https://repo.maven.apache.org/x.pom'. Received status code 404 from server: Not Found
[ERROR]: Error when finding available api versions from default (https://galaxy.ansible.com) (HTTP Code: 404, Message: Not Found)
Unable to find Go version '9.9.9' for platform linux and architecture x64.
Get "http://127.0.0.1:8080/healthz": dial tcp 127.0.0.1:8080: connect: connection refused
Error response from daemon: driver failed programming external connectivity: Bind for 0.0.0.0:443 failed: port is already allocated
    app_test.go:92: status code 500
    api_test.go:10: create: page rate limit exceeded
    api_test.go:11: got 429 Too Many Requests, want 201 Created
read tcp 127.0.0.1:41234->127.0.0.1:38211: read: connection reset by peer
read tcp 127.0.0.1:41234->127.0.0.1:38211: i/o timeout
java.net.SocketTimeoutException: Read timed out
Exception in thread "main" java.lang.RuntimeException: Verification of Gradle distribution failed!
  One artifact failed verification: x.pom (x:y:1) from repository Gradle Central Plugin Repository
LINES
# Gradle puts the cause of a failed fetch on the line after "Could not GET".
cr_run 112 completed failure 1 failure && cr_log 1121 "      > Could not GET 'https://repo.maven.apache.org/maven2/x/y/1/y-1.pom'." '         > Read timed out'
check "ci-retry: Gradle cause on the next line: transient" 0 "$(ci_retry 112 --dry-run)"
cr_log 1121 "      > Could not GET 'https://repo.maven.apache.org/maven2/x/y/1/y-1.pom'." 'FooTest > bar FAILED' '         > Read timed out'
check "ci-retry: cause two lines down: real" 10 "$(ci_retry 112 --dry-run)"
# Someone else reruns the run while ci-retry.sh waits: no second rerun, not an error.
cr_run 113 completed failure 1 failure && cr_log 1131 "$docker429"
check "ci-retry: rerun by someone else meanwhile: 12" 12 "$(CR_RACE=113 ci_retry 113 --wait 60)"
check "ci-retry: no second rerun" 0 "$(cat "$cr/reruns" 2> /dev/null | wc -l)"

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
  "run "*) exec "$CR/bin/gh" "$@" ;; # ci-retry.sh's fake, with its run data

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
{ pr 1 1 "$fail"; pr 2 3 "$fail"; pr 3 1 "$fail"; pr 4 1 "$running"; pr 5 9 "$green"; pr 6 8 "$fail"; pr 7 1 "$status_err"
  pr 8 4 "$fail"; pr 9 4 "$fail"; pr 10 9 "$fail"; } | jq -s . > "$rr/prs.json"
# On main and failing: #8 (4 d) on a 429 at attempt 3 (above ci-retry.yml's cap, below
# renovate-retry's), #9 (4 d) on a test, #10 (9 d) on a 429.
printf '0\n' | tee "$rr/behind.sha8" "$rr/behind.sha9" > "$rr/behind.sha10"
for n in 8 9 10; do printf '[{"databaseId":20%s,"conclusion":"failure"}]\n' "$n" > "$cr/runs.sha$n"; done
cr_run 208 completed failure 3 failure && cr_log 2081 "$gradle429"
cr_run 209 completed failure 1 failure && cr_log 2091 '--- FAIL: TestX (0.21s)'
cr_run 2010 completed failure 1 failure && cr_log 20101 "$docker429"
printf '3\n' > "$rr/behind.sha1"; printf '0\n' > "$rr/behind.sha2"; printf '0\n' > "$rr/behind.sha3"
printf '2\n' > "$rr/behind.sha6"; printf '1\n' > "$rr/behind.sha7"
printf 'Update.\n\n---\n\n - [ ] <!-- rebase-check -->If you want to rebase/retry this PR, check this box\n' > "$rr/body.1"
printf 'Update.\n\n - [x] <!-- rebase-check -->If you want to rebase/retry this PR, check this box\n' > "$rr/body.6"
printf 'Edited by hand.\n' > "$rr/body.7"
retry() { PATH="$rr/bin:$tmp/bin:$PATH" GH_REPO=o/r RENOVATE_RETRY_NOW=$now RUN_URL=https://example.com/run HC_PING_KEY=K ./renovate-retry.sh "$@" 2>&1; }
rm -f "$cr/reruns"
rr_out="$(retry --dry-run)"
check "retry: dry run edits nothing" 0 "$(find "$rr" -name 'edited.*' | wc -l)"
check "retry: dry run reruns nothing" 0 "$(cat "$cr/reruns" 2> /dev/null | wc -l)"
check "retry: dry run would rerun #8" 1 "$(grep -c '^#8: failing on current main; run 208: .*would rerun' <<< "$rr_out")"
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
check "retry: reruns #8 and #10 (transient), not #9" "run rerun 208 --repo o/r --failed|run rerun 2010 --repo o/r --failed" "$(paste -sd'|' "$cr/reruns")"
check "retry: #8 rerun as attempt 4 of 6" 1 "$(grep -c '^#8: failing on current main; run 208: .*reran the failed jobs as attempt 4 of 6' <<< "$rr_out")"
check "retry: #9 real failure says so" 1 "$(grep -c '^#9: failing on current main; run 209: .*not transient' <<< "$rr_out")"
check "retry: stuck = #2 (on main, 3 d), #6 (8 d), #9 (on main, real), #10 (9 d, even rerun)" "#2 #6 #9 #10" "$(grep -o '#[0-9]* chore' "$tmp/curl.args" | cut -d' ' -f1 | xargs)"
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
