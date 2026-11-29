#!/usr/bin/env bash
# Test for restore-drill.sh and restore-drill-rescue.sh against fake curl, ssh, sops and gh.
# Usage: scripts/test-restore-drill.sh   (called by scripts/test-scripts.sh)
# Exit codes: 0 all passed, 1 a check failed.

set -u
export PYTHONDONTWRITEBYTECODE=1

here=$(cd -- "$(dirname -- "$0")" && pwd -P)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }

# has LABEL PATTERN FILE / hasnt LABEL PATTERN FILE
has() { if grep -qE -- "$2" "$3"; then ok "$1"; else bad "$1 (no match for: $2)"; fi; }
hasnt() { if grep -qE -- "$2" "$3"; then bad "$1 (unexpected match: $2)"; else ok "$1"; fi; }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2', want '$3')"; fi; }

export FAKE_LOG="$tmp/calls.log" FAKE_ARGV="$tmp/argv.log" FAKE_STDIN="$tmp/stdin.log" FAKE_STATE="$tmp/fake.json"
mkdir -p "$tmp/bin" "$tmp/root/infra/secrets"
: >"$tmp/root/infra/secrets/github.sops.yaml"
printf 'region = "sea"\nplan = "vc2-1c-1gb"\nhostname = "ptt-prod"\n' >"$tmp/terraform.tfvars"
export PTT_REPO_ROOT="$tmp/root" PTT_SOPS_FILE="$tmp/root/infra/secrets/github.sops.yaml"
export PTT_PROD_TFVARS="$tmp/terraform.tfvars"
export PTT_VULTR_API_URL="https://vultr.example.test" PTT_TS_API_URL="https://ts.example.test"
export PTT_HC_API_URL="https://hc.example.test"
export PTT_DRILL_POLL=0 PTT_DRILL_SETTLE=0 PTT_DRILL_TIMEOUT=0 PTT_DRILL_RESTORE_TIMEOUT=30

VKEY="fake-vultr-key-0001"
TSEC="fake-ts-oauth-secret-0002"
AKEY="tskey-FAKE-authkey-0003"
HKEY="fake-hc-key-0004"

cat >"$tmp/bin/sops" <<SH
#!/bin/sh
echo "sops \$*" >>"\$FAKE_LOG"
case "\$*" in
  *VULTR_API_KEY*) printf '%s' "$VKEY" ;;
  *TAILSCALE_OAUTH_CLIENT_ID*) [ -n "\${FAKE_NO_TS:-}" ] || printf '%s' "fake-ts-client-id" ;;
  *TAILSCALE_OAUTH_SECRET*) [ -n "\${FAKE_NO_TS:-}" ] || printf '%s' "$TSEC" ;;
  *TOFU_RECORD_NAME*) printf '%s' "prod-host.example.org" ;;
  *HEALTHCHECKS_API_KEY*) printf '%s' "$HKEY" ;;
esac
SH
cat >"$tmp/bin/ssh" <<'SH'
#!/bin/sh
echo "ssh $*" >>"$FAKE_LOG"
if [ -n "${FAKE_SSH_HOSTKEY:-}" ]; then echo "Host key verification failed." >&2; exit 255; fi
case "$*" in
  *"tailscale status --self --json"*)
    printf '{"Self":{"HostName":"%s","Online":%s}}' "${FAKE_CK_HOST:-ptt-drill}" "${FAKE_CK_ONLINE:-true}" ;;
  *"ls -1 /etc/ssh/sshd_config.d"*) printf '%s\n' "10-other.conf" ${FAKE_CK_SSHD:+20-ptt-listen.conf} ;;
  *"ls -1A /opt/ptt/secrets"*) [ -z "${FAKE_CK_SECRETS:-}" ] || printf '%s\n' "fcm.json" ;;
  *"grep -E"*"/opt/ptt/.env"*)
    printf '%s\n' "PTTD_FCM_CREDENTIALS_FILE=${FAKE_CK_ENV_FCM:-}" "PTTD_HEALTHCHECKS_PING_KEY_FILE=${FAKE_CK_ENV_HC:-}" ;;
  *"systemctl is-enabled"*) if [ -n "${FAKE_CK_TIMER:-}" ]; then echo enabled; else echo disabled; exit 1; fi ;;
  *"docker ps"*)
    echo ptt-pttd-1
    [ -z "${FAKE_CK_CADDY:-}" ] || echo ptt-caddy-1
    if [ -f "$FAKE_LOG.up" ] && [ -n "${FAKE_CK_LATE_EXTRA:-}" ]; then echo ptt-other-1; fi ;;
  *"migrate status"*)
    printf '%s\n' "VERSION  STATE  APPLIED AT (UTC)  FILE" "40  applied  2026-01-01  0040_a.sql" "41  applied  2026-01-02  0041_b.sql"
    printf '%s\n' "${FAKE_CK_TOPVER:-42}  ${FAKE_CK_TOPSTATE:-applied}  2026-01-03  0042_c.sql" ;;
  *"docker network rm"*) : >"$FAKE_LOG.net" ;;
  *"up -d --no-deps pttd"*)
    if [ -n "${FAKE_CK_NETERR:-}" ] && [ ! -f "$FAKE_LOG.net" ]; then
      echo "Error response from daemon: endpoint with name ptt-pttd-1 already exists in network ptt_default" >&2; exit 1
    fi
    [ -z "${FAKE_CK_UPFAIL:-}" ] || exit 1
    : >"$FAKE_LOG.up" ;;
  *"logs --tail 50 pttd"*)
    if [ -z "${FAKE_CK_NOSTARTUP:-}" ]; then
      echo "level=INFO msg=\"FCM is not configured; pushes disabled\""
      echo "level=INFO msg=\"healthchecks ping key not set; no monitoring pings\""
    fi
    [ -z "${FAKE_CK_FCMOFF:-}" ] || echo "level=WARN msg=\"roster push failed\" err=\"FCM not configured\""
    [ -z "${FAKE_CK_LOGS:-}" ] || echo "$FAKE_CK_LOGS" ;;
  *"curl -fsS -m 5 http://169.254.169.254/v1/instance-v2-id"*)
    [ -z "${FAKE_CK_NOMETA:-}" ] || exit 7
    printf '%s' "${FAKE_CK_INSTID:-scratch-1}" ;;
  *"curl -fsS -m 10 127.0.0.1:9090/internal/status"*) [ -z "${FAKE_CK_NOSTATUS:-}" ] || exit 22 ;;
  *"admin devices --json"*)
    # last_seen_at changes on every call (a counter), as on a live server
    nseen=$(cat "$FAKE_LOG.seen" 2>/dev/null || echo 0); nseen=$((nseen + 1)); echo "$nseen" >"$FAKE_LOG.seen"
    # three devices; FAKE_CK_DEVDIFF adds one, FAKE_CK_DEVMISS drops id2,
    # FAKE_CK_DEVREV revokes id2 (set it for prepare only: production revoked it after the backup)
    r2=null; [ -z "${FAKE_CK_DEVREV:-}" ] || r2='"2099-01-01T00:00:00Z"'
    printf '[{"id":"id1","person":"p1","admin":true,"name":"secret-phone-1","is_test":false,"revoked_at":null,"last_seen_at":"2026-01-0%dT00:00:00Z","version":"v%d"}' "$((nseen % 9))" "$nseen"
    if [ -z "${FAKE_CK_DEVMISS:-}" ]; then
      printf ',{"id":"id2","person":"p2","admin":false,"name":"secret-phone-2","is_test":false,"revoked_at":%s,"last_seen_at":null,"version":"v%d"}' "$r2" "$nseen"
    fi
    printf ',{"id":"id3","person":"p2","admin":false,"name":"secret-tablet-3","is_test":false,"revoked_at":"2020-01-01T00:00:00Z","last_seen_at":null,"version":"v1"}'
    [ -z "${FAKE_CK_DEVDIFF:-}" ] || printf ',{"id":"id4","person":"p3","admin":false,"name":"secret-extra-4","is_test":false,"revoked_at":null,"last_seen_at":null,"version":"v1"}'
    printf ']\n' ;;
  *"admin status"*)
    [ -z "${FAKE_CK_UNHEALTHY:-}" ] || exit 1
    printf '{"db_ok":true,"schema_version":%s}' "${FAKE_CK_SCHEMA:-42}" ;;
  *"ls -1 /data/snapshots"*)
    nt=$(date -u -d "now - $((3 + ${FAKE_CK_GAP:-2})) hours" +%Y%m%dT%H%M%S)
    printf '%s\n' "snap-a" "snap-b" "nightly-20200101T000000.000Z-v41.db" "nightly-${nt}.123Z-v42.db" ;;
