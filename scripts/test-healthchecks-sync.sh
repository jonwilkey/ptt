#!/usr/bin/env bash
# Test for healthchecks-sync.sh against a stateful fake Healthchecks.io API (a local HTTP server)
# and a fake sops on PATH; also checks checks.yaml against the operations.md table.
# Usage: scripts/test-healthchecks-sync.sh   (called by scripts/test-scripts.sh)
# Exit codes: 0 all passed, 1 a check failed.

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

KEY=fake-key-for-tests-only
export NO_PROXY=127.0.0.1 no_proxy=127.0.0.1
mkdir -p "$tmp/bin"
export PATH="$tmp/bin:$PATH"
export PTT_SOPS_FILE="$tmp/github.sops.yaml"
: >"$PTT_SOPS_FILE"
cat >"$tmp/bin/sops" <<SH
#!/bin/sh
[ -n "\${FAKE_NO_KEY:-}" ] && exit 1
printf '%s' '$KEY'
SH
chmod +x "$tmp/bin/sops"

cat >"$tmp/server.py" <<'PY'
import json, os, sys
from http.server import BaseHTTPRequestHandler, HTTPServer

state = json.load(open(sys.argv[1]))
LOG, PORTFILE = sys.argv[2], sys.argv[3]
KEY = os.environ["FAKE_HC_KEY"]
CHANNELS = ["c1", "c2"]


def view(c):
    c = dict(c)
    if state.get("readonly"):
        c["unique_key"] = "u-" + c.pop("uuid")
        c.pop("channels", None)
    return c


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def send(self, code, obj):
        raw = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def auth(self):
        if state.get("unauth") or self.headers.get("X-Api-Key") != KEY:
            self.send(401, {"error": "not authorized"})
            return False
        return True

    def do_GET(self):
        with open(LOG, "a") as f:
            f.write(f"GET {self.path}\n")
        if not self.auth():
            return
        if state.get("badbody"):
            raw = b"<html>maintenance</html>"
            self.send_response(200)
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)
            return
        if self.path == "/channels/" and state.get("readonly"):
            self.send(401, {"error": "not authorized"})
            return
        if self.path == "/checks/":
            self.send(200, {"checks": [view(c) for c in state["checks"]]})
        elif self.path == "/channels/":
            self.send(200, {"channels": [{"id": i, "name": i, "kind": "email"} for i in CHANNELS]})
        else:
            self.send(404, {})

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        with open(LOG, "a") as f:
            f.write(f"POST {self.path} {json.dumps(body, sort_keys=True)}\n")
        if not self.auth():
            return
        if state.get("fail_post"):
            self.send(400, {"error": "bad schedule " + "x" * 600})
            return
        if body.get("channels") == "*":
            body["channels"] = ",".join(CHANNELS)
        if self.path == "/checks/":
            c = {"uuid": f"u{len(state['checks'])}"}
            state["checks"].append(c)
            code = 201
        else:
            uuid = self.path.rsplit("/", 1)[1]
            c = next((x for x in state["checks"] if x["uuid"] == uuid), None)
            if c is None:
                self.send(404, {})
                return
            code = 200
        if "schedule" in body:
            c.pop("timeout", None)
        c.update(body)
        self.send(code, c)


srv = HTTPServer(("127.0.0.1", 0), H)
open(PORTFILE, "w").write(str(srv.server_port))
srv.serve_forever()
PY

# start_server '<state json>' : starts the fake and sets PTT_HC_API_URL; the log is $tmp/req.log.
start_server() {
  [ -n "$srv_pid" ] && kill "$srv_pid" 2>/dev/null
  printf '%s' "$1" >"$tmp/state.json"
  : >"$tmp/req.log"
  rm -f "$tmp/port"
  FAKE_HC_KEY=$KEY python3 -I "$tmp/server.py" "$tmp/state.json" "$tmp/req.log" "$tmp/port" &
  srv_pid=$!
  for _ in $(seq 1 50); do [ -s "$tmp/port" ] && break; sleep 0.1; done
  [ -s "$tmp/port" ] || { bad "fake server did not start"; exit 1; }
  PTT_HC_API_URL="http://127.0.0.1:$(cat "$tmp/port")"
  export PTT_HC_API_URL
}
writes() { grep -c '^POST' "$tmp/req.log"; }

sync() { "$here/healthchecks-sync.sh" "$@" >"$tmp/out" 2>&1; echo $?; }

# A project that matches checks.yaml, built from the file itself. $1 = tz override for ptt-security.
matching() {
  python3 -I - "$root/infra/healthchecks/checks.yaml" "${1:-}" <<'PY'
import json, sys, yaml
spec = yaml.safe_load(open(sys.argv[1]))
out = []
for i, c in enumerate(spec["checks"]):
    d = dict(c, name=c["slug"], uuid=f"u{i}", channels="c1,c2")
    if c["slug"] == "ptt-security" and sys.argv[2]:
        d["tz"] = sys.argv[2]
    out.append(d)
print(json.dumps({"checks": out}))
PY
}

