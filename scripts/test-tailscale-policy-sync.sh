#!/usr/bin/env bash
# Test for tailscale-policy-sync.sh against a stateful fake Tailscale API (a local HTTP server)
# and a fake sops on PATH; also unit-tests the HuJSON reader and renderer and renders the real
# infra/tailscale/policy.hujson. Never calls the real API.
# Usage: scripts/test-tailscale-policy-sync.sh   (called by scripts/test-scripts.sh)
# Exit codes: 0 all passed, 1 a check failed.

# shellcheck disable=SC2016  # single quotes hold Python code and literal \${...} on purpose
set -u

here=$(cd -- "$(dirname -- "$0")" && pwd -P)
root=$(cd -- "$here/.." && pwd -P)
tmp=$(mktemp -d)
srv_pid=""
# shellcheck disable=SC2317,SC2329
cleanup() {
  [ -n "$srv_pid" ] && kill "$srv_pid" 2>/dev/null
  rm -rf "$tmp"
}
trap cleanup EXIT
fail=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }

CID=fake-client-id-xyz
SECRET=fake-oauth-secret-for-tests
TOKEN=fake-access-token-for-tests
export NO_PROXY=127.0.0.1 no_proxy=127.0.0.1
mkdir -p "$tmp/bin"
export PATH="$tmp/bin:$PATH"
export PTT_SOPS_FILE="$tmp/github.sops.yaml"
: >"$PTT_SOPS_FILE"
export PTT_REPO_ROOT="$root"
export FAKE_LOGINS="alice@github, bob@github"
cat >"$tmp/bin/sops" <<SH
#!/bin/sh
case "\$3" in
  *TAILSCALE_OAUTH_CLIENT_ID*) printf '%s' '$CID' ;;
  *TAILSCALE_OAUTH_SECRET*) printf '%s' '$SECRET' ;;
  *TAILSCALE_ADMIN_LOGINS*) printf '%s' "\${FAKE_LOGINS:-}" ;;
  *EXTRA_FIELD*) printf '%s' 'x' ;;
  *) exit 1 ;;
esac
SH
chmod +x "$tmp/bin/sops"

cat >"$tmp/server.py" <<'PY'
import json, os, sys, urllib.parse
from http.server import BaseHTTPRequestHandler, HTTPServer

state = json.load(open(sys.argv[1]))
LOG, PORTFILE = sys.argv[2], sys.argv[3]
CID, SECRET, TOKEN = os.environ["FAKE_CID"], os.environ["FAKE_SECRET"], os.environ["FAKE_TOKEN"]


def log(line):
    with open(LOG, "a") as f:
        f.write(line + "\n")


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def send(self, code, raw, headers=()):
        self.send_response(code)
        self.send_header("Content-Length", str(len(raw)))
        for k, v in headers:
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(raw)

    def body(self):
        return self.rfile.read(int(self.headers.get("Content-Length", 0))).decode()

    def authed(self):
        return self.headers.get("Authorization") == "Bearer " + TOKEN

    def do_GET(self):
        log(f"GET {self.path} accept={self.headers.get('Accept')}")
        if not self.authed():
            return self.send(401, b"{}")
        hdrs = [] if state.get("no_etag") else [("ETag", state["etag"])]
        self.send(200, json.dumps(state["live"]).encode(), hdrs)

    def do_POST(self):
        body = self.body()
        if self.path == "/api/v2/oauth/token":
            q = urllib.parse.parse_qs(body)
            log("TOKEN")
            if state.get("token_401"):
                return self.send(401, b"{}")
            if q.get("client_id") == [CID] and q.get("client_secret") == [SECRET]:
                return self.send(200, json.dumps({"access_token": TOKEN}).encode())
            return self.send(401, b"{}")
        if not self.authed():
            return self.send(401, b"{}")
        if self.path.endswith("/acl/validate"):
            log("VALIDATE")
            if state.get("validate_fail"):
                return self.send(200, json.dumps({"message": "test(s) failed", "data": [
                    {"user": "tag:ci", "errors": ["denied by test"]}]}).encode())
            if state.get("validate_raw"):
                return self.send(200, state["validate_raw"].encode())
            return self.send(200, b"{}")
        if self.path.endswith("/acl"):
            log("POST if-match=%s ctype=%s" % (self.headers.get("If-Match"),
                                                self.headers.get("Content-Type")))
            open(LOG + ".body", "w").write(body)
            if state.get("post_412"):
                return self.send(412, b'{"message":"precondition failed"}')
            if "want" in state:
                state["live"] = state["want"]
            return self.send(200, b"{}")
        self.send(404, b"{}")