esac
SH
cat >"$tmp/bin/gh" <<'SH'
#!/bin/sh
echo "gh $*" >>"$FAKE_LOG"
case "$1 $2" in
  "repo view") echo "owner/repo" ;;
esac
SH
cat >"$tmp/bin/curl" <<'PY'
#!/usr/bin/env python3
import datetime, json, os, re, sys

argv = sys.argv[1:]
with open(os.environ["FAKE_ARGV"], "a") as f:
    f.write("curl " + " ".join(argv) + "\n")
method, url = "GET", argv[-1]
for i, a in enumerate(argv):
    if a == "-X":
        method = argv[i + 1]
cfg = sys.stdin.read() if "-K" in argv else ""
with open(os.environ["FAKE_STDIN"], "a") as f:
    f.write(cfg)
headers, data = [], None
for ln in cfg.splitlines():
    if ln.startswith("header = "):
        headers.append(json.loads(ln[9:]))
    elif ln.startswith("data = "):
        data = json.loads(ln[7:])
m = re.match(r"https?://([^/]+)(/[^?]*)(\?.*)?$", url)
host, path = m.group(1), m.group(2)
env = os.environ.get
sp = env("FAKE_STATE")
try:
    S = json.load(open(sp))
except OSError:
    S = {"inst": {}, "fw": {}, "devs": [], "keys": []}
if env("FAKE_SEED_SCRATCH") and "scratch-1" not in S["inst"]:
    S["inst"]["scratch-1"] = {"label": env("FAKE_SCRATCH_LABEL", "ptt-drill"), "iso": "ready"}


def out(code, obj=None):
    json.dump(S, open(sp, "w"))
    sys.stdout.write((json.dumps(obj) if obj is not None else "") + "\n" + str(code))
    sys.exit(0)


def log(extra=""):
    with open(os.environ["FAKE_LOG"], "a") as f:
        f.write("%s %s %s%s\n" % (method, host, path, extra))


def inst_obj(i):
    I = S["inst"][i]
    ss = "ok"
    if I.get("lock", 0) > 0:  # a restore is running: status stays active, server_status is locked
        ss = "locked"
        I["lock"] -= 1
    return {"id": i, "label": I["label"], "status": "active", "power_status": "running",
            "server_status": ss, "main_ip": "203.0.113.9", "region": "sea", "plan": "vc2-1c-1gb"}


body = json.loads(data) if data and data.startswith("{") else {}
if host == "vultr.example.test":
    log(" " + data if data else "")
    if "Authorization: Bearer %s" % os.environ["FAKE_VKEY"] not in headers:
        out(401)
    nprod = int(env("FAKE_PROD_COUNT", "1"))
    prods = ["prod-%d" % (k + 1) for k in range(nprod)]
    if method == "GET" and path == "/v2/instances":
        plist = [{"id": p, "label": "ptt-prod", "region": "sea", "plan": "vc2-1c-1gb"} for p in prods]
        slist = [inst_obj(i) for i in S["inst"]]
        if env("FAKE_PAGES"):  # production on page 1, the scratch instance on page 2
            if "cursor=c2" in (m.group(3) or ""):
                out(200, {"instances": slist, "meta": {"links": {"next": ""}}})
            out(200, {"instances": plist, "meta": {"links": {"next": "c2"}}})
        out(200, {"instances": plist + slist, "meta": {"links": {"next": ""}}})
    if method == "GET" and path == "/v2/backups":
        if env("FAKE_NO_BACKUP"):
            out(200, {"backups": []})
        now = datetime.datetime.now(datetime.timezone.utc)
        age = float(env("FAKE_BACKUP_AGE", "3"))
        f = "%Y-%m-%dT%H:%M:%S+00:00"
        def bk(i, h, src="prod-1", stt="complete"):
            return {"id": i, "source": src, "status": stt, "date_created": (now - datetime.timedelta(hours=h)).strftime(f)}
        # bk-other (another instance) and bk-pending are newer than bk-new and must never be picked
        out(200, {"backups": [bk("bk-old", age + 24), bk("bk-new", age),
                              bk("bk-other", age - 1, src="someone-else"), bk("bk-pending", age - 2, stt="pending")]})
    if method == "GET" and path == "/v2/os":
        out(200, {"os": [{"id": 1, "name": "Debian 11 x64 (bullseye)"}, {"id": 2, "name": "Debian 12 x64 (bookworm)"},
                         {"id": 3, "name": "Ubuntu 22.04 x64"}]})
    if method == "GET" and path == "/v2/iso-public":
        out(200, {"public_isos": [{"id": "iso-sr", "name": "SystemRescue 11", "description": ""},
                                  {"id": "iso-x", "name": "Other", "description": ""}]})
    if method == "POST" and path == "/v2/firewalls":
        S["fw"]["fw-1"] = {"description": body.get("description")}
        out(201, {"firewall_group": {"id": "fw-1", "description": body.get("description")}})
    mm = re.match(r"^/v2/firewalls/([^/]+)$", path)
    if mm:
        if mm.group(1) not in S["fw"]:
            out(404)
        if method == "GET":
            out(200, {"firewall_group": {"id": mm.group(1), "description": S["fw"][mm.group(1)]["description"]}})
        if env("FAKE_FW_DELETE_FAIL"):
            out(400, {"error": "firewall group still in use"})
        del S["fw"][mm.group(1)]
        out(204)
    if method == "POST" and path == "/v2/instances":
        if env("FAKE_CREATE_PROD_ID"):  # a broken API answering the create with production's id
            out(202, {"instance": {"id": "prod-1"}})
        # FAKE_CREATE_LABEL: the created instance comes back labelled something else (e.g. ptt-prod)
        S["inst"]["scratch-1"] = {"label": env("FAKE_CREATE_LABEL", body.get("label")), "iso": "ready"}
        out(202, {"instance": {"id": "scratch-1"}})
    mm = re.match(r"^/v2/instances/([^/]+)(/.*)?$", path)
    if mm:
        iid, sub = mm.group(1), mm.group(2) or ""
        if iid in prods and method == "GET" and sub == "":
            out(200, {"instance": {"id": iid, "label": "ptt-prod", "status": "active", "power_status": "running",
                                   "server_status": env("FAKE_PROD_SS", "ok")}})
        if iid not in S["inst"]:
            out(404)
        I = S["inst"][iid]
        if method == "GET" and sub == "":
            out(200, {"instance": inst_obj(iid)})
        if method == "DELETE" and sub == "":
            del S["inst"][iid]
            out(204)
        if method == "GET" and sub == "/iso":
            if I.get("dropin", 0) > 0:  # FAKE_DROP_MID: the ISO falls off a few polls into the restore
                I["dropin"] -= 1
                if I["dropin"] == 0:
                    I["iso"] = "ready"
            if I.get("blind"):  # FAKE_ISO_BLIND: after the restore the ISO state cannot be read
                out(500)
            out(200, {"iso_status": {"state": I["iso"]}})
        if method == "POST" and sub == "/iso/attach":
            I["iso"] = "isomounting" if env("FAKE_ISO_NEVER") else "isomounted"
            out(202)
        if method == "POST" and sub == "/iso/detach":
            I["iso"] = "ready"
            out(202)
        if method == "POST" and sub == "/restore":
            if I["iso"] != "isomounted":
                out(409)
            if env("FAKE_DETACH_ON_RESTORE"):
                I["iso"] = "ready"
            if env("FAKE_DROP_MID"):
                I["dropin"] = 3
            if env("FAKE_ISO_BLIND"):
                I["blind"] = True
            I["lock"] = int(env("FAKE_LOCK_POLLS", "2"))
            out(202)
        if method == "POST" and sub in ("/reboot", "/halt"):
            out(204)
    out(404)