# Empty project: report lists 7 CREATE and exits 1 with no writes.
start_server '{"checks": []}'
rc=$(sync)
n=$(grep -c '^CREATE ' "$tmp/out")
if [ "$rc" = 1 ] && [ "$n" = 7 ] && [ "$(writes)" = 0 ]; then ok "report on an empty project: 7 CREATE, exit 1, no writes"; else bad "empty report rc=$rc creates=$n"; fi

# --apply creates all seven with the full field set, and a second --apply writes nothing.
rc=$(sync --apply)
w=$(writes)
if [ "$rc" = 0 ] && [ "$w" = 7 ] && [ "$(grep -c '^POST /checks/ ' "$tmp/req.log")" = 7 ]; then ok "--apply creates the seven checks"; else bad "apply rc=$rc writes=$w"; fi
if grep -q 'POST /checks/ {"channels": "\*", "grace": 3600, "name": "ptt-snapshot", "schedule": "0 2 \* \* \*", "slug": "ptt-snapshot", "tz": "America/Los_Angeles"}' "$tmp/req.log" &&
  grep -q 'POST /checks/ {"channels": "\*", "grace": 300, "name": "ptt-uptime", "slug": "ptt-uptime", "timeout": 300}' "$tmp/req.log"; then
  ok "create bodies carry name, slug, timing, tz and channels *"
else bad "create bodies: $(head -2 "$tmp/req.log")"; fi
: >"$tmp/req.log"
rc=$(sync --apply)
if [ "$rc" = 0 ] && [ "$(writes)" = 0 ]; then ok "second --apply makes no writes"; else bad "second apply rc=$rc writes=$(writes)"; fi
rc=$(sync)
if [ "$rc" = 0 ] && ! grep -q -E '^(CREATE|UPDATE)' "$tmp/out"; then ok "report after apply is clean, exit 0"; else bad "report after apply rc=$rc"; fi

# Matching project: exit 0, no writes.
start_server "$(matching)"
rc=$(sync)
if [ "$rc" = 0 ] && [ "$(grep -c '^OK ' "$tmp/out")" -ge 18 ] && [ "$(writes)" = 0 ]; then ok "matching project: exit 0, no writes"; else bad "matching rc=$rc"; fi

# UTC drift: one UPDATE row for tz, then one write by uuid with the full set, then clean.
start_server "$(matching UTC)"
rc=$(sync)
if [ "$rc" = 1 ] && [ "$(grep -c '^UPDATE ' "$tmp/out")" = 1 ] && grep -q '^UPDATE ptt-security tz: UTC -> America/Los_Angeles' "$tmp/out"; then ok "UTC drift reports one UPDATE for tz"; else bad "drift rc=$rc: $(grep UPDATE "$tmp/out")"; fi
rc=$(sync --apply)
if [ "$rc" = 0 ] && [ "$(writes)" = 1 ] && grep -q '^POST /checks/u5 {.*"tz": "America/Los_Angeles"' "$tmp/req.log" && grep -q '"grace": 86400' "$tmp/req.log"; then ok "--apply updates the drifted check by uuid with the full field set"; else bad "drift apply rc=$rc: $(grep POST "$tmp/req.log")"; fi
: >"$tmp/req.log"
rc=$(sync --apply)
if [ "$rc" = 0 ] && [ "$(writes)" = 0 ]; then ok "no writes once the drift is fixed"; else bad "after drift fix rc=$rc"; fi

# Channels: a check missing an integration is an UPDATE; --only limits the scope; EXTRA is only reported.
start_server "$(matching | python3 -I -c '
import json, os, sys
d = json.load(sys.stdin)
d["checks"][0]["channels"] = "c1"
d["checks"].append({"uuid": "ux", "slug": "other", "name": "other", "timeout": 60, "grace": 60, "channels": ""})
print(json.dumps(d))')"
rc=$(sync)
if [ "$rc" = 1 ] && grep -q '^UPDATE ptt-uptime channels: 1 -> all 2' "$tmp/out" && grep -q '^EXTRA  other' "$tmp/out"; then ok "missing integration is an UPDATE; extra check is reported"; else bad "channels rc=$rc: $(grep -E 'UPDATE|EXTRA' "$tmp/out")"; fi
rc=$(sync --only ptt-fcm)
if [ "$rc" = 0 ] && ! grep -q 'EXTRA' "$tmp/out"; then ok "--only limits the report"; else bad "only rc=$rc"; fi
rc=$(sync --apply)
if [ "$rc" = 0 ] && [ "$(writes)" = 1 ] && grep -q '^POST /checks/u0 .*"channels": "\*"' "$tmp/req.log" && ! grep -q 'u[x]' "$tmp/req.log"; then ok "--apply assigns all integrations, never touches the extra check"; else bad "channels apply rc=$rc"; fi
rc=$(sync --only nope)
if [ "$rc" = 2 ]; then ok "unknown --only slug exits 2"; else bad "unknown slug rc=$rc"; fi