srv = HTTPServer(("127.0.0.1", 0), H)
open(PORTFILE, "w").write(str(srv.server_port))
srv.serve_forever()
PY

# Load the helper as a module (python -I does not put its directory on the path).
pyh() { python3 -I -c '
import importlib.util, sys
spec = importlib.util.spec_from_file_location("tps", sys.argv[1])
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
exec(sys.argv[2])
' "$here/tailscale-policy-sync.py" "$1"; }

# Live policy equal to the real file rendered with the fake logins.
if pyh '
import json
src = open(sys.argv[1].replace("tailscale-policy-sync.py", "../infra/tailscale/policy.hujson")).read()
json.dump(m.parse_hujson(m.render(src, {"TAILSCALE_ADMIN_LOGINS": ["alice@github", "bob@github"]})),
          open("'"$tmp"'/live.json", "w"))
'; then ok "real policy.hujson renders and parses"; else bad "real policy.hujson renders and parses"; fi
LIVE=$(cat "$tmp/live.json")

# start_server '<state json>' : starts the fake and sets PTT_TS_API_URL; the log is $tmp/req.log.
start_server() {
  [ -n "$srv_pid" ] && kill "$srv_pid" 2>/dev/null
  printf '%s' "$1" >"$tmp/state.json"
  : >"$tmp/req.log"
  rm -f "$tmp/port" "$tmp/req.log.body"
  FAKE_CID=$CID FAKE_SECRET=$SECRET FAKE_TOKEN=$TOKEN \
    python3 -I "$tmp/server.py" "$tmp/state.json" "$tmp/req.log" "$tmp/port" &
  srv_pid=$!
  for _ in $(seq 1 50); do [ -s "$tmp/port" ] && break; sleep 0.1; done
  [ -s "$tmp/port" ] || { bad "fake server did not start"; exit 1; }
  PTT_TS_API_URL="http://127.0.0.1:$(cat "$tmp/port")"
  export PTT_TS_API_URL
}
posts() { grep -c '^POST' "$tmp/req.log"; }
# live_with_extra : the live policy plus an extra rule (drift), as a JSON string.
drifted=$(printf '%s' "$LIVE" | python3 -I -c '
import json, sys
p = json.load(sys.stdin)
p["acls"].append({"action": "accept", "src": ["*"], "dst": ["*:*"]})
print(json.dumps(p))')
sync="$here/tailscale-policy-sync.sh"

# 1. Matching live policy: OK, no writes.
start_server "{\"live\": $LIVE, \"etag\": \"\\\"e1\\\"\"}"
out=$("$sync" 2>&1); rc=$?
if [ "$rc" -eq 0 ] && grep -q '^OK' <<<"$out" && [ "$(posts)" -eq 0 ]; then ok "matching policy: exit 0, no writes"; else bad "matching rc=$rc: $out"; fi
if grep -q 'accept=application/json' "$tmp/req.log"; then ok "GET asks for JSON"; else bad "GET Accept header"; fi
out=$("$sync" --apply 2>&1); rc=$?
if [ "$rc" -eq 0 ] && [ "$(posts)" -eq 0 ] && ! grep -q VALIDATE "$tmp/req.log"; then ok "--apply on matching policy writes nothing"; else bad "--apply matching rc=$rc"; fi
if grep -q "$SECRET" "$tmp/req.log"; then bad "log leak"; fi

# 2. Drift: diff + exit 1, no writes.
start_server "{\"live\": $drifted, \"want\": $LIVE, \"etag\": \"\\\"e2\\\"\"}"
out=$("$sync" 2>&1); rc=$?
if [ "$rc" -eq 1 ] && grep -q '^-.*"\*:\*"' <<<"$out" && grep -q '^--- live' <<<"$out" && [ "$(posts)" -eq 0 ]; then ok "drift: diff, exit 1, no writes"; else bad "drift rc=$rc: $out"; fi

# 3. --apply: validate, then one POST with the ETag; body keeps comments and the expanded logins.
out=$("$sync" --apply 2>&1); rc=$?
if [ "$rc" -eq 0 ] && [ "$(posts)" -eq 1 ] && grep -q '^VALIDATE' "$tmp/req.log" \
  && grep -q 'if-match="e2" ctype=application/hujson' "$tmp/req.log" \
  && grep -q 'applied' <<<"$out"; then ok "--apply validates then posts once with If-Match"; else bad "--apply rc=$rc: $out"; fi
out=$("$sync" --apply 2>&1); rc=$?
if [ "$rc" -eq 0 ] && [ "$(posts)" -eq 1 ] && grep -q '^OK' <<<"$out"; then ok "second --apply after a drift apply writes nothing"; else bad "second apply rc=$rc posts=$(posts)"; fi
if [ "$(grep -n 'VALIDATE\|^POST' "$tmp/req.log" | head -1 | cut -d: -f2)" = "VALIDATE" ]; then ok "validate precedes post"; else bad "order"; fi
if grep -q '// Admins: SSH and Prometheus' "$tmp/req.log.body" \
  && grep -q '"alice@github", "bob@github"' "$tmp/req.log.body" \
  && ! grep -q '\${' "$tmp/req.log.body"; then ok "pushed body keeps comments and expanded logins"; else bad "pushed body"; fi

# 4. Validate failure: message printed, no POST.
start_server "{\"live\": $drifted, \"etag\": \"\\\"e3\\\"\", \"validate_fail\": true}"
out=$("$sync" --apply 2>&1); rc=$?
if [ "$rc" -eq 1 ] && grep -q 'denied by test' <<<"$out" && [ "$(posts)" -eq 0 ]; then ok "validate failure: message, no POST, exit 1"; else bad "validate fail rc=$rc: $out"; fi

# 4b. Validate: a 200 with an unparseable body, or a non-object, is not a pass; no POST.
for raw in 'oops not json' '[1]'; do
  start_server "{\"live\": $drifted, \"etag\": \"\\\"e3\\\"\", \"validate_raw\": \"$raw\"}"
  out=$("$sync" --apply 2>&1); rc=$?
  if [ "$rc" -eq 1 ] && grep -q 'validate: unexpected response' <<<"$out" && [ "$(posts)" -eq 0 ]; then ok "validate body '$raw': exit 1, no POST"; else bad "validate raw '$raw' rc=$rc: $out"; fi
done

# 4c. No ETag on GET: refuse before validate; no POST.
start_server "{\"live\": $drifted, \"no_etag\": true}"
out=$("$sync" --apply 2>&1); rc=$?
if [ "$rc" -eq 1 ] && grep -q 'no ETag' <<<"$out" && [ "$(posts)" -eq 0 ] && ! grep -q VALIDATE "$tmp/req.log"; then ok "missing ETag: refused before validate, no POST"; else bad "no etag rc=$rc: $out"; fi

# 5. 412.
start_server "{\"live\": $drifted, \"etag\": \"\\\"e4\\\"\", \"post_412\": true}"
out=$("$sync" --apply 2>&1); rc=$?
if [ "$rc" -eq 1 ] && grep -q 'HTTP 412' <<<"$out" && grep -q 'edited' <<<"$out" && [ "$(posts)" -eq 1 ]; then ok "412: clear message, exit 1, no retry"; else bad "412 rc=$rc posts=$(posts): $out"; fi

# 6. Empty and unknown placeholders fail before any network call.
start_server "{\"live\": $LIVE, \"etag\": \"\\\"e5\\\"\"}"
out=$(FAKE_LOGINS=" , " "$sync" 2>&1); rc=$?
if [ "$rc" -eq 1 ] && grep -q 'TAILSCALE_ADMIN_LOGINS is empty' <<<"$out" && [ ! -s "$tmp/req.log" ]; then ok "empty field: error before network"; else bad "empty rc=$rc: $out"; fi
printf '{"groups": {"g": ["${NOPE}"]}}\n' >"$tmp/unknown.hujson"
out=$(PTT_TS_POLICY="$tmp/unknown.hujson" "$sync" 2>&1); rc=$?
if [ "$rc" -eq 1 ] && grep -q 'unknown placeholder' <<<"$out" && [ ! -s "$tmp/req.log" ]; then ok "unknown placeholder: error before network"; else bad "unknown rc=$rc: $out"; fi
printf 'EXTRA_FIELD:\n  kind: secret\n  scopes: [local, ci]\n' >"$tmp/inv.yaml"
printf '{"groups": {"g": ["${EXTRA_FIELD}"]}}\n' >"$tmp/scope.hujson"
out=$(PTT_TS_INVENTORY="$tmp/inv.yaml" PTT_TS_POLICY="$tmp/scope.hujson" "$sync" 2>&1); rc=$?
if [ "$rc" -eq 1 ] && grep -q 'scopes: \[local\]' <<<"$out" && [ ! -s "$tmp/req.log" ]; then ok "non-local field rejected"; else bad "scope rc=$rc: $out"; fi
printf '{"groups": {"g": "x${TAILSCALE_ADMIN_LOGINS}"}}\n' >"$tmp/inline.hujson"
out=$(PTT_TS_POLICY="$tmp/inline.hujson" "$sync" 2>&1); rc=$?
if [ "$rc" -eq 1 ] && grep -q 'whole array element' <<<"$out" && [ ! -s "$tmp/req.log" ]; then ok "placeholder inside a longer string rejected"; else bad "inline rc=$rc: $out"; fi

# 7. --pull: reverse-substitutes, refuses to overwrite.
start_server "{\"live\": $LIVE, \"etag\": \"\\\"e6\\\"\"}"
out=$("$sync" --pull "$tmp/pulled.hujson" 2>&1); rc=$?
if [ "$rc" -eq 0 ] && grep -q '"${TAILSCALE_ADMIN_LOGINS}"' "$tmp/pulled.hujson" \
  && ! grep -q 'alice\|bob' "$tmp/pulled.hujson"; then ok "--pull replaces logins by the placeholder"; else bad "pull rc=$rc: $out"; fi
out=$("$sync" --pull "$tmp/pulled.hujson" 2>&1); rc=$?
if [ "$rc" -eq 1 ] && grep -q 'not overwriting' <<<"$out"; then ok "--pull refuses to overwrite"; else bad "pull overwrite rc=$rc: $out"; fi
# The pulled file renders back to the live policy (round trip, no drift).
out=$(PTT_TS_POLICY="$tmp/pulled.hujson" "$sync" 2>&1); rc=$?
if [ "$rc" -eq 0 ]; then ok "pulled file round-trips to no drift"; else bad "round trip rc=$rc: $out"; fi

# 8. The OAuth secret and token never appear in output.
all=$({ "$sync"; "$sync" --apply; } 2>&1)
if ! grep -q "$SECRET\|$TOKEN" <<<"$all$(cat "$tmp/req.log")"; then ok "secret and token not in output"; else bad "secret or token leaked"; fi
# The token endpoint rejecting the OAuth client: clean message, exit 1, no secret printed.
start_server "{\"live\": $LIVE, \"etag\": \"\\\"e7\\\"\", \"token_401\": true}"
out=$("$sync" 2>&1); rc=$?
if [ "$rc" -eq 1 ] && grep -q 'OAuth token request' <<<"$out" && ! grep -q "$SECRET" <<<"$out"; then ok "token endpoint 401: clean error, exit 1"; else bad "token 401 rc=$rc: $out"; fi
# Different logins than the live policy: drift is reported.
start_server "{\"live\": $LIVE, \"etag\": \"\\\"e8\\\"\"}"
out=$(PTT_TS_API_URL="$PTT_TS_API_URL" FAKE_LOGINS="x@github" "$sync" 2>&1); rc=$?
if [ "$rc" -eq 1 ]; then ok "different logins: drift reported"; else bad "logins rc=$rc"; fi

# sops itself failing (no key / bad file) is told apart from an empty field.
mkdir -p "$tmp/sopsfail"
printf '#!/bin/sh\necho "secret-stderr-text" >&2\nexit 7\n' >"$tmp/sopsfail/sops"
chmod +x "$tmp/sopsfail/sops"
out=$(PTT_SOPS_FILE="$tmp/github.sops.yaml" PATH="$tmp/sopsfail:$PATH" "$sync" 2>&1); rc=$?
if [ "$rc" -eq 1 ] && grep -q 'sops -d failed' <<<"$out" && grep -q 'rc 7' <<<"$out" && ! grep -q 'secret-stderr-text' <<<"$out"; then ok "sops failure: distinct error"; else bad "sops fail rc=$rc: $out"; fi
# A login without @ warns (value not printed).
err=$(FAKE_LOGINS="alice@github, typo" "$sync" 2>&1 >/dev/null); rc=$?
if grep -q 'has no @' <<<"$err" && ! grep -q 'typo' <<<"$err"; then ok "login without @ warns, value not printed"; else bad "no-@ warn: $err"; fi
# --pull warns when strings with @ remain.
start_server "{\"live\": $LIVE, \"etag\": \"\\\"e9\\\"\"}"
out=$(FAKE_LOGINS="alice@github" "$sync" --pull "$tmp/pulled2.hujson" 2>&1); rc=$?
if [ "$rc" -eq 0 ] && grep -q 'strings with @ remain' <<<"$out" && ! grep -q 'bob' <<<"$out"; then ok "--pull warns about remaining @ strings"; else bad "pull warn rc=$rc: $out"; fi

# 9. Usage.
"$sync" --bogus >/dev/null 2>&1; rc=$?
if [ "$rc" -eq 2 ]; then ok "bad flag exits 2"; else bad "bad flag rc=$rc"; fi
"$sync" --pull >/dev/null 2>&1; rc=$?
if [ "$rc" -eq 2 ]; then ok "--pull without path exits 2"; else bad "pull no path rc=$rc"; fi

# 10. HuJSON reader and renderer units.
if pyh '
t = r"""{
  // line comment with "quotes" and /* not a block */
  "url": "http://x//y", /* block
  comment */ "a": [1, 2, 3,],
  "s": "has // and /* inside",
  "esc": "q\"uote // still string",
  "o": {"k": "v",},
}"""
j = m.parse_hujson(t)
assert j == {"url": "http://x//y", "a": [1, 2, 3], "s": "has // and /* inside",
             "esc": "q" + chr(34) + "uote // still string", "o": {"k": "v"}}, j
assert m.parse_hujson("[1, // c\n 2, ] ") == [1, 2]
' ; then ok "HuJSON reader: comments, strings with //, block comments, trailing commas"; else bad "HuJSON reader"; fi
if pyh '
src = """{"g": ["${A}", "x"], // "${B}" in a comment is ignored
  "h": ["y", "${A}",]}"""
out = m.render(src, {"A": ["p", "q"]})
assert out.count("\"p\", \"q\"") == 2 and "${A}" not in out.replace("// \"${B}\"", ""), out
assert "\"${B}\" in a comment" in out
try:
    m.render("[\"${Z}\"]", {})
    raise SystemExit("no error")
except m.Fail:
    pass
try:
    m.parse_hujson("{\"a\": \"unterminated}")
    raise SystemExit("no error")
except m.Fail:
    pass
' ; then ok "renderer expands whole elements, ignores comments, errors on empty"; else bad "renderer"; fi

exit "$fail"