if host == "ts.example.test":
    log()
    if method == "POST" and path == "/api/v2/oauth/token":
        out(200, {"access_token": "fake-ts-token-0005"})
    if "Authorization: Bearer fake-ts-token-0005" not in headers:
        out(401)
    if method == "POST" and path == "/api/v2/tailnet/-/keys":
        if env("FAKE_TS_403"):
            out(403, {"message": "forbidden"})
        out(200, {"id": "k1", "key": os.environ["FAKE_AKEY"]})
    if method == "GET" and path == "/api/v2/tailnet/-/devices":
        d = [{"id": "d-prod", "hostname": "ptt-prod", "name": "ptt-prod.tail.example.ts.net", "connectedToControl": True},
             {"id": "d-x", "hostname": "someone-phone", "name": "someone-phone.tail.example.ts.net", "connectedToControl": True}]
        if env("FAKE_DRILL_DEVICE"):
            d.append({"id": "d-drill", "hostname": "ptt-drill", "name": "ptt-drill.tail.example.ts.net", "connectedToControl": True})
        if env("FAKE_SECOND_PROD"):
            d.append({"id": "d-prod2", "hostname": "ptt-prod-1", "name": "ptt-prod-1.tail.example.ts.net", "connectedToControl": True})
        out(200, {"devices": d})
    if method == "GET" and path == "/api/v2/device/d-prod":
        if env("FAKE_PROD_DEV") == "403":
            out(403, {"message": "forbidden"})
        if env("FAKE_PROD_DEV") == "noconn":  # 200 but no clientConnectivity block
            out(200, {"id": "d-prod"})
        eps = env("FAKE_PROD_EPS", "198.51.100.7:41641,198.51.100.8:41641").split(",")
        out(200, {"id": "d-prod", "clientConnectivity": {"endpoints": eps}})
    if method == "GET" and path == "/api/v2/device/d-drill":
        eps = env("FAKE_DRILL_EPS", "203.0.113.9:41641,100.64.0.9:41641").split(",")
        out(200, {"id": "d-drill", "clientConnectivity": {"endpoints": eps}})
    if method == "DELETE" and path.startswith("/api/v2/tailnet/-/keys/") and env("FAKE_KEY_REVOKE_403"):
        out(403, {"message": "forbidden"})
    if method == "DELETE" and (path.startswith("/api/v2/device/") or path.startswith("/api/v2/tailnet/-/keys/")):
        out(200)
    out(404)
if host == "hc.example.test":
    log()
    if "X-Api-Key: %s" % os.environ["FAKE_HKEY"] not in headers:
        out(401)
    if path == "/api/v3/checks/":
        out(200, {"checks": [{"name": "ptt-uptime", "status": "up"}, {"name": "ptt-backup", "status": env("FAKE_HC_STATUS", "up")}]})
if host == "prod-host.example.org":
    log()
    out(int(env("FAKE_HEALTHZ", "200")))
out(404)
PY
chmod +x "$tmp/bin/sops" "$tmp/bin/ssh" "$tmp/bin/gh" "$tmp/bin/curl"
export FAKE_VKEY="$VKEY" FAKE_AKEY="$AKEY" FAKE_HKEY="$HKEY"
export PATH="$tmp/bin:$PATH"

st="$tmp/state.json"
base="$tmp/base-state.json"
out="$tmp/out.txt"
rc=0

# newcase: fresh fake world and logs, no state file, no scenario env.
newcase() {
  rm -f "$FAKE_LOG" "$FAKE_ARGV" "$FAKE_STDIN" "$FAKE_STATE" "$st" "$FAKE_LOG.seen"
  : >"$FAKE_LOG"; : >"$FAKE_ARGV"; : >"$FAKE_STDIN"
  unset FAKE_NO_TS FAKE_PROD_COUNT FAKE_NO_BACKUP FAKE_BACKUP_AGE FAKE_TS_403 FAKE_ISO_NEVER FAKE_DETACH_ON_RESTORE
  unset FAKE_SECOND_PROD FAKE_DRILL_DEVICE FAKE_SEED_SCRATCH FAKE_SCRATCH_LABEL FAKE_HC_STATUS FAKE_HEALTHZ
  unset FAKE_PAGES FAKE_FW_DELETE_FAIL FAKE_PROD_SS FAKE_DROP_MID FAKE_LOCK_POLLS FAKE_PROD_EPS FAKE_KEY_REVOKE_403
  unset FAKE_CREATE_PROD_ID FAKE_CREATE_LABEL FAKE_ISO_BLIND FAKE_PROD_DEV
}
# drill ARGS...: run restore-drill.sh with the case state file; stdin is empty unless piped.
drill() { "$here/restore-drill.sh" "$@" --state "$st" >"$out" 2>&1 </dev/null; rc=$?; }
# setscratch ID: point the state file's scratch id at ID (and fw-1).
setscratch() {
  python3 -I -c '
import json, sys
p, i = sys.argv[1], sys.argv[2]
d = json.load(open(p))
d["scratch"] = {"id": i, "fw_id": "fw-1", "iso_id": "iso-sr"}
json.dump(d, open(p, "w"))' "$st" "$1"
}
writes() { grep -E '^(POST|DELETE) ' "$FAKE_LOG"; }

# ---------------------------------------------------------------- prepare
newcase
drill prepare
eq "prepare happy: exit 0" "$rc" "0"
has "prepare happy: backup row" '^OK +backup +newest bk-new' "$out"
has "prepare happy: auth key created" '^OK +authkey +created' "$out"
perm=$(stat -c %a "$st" 2>/dev/null)
eq "prepare happy: state file mode 600" "$perm" "600"
has "prepare happy: state holds backup id and prod id" '"bk-new"' "$st"
has "prepare happy: state holds device count" '"device_count": 3' "$st"
hasnt "prepare happy: no device names stored" 'secret-phone|secret-tablet' "$st"
hasnt "prepare happy: no device names in output" 'secret-phone|secret-tablet' "$out"
hasnt "prepare happy: auth key not printed" "$AKEY" "$out"
has "prepare happy: auth key kept in state" "$AKEY" "$st"
hasnt "prepare happy: no Vultr write calls" '^(POST|DELETE) vultr' "$FAKE_LOG"
cp "$st" "$base"

newcase
export FAKE_NO_BACKUP=1
drill prepare
eq "prepare FAIL without a backup: exit 1" "$rc" "1"
has "prepare FAIL without a backup: row" '^FAIL +backup' "$out"

newcase
export FAKE_PROD_COUNT=2
drill prepare
eq "prepare FAIL on two labelled instances: exit 1" "$rc" "1"
has "prepare FAIL on two labelled instances: row" '^FAIL +instance +2 instances' "$out"

newcase
export FAKE_BACKUP_AGE=30
drill prepare
eq "prepare old backup: still exit 0" "$rc" "0"
has "prepare old backup: WARN row" '^WARN +backup .*over 25 h' "$out"

newcase
export FAKE_TS_403=1
drill prepare
eq "prepare Tailscale 403: exit 0" "$rc" "0"
has "prepare Tailscale 403: TODO row" '^TODO +authkey .*403' "$out"

newcase
export FAKE_NO_TS=1
drill prepare
eq "prepare without OAuth secrets: exit 0" "$rc" "0"
has "prepare without OAuth secrets: TODO row" '^TODO +authkey' "$out"

# ---------------------------------------------------------------- up
newcase
cp "$base" "$st"
drill up
eq "up happy: exit 0" "$rc" "0"
w=$(writes | awk '{print $1" "$3}' | tr '\n' ',')
eq "up happy: write order firewall, instance, iso, restore, nothing else" "$w" \
  "POST /v2/firewalls,POST /v2/instances,POST /v2/instances/scratch-1/iso/attach,POST /v2/instances/scratch-1/restore,"
iso_line=$(grep -n 'GET vultr.example.test /v2/instances/scratch-1/iso$' "$FAKE_LOG" | head -1 | cut -d: -f1)
res_line=$(grep -n 'POST vultr.example.test /v2/instances/scratch-1/restore' "$FAKE_LOG" | cut -d: -f1)
if [ -n "$iso_line" ] && [ -n "$res_line" ] && [ "$iso_line" -lt "$res_line" ]; then ok "up happy: ISO status read before the restore"; else bad "up happy: ISO status read before the restore"; fi
has "up happy: restore body names the backup" 'restore \{"backup_id": "bk-new"\}' "$FAKE_LOG"
hasnt "up happy: nothing writes to production" 'prod-1/(restore|iso|reboot)|(DELETE|POST) vultr.example.test /v2/instances/prod' "$FAKE_LOG"
hasnt "up happy: restore body never names production" 'restore \{[^}]*prod-' "$FAKE_LOG"
has "up happy: create body uses the drill label" '"label": "ptt-drill"' "$FAKE_LOG"
has "up happy: create body picks Debian 12" '"os_id": 2' "$FAKE_LOG"
has "up happy: next step printed" '^TODO +next' "$out"
has "up happy: state records the scratch id" '"scratch-1"' "$st"