# Read-only key: report works (channels not visible), --apply refuses.
start_server "$(matching UTC | python3 -I -c '
import json, sys
d = json.load(sys.stdin)
d["readonly"] = True
print(json.dumps(d))')"
rc=$(sync)
if [ "$rc" = 1 ] && grep -q '^UPDATE ptt-security tz: UTC' "$tmp/out"; then ok "read-only key: report works"; else bad "readonly report rc=$rc"; fi
rc=$(sync --apply)
if [ "$rc" = 1 ] && grep -q 'read-write API key' "$tmp/out" && [ "$(writes)" = 0 ]; then ok "read-only key: --apply refuses with a clear message"; else bad "readonly apply rc=$rc: $(tail -1 "$tmp/out")"; fi

# Read-only key on an empty project: /channels/ gives 401, the message says the key may be read-only.
start_server '{"checks": [], "readonly": true}'
rc=$(sync)
if [ "$rc" = 1 ] && grep -q 'may be read-only' "$tmp/out"; then ok "empty project + read-only key: says the key may be read-only"; else bad "empty readonly rc=$rc: $(cat "$tmp/out")"; fi

# A renamed check is drift.
start_server "$(matching | python3 -I -c '
import json, sys
d = json.load(sys.stdin)
d["checks"][0]["name"] = "Old name"
print(json.dumps(d))')"
rc=$(sync)
if [ "$rc" = 1 ] && [ "$(grep -c '^UPDATE ' "$tmp/out")" = 1 ] && grep -q '^UPDATE ptt-uptime name: Old name -> ptt-uptime' "$tmp/out"; then ok "a renamed check is an UPDATE"; else bad "rename rc=$rc: $(grep UPDATE "$tmp/out")"; fi

# A 200 response that is not a JSON object fails cleanly.
start_server '{"checks": [], "badbody": true}'
rc=$(sync)
if [ "$rc" = 1 ] && grep -q 'not a JSON object' "$tmp/out" && ! grep -q Traceback "$tmp/out"; then ok "non-JSON 200 body fails with a clear message"; else bad "badbody rc=$rc: $(cat "$tmp/out")"; fi

# Errors: 401, a failed write (capped body, names the slug, stops), a missing key.
start_server '{"checks": [], "unauth": true}'
rc=$(sync)
if [ "$rc" = 1 ] && grep -q 'HTTP 401' "$tmp/out"; then ok "HTTP 401 gives a clear error"; else bad "401 rc=$rc: $(cat "$tmp/out")"; fi
start_server '{"checks": [], "fail_post": true}'
rc=$(sync --apply)
if [ "$rc" = 1 ] && grep -q 'ptt-uptime.*HTTP 400 .*bad schedule' "$tmp/out" && [ "$(writes)" = 1 ] && [ "$(wc -c <"$tmp/out")" -lt 1500 ]; then ok "failed write stops with slug, status and capped body"; else bad "failed write rc=$rc writes=$(writes): $(tail -2 "$tmp/out")"; fi
rc=$(FAKE_NO_KEY=1 sync)
if [ "$rc" = 1 ] && grep -q 'scripts/sops-prompt.sh HEALTHCHECKS_API_KEY' "$tmp/out"; then ok "missing key names sops-prompt.sh"; else bad "no key rc=$rc"; fi

# The key never shows in output or the fake's request log (it reaches the client via stdin).
start_server '{"checks": []}'
sync --apply >/dev/null
if grep -q "$KEY" "$tmp/out" "$tmp/req.log" "$tmp/state.json"; then bad "key leaked"; else ok "key never in output or request log"; fi

# checks.yaml and the operations.md table agree; a drifted copy is caught.
if python3 -I "$here/check-healthchecks-table.py" "$root/infra/healthchecks/checks.yaml" "$root/docs/operations.md" >"$tmp/out" 2>&1; then ok "checks.yaml matches the operations.md table"; else bad "table check: $(cat "$tmp/out")"; fi
sed 's/timeout: 300,/timeout: 600,/' "$root/infra/healthchecks/checks.yaml" >"$tmp/drift.yaml"
if python3 -I "$here/check-healthchecks-table.py" "$tmp/drift.yaml" "$root/docs/operations.md" >"$tmp/out" 2>&1; then bad "table check missed a drift"; else ok "table check catches a drifted checks.yaml"; fi

exit "$fail"