newcase
cp "$base" "$st"
export FAKE_ISO_NEVER=1
drill up
eq "up ISO never mounts: exit 1" "$rc" "1"
has "up ISO never mounts: FAIL row" '^FAIL +iso .*NOT restoring' "$out"
hasnt "up ISO never mounts: no restore call" '/restore' "$FAKE_LOG"

newcase
cp "$base" "$st"
export FAKE_DETACH_ON_RESTORE=1
drill up
eq "up ISO detached by restore: exit 1" "$rc" "1"
has "up ISO detached by restore: FAIL row" '^FAIL +iso' "$out"
has "up ISO detached by restore: halted" 'POST vultr.example.test /v2/instances/scratch-1/halt' "$FAKE_LOG"
n=$(grep -c 'POST vultr.example.test /v2/instances/scratch-1/iso/attach' "$FAKE_LOG")
eq "up ISO detached by restore: no re-attach" "$n" "1"
hasnt "up ISO detached by restore: no reboot" '/reboot' "$FAKE_LOG"

newcase
cp "$base" "$st"
export FAKE_LOCK_POLLS=4
drill up
eq "up waits through a locked restore: exit 0" "$rc" "0"
has "up waits through a locked restore: attach after ok" 'iso/attach' "$FAKE_LOG"
hasnt "up waits through a locked restore: no halt" '/halt' "$FAKE_LOG"
# the instance was polled at least once per locked poll after the restore call
n=$(sed -n '/scratch-1\/restore/,$p' "$FAKE_LOG" | grep -c 'GET vultr.example.test /v2/instances/scratch-1$')
if [ "$n" -ge 4 ]; then ok "up waits through a locked restore: instance polled >= lock polls ($n)"; else bad "up waits through a locked restore: instance polled $n times after /restore, want >= 4"; fi

newcase
cp "$base" "$st"
export FAKE_LOCK_POLLS=0
drill up
eq "up restore never left ok: exit 0" "$rc" "0"
has "up restore never left ok: WARN row" '^WARN +restore .*never left ok' "$out"

newcase
cp "$base" "$st"
export FAKE_DROP_MID=1
drill up
eq "up ISO drops mid-restore: exit 1" "$rc" "1"
has "up ISO drops mid-restore: FAIL row" '^FAIL +iso' "$out"
has "up ISO drops mid-restore: halted" '/scratch-1/halt' "$FAKE_LOG"
n=$(sed -n '/scratch-1\/restore/,/scratch-1\/halt/p' "$FAKE_LOG" | grep -c '/scratch-1/iso$')
if [ "$n" -gt 1 ]; then ok "up ISO drops mid-restore: >1 ISO poll before the halt ($n)"; else bad "up ISO drops mid-restore: $n ISO polls before the halt"; fi
has "up ISO drops mid-restore: recovery shown" "ptt-uptime is green" "$out"

# N2: a blind ISO (HTTP 500 after the restore) warns after 3 polls
newcase
cp "$base" "$st"
export FAKE_ISO_BLIND=1 FAKE_LOCK_POLLS=5
drill up
has "up blind ISO: WARN row" '^WARN +iso .*cannot see ISO state' "$out"
n=$(grep -cE "^WARN +iso" "$out")
eq "up blind ISO: warned once" "$n" "1"

newcase
cp "$base" "$st"
export FAKE_SEED_SCRATCH=1
setscratch scratch-1
drill up
eq "up refuses with an existing scratch instance: exit 1" "$rc" "1"
has "up refuses with an existing scratch instance: row" '^FAIL +up .*earlier or partial' "$out"
w=$(writes | wc -l)
eq "up refuses with an existing scratch instance: no writes" "$w" "0"

newcase
cp "$base" "$st"
export FAKE_SEED_SCRATCH=1 FAKE_SCRATCH_LABEL=ptt-prod
setscratch scratch-1
drill up
eq "up refuses when the recorded instance has another label: exit 1" "$rc" "1"
has "up refuses when the recorded instance has another label: guard row" '^FAIL +up ' "$out"
w=$(writes | wc -l)
eq "up refuses when the recorded instance has another label: no writes" "$w" "0"

newcase
cp "$base" "$st"
setscratch prod-1
drill up
eq "up refuses state naming production: exit 1" "$rc" "1"
has "up refuses state naming production: guard row" '^FAIL +up ' "$out"
w=$(writes | wc -l)
eq "up refuses state naming production: no writes" "$w" "0"

newcase
drill up
eq "up without prepare: exit 1" "$rc" "1"
has "up without prepare: state row" '^FAIL +state' "$out"

# ---------------------------------------------------------------- boot / down guards
for guardcase in label prodid; do
  newcase
  cp "$base" "$st"
  if [ "$guardcase" = label ]; then
    export FAKE_SEED_SCRATCH=1 FAKE_SCRATCH_LABEL=ptt-prod
    setscratch scratch-1
  else
    setscratch prod-1
  fi
  echo "boot ptt-drill" | "$here/restore-drill.sh" boot --state "$st" >"$out" 2>&1
  rc=$?
  eq "boot refuses ($guardcase): exit 1" "$rc" "1"
  has "boot refuses ($guardcase): guard row" '^FAIL +guard' "$out"
  w=$(writes | wc -l)
  eq "boot refuses ($guardcase): no writes" "$w" "0"
  drill down --yes
  eq "down refuses ($guardcase): exit 1" "$rc" "1"
  has "down refuses ($guardcase): guard row" '^FAIL +guard' "$out"
  w=$(writes | wc -l)
  eq "down refuses ($guardcase): no writes" "$w" "0"
done

# boot happy path and wrong phrase
newcase
cp "$base" "$st"
drill up
echo "nope" | "$here/restore-drill.sh" boot --state "$st" >"$out" 2>&1
eq "boot wrong phrase: exit 1" "$?" "1"
hasnt "boot wrong phrase: no detach" 'iso/detach' "$FAKE_LOG"
echo "boot ptt-drill" | "$here/restore-drill.sh" boot --state "$st" >"$out" 2>&1
eq "boot typed phrase: exit 0" "$?" "0"
has "boot typed phrase: detaches the ISO" 'POST vultr.example.test /v2/instances/scratch-1/iso/detach' "$FAKE_LOG"
hasnt "boot typed phrase: no extra reboot" '/reboot' "$FAKE_LOG"

# ---------------------------------------------------------------- down
newcase
cp "$base" "$st"
drill up
export FAKE_DRILL_DEVICE=1
echo "no" | "$here/restore-drill.sh" down --state "$st" >"$out" 2>&1
eq "down wrong phrase: exit 1" "$?" "1"
hasnt "down wrong phrase: nothing deleted" '^DELETE' "$FAKE_LOG"
echo "destroy ptt-drill" | "$here/restore-drill.sh" down --state "$st" >"$out" 2>&1
eq "down typed phrase: exit 0" "$?" "0"
has "down: instance deleted" 'DELETE vultr.example.test /v2/instances/scratch-1$' "$FAKE_LOG"
has "down: firewall group deleted" 'DELETE vultr.example.test /v2/firewalls/fw-1$' "$FAKE_LOG"
has "down: Tailscale device deleted" 'DELETE ts.example.test /api/v2/device/d-drill$' "$FAKE_LOG"
has "down: auth key deleted" 'DELETE ts.example.test /api/v2/tailnet/-/keys/k1$' "$FAKE_LOG"
hasnt "down: production never written" 'DELETE vultr.example.test /v2/(instances|firewalls)/(prod|fw-2)' "$FAKE_LOG"
has "down: production Vultr check" '^OK +prod +Vultr instance prod-1 status active' "$out"
has "down: production Tailscale check" '^OK +prod +Tailscale ptt-prod online' "$out"
has "down: production healthz check" '^OK +prod +healthz HTTP 200' "$out"
has "down: Healthchecks check" '^OK +prod +Healthchecks: 2 checks read' "$out"
has "down: elapsed time row" '^OK +elapsed' "$out"
has "down: root password TODO" '^TODO +password' "$out"
hasnt "down: auth key value blanked in state" "$AKEY" "$st"

newcase
cp "$base" "$st"
drill up
export FAKE_HC_STATUS=down FAKE_HEALTHZ=502
drill down --yes
eq "down --yes with production unhealthy: exit 1" "$rc" "1"
has "down: healthz failure reported" '^FAIL +prod +healthz HTTP 502' "$out"
has "down: Healthchecks failure reported" '^FAIL +prod +Healthchecks ptt-backup: down' "$out"
has "down --yes: still deletes the drill instance" 'DELETE vultr.example.test /v2/instances/scratch-1$' "$FAKE_LOG"

newcase
cp "$base" "$st"
drill up
export FAKE_NO_TS=1
drill down --yes
eq "down without OAuth: exit 0" "$rc" "0"
has "down without OAuth: TODO row" '^TODO +tailscale' "$out"

# ---------------------------------------------------------------- status
newcase
cp "$base" "$st"
drill up
export FAKE_DRILL_DEVICE=1
drill status
eq "status healthy: exit 0" "$rc" "0"
has "status healthy: identity row" '^OK +identity +no second ptt-prod' "$out"
hasnt "status: GETs only" '^(POST|DELETE|PUT) ' <(grep -v 'oauth/token' "$FAKE_LOG" | sed -n '/ts.example.test/,$p')
export FAKE_SECOND_PROD=1
drill status
eq "status with a second ptt-prod: exit 1" "$rc" "1"
has "status with a second ptt-prod: loud FAIL" '^FAIL +identity +a SECOND ptt-prod' "$out"

# ---------------------------------------------------------------- rescue
repo="$tmp/repo"
mkdir -p "$repo/scripts"
cp "$here/restore-drill-rescue.sh" "$repo/scripts/"
git -C "$repo" init -q -b main
git -C "$repo" add scripts
git -C "$repo" -c user.name=test -c user.email=test@example.com commit -q -m init
git -C "$repo" update-ref refs/remotes/origin/main HEAD
commit=$(git -C "$repo" rev-parse HEAD)
want=$(sha256sum "$here/restore-drill-rescue.sh" | cut -d' ' -f1)
newcase
printf '{"ts_key": {"id": "k1", "value": "%s"}}' "$AKEY" >"$st"
PTT_REPO_ROOT="$repo" drill rescue
eq "rescue: exit 0" "$rc" "0"
has "rescue: URL names the pushed commit" "raw.githubusercontent.com/owner/repo/$commit/scripts/restore-drill-rescue.sh" "$out"
has "rescue: sha256 matches the file" "echo \"$want  /tmp/r.sh\" \\| sha256sum -c" "$out"
has "rescue: passes the auth key" "sh /tmp/r.sh --auth-key $AKEY" "$out"
lines=$(sed -n '/^--- paste/,/^--- end/p' "$out" | sed '1d;$d' | grep -c .)
eq "rescue: paste block is one line" "$lines" "1"
len=$(sed -n '/^--- paste/,/^--- end/p' "$out" | sed '1d;$d' | head -1 | wc -c)
if [ "$len" -lt 400 ]; then ok "rescue: command is short ($len chars)"; else bad "rescue: command is short ($len chars)"; fi
PTT_REPO_ROOT="$repo" drill rescue --full
eq "rescue --full: exit 0" "$rc" "0"
has "rescue --full: contains the script" 'sed -i -e' "$out"
printf '{}' >"$st"
PTT_REPO_ROOT="$repo" drill rescue
has "rescue without a key: TODO row" '^TODO +rescue +no auth key' "$out"
echo "# local edit" >>"$repo/scripts/restore-drill-rescue.sh"
PTT_REPO_ROOT="$repo" drill rescue
eq "rescue with a locally edited script: exit 1" "$rc" "1"
has "rescue with a locally edited script: row" '^FAIL +rescue .*differs' "$out"

# ---------------------------------------------------------------- rescue script on a fake disk
disk="$tmp/disk"
mkdisk() {
  rm -rf "$disk"
  mkdir -p "$disk/opt/ptt/secrets" "$disk/var/lib/tailscale" "$disk/etc/ssh/sshd_config.d" \
    "$disk/etc/systemd/system/timers.target.wants" "$disk/var/lib/docker/containers/abc123"
  printf 'PTTD_FCM_CREDENTIALS_FILE=/run/secrets/fcm\nPTTD_HEALTHCHECKS_PING_KEY_FILE=/run/secrets/hc\nPTTD_OTHER=keep\n' >"$disk/opt/ptt/.env"
  echo secret >"$disk/opt/ptt/secrets/fcm.json"
  echo state >"$disk/var/lib/tailscale/tailscaled.state"
  echo listen >"$disk/etc/ssh/sshd_config.d/20-ptt-listen.conf"
  ln -s /etc/systemd/system/ptt-snapshot.timer "$disk/etc/systemd/system/timers.target.wants/ptt-snapshot.timer"
  echo cfg >"$disk/var/lib/docker/containers/abc123/config.v2.json"
}
mkdisk
sh "$here/restore-drill-rescue.sh" --auth-key "$AKEY" --root "$disk" >"$out" 2>&1
eq "rescue script: exit 0" "$?" "0"
if [ ! -e "$disk/var/lib/tailscale" ]; then ok "rescue script: tailscale state removed"; else bad "rescue script: tailscale state removed"; fi
if [ ! -e "$disk/etc/ssh/sshd_config.d/20-ptt-listen.conf" ]; then ok "rescue script: sshd drop-in removed"; else bad "rescue script: sshd drop-in removed"; fi
n=$(find "$disk/opt/ptt/secrets" -mindepth 1 | wc -l)
eq "rescue script: secrets emptied" "$n" "0"
has "rescue script: .env secret lines blanked" '^PTTD_FCM_CREDENTIALS_FILE=$' "$disk/opt/ptt/.env"
has "rescue script: .env HC line blanked" '^PTTD_HEALTHCHECKS_PING_KEY_FILE=$' "$disk/opt/ptt/.env"
has "rescue script: other .env lines kept" '^PTTD_OTHER=keep$' "$disk/opt/ptt/.env"
if [ ! -e "$disk/etc/systemd/system/timers.target.wants/ptt-snapshot.timer" ] && [ ! -L "$disk/etc/systemd/system/timers.target.wants/ptt-snapshot.timer" ]; then ok "rescue script: snapshot timer link removed"; else bad "rescue script: snapshot timer link removed"; fi
if [ -f "$disk/var/lib/docker/containers.parked/abc123/config.v2.json" ] && [ ! -e "$disk/var/lib/docker/containers" ]; then ok "rescue script: docker containers parked"; else bad "rescue script: docker containers parked"; fi
has "rescue script: verified line" 'verified: identity and secrets are gone' "$out"
eq "rescue script: key file content" "$(cat "$disk/root/.ptt-drill-authkey")" "$AKEY"
eq "rescue script: key file mode" "$(stat -c %a "$disk/root/.ptt-drill-authkey")" "600"
has "rescue script: unit joins as ptt-drill" '--hostname=ptt-drill' "$disk/etc/systemd/system/ptt-drill-join.service"
if [ -L "$disk/etc/systemd/system/multi-user.target.wants/ptt-drill-join.service" ]; then ok "rescue script: unit enabled"; else bad "rescue script: unit enabled"; fi
hasnt "rescue script: key not echoed" "$AKEY" "$out"
# idempotent: run again after production-like leftovers reappear (a second parked container)
mkdir -p "$disk/var/lib/docker/containers/def456"
sh "$here/restore-drill-rescue.sh" --auth-key "$AKEY" --root "$disk" >"$out" 2>&1
eq "rescue script twice: exit 0" "$?" "0"
if [ -d "$disk/var/lib/docker/containers.parked/def456" ] && [ -d "$disk/var/lib/docker/containers.parked/abc123" ]; then ok "rescue script twice: containers merged into the parked dir"; else bad "rescue script twice: containers merged into the parked dir"; fi
sh "$here/restore-drill-rescue.sh" --root "$disk" >"$out" 2>&1
eq "rescue script without a key: exit 0" "$?" "0"
has "rescue script without a key: says step 4 is manual" 'step 4 \(tailscale up\) is manual' "$out"
sh "$here/restore-drill-rescue.sh" --root "$tmp/nonexistent" >"$out" 2>&1
eq "rescue script on a non-ptt tree: exit 1" "$?" "1"
sh "$here/restore-drill-rescue.sh" --bogus >"$out" 2>&1
eq "rescue script bad option: exit 2" "$?" "2"

# ---------------------------------------------------------------- usage, secrets hygiene
"$here/restore-drill.sh" bogus >"$out" 2>&1
eq "bad subcommand: exit 2" "$?" "2"
"$here/restore-drill.sh" --help >"$out" 2>&1
eq "--help: exit 0" "$?" "0"
has "--help documents the Tailscale scopes" 'auth_keys' "$out"

# ---------------------------------------------------------------- review-fix cases
# N1: only complete backups of production are candidates (the fake holds newer decoys)
hasnt "N1 backup filter: decoys never recorded" 'bk-other|bk-pending' "$base"

# N11: the instance list is paged, production on page 1 and the scratch instance on page 2
newcase
export FAKE_PAGES=1
drill prepare
eq "paged list prepare: exit 0" "$rc" "0"
drill up
eq "paged list up: exit 0" "$rc" "0"
n=$(grep -c 'GET vultr.example.test /v2/instances$' "$FAKE_LOG")
if [ "$n" -ge 2 ]; then ok "paged list: second page fetched"; else bad "paged list: second page fetched ($n)"; fi

# N6: a recorded auth key is revoked before a new one is created
newcase
drill prepare
drill prepare
has "prepare again: old key revoked" 'DELETE ts.example.test /api/v2/tailnet/-/keys/k1$' "$FAKE_LOG"
newcase
drill prepare
export FAKE_KEY_REVOKE_403=1
drill prepare
has "prepare again, revoke 403: WARN row" '^WARN +authkey' "$out"

# N4: a failed firewall DELETE keeps the id in state; up then refuses the partial state
newcase
cp "$base" "$st"
drill up
export FAKE_DRILL_DEVICE=1 FAKE_FW_DELETE_FAIL=1 PTT_DRILL_FW_TRIES=2
drill down --yes
eq "down firewall DELETE fails: exit 1" "$rc" "1"
has "down firewall DELETE fails: FAIL row" '^FAIL +firewall' "$out"
has "down firewall DELETE fails: fw_id kept" '"fw_id": "fw-1"' "$st"
n=$(grep -c 'DELETE vultr.example.test /v2/firewalls/fw-1$' "$FAKE_LOG")
eq "down firewall DELETE fails: retried" "$n" "2"
unset FAKE_FW_DELETE_FAIL
drill up
eq "up with a partial state: exit 1" "$rc" "1"
has "up with a partial state: refuses" '^FAIL +up .*down' "$out"
drill down --yes
has "down retry: firewall deleted" '^OK +firewall' "$out"

# N9: production must be active, running and server_status ok
newcase
cp "$base" "$st"
drill up
export FAKE_DRILL_DEVICE=1 FAKE_PROD_SS=locked
drill down --yes
eq "down with production locked: exit 1" "$rc" "1"
has "down with production locked: FAIL row" '^FAIL +prod +Vultr instance prod-1 .*server_status locked' "$out"

# N8: Healthchecks grace and paused are WARN
for hcs in grace paused; do
  newcase
  cp "$base" "$st"
  drill up
  export FAKE_DRILL_DEVICE=1 FAKE_HC_STATUS=$hcs
  drill down --yes
  eq "down Healthchecks $hcs: exit 0" "$rc" "0"
  has "down Healthchecks $hcs: WARN row" "^WARN +prod +Healthchecks ptt-backup: $hcs" "$out"
done

# B2: endpoints
newcase
cp "$base" "$st"
drill up
export FAKE_DRILL_DEVICE=1 FAKE_PROD_EPS="203.0.113.9:41641,198.51.100.7:41641"
drill status
eq "status endpoint leak: exit 1" "$rc" "1"
has "status endpoint leak: FAIL row" '^FAIL +identity .*203.0.113.9' "$out"
export FAKE_PROD_EPS="198.51.100.77:41641"
drill status
has "status changed endpoints: WARN row" '^WARN +prod-endpoints' "$out"
has "status identity row lists the manual checks" 'ptt-uptime green' "$out"
has "status drill-ip OK when ptt-drill's endpoints include the scratch IP" '^OK +drill-ip ' "$out"
export FAKE_DRILL_EPS="198.51.100.99:41641"
drill status
has "status drill-ip FAIL when ptt-drill is not the scratch instance" '^FAIL +drill-ip .*do not trust' "$out"
unset FAKE_DRILL_EPS

# N7: a malformed key is refused
newcase
cp "$base" "$st"
sed -i "s/\"value\": \"[^\"]*\"/\"value\": \"tskey-ok; touch x\"/" "$st"
PTT_REPO_ROOT="$repo" drill rescue
eq "rescue malformed key: exit 1" "$rc" "1"
has "rescue malformed key: FAIL row" '^FAIL +rescue' "$out"
hasnt "rescue malformed key: not printed" 'touch x' "$out"

# N5: an unexpected exception still ends in a FAIL row and the summary
newcase
printf '{"version": 1, "prod": [1]}' >"$st"
drill up
eq "internal error: exit 1" "$rc" "1"
has "internal error: FAIL row" '^FAIL +' "$out"
# the logs are reset per case; run a full cycle and check argv for every key
newcase
cp "$base" "$st"
drill up
export FAKE_DRILL_DEVICE=1
drill status
drill down --yes
for k in "$VKEY" "$TSEC" "$AKEY" "$HKEY"; do
  hasnt "full cycle: key not in curl argv ($k)" "$k" "$FAKE_ARGV"
  hasnt "full cycle: key not in sops/ssh/gh log ($k)" "$k" "$FAKE_LOG"
  hasnt "full cycle: key not in output ($k)" "$k" "$out"
done
has "full cycle: Vultr key reached curl on stdin" "$VKEY" "$FAKE_STDIN"

# B1: status never prints OK for prod-endpoints without checking
newcase
cp "$base" "$st"
drill up
export FAKE_DRILL_DEVICE=1 FAKE_PROD_DEV=403
drill status
has "status device GET 403: cannot-check row" '^(TODO|WARN) +prod-endpoints .*cannot check' "$out"
hasnt "status device GET 403: never OK" '^OK +prod-endpoints' "$out"
export FAKE_PROD_DEV=noconn
drill status
has "status device without clientConnectivity: cannot-check row" '^(TODO|WARN) +prod-endpoints .*cannot check' "$out"
hasnt "status device without clientConnectivity: never OK" '^OK +prod-endpoints' "$out"
unset FAKE_PROD_DEV
drill status
has "status checked endpoints: OK row" '^OK +prod-endpoints' "$out"
drill down --yes
export FAKE_DRILL_DEVICE=1
drill status
has "status without a scratch instance: cannot-check row" '^(TODO|WARN) +prod-endpoints .*cannot check' "$out"
hasnt "status without a scratch instance: never OK" '^OK +prod-endpoints' "$out"

# N4: a create that answers with production's label or id must never reach attach/restore/halt
newcase
cp "$base" "$st"
export FAKE_CREATE_LABEL=ptt-prod
drill up
eq "up created instance labelled ptt-prod: exit 1" "$rc" "1"
has "up created instance labelled ptt-prod: FAIL row" '^FAIL +' "$out"
hasnt "up created instance labelled ptt-prod: no attach, restore or halt" '/(iso/attach|restore|halt)' "$FAKE_LOG"

newcase
cp "$base" "$st"
export FAKE_CREATE_PROD_ID=1
drill up
eq "up create answers with the production id: exit 1" "$rc" "1"
has "up create answers with the production id: FAIL row" '^FAIL +' "$out"
hasnt "up create answers with the production id: no attach, restore or halt" '/(iso/attach|restore|halt)' "$FAKE_LOG"

# N4: check_write unit test (drill-owned id allowed; production id, unowned id, production in body refused)
cw="$tmp/cw.txt"
python3 -I - "$here/restore-drill.py" >"$cw" 2>&1 <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("rd", sys.argv[1])
rd = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rd)
class S:
    def __init__(self, d): self.d = d
    def get(self, *k):
        x = self.d
        for i in k:
            x = (x or {}).get(i)
        return x
v = rd.Vultr(S({"prod": {"id": "prod-1"}, "scratch": {"id": "scr-1", "fw_id": "fw-1"}}))
def refused(m, p, b=None):
    try:
        v.check_write(m, p, b)
    except RuntimeError:
        return "refused"
    return "ALLOWED"
print("owned", refused("POST", "/v2/instances/scr-1/halt"))
print("prod", refused("POST", "/v2/instances/prod-1/halt"))
print("prodrm", refused("DELETE", "/v2/instances/prod-1"))
print("unowned", refused("POST", "/v2/instances/other-9/restore"))
print("body", refused("POST", "/v2/instances/scr-1/restore", {"backup_id": "x", "note": "prod-1"}))
print("path", refused("PATCH", "/v2/instances/scr-1"))
PY
has "check_write: drill-owned id passes" '^owned ALLOWED' "$cw"
has "check_write: production id refused" '^prod refused' "$cw"
has "check_write: production delete refused" '^prodrm refused' "$cw"
has "check_write: unowned id refused" '^unowned refused' "$cw"
has "check_write: body naming production refused" '^body refused' "$cw"
has "check_write: unlisted write refused" '^path refused' "$cw"

# N5: prepare refuses on a leftover firewall id and warns about a dropped auth key
newcase
cp "$base" "$st"
python3 -I -c '
import json, sys
d = json.load(open(sys.argv[1]))
d["scratch"] = {"fw_id": "fw-1"}
json.dump(d, open(sys.argv[1], "w"))' "$st"
drill prepare
eq "prepare with a leftover fw_id: exit 1" "$rc" "1"
has "prepare with a leftover fw_id: FAIL row" '^FAIL +prepare' "$out"
newcase
cp "$base" "$st"
export FAKE_NO_TS=1
drill prepare
has "prepare without Tailscale: WARN about the dropped key" '^WARN +authkey .*earlier auth key' "$out"

# N6: the rescue one-shot unit has a start timeout
has "rescue unit: TimeoutStartSec" '^TimeoutStartSec=5min' "$here/restore-drill-rescue.sh"

# ---------------------------------------------------------------- check

export PTT_DRILL_CHECK_TIMEOUT=0
# setck AGE_H START_MIN: ready state for check; `up` restored AGE_H hours after the backup, prepare began START_MIN ago.
setck() {
  python3 -I -c '
import json, sys, datetime
p, h, m = sys.argv[1], float(sys.argv[2]), float(sys.argv[3])
d = json.load(open(p))
bk = datetime.datetime.fromisoformat(d["backup"]["date_created"])
d["restore_done"] = (bk + datetime.timedelta(hours=h)).isoformat()
d["start"] = (datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(minutes=m)).isoformat()
d["ready"] = True
json.dump(d, open(p, "w"))' "$st" "$1" "$2"
}
ckcase() { newcase; unset FAKE_CK_HOST FAKE_CK_ONLINE FAKE_CK_SSHD FAKE_CK_SECRETS FAKE_CK_ENV_FCM FAKE_CK_ENV_HC FAKE_CK_TIMER
  unset FAKE_CK_CADDY FAKE_CK_LATE_EXTRA FAKE_CK_TOPVER FAKE_CK_TOPSTATE FAKE_CK_NETERR FAKE_CK_UPFAIL FAKE_CK_LOGS
  unset FAKE_CK_NOSTATUS FAKE_CK_DEVDIFF FAKE_CK_UNHEALTHY FAKE_CK_SCHEMA FAKE_CK_GAP
  unset FAKE_CK_NOSTARTUP FAKE_CK_FCMOFF FAKE_CK_NOMETA FAKE_CK_INSTID FAKE_CK_DEVMISS FAKE_CK_DEVREV
  rm -f "$FAKE_LOG.up" "$FAKE_LOG.net"; cp "$base" "$st"; setck 4 30; setscratch scratch-1; }

ckcase
drill check
eq "check happy path: exit 0" "$rc" "0"
has "check: identity row" '^OK +identity .*ptt-drill' "$out"
has "check: isolation row" '^OK +isolation' "$out"
has "check: schema row" '^OK +schema' "$out"
has "check: devices row" '^OK +devices' "$out"
has "check: snapshot row" '^OK +snapshot .*h before the backup' "$out"
has "check: backup-age row" '^OK +backup-age' "$out"
has "check: serve row" '^OK +serve' "$out"
has "check: status row" '^OK +status' "$out"
has "check: containers row" '^OK +containers' "$out"
has "check: logs row" '^OK +logs' "$out"
has "check: timing row" '^OK +timing .*minutes since prepare' "$out"
has "check: drill-log row" '\| [0-9]{4}-[0-9]{2}-[0-9]{2} \| [0-9.]+ h \| [0-9]+ min \| pass \|' "$out"
hasnt "check: no FAIL rows" '^FAIL' "$out"
# only fixed remote commands: every ssh call matches the allowlist and none names production
nbad=$(grep -vE '^ssh .*(tailscale status --self --json|ls -1 /etc/ssh/sshd_config\.d|ls -1A /opt/ptt/secrets|grep -E .*/opt/ptt/\.env|systemctl is-enabled ptt-snapshot\.timer|docker ps --format|compose -f /opt/ptt/compose\.yaml (run --rm --no-deps -T pttd (migrate status|admin devices --json)|up -d --no-deps pttd|exec -T pttd /pttd admin status --json|logs --tail 50 pttd)|curl -fsS -m 10 127\.0\.0\.1:9090/internal/status|curl -fsS -m 5 http://169\.254\.169\.254/v1/instance-v2-id|ls -1 /data/snapshots)' "$FAKE_LOG" | grep -cE '^ssh ')
eq "check: only fixed remote commands sent" "$nbad" "0"
n=$(grep -c '^ssh ' "$FAKE_LOG")
if [ "$n" -ge 10 ]; then ok "check: ssh was used ($n calls)"; else bad "check: too few ssh calls ($n)"; fi
hasnt "check: never names production or starts caddy" 'ptt-prod|up -d .*caddy|compose.* caddy' "$FAKE_LOG"
has "check: ssh targets the drill host" '^ssh .*ptt-drill' "$FAKE_LOG"
ckcase
drill check
drill down --yes
has "down prints the check result" '^OK +check .*pass' "$out"
has "down prints the drill-log row" '^OK +drill-log .*\| pass \|' "$out"
has "down names the checks that are not up" '^OK +prod +Healthchecks: .* not up' "$out"
ckcase
FAKE_SSH_HOSTKEY=1 drill check
eq "check unknown host key: exit 1" "$rc" "1"
has "check unknown host key: explains and names the steps" '^FAIL +ssh .*unknown ssh host key.*drill-ip' "$out"

# guards
ckcase
drill check --drill-host ptt-prod
eq "check refuses ptt-prod: exit 1" "$rc" "1"
has "check refuses ptt-prod: guard row" '^FAIL +guard' "$out"
n=$(grep -c '^ssh ' "$FAKE_LOG")
eq "check refuses ptt-prod: no ssh" "$n" "0"
ckcase
drill check --drill-host my-box --ssh-host my-box
eq "check refuses the ssh host: exit 1" "$rc" "1"
has "check refuses the ssh host: guard row" '^FAIL +guard' "$out"
ckcase
drill check --drill-host ptt-prod-2
has "check refuses names starting ptt-prod" '^FAIL +guard' "$out"
n=$(grep -c '^ssh ' "$FAKE_LOG")
eq "check refuses names starting ptt-prod: no ssh" "$n" "0"

ckcase
export FAKE_CK_HOST=ptt-prod
drill check
eq "check wrong remote hostname: exit 1" "$rc" "1"
has "check wrong remote hostname: FAIL identity" '^FAIL +identity' "$out"
n=$(grep -c '^ssh ' "$FAKE_LOG")
eq "check wrong remote hostname: only the tailscale call ran" "$n" "1"
ckcase
export FAKE_CK_ONLINE=false
drill check
has "check offline node: FAIL identity" '^FAIL +identity .*not Online' "$out"

# identity not stripped, one item at a time
ckcase
export FAKE_CK_SSHD=1
drill check
eq "check sshd listen file: exit 1" "$rc" "1"
has "check sshd listen file: identity not stripped" '^FAIL +isolation .*identity not stripped' "$out"
ckcase
export FAKE_CK_SECRETS=1
drill check
has "check secrets present: identity not stripped" '^FAIL +isolation .*identity not stripped' "$out"
ckcase
export FAKE_CK_ENV_FCM=/run/secrets/fcm.json
drill check
has "check .env FCM path set: identity not stripped" '^FAIL +isolation .*identity not stripped' "$out"
ckcase
export FAKE_CK_ENV_HC=/run/secrets/hc
drill check
has "check .env HC path set: identity not stripped" '^FAIL +isolation .*identity not stripped' "$out"
ckcase
export FAKE_CK_TIMER=1
drill check
has "check snapshot timer enabled: identity not stripped" '^FAIL +isolation .*identity not stripped' "$out"
ckcase
export FAKE_CK_CADDY=1
drill check
has "check caddy running: identity not stripped" '^FAIL +isolation .*identity not stripped' "$out"
hasnt "check caddy running: stopped before serving" 'up -d --no-deps pttd' "$FAKE_LOG"

# data
ckcase
export FAKE_CK_TOPVER=41
drill check
has "check schema mismatch: FAIL" '^FAIL +schema .*top migration 41' "$out"
ckcase
export FAKE_CK_TOPSTATE=pending
drill check
has "check pending migration: FAIL" '^FAIL +schema .*not applied' "$out"
# setref VER: pretend production's schema was VER at prepare
setref() {
  python3 -I -c '
import json, sys
d = json.load(open(sys.argv[1]))
d["ref"]["schema_version"] = int(sys.argv[2])
json.dump(d, open(sys.argv[1], "w"))' "$st" "$1"
}
ckcase
setref 43
drill check
eq "check schema advanced after the backup: exit 0" "$rc" "0"
has "check schema advanced after the backup: WARN with the reason" '^WARN +schema .*newest nightly is also v42' "$out"
hasnt "check schema advanced after the backup: no FAIL" '^FAIL' "$out"
ckcase
setref 43
export FAKE_CK_TOPVER=41
drill check
has "check schema below the newest nightly: FAIL" '^FAIL +schema .*not explained' "$out"
ckcase
export FAKE_CK_DEVDIFF=1
drill check
has "check device enrolled after: FAIL naming the id" '^FAIL +devices .*restored but not in production: id4' "$out"
hasnt "check device mismatch: no names printed" 'secret-' "$out"
ckcase
export FAKE_CK_DEVMISS=1
drill check
has "check device missing: FAIL naming the id" '^FAIL +devices .*not restored: id2' "$out"
# a device production revoked after the backup is a WARN (prepare saw id2 revoked, the restored copy has it active)
newcase
unset FAKE_CK_DEVMISS
export FAKE_CK_DEVREV=1
drill prepare
unset FAKE_CK_DEVREV
setck 4 30
setscratch scratch-1
drill check
eq "check device revoked after the backup: exit 0" "$rc" "0"
has "check device revoked after the backup: WARN with the id" '^WARN +devices .*id2' "$out"
hasnt "check device revoked after the backup: no names" 'secret-' "$out"
hasnt "check device revoked after the backup: state holds no names" 'secret-' "$st"
# last_seen_at and version differ between prepare and check (the fake counts calls) and still pass
ckcase
echo 1 >"$FAKE_LOG.seen"   # as if prepare had already called the fake once
drill check
eq "check: devices fake counter moved on" "$(cat "$FAKE_LOG.seen")" "2"
has "check: devices ok after last_seen and version changed" '^OK +devices' "$out"
# identity: Vultr metadata instance id
ckcase
export FAKE_CK_INSTID=other-box
drill check
eq "check leftover drill instance: exit 1" "$rc" "1"
has "check leftover drill instance: FAIL identity" '^FAIL +identity .*not the drill instance' "$out"
ckcase
export FAKE_CK_NOMETA=1
drill check
eq "check metadata unreachable: exit 0" "$rc" "0"
has "check metadata unreachable: WARN identity" '^WARN +identity .*metadata' "$out"
ckcase
drill check
has "check metadata match: OK row" '^OK +identity .*Vultr metadata instance id matches' "$out"
# host names starting with a dash
ckcase
drill check --drill-host=-oProxyCommand=x
eq "check refuses a dash host: exit 1" "$rc" "1"
has "check refuses a dash host: guard row" '^FAIL +guard' "$out"
n=$(grep -c '^ssh ' "$FAKE_LOG")
eq "check refuses a dash host: no ssh" "$n" "0"
ckcase
drill check --ssh-host=-oProxyCommand=x
has "check refuses a dash ssh host: guard row" '^FAIL +guard' "$out"
newcase
drill prepare --ssh-host=-oProxyCommand=x
eq "prepare refuses a dash ssh host: exit 1" "$rc" "1"
n=$(grep -c '^ssh ' "$FAKE_LOG")
eq "prepare refuses a dash ssh host: no ssh" "$n" "0"
ckcase
export FAKE_CK_GAP=30
drill check
has "check nightly too old: FAIL" '^FAIL +snapshot .*older than the backup' "$out"
eq "check nightly too old: exit 1" "$rc" "1"
has "check nightly too old: FAIL row in the log row" '\| FAIL \|' "$out"

# backup age and timing
ckcase
setck 30 30
drill check
eq "check old backup: still exit 0" "$rc" "0"
has "check old backup: WARN" '^WARN +backup-age .*over 25 h' "$out"
has "check old backup: result mentions warning" '\| pass with 1 warning' "$out"
ckcase
setck 4 90
drill check
has "check slow drill: WARN timing" '^WARN +timing' "$out"

# serve
ckcase
export FAKE_CK_UNHEALTHY=1
drill check
eq "check pttd never healthy: exit 1 (bounded)" "$rc" "1"
has "check pttd never healthy: FAIL serve" '^FAIL +serve .*not healthy' "$out"
ckcase
export FAKE_CK_SCHEMA=41
drill check
has "check served schema mismatch: FAIL" '^FAIL +serve .*schema_version 41' "$out"
ckcase
export FAKE_CK_NOSTATUS=1
drill check
has "check /internal/status down: FAIL" '^FAIL +serve .*internal/status' "$out"
ckcase
export FAKE_CK_LATE_EXTRA=1
drill check
has "check extra container after up: FAIL" '^FAIL +containers' "$out"
ckcase
export FAKE_CK_LOGS='level=WARN msg="roster push failed" err=x'
drill check
has "check FCM line in logs: FAIL" '^FAIL +logs' "$out"
ckcase
export FAKE_CK_LOGS='level=WARN msg="healthchecks ping failed" err=x'
drill check
has "check HC line in logs: FAIL" '^FAIL +logs' "$out"
ckcase
export FAKE_CK_FCMOFF=1
drill check
eq "check 'FCM not configured' lines: exit 0" "$rc" "0"
has "check 'FCM not configured' lines: logs OK with a count" "^OK +logs .*1 push\\(es\\) refused with 'FCM not configured'" "$out"
ckcase
export FAKE_CK_FCMOFF=1
export FAKE_CK_LOGS='level=WARN msg="roster push failed" err=x'
drill check
has "check FCM refusals plus a real push failure: FAIL" '^FAIL +logs' "$out"
ckcase
export FAKE_CK_NOSTARTUP=1
drill check
has "check startup lines missing: FAIL keys may be present" '^FAIL +logs .*keys may be present' "$out"
ckcase
export FAKE_CK_NETERR=1
drill check
eq "check network retry: exit 0" "$rc" "0"
has "check network retry: WARN says so" '^WARN +serve .*retrying once' "$out"
has "check network retry: network removed" 'docker network rm ptt_default' "$FAKE_LOG"
n=$(grep -c 'up -d --no-deps pttd' "$FAKE_LOG")
eq "check network retry: up -d ran twice" "$n" "2"
ckcase
export FAKE_CK_UPFAIL=1
drill check
has "check up -d failure: FAIL serve" '^FAIL +serve' "$out"
hasnt "check up -d failure: no retry without a network error" 'docker network rm' "$FAKE_LOG"

exit "$fail"
