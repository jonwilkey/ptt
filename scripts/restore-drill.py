"""Logic for scripts/restore-drill.sh (run as python3 -I). See that file for usage.

Safety model: every Vultr write goes through Vultr.call(), which only accepts the fixed set of
drill paths, only on ids this script recorded in its state file, and never on the production
instance id. Keys travel to curl on stdin (-K -), never in argv.
"""

import argparse
import datetime
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import time

rows = []
LABEL = "ptt-drill"


class Stop(Exception):
    """Abort the command; the rows so far are still printed."""


def row(status, check, detail=""):
    rows.append((status, check, detail))


def fail(check, detail):
    row("FAIL", check, detail)
    raise Stop()


def finish():
    for s, c, d in rows:
        print("%-6s %-9s %s" % (s, c, d))
    nf = sum(1 for r in rows if r[0] == "FAIL")
    nw = sum(1 for r in rows if r[0] == "WARN")
    print("\n%d FAIL, %d WARN" % (nf, nw))
    return 1 if nf else 0


# ---------------------------------------------------------------- environment

here = os.path.dirname(os.path.realpath(__file__))
root = os.environ.get("PTT_REPO_ROOT") or os.path.dirname(here)
local_root = root
if not os.environ.get("PTT_REPO_ROOT"):
    try:
        gd = subprocess.run(["git", "rev-parse", "--absolute-git-dir"], cwd=root, capture_output=True, text=True).stdout.strip()
        cd = subprocess.run(["git", "rev-parse", "--git-common-dir"], cwd=root, capture_output=True, text=True).stdout.strip()
        cd = os.path.realpath(os.path.join(root, cd)) if cd else ""
        if gd and cd and os.path.realpath(gd) != cd:
            local_root = os.path.dirname(cd)
    except OSError:
        pass
sops_file = os.environ.get("PTT_SOPS_FILE") or os.path.join(root, "infra/secrets/github.sops.yaml")
tfvars_file = os.environ.get("PTT_PROD_TFVARS") or os.path.join(local_root, "infra/tofu/prod/terraform.tfvars")
POLL = float(os.environ.get("PTT_DRILL_POLL", "5"))
TIMEOUT = float(os.environ.get("PTT_DRILL_TIMEOUT", "300"))  # instance active, ISO mounted
RESTORE_TIMEOUT = float(os.environ.get("PTT_DRILL_RESTORE_TIMEOUT", "1800"))  # restore to finish
CHECK_TIMEOUT = float(os.environ.get("PTT_DRILL_CHECK_TIMEOUT", "60"))  # check: pttd healthy after up -d
FW_TRIES = int(os.environ.get("PTT_DRILL_FW_TRIES", "5"))
SETTLE = float(os.environ.get("PTT_DRILL_SETTLE", "60"))  # restore: let Vultr leave "active" first
VULTR_URL = os.environ.get("PTT_VULTR_API_URL", "https://api.vultr.com")
TS_URL = os.environ.get("PTT_TS_API_URL", "https://api.tailscale.com")
HC_URL = os.environ.get("PTT_HC_API_URL", "https://healthchecks.io")

_secrets = {}


def sops_get(name):
    if name in _secrets:
        return _secrets[name]
    p = subprocess.run(["sops", "-d", "--extract", '["%s"]' % name, sops_file], capture_output=True, text=True)
    v = p.stdout.strip() if p.returncode == 0 else ""
    _secrets[name] = v or None
    return _secrets[name]


def ssh_run_err(host, *cmd):
    p = subprocess.run(["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=15", "-o", "ServerAliveInterval=15",
                        "-o", "ServerAliveCountMax=4", host, *cmd], capture_output=True, text=True)
    return p.returncode, p.stdout, p.stderr


def ssh_run(host, *cmd):
    rc, out, _ = ssh_run_err(host, *cmd)
    return rc, out


HOST_RE = re.compile(r"^[A-Za-z0-9._@][A-Za-z0-9._@-]*$")  # no leading "-": it would be read as an ssh option


def device_proj(out):
    """Stable projection of `admin devices --json` (volatile last_seen_at and version dropped), sorted by id."""
    j = json.loads(out)
    if j is None:
        j = []
    if not isinstance(j, list):
        raise ValueError("not a list")
    devs = [{"id": str(d["id"]), "person": d.get("person"), "admin": bool(d.get("admin")), "name": d.get("name"),
             "is_test": bool(d.get("is_test")), "revoked_at": d.get("revoked_at") or None} for d in j]
    return sorted(devs, key=lambda d: d["id"])


def _h(o):
    return hashlib.sha256(json.dumps(o, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def device_hash(devs):
    return _h(devs)


def device_ref(devs):
    """Per-id hashes (no names) so a later mismatch can be explained id by id."""
    return {d["id"]: {"all": _h(d), "base": _h({k: v for k, v in d.items() if k != "revoked_at"}),
                      "revoked_at": d["revoked_at"]} for d in devs}


def cfg_quote(s):
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n") + '"'


def http(method, url, headers=(), data=None, jbody=None, timeout=60):
    """curl with headers and body on stdin config. Returns (status code, parsed json or None)."""
    lines = ["header = " + cfg_quote(h) for h in headers]
    if jbody is not None:
        lines.append("header = " + cfg_quote("Content-Type: application/json"))
        data = json.dumps(jbody)
    if data is not None:
        lines.append("data = " + cfg_quote(data))
    argv = ["curl", "-sS", "--max-time", str(int(timeout)), "-X", method, "-w", "\n%{http_code}", "-K", "-", url]
    p = subprocess.run(argv, input="\n".join(lines) + "\n", capture_output=True, text=True)
    out = p.stdout
    body, _, code = out.rpartition("\n")
    try:
        c = int(code)
    except ValueError:
        return 0, None
    try:
        return c, json.loads(body) if body.strip() else None
    except ValueError:
        return c, None


def wait_for(fn, timeout, poll=None):
    end = time.monotonic() + timeout
    while True:
        v = fn()
        if v:
            return v
        if time.monotonic() >= end:
            return None
        time.sleep(POLL if poll is None else poll)


# ---------------------------------------------------------------- state

class State:
    def __init__(self, path):
        self.path = path
        self.d = {}
        if os.path.exists(path):
            with open(path) as f:
                self.d = json.load(f)

    def save(self):
        os.makedirs(os.path.dirname(os.path.abspath(self.path)), exist_ok=True)
        tmp = self.path + ".tmp"
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as f:
            json.dump(self.d, f, indent=1)
        os.chmod(tmp, 0o600)
        os.replace(tmp, self.path)

    def get(self, *keys):
        v = self.d
        for k in keys:
            if not isinstance(v, dict) or k not in v:
                return None
            v = v[k]
        return v


# ---------------------------------------------------------------- Vultr

WRITE_PATHS = [
    ("POST", re.compile(r"^/v2/instances$"), False),
    ("POST", re.compile(r"^/v2/firewalls$"), False),
    ("POST", re.compile(r"^/v2/instances/([^/]+)/(iso/attach|iso/detach|restore|reboot|halt)$"), True),
    ("DELETE", re.compile(r"^/v2/instances/([^/]+)$"), True),
    ("DELETE", re.compile(r"^/v2/firewalls/([^/]+)$"), True),
]


class Vultr:
    def __init__(self, st):
        self.st = st
        self.owned = set()  # ids this script created and recorded
        self.prod_id = st.get("prod", "id")
        for k in (("scratch", "id"), ("scratch", "fw_id")):
            v = st.get(*k)
            if v:
                self.owned.add(v)

    def call(self, method, path, body=None):
        if method != "GET":
            self.check_write(method, path, body)
        key = sops_get("VULTR_API_KEY")
        if not key:
            fail("vultr", "VULTR_API_KEY missing from sops")
        return http(method, VULTR_URL + path, ["Authorization: Bearer " + key], jbody=body)

    def check_write(self, method, path, body):
        for m, rx, needs_id in WRITE_PATHS:
            mt = rx.match(path)
            if m == method and mt:
                if needs_id:
                    rid = mt.group(1)
                    if rid == self.prod_id or rid not in self.owned:
                        raise RuntimeError("refusing %s %s: not a drill-owned id" % (method, path))
                if self.prod_id and self.prod_id in json.dumps(body or {}):
                    raise RuntimeError("refusing %s %s: body names production" % (method, path))
                return
        raise RuntimeError("refusing %s %s: not an allowed drill write" % (method, path))

    def own(self, rid):
        self.owned.add(rid)


def list_instances(v):
    out, cursor = [], ""
    while True:
        code, j = v.call("GET", "/v2/instances?per_page=500" + ("&cursor=" + cursor if cursor else ""))
        if code != 200 or not j:
            fail("vultr", "list instances: HTTP %s" % code)
        out += j.get("instances", [])
        cursor = ((j.get("meta") or {}).get("links") or {}).get("next") or ""
        if not cursor:
            return out


def parse_tfvars():
    vals = {"region": "sea", "plan": "vc2-1c-1gb", "hostname": "ptt-prod"}
    if not os.path.exists(tfvars_file):
        row("WARN", "tfvars", "%s not found; using defaults %s" % ("terraform.tfvars", vals))
        return vals
    with open(tfvars_file) as f:
        for ln in f:
            m = re.match(r'^\s*(region|plan|hostname)\s*=\s*"([^"]*)"', ln)
            if m:
                vals[m.group(1)] = m.group(2)
    row("OK", "tfvars", "region=%s plan=%s hostname=%s" % (vals["region"], vals["plan"], vals["hostname"]))
    return vals


def guard_scratch(st, v):
    """Re-GET the recorded scratch instance; it must be labelled ptt-drill and not production."""
    sid = st.get("scratch", "id")
    if not sid:
        fail("guard", "no scratch instance in the state file")
    if sid == st.get("prod", "id"):
        fail("guard", "state names the production instance as scratch; refusing")
    code, j = v.call("GET", "/v2/instances/" + sid)
    if code == 404:
        return None
    inst = (j or {}).get("instance") or {}
    if code != 200 or inst.get("id") != sid:
        fail("guard", "GET instance: HTTP %s" % code)
    if inst.get("label") != LABEL:
        fail("guard", "instance %s has label %r, not %s; refusing" % (sid, inst.get("label"), LABEL))
    if inst.get("id") == st.get("prod", "id"):
        fail("guard", "instance is production; refusing")
    return inst


def instance_ready(v, sid):
    def f():
        code, j = v.call("GET", "/v2/instances/" + sid)
        i = (j or {}).get("instance") or {}
        ok = code == 200 and i.get("status") == "active" and i.get("power_status") == "running"
        return i if ok and i.get("server_status") in (None, "ok") else None
    return f


RECOVERY = ("power it off at once, then check that the real ptt-prod shows as connected in the Tailscale "
            "console, that ptt-uptime is green in Healthchecks.io, confirm SSH to ptt-prod still works "
            "(the same node key briefly ran twice), and tell the other admin. Then reboot into the ISO "
            "and continue at runbook step 3, or run `restore-drill.sh down` and start again at 2.1")


def wait_restore(st, v, sid):
    """Wait until the restore is really done: server_status back to ok (after it was seen
    leaving ok, bounded by SETTLE seconds). Checks the ISO on every poll; if it left
    isomounted the restored disk may be booting: halt at once and fail."""
    t0 = time.monotonic()
    left = False
    blind = 0
    warned = False
    while True:
        s = iso_state(v, sid)
        if s is None:
            blind += 1
            if blind >= 3 and not warned:
                warned = True
                row("WARN", "iso", "cannot see ISO state (3 polls in a row without HTTP 200); watch the web console")
        else:
            blind = 0
        if s is not None and s != "isomounted":
            # Report first, so a failing guard or halt cannot hide the recovery steps.
            row("FAIL", "iso", "ISO state %r during the restore: the restored disk may have booted with "
                "production's identity. Halting %s now. If the scratch instance booted the restored disk by "
                "mistake: %s." % (s, sid, RECOVERY))
            try:
                guard_scratch(st, v)
                hc, _ = v.call("POST", "/v2/instances/%s/halt" % sid)
                row("OK" if hc in (200, 201, 202, 204) else "FAIL", "iso", "halt sent to %s (HTTP %s)" % (sid, hc))
            except Stop:
                row("FAIL", "iso", "halt NOT sent (guard failed); halt %s in the Vultr console" % sid)
            raise Stop()
        code, j = v.call("GET", "/v2/instances/" + sid)
        i = (j or {}).get("instance") or {}
        if code == 200 and i.get("server_status") not in (None, "ok"):
            left = True
        elif code == 200 and i.get("status") == "active" and i.get("power_status") == "running" \
                and i.get("server_status") == "ok":
            if left:
                return
            if time.monotonic() - t0 >= SETTLE:
                row("WARN", "restore", "server_status never left ok within %.0f s; assuming the restore "
                    "finished, verify in the Vultr console" % SETTLE)
                return
        if time.monotonic() - t0 >= RESTORE_TIMEOUT:
            fail("restore", "not finished within %.0f s (PTT_DRILL_RESTORE_TIMEOUT); check the Vultr console" % RESTORE_TIMEOUT)
        time.sleep(POLL)


def iso_state(v, sid):
    code, j = v.call("GET", "/v2/instances/%s/iso" % sid)
    return ((j or {}).get("iso_status") or {}).get("state") if code == 200 else None


# ---------------------------------------------------------------- Tailscale

class Tailscale:
    TODO_KEY = ("Tailscale admin console > Settings > Keys > Generate auth key: description ptt-drill, "
                "Reusable off, Expiration 1 day, Ephemeral off, Pre-approved on, tag tag:ptt-server "
                "(runbook step 1.2). Or grant the OAuth client the auth_keys scope (tag:ptt-server).")

    def __init__(self):
        self.token = None
        self.tried = False

    def ok(self):
        if self.tried:
            return bool(self.token)
        self.tried = True
        cid, sec = sops_get("TAILSCALE_OAUTH_CLIENT_ID"), sops_get("TAILSCALE_OAUTH_SECRET")
        if not cid or not sec:
            return False
        code, j = http("POST", TS_URL + "/api/v2/oauth/token",
                       data="client_id=%s&client_secret=%s&grant_type=client_credentials" % (cid, sec))
        self.token = (j or {}).get("access_token") if code == 200 else None
        return bool(self.token)

    def call(self, method, path, body=None):
        return http(method, TS_URL + path, ["Authorization: Bearer " + self.token], jbody=body)

    def devices(self):
        code, j = self.call("GET", "/api/v2/tailnet/-/devices")
        if code != 200:
            return None, code
        return (j or {}).get("devices", []), code


def dev_name(d):
    return (d.get("hostname") or (d.get("name") or "").split(".")[0] or "")


def named(devs, prefix=None, exact=None):
    out = []
    for d in devs:
        n = dev_name(d)
        full = (d.get("name") or "").split(".")[0]
        if exact is not None and exact in (n, full):
            out.append(d)
        if prefix is not None and (n.startswith(prefix) or full.startswith(prefix)):
            out.append(d)
    return out


# ---------------------------------------------------------------- commands

def need_ready(st):
    if not st.get("ready"):
        fail("state", "state file missing or prepare did not finish clean; run prepare first")


def require_tools(*tools):
    miss = [t for t in tools if not shutil.which(t)]
    if miss:
        fail("tools", "missing: " + ", ".join(miss))
    row("OK", "tools", " ".join(tools))


def cmd_prepare(a, st):
    require_tools("sops", "curl", "python3", "ssh")
    if st.get("scratch", "id") or st.get("scratch", "fw_id"):
        fail("prepare", "state already holds scratch resources (instance %s, firewall %s); run `restore-drill.sh "
             "status` or `down` first" % (st.get("scratch", "id"), st.get("scratch", "fw_id")))
    host = a.ssh_host
    if not HOST_RE.match(host):
        fail("ssh", "bad host name")
    if not sops_get("VULTR_API_KEY"):
        fail("sops", "VULTR_API_KEY missing")
    row("OK", "sops", "VULTR_API_KEY present")
    for n in ("TAILSCALE_OAUTH_CLIENT_ID", "TAILSCALE_OAUTH_SECRET"):
        if not sops_get(n):
            row("TODO", "sops", n + " absent; the Tailscale steps become manual")
    tf = parse_tfvars()
    v = Vultr(st)
    matches = [i for i in list_instances(v) if i.get("label") == tf["hostname"]]
    if len(matches) != 1:
        fail("instance", "%d instances labelled %s (need exactly 1)" % (len(matches), tf["hostname"]))
    prod = matches[0]
    row("OK", "instance", "production %s %s %s" % (prod["id"], prod.get("region"), prod.get("plan")))
    code, j = v.call("GET", "/v2/backups?instance_id=" + prod["id"])
    backs = sorted((b for b in (j or {}).get("backups", [])
                    if b.get("source") == prod["id"] and b.get("status") == "complete"),
                   key=lambda b: b.get("date_created", ""))
    if code != 200 or not backs:
        fail("backup", "no complete automatic backup of the production instance (HTTP %s)" % code)
    b = backs[-1]
    age = None
    try:
        t = datetime.datetime.strptime(b["date_created"][:19], "%Y-%m-%dT%H:%M:%S").replace(tzinfo=datetime.timezone.utc)
        age = (datetime.datetime.now(datetime.timezone.utc) - t).total_seconds() / 3600
    except (KeyError, ValueError):
        pass
    if age is None:
        row("WARN", "backup", "newest %s has no parsable date" % b.get("id"))
    elif age > 25:
        row("WARN", "backup", "newest %s is %.0f h old (over 25 h)" % (b["id"], age))
    else:
        row("OK", "backup", "newest %s, %.1f h old" % (b["id"], age))

    ref = {}
    rc, out = ssh_run(host, "sudo", "docker", "compose", "-f", "/opt/ptt/compose.yaml", "exec", "-T", "pttd", "/pttd", "admin", "devices", "--json")
    if rc != 0:
        fail("ssh", "admin devices --json failed on %s" % host)
    try:
        devs = device_proj(out)
    except (ValueError, KeyError, TypeError):
        fail("ssh", "admin devices --json gave no parsable device list")
    ref["device_count"] = len(devs)
    ref["device_hash"] = device_hash(devs)
    ref["device_ids"] = [d["id"] for d in devs]
    ref["devices"] = device_ref(devs)
    rc, out = ssh_run(host, "sudo", "docker", "compose", "-f", "/opt/ptt/compose.yaml", "exec", "-T", "pttd", "/pttd", "admin", "status", "--json")
    try:
        ref["schema_version"] = json.loads(out)["schema_version"]
    except (ValueError, KeyError, TypeError):
        fail("ssh", "admin status --json gave no schema_version")
    rc, out = ssh_run(host, "sudo", "ls", "-1", "/data/snapshots")
    ref["snapshots"] = sorted(x for x in out.splitlines() if x.strip()) if rc == 0 else []
    row("OK", "reference", "%d devices, schema %s, %d snapshots" % (ref["device_count"], ref["schema_version"], len(ref["snapshots"])))

    ts = Tailscale()
    key = None
    prod_dev = None
    endpoints = None
    if ts.ok():
        devs, _ = ts.devices()
        pd = named(devs or [], exact="ptt-prod")
        prod_dev = pd[0].get("id") if len(pd) == 1 else None
        old = st.get("ts_key") or {}
        if old.get("id") and old.get("value"):
            code, _ = ts.call("DELETE", "/api/v2/tailnet/-/keys/%s" % old["id"])
            if code in (200, 204, 404):
                row("OK", "authkey", "revoked the unrevoked key from the earlier prepare")
            else:
                row("WARN", "authkey", "could not revoke the earlier auth key %s (HTTP %s); revoke it in the "
                    "Tailscale console (Settings > Keys)" % (old["id"], code))
        if prod_dev:
            code, j = ts.call("GET", "/api/v2/device/%s?fields=all" % prod_dev)
            eps = ((j or {}).get("clientConnectivity") or {}).get("endpoints")
            if code == 200 and isinstance(eps, list):
                endpoints = sorted(eps)
                row("OK", "tsprod", "ptt-prod endpoints recorded (%d)" % len(endpoints))
            else:
                row("WARN", "tsprod", "could not read ptt-prod's endpoints (HTTP %s); the reused-node-key check is manual" % code)
        code, j = ts.call("POST", "/api/v2/tailnet/-/keys", {
            "capabilities": {"devices": {"create": {"reusable": False, "ephemeral": False, "preauthorized": True, "tags": ["tag:ptt-server"]}}},
            "expirySeconds": 86400, "description": LABEL})
        if code in (200, 201) and j and j.get("key"):
            key = {"id": j.get("id"), "value": j["key"]}
            row("OK", "authkey", "created (1 day, single use); stored in the state file only")
        elif code == 403:
            row("TODO", "authkey", "API returned 403 (missing scope): " + Tailscale.TODO_KEY)
        else:
            row("WARN", "authkey", "create failed: HTTP %s; " % code + Tailscale.TODO_KEY)
    else:
        row("TODO", "authkey", Tailscale.TODO_KEY)
        old = st.get("ts_key") or {}
        if old.get("id"):
            row("WARN", "authkey", "Tailscale is unavailable, so the earlier auth key %s could not be revoked and is "
                "no longer recorded; revoke it in the Tailscale console (Settings > Keys)" % old["id"])

    st.d = {"prod": {"id": prod["id"], "label": prod.get("label"), "region": prod.get("region") or tf["region"],
                     "plan": prod.get("plan") or tf["plan"], "hostname": tf["hostname"], "ts_device": prod_dev,
                     "ts_endpoints": endpoints},
            "backup": {"id": b["id"], "date_created": b.get("date_created")}, "ref": ref, "ts_key": key,
            "start": datetime.datetime.now(datetime.timezone.utc).isoformat(), "ready": True}
    st.save()
    row("OK", "state", "%s written (mode 600); drill clock started" % a.state)


def pick_os(v):
    code, j = v.call("GET", "/v2/os")
    best = None
    for o in (j or {}).get("os", []):
        m = re.match(r"^Debian (\d+) x64", o.get("name", ""))
        if m and (best is None or int(m.group(1)) > best[0]):
            best = (int(m.group(1)), o["id"], o["name"])
    if not best:
        fail("os", "no 'Debian N x64' in /v2/os (HTTP %s)" % code)
    row("OK", "os", "%s (id %s)" % (best[2], best[1]))
    return best[1]


def pick_iso(v, forced):
    if forced:
        return forced
    code, j = v.call("GET", "/v2/iso-public")
    isos = (j or {}).get("public_isos", [])
    sysr = [i for i in isos if "systemrescue" in (i.get("name", "") + i.get("description", "")).lower()]
    if not sysr:
        fail("iso", "no SystemRescue ISO in /v2/iso-public; pass --iso-id (HTTP %s)" % code)
    return sorted(sysr, key=lambda i: i.get("name", ""))[-1]["id"]


def cmd_up(a, st):
    need_ready(st)
    v = Vultr(st)
    prod_id = st.get("prod", "id")
    if st.get("scratch", "id") or st.get("scratch", "fw_id"):
        fail("up", "state records scratch resources (instance %s, firewall %s) from an earlier or partial up; "
             "run `restore-drill.sh down` first" % (st.get("scratch", "id"), st.get("scratch", "fw_id")))
    # production must still be there; GET only
    code, j = v.call("GET", "/v2/instances/" + prod_id)
    if code != 200:
        fail("instance", "production instance GET: HTTP %s" % code)
    os_id = pick_os(v)
    iso_id = pick_iso(v, a.iso_id)
    st.d["scratch"] = {"iso_id": iso_id}

    code, j = v.call("POST", "/v2/firewalls", {"description": LABEL})
    fw = (j or {}).get("firewall_group", {}).get("id")
    if code not in (200, 201) or not fw:
        fail("firewall", "create: HTTP %s" % code)
    v.own(fw)
    st.d["scratch"]["fw_id"] = fw
    st.save()
    row("OK", "firewall", "group %s, no rules" % fw)

    prod = st.d["prod"]
    code, j = v.call("POST", "/v2/instances", {
        "region": prod["region"], "plan": prod["plan"], "os_id": os_id, "label": LABEL, "hostname": LABEL,
        "backups": "disabled", "enable_ipv6": False, "firewall_group_id": fw})
    sid = (j or {}).get("instance", {}).get("id")
    if code not in (200, 201, 202) or not sid:
        fail("instance", "create: HTTP %s" % code)
    if sid == prod_id:
        fail("instance", "create returned the production id; refusing")
    v.own(sid)
    st.d["scratch"]["id"] = sid
    st.save()
    if not wait_for(instance_ready(v, sid), TIMEOUT):
        fail("instance", "%s not active/running within %.0f s" % (sid, TIMEOUT))
    row("OK", "instance", "scratch %s active (label %s)" % (sid, LABEL))

    guard_scratch(st, v)
    code, _ = v.call("POST", "/v2/instances/%s/iso/attach" % sid, {"iso_id": iso_id})
    if code not in (200, 201, 202, 204):
        fail("iso", "attach: HTTP %s" % code)
    if not wait_for(lambda: iso_state(v, sid) == "isomounted", TIMEOUT):
        fail("iso", "ISO not isomounted within %.0f s; NOT restoring" % TIMEOUT)
    row("OK", "iso", "%s mounted on %s" % (iso_id, sid))
    if not wait_for(instance_ready(v, sid), TIMEOUT):  # attach reboots the instance
        fail("iso", "%s not active/running after the ISO attach within %.0f s" % (sid, TIMEOUT))

    guard_scratch(st, v)
    if iso_state(v, sid) != "isomounted":
        fail("iso", "ISO no longer mounted before the restore; NOT restoring")
    bid = st.get("backup", "id")
    code, _ = v.call("POST", "/v2/instances/%s/restore" % sid, {"backup_id": bid})
    if code not in (200, 201, 202, 204):
        fail("restore", "HTTP %s" % code)
    row("OK", "restore", "backup %s onto %s started" % (bid, sid))
    wait_restore(st, v, sid)
    row("OK", "restore", "finished (server_status ok)")
    st.d["restore_done"] = datetime.datetime.now(datetime.timezone.utc).isoformat()
    st.save()
    row("OK", "iso", "still attached after the restore")
    row("TODO", "next", "open the Vultr web console for %s, then run `scripts/restore-drill.sh rescue` and paste its command" % LABEL)


def cmd_boot(a, st):
    need_ready(st)
    v = Vultr(st)
    inst = guard_scratch(st, v)
    if inst is None:
        fail("boot", "scratch instance is gone")
    sys.stdout.write("Type 'boot ptt-drill' to detach the ISO and reboot %s: " % inst["id"])
    sys.stdout.flush()
    if sys.stdin.readline().strip() != "boot ptt-drill":
        fail("boot", "confirmation phrase not typed; nothing changed")
    sid = inst["id"]
    code, _ = v.call("POST", "/v2/instances/%s/iso/detach" % sid)
    if code not in (200, 201, 202, 204):
        fail("boot", "detach: HTTP %s" % code)
    if not wait_for(lambda: iso_state(v, sid) != "isomounted", TIMEOUT):
        fail("boot", "ISO still mounted after %.0f s" % TIMEOUT)
    row("OK", "boot", "ISO detached (Vultr reboots the instance itself), %s booting; run `restore-drill.sh status` in a minute" % sid)


def git(*args):
    p = subprocess.run(["git", *args], cwd=root, capture_output=True)
    return p.returncode, p.stdout


def cmd_rescue(a, st):
    rel = "scripts/restore-drill-rescue.sh"
    rc, out = (1, b"")
    if shutil.which("gh"):
        p = subprocess.run(["gh", "repo", "view", "--json", "nameWithOwner", "--jq", ".nameWithOwner"], cwd=root, capture_output=True, text=True)
        rc, out = p.returncode, p.stdout.encode()
    slug = out.decode().strip() if rc == 0 else ""
    if not re.match(r"^[\w.-]+/[\w.-]+$", slug):
        rc, out = git("remote", "get-url", "origin")
        m = re.search(r"github\.com[:/]([\w.-]+/[\w.-]+?)(?:\.git)?\s*$", out.decode())
        slug = m.group(1) if m else ""
    if not slug:
        fail("rescue", "cannot work out owner/repo from gh or the origin remote")
    rc, out = git("rev-parse", "origin/main")
    commit = out.decode().strip()
    if rc != 0 or not commit:
        fail("rescue", "origin/main not found; fetch first")
    rc, blob = git("show", "%s:%s" % (commit, rel))
    if rc != 0:
        fail("rescue", "%s is not in origin/main (%s); push the PR that adds it and merge first" % (rel, commit[:10]))
    sha = hashlib.sha256(blob).hexdigest()
    with open(os.path.join(root, rel), "rb") as f:
        local = f.read()
    if local != blob:
        fail("rescue", "local %s differs from origin/main; the pasted command would run the pushed version" % rel)
    row("OK", "rescue", "origin/main %s, sha256 %s" % (commit[:10], sha[:12]))
    key = (st.get("ts_key") or {}).get("value") or ""
    if key and not re.match(r"^tskey-[A-Za-z0-9-]+$", key):
        fail("rescue", "the auth key in the state file is not a tskey-... value; not printing it")
    extra = (" --auth-key " + key if key else "") + (" --root-password" if a.root_password else "")
    if not key:
        row("TODO", "rescue", "no auth key in the state file: runbook step 4 (tailscale up) stays manual")
    url = "https://raw.githubusercontent.com/%s/%s/%s" % (slug, commit, rel)
    run = "sh /tmp/r.sh" + extra
    print("\n--- paste into the rescue ISO console (it contains the one-time auth key) ---")
    if a.full:
        print("cat > /tmp/r.sh <<'EOF'")
        sys.stdout.write(blob.decode())
        print("EOF")
        print('echo "%s  /tmp/r.sh" | sha256sum -c && %s' % (sha, run))
    else:
        print('curl -fsSL %s -o /tmp/r.sh && echo "%s  /tmp/r.sh" | sha256sum -c && %s' % (url, sha, run))
    print("--- end ---\n")


def cmd_status(a, st):
    need_ready(st)
    v = Vultr(st)
    inst = guard_scratch(st, v) if st.get("scratch", "id") else None
    if st.get("scratch", "id") and inst is None:
        row("WARN", "instance", "scratch instance %s no longer exists" % st.get("scratch", "id"))
    elif inst:
        sid = inst["id"]
        row("OK", "instance", "%s status=%s power=%s" % (sid, inst.get("status"), inst.get("power_status")))
        row("OK", "iso", "state %s" % iso_state(v, sid))
    else:
        row("SKIP", "instance", "no scratch instance recorded")
    fw = st.get("scratch", "fw_id")
    if fw:
        code, j = v.call("GET", "/v2/firewalls/" + fw)
        g = (j or {}).get("firewall_group") or {}
        row("OK" if code == 200 and g.get("description") == LABEL else "WARN", "firewall", "group %s HTTP %s" % (fw, code))
    ts = Tailscale()
    if not ts.ok():
        row("TODO", "tailscale", "no OAuth client or token; check in the Tailscale admin console")
        return
    devs, code = ts.devices()
    if devs is None:
        row("TODO", "tailscale", "device list HTTP %s; check in the admin console" % code)
        return
    d = named(devs, exact=LABEL)
    if d:
        row("OK" if d[0].get("connectedToControl") else "WARN", "tailscale", "ptt-drill present, %s" % ("online" if d[0].get("connectedToControl") else "offline"))
        # Positive proof that the tailnet's ptt-drill is the scratch instance (also what to trust
        # before accepting its new ssh host key: cloud-init regenerates host keys on a new instance).
        ip = (inst or {}).get("main_ip")
        dcode, dj = ts.call("GET", "/api/v2/device/%s?fields=all" % d[0].get("id"))
        raw = ((dj or {}).get("clientConnectivity") or {}).get("endpoints") if dcode == 200 else None
        if not isinstance(raw, list) or not ip or ip == "0.0.0.0":
            row("WARN", "drill-ip", "cannot check ptt-drill's endpoints against the scratch IP (device HTTP %s)" % dcode)
        elif any(isinstance(e, str) and e.rsplit(":", 1)[0].strip("[]") == ip for e in raw):
            row("OK", "drill-ip", "ptt-drill's Tailscale endpoints include the scratch instance's IP")
        else:
            row("FAIL", "drill-ip", "ptt-drill's Tailscale endpoints do NOT include the scratch IP: this ptt-drill is "
                                    "not the scratch instance; do not trust its ssh host key")
    else:
        row("WARN", "tailscale", "no device named ptt-drill yet")
    prod_dev = st.get("prod", "ts_device")
    pp = named(devs, prefix="ptt-prod")
    extra = [d for d in pp if d.get("id") != prod_dev] if prod_dev else (pp[1:] if len(pp) > 1 else [])
    if extra:
        row("FAIL", "identity", "a SECOND ptt-prod device exists: the restored disk booted with production's identity. "
                                "Remove it in the Tailscale console, boot the scratch disk from the ISO, rm -rf /var/lib/tailscale, "
                                "redo runbook step 3, and re-check production")
    else:
        row("OK", "identity", "no second ptt-prod device (this does NOT detect a reused node key: also check "
                              "ptt-prod connected, ptt-uptime green, ssh ptt-prod)")
    if prod_dev:
        code, j = ts.call("GET", "/api/v2/device/%s?fields=all" % prod_dev)
        raw = ((j or {}).get("clientConnectivity") or {}).get("endpoints") if code == 200 else None
        eps = sorted(raw) if isinstance(raw, list) else None
        ip = (inst or {}).get("main_ip")
        if eps is None:
            row("TODO", "prod-endpoints", "cannot check: device GET HTTP %s%s; check ptt-prod in the admin console"
                % (code, "" if code != 200 else " has no clientConnectivity.endpoints"))
        elif not ip or ip == "0.0.0.0":
            row("WARN", "prod-endpoints", "cannot check production's endpoints against the scratch IP: no usable "
                "scratch instance address (instance gone or no main_ip); check ptt-prod in the admin console")
        elif any(e.rsplit(":", 1)[0].strip("[]") == ip for e in eps if isinstance(e, str)):
            row("FAIL", "identity", "production's Tailscale endpoints include the scratch IP %s: the restored disk is "
                                    "using production's node key. Stop it (restore-drill.sh down), then check ptt-prod" % ip)
        else:
            row("OK", "prod-endpoints", "production endpoints do not include the scratch IP")
        rec = st.get("prod", "ts_endpoints")
        if eps is not None and rec is not None and eps != rec:
            row("WARN", "prod-endpoints", "production endpoints changed since prepare (%d -> %d); may be benign roaming" % (len(rec), len(eps)))


DRILL_NAME = "ptt-drill"
DC = ("sudo", "docker", "compose", "-f", "/opt/ptt/compose.yaml")
# Server log lines that would mean the scratch box tried to push or ping. Successful sends and pings
# are not logged by the server, so only failed attempts can be seen. Benign startup lines such as
# "FCM is not configured" and "healthchecks ping key not set" are deliberately not matched.
#   server/internal/monitor/pinger.go:81      "healthchecks ping failed"
#   server/internal/push/roster.go:103,147    "roster push" + " failed" (and ": list devices failed", ": clear token failed")
#   server/internal/push/checkin.go:16        "check_in push" + " failed"
#   server/internal/pages/push.go:157-184     "page push: ..." and "page push failed[ permanently]"
HC_LOG_RE = re.compile(r"healthchecks ping failed", re.I)
FCM_LOG_RE = re.compile(r"\b(roster|check_in|page) push\b", re.I)
FCM_OFF_RE = re.compile(r"FCM not configured", re.I)  # push/config.go: the refusal that proves FCM is stripped


def parse_iso(s):
    t = datetime.datetime.fromisoformat(s.replace("Z", "+00:00"))
    return t if t.tzinfo else t.replace(tzinfo=datetime.timezone.utc)


def bare_host(h):
    return h.rsplit("@", 1)[-1].strip().lower()


def cmd_check(a, st):
    host = a.drill_host
    if not HOST_RE.match(host) or not HOST_RE.match(a.ssh_host):
        fail("guard", "bad drill host or ssh host name")
    if bare_host(host) == bare_host(a.ssh_host) or bare_host(host).startswith("ptt-prod"):
        fail("guard", "drill host %s is (or looks like) the production host %s; check only runs on the scratch box"
             % (host, a.ssh_host))
    need_ready(st)
    require_tools("ssh")
    first = len(rows)
    ident = []

    def run(*cmd):
        return ssh_run_err(host, *cmd)

    def ssh_down(rc, what, err=""):
        if rc == 255:
            first = next((x.strip() for x in (err or "").splitlines() if x.strip()), "")
            if "Host key verification failed" in first:
                fail("ssh", "%s has an unknown ssh host key (expected: cloud-init makes new host keys on a new "
                            "instance). Run `restore-drill.sh status` (drill-ip must be OK), compare "
                            "`ssh-keyscan -t ed25519 %s | ssh-keygen -lf -` with what ssh shows, then `ssh %s true` "
                            "and answer yes" % (host, host, host))
            fail("ssh", "cannot reach %s for: %s%s" % (host, what, (": " + first[:200]) if first else ""))

    try:
        # 1. Identity. Nothing else runs before this passes.
        rc, out, err = run("sudo", "tailscale", "status", "--self", "--json")
        ssh_down(rc, "tailscale status", err)
        try:
            me = json.loads(out)["Self"]
            name, online = me["HostName"], bool(me.get("Online"))
        except (ValueError, KeyError, TypeError):
            fail("identity", "tailscale status --self --json on %s gave no Self.HostName" % host)
        if name != DRILL_NAME:
            fail("identity", "remote node is named %r, not %s; refusing to run anything else" % (name, DRILL_NAME))
        if not online:
            fail("identity", "node %s is not Online in Tailscale" % DRILL_NAME)
        ident.append(1)
        row("OK", "identity", "remote Tailscale node is %s and Online" % DRILL_NAME)
        # The Vultr metadata service names the instance this box really is: a leftover ptt-drill
        # from an earlier drill would carry the right Tailscale name but another instance id.
        # /v1/instanceid is the legacy numeric id; the API's UUID is /v1/instance-v2-id.
        rc, out, _ = run("curl", "-fsS", "-m", "5", "http://169.254.169.254/v1/instance-v2-id")
        ssh_down(rc, "metadata instance-v2-id")
        want_id = st.get("scratch", "id")
        if rc != 0 or not out.strip():
            row("WARN", "identity", "Vultr metadata instance id unreachable (curl rc %d); cannot confirm this box is the drill instance" % rc)
        elif out.strip() != want_id:
            fail("identity", "this box's Vultr instance id is not the drill instance in the state file: a leftover "
                 "ptt-drill from an earlier drill? Run `down` for it and `up` again")
        else:
            row("OK", "identity", "Vultr metadata instance id matches the drill instance in the state file")

        # 2. Isolation, proved on the disk.
        bad = []
        rc, out, _ = run("sudo", "ls", "-1", "/etc/ssh/sshd_config.d")
        ssh_down(rc, "ls sshd_config.d")
        if "20-ptt-listen.conf" in out.split():
            bad.append("sshd_config.d/20-ptt-listen.conf exists")
        rc, out, _ = run("sudo", "ls", "-1A", "/opt/ptt/secrets")
        ssh_down(rc, "ls secrets")
        if rc == 0 and out.strip():
            bad.append("/opt/ptt/secrets is not empty (%d entries)" % len(out.split()))
        rc, out, _ = run("sudo", "grep", "-E", "^PTTD_(FCM_CREDENTIALS_FILE|HEALTHCHECKS_PING_KEY_FILE)=", "/opt/ptt/.env")
        ssh_down(rc, "grep .env")
        for line in out.splitlines():
            k, _, val = line.partition("=")
            if val.strip().strip("'\"").strip():
                bad.append(".env %s is set" % k.strip())
        rc, out, _ = run("systemctl", "is-enabled", "ptt-snapshot.timer")
        ssh_down(rc, "is-enabled")
        if out.strip() in ("enabled", "enabled-runtime", "linked", "alias"):
            bad.append("ptt-snapshot.timer is %s" % out.strip())
        rc, out, _ = run("sudo", "docker", "ps", "--format", "{{.Names}}")
        ssh_down(rc, "docker ps")
        if rc != 0:
            fail("docker", "docker ps failed")
        if any("caddy" in n.lower() for n in out.split()):
            bad.append("a caddy container is running")
        if bad:
            fail("isolation", "identity not stripped: " + "; ".join(bad))
        row("OK", "isolation", "no sshd listen file, secrets empty, .env key paths blank, snapshot timer off, no caddy")

        # 3. Data.
        ref_ver = st.get("ref", "schema_version")
        exp_ver = ref_ver  # the schema version the serving pttd must report
        bk = None
        try:
            bk = parse_iso(st.get("backup", "date_created"))
        except (AttributeError, TypeError, ValueError):
            pass
        rc, snap_out, _ = run("sudo", "ls", "-1", "/data/snapshots")
        ssh_down(rc, "ls snapshots")
        nights = []
        for n in snap_out.split():
            m = re.match(r"^nightly-(\d{8}T\d{6})\.\d+Z-v(\d+)\.db$", n)
            if m:
                nights.append((m.group(1), n, int(m.group(2))))
        rc, out, _ = run(*DC, "run", "--rm", "--no-deps", "-T", "pttd", "migrate", "status")
        ssh_down(rc, "migrate status")
        vers = []
        pend = []
        for line in out.splitlines():
            tok = line.split()
            if len(tok) >= 2 and tok[0].isdigit():
                vers.append(int(tok[0]))
                if tok[1] != "applied":
                    pend.append(tok[0])
        if rc != 0 or not vers:
            fail("schema", "migrate status failed or listed no migrations")
        if pend:
            fail("schema", "migrations not applied: " + ", ".join(pend))
        if str(max(vers)) == str(ref_ver):
            row("OK", "schema", "%d migrations applied, top version %d equals production's" % (len(vers), max(vers)))
        else:
            newest_v = max(nights)[2] if nights else None
            prep_t = None
            try:
                prep_t = parse_iso(st.get("start"))
            except (AttributeError, TypeError, ValueError):
                pass
            try:
                ref_int = int(ref_ver)
            except (TypeError, ValueError):
                ref_int = None
            if (ref_int is not None and max(vers) < ref_int and newest_v == max(vers)
                    and bk is not None and prep_t is not None and prep_t > bk):
                exp_ver = max(vers)
                row("WARN", "schema", "top migration %d, production's schema was %s at prepare; the newest nightly is also v%d "
                    "and production was prepared after the backup, so production's schema most likely advanced after the "
                    "backup (a deploy in between). Confirm with the release history" % (max(vers), ref_ver, newest_v))
            else:
                fail("schema", "top migration %d, production's schema version was %s (and not explained by the newest "
                     "nightly's version or by a deploy after the backup)" % (max(vers), ref_ver))

        rc, out, _ = run(*DC, "run", "--rm", "--no-deps", "-T", "pttd", "admin", "devices", "--json")
        ssh_down(rc, "admin devices --json")
        if rc != 0:
            fail("devices", "admin devices --json failed")
        try:
            devs = device_proj(out)
        except (ValueError, KeyError, TypeError):
            fail("devices", "admin devices --json gave no parsable device list")
        if device_hash(devs) == st.get("ref", "device_hash") and len(devs) == st.get("ref", "device_count"):
            row("OK", "devices", "%d devices, identical to production's list (stable columns, hash)" % len(devs))
        else:
            refd = st.get("ref", "devices")
            if not isinstance(refd, dict):
                fail("devices", "%d devices, production had %s, and the state file has no per-id reference to diff"
                     % (len(devs), st.get("ref", "device_count")))
            mine = device_ref(devs)
            missing = sorted(set(refd) - set(mine))  # on production, not in the backup (or enrolled later)
            extra = sorted(set(mine) - set(refd))
            changed, revoked_later = [], []
            for i in sorted(set(refd) & set(mine)):
                if refd[i].get("all") == mine[i]["all"]:
                    continue
                r_rev = refd[i].get("revoked_at")
                late = False
                if refd[i].get("base") == mine[i]["base"] and r_rev and not mine[i]["revoked_at"] and bk is not None:
                    try:
                        late = parse_iso(r_rev) > bk
                    except ValueError:
                        pass
                (revoked_later if late else changed).append(i)
            if missing or extra or changed:
                fail("devices", "device list differs from production's (ids only): in production but not restored: %s; "
                     "restored but not in production: %s; changed: %s%s" % (
                         ", ".join(missing) or "none", ", ".join(extra) or "none", ", ".join(changed) or "none",
                         "; revoked after the backup (benign): " + ", ".join(revoked_later) if revoked_later else ""))
            row("WARN", "devices", "%d device(s) were revoked on production after the backup was taken (ids: %s); "
                "expected, the restored copy still has them active" % (len(revoked_later), ", ".join(revoked_later)))

        if not nights:
            fail("snapshot", "no nightly-*.db in /data/snapshots")
        newest = max(nights)
        if bk is None:
            row("WARN", "snapshot", "newest %s; backup date unknown, age not checked" % newest[1])
        else:
            t = datetime.datetime.strptime(newest[0], "%Y%m%dT%H%M%S").replace(tzinfo=datetime.timezone.utc)
            gap = (bk - t).total_seconds() / 3600
            if gap > 24:
                fail("snapshot", "newest nightly %s is %.1f h older than the backup (limit 24 h)" % (newest[1], gap))
            row("OK", "snapshot", "newest nightly %s is %.1f h before the backup (limit 24 h)" % (newest[1], gap))

        # 4. Backup age at restore time.
        age_h = None
        rd = st.d.get("restore_done")
        if bk is not None and rd:
            try:
                age_h = (parse_iso(rd) - bk).total_seconds() / 3600
            except ValueError:
                pass
        if age_h is None:
            row("WARN", "backup-age", "no restore time recorded by `up`; backup age at restore unknown")
        elif age_h > 25:
            row("WARN", "backup-age", "the backup was %.1f h old when restored (over 25 h)" % age_h)
        else:
            row("OK", "backup-age", "the backup was %.1f h old when restored" % age_h)

        # 5. Serve: pttd alone.
        up = DC + ("up", "-d", "--no-deps", "pttd")
        rc, out, err = run(*up)
        ssh_down(rc, "compose up")
        if rc != 0 and re.search(r"endpoint with name .* already exists|network .* not found", out + err, re.I):
            row("WARN", "serve", "compose reported an existing endpoint/network; removing ptt_default (scratch box) and retrying once")
            run("sudo", "docker", "network", "rm", "ptt_default")
            rc, out, err = run(*up)
            ssh_down(rc, "compose up (retry)")
        if rc != 0:
            fail("serve", "docker compose up -d --no-deps pttd failed")
        got = {}

        def healthy():
            r, o, _ = run(*DC, "exec", "-T", "pttd", "/pttd", "admin", "status", "--json")
            try:
                j = json.loads(o)
            except ValueError:
                return False
            if r == 0 and j.get("db_ok") is True:
                got.update(j)
                return True
            return False

        if not wait_for(healthy, CHECK_TIMEOUT):
            fail("serve", "pttd not healthy (admin status --json db_ok) within %.0f s" % CHECK_TIMEOUT)
        if str(got.get("schema_version")) != str(exp_ver):
            fail("serve", "running pttd reports schema_version %s, expected %s" % (got.get("schema_version"), exp_ver))
        row("OK", "serve", "pttd healthy: db_ok, schema_version %s" % got.get("schema_version"))
        rc, _, _ = run("curl", "-fsS", "-m", "10", "127.0.0.1:9090/internal/status")
        if rc != 0:
            fail("serve", "127.0.0.1:9090/internal/status did not answer 200 (curl rc %d)" % rc)
        row("OK", "status", "/internal/status answered 200")
        rc, out, _ = run("sudo", "docker", "ps", "--format", "{{.Names}}")
        names = out.split()
        if rc != 0 or not names or any("pttd" not in n for n in names):
            fail("containers", "docker ps shows %s; only the pttd container may run" % (", ".join(names) or "nothing"))
        row("OK", "containers", "only %s is running" % ", ".join(names))
        rc, out, _ = run(*DC, "logs", "--tail", "50", "pttd")
        ssh_down(rc, "compose logs")
        loglines = out.splitlines()
        # "FCM not configured" errors are the push code refusing to send: proof the stripping worked.
        stripped = [x for x in loglines if FCM_OFF_RE.search(x)]
        hits = [x.strip() for x in loglines if not FCM_OFF_RE.search(x) and (HC_LOG_RE.search(x) or FCM_LOG_RE.search(x))]
        if hits:
            fail("logs", "%d line(s) show a push or ping attempt, e.g. %s" % (len(hits), hits[0][:160]))
        missing_on = [pat for pat in ("FCM is not configured", "healthchecks ping key not set") if pat not in out]
        if missing_on:
            fail("logs", "startup line(s) not seen in the last 50 pttd log lines: %s; the FCM or Healthchecks keys may be "
                 "present" % ", ".join(repr(m) for m in missing_on))
        row("OK", "logs", "startup lines show FCM and Healthchecks off; no push or ping attempts in the last 50 pttd log lines"
            "%s (matched: %s; %s; successes are not logged)" % (
                "; %d push(es) refused with 'FCM not configured' (stripping worked)" % len(stripped) if stripped else "",
                HC_LOG_RE.pattern, FCM_LOG_RE.pattern))
    except Stop:
        pass
    except Exception as e:  # an unexpected error must never leave a "pass"
        row("FAIL", "internal", "%s: %s" % (type(e).__name__, str(e)[:200]))
    finally:
        # 6 and 7: timing, record, drill-log row (only once the node identity was proven).
        now = datetime.datetime.now(datetime.timezone.utc)
        mins = None
        try:
            mins = (now - parse_iso(st.get("start"))).total_seconds() / 60
        except (AttributeError, TypeError, ValueError):
            pass
        if ident:
            if mins is None:
                row("WARN", "timing", "no start time in the state file")
            elif mins > 60:
                row("WARN", "timing", "%.0f minutes since prepare (target under 60)" % mins)
            else:
                row("OK", "timing", "%.0f minutes since prepare (target under 60)" % mins)
        mine = rows[first:]
        nfail = sum(1 for r in mine if r[0] == "FAIL")
        nwarn = sum(1 for r in mine if r[0] == "WARN")
        result = "pass" if not nfail and not nwarn else ("FAIL" if nfail else "pass with %d warning(s)" % nwarn)
        if ident:
            try:
                bk2 = parse_iso(st.get("backup", "date_created"))
                rd2 = st.d.get("restore_done")
                ref_t = parse_iso(rd2) if rd2 else now
                bage = "%.0f" % ((ref_t - bk2).total_seconds() / 3600)
            except (AttributeError, TypeError, ValueError):
                bage = "?"
            drill = "| %s | %s h | %s min | %s |" % (now.strftime("%Y-%m-%d"), bage, "%.0f" % mins if mins is not None else "?", result)
            row("OK", "drill-log", drill)
            st.d["check"] = {"at": now.isoformat(), "result": result, "drill_row": drill,
                             "rows": [list(r) for r in mine if r[0] != "OK" or r[1] != "drill-log"]}
            st.save()


def cmd_down(a, st):
    need_ready(st)
    v = Vultr(st)
    prod_id = st.get("prod", "id")
    inst = guard_scratch(st, v) if st.get("scratch", "id") else None
    fw = st.get("scratch", "fw_id")
    fwg = None
    fw_code = None
    if fw:
        fw_code, j = v.call("GET", "/v2/firewalls/" + fw)
        fwg = (j or {}).get("firewall_group") if fw_code == 200 else None
        if fwg and fwg.get("description") != LABEL:
            fail("guard", "firewall group %s is not described %s; refusing" % (fw, LABEL))
    if not a.yes:
        sys.stdout.write("Type 'destroy ptt-drill' to delete the scratch instance and firewall group: ")
        sys.stdout.flush()
        if sys.stdin.readline().strip() != "destroy ptt-drill":
            fail("down", "confirmation phrase not typed; nothing changed")
    if inst:
        sid = inst["id"]
        code, _ = v.call("DELETE", "/v2/instances/" + sid)
        if code not in (200, 202, 204):
            fail("down", "delete instance: HTTP %s" % code)
        if not wait_for(lambda: v.call("GET", "/v2/instances/" + sid)[0] == 404, TIMEOUT):
            fail("down", "instance %s still exists after %.0f s" % (sid, TIMEOUT))
        row("OK", "instance", "deleted %s" % sid)
    else:
        row("SKIP", "instance", "no scratch instance")
    fw_gone = not fw or (fwg is None and fw_code == 404)
    if fwg:
        # Vultr may refuse while the instance is still being released: retry with backoff
        code = None
        for n in range(FW_TRIES):
            code, _ = v.call("DELETE", "/v2/firewalls/" + fw)
            if code in (200, 204, 404):
                break
            time.sleep(POLL * (n + 1))
        fw_gone = code in (200, 204, 404)
        row("OK" if fw_gone else "FAIL", "firewall", "delete %s: HTTP %s%s" % (
            fw, code, "" if fw_gone else "; group kept in the state file, run `down` again or delete it in the Vultr console"))
    elif fw and not fw_gone:
        row("FAIL", "firewall", "group %s lookup HTTP %s; kept in the state file, run `down` again" % (fw, fw_code))
    st.d["scratch"] = {} if fw_gone else {"fw_id": fw}
    st.save()

    ts = Tailscale()
    key = st.get("ts_key") or {}
    if ts.ok():
        devs, code = ts.devices()
        d = named(devs or [], exact=LABEL)
        if devs is None:
            row("TODO", "tailscale", "device list HTTP %s; delete device ptt-drill in the admin console" % code)
        elif not d:
            row("OK", "tailscale", "no ptt-drill device to delete")
        else:
            code, _ = ts.call("DELETE", "/api/v2/device/%s" % d[0]["id"])
            if code in (200, 204):
                row("OK", "tailscale", "device ptt-drill deleted")
            else:
                row("TODO", "tailscale", "device delete HTTP %s (needs devices:core write): delete ptt-drill in Machines in the admin console" % code)
        if key.get("id"):
            code, _ = ts.call("DELETE", "/api/v2/tailnet/-/keys/%s" % key["id"])
            if code in (200, 204, 404):
                row("OK", "authkey", "deleted")
            else:
                row("TODO", "authkey", "key delete HTTP %s: revoke the ptt-drill key in Settings > Keys" % code)
        else:
            row("TODO", "authkey", "no key id recorded: revoke the ptt-drill key in Settings > Keys if one was made by hand")
    else:
        row("TODO", "tailscale", "delete device ptt-drill (Machines) and revoke the ptt-drill auth key (Settings > Keys) in the admin console")

    # production untouched
    code, j = v.call("GET", "/v2/instances/" + prod_id)
    pi = (j or {}).get("instance") or {}
    prod_ok = (code == 200 and pi.get("status") == "active" and pi.get("power_status") == "running"
               and pi.get("server_status") == "ok")
    row("OK" if prod_ok else "FAIL", "prod", "Vultr instance %s status %s power %s server_status %s" % (
        prod_id, pi.get("status"), pi.get("power_status"), pi.get("server_status")))
    if ts.token:
        devs, _ = ts.devices()
        pd = named(devs or [], exact="ptt-prod")
        up = len(pd) == 1 and pd[0].get("connectedToControl")
        row("OK" if up else "FAIL", "prod", "Tailscale ptt-prod %s" % ("online" if up else "missing or offline"))
    else:
        row("TODO", "prod", "check Tailscale ptt-prod is online in the admin console")
    domain = sops_get("TOFU_RECORD_NAME")
    if domain:
        code, _ = http("GET", "https://%s/healthz" % domain, timeout=20)
        row("OK" if code == 200 else "FAIL", "prod", "healthz HTTP %s" % code)
    else:
        row("SKIP", "prod", "TOFU_RECORD_NAME not in sops; healthz not checked")
    hk = sops_get("HEALTHCHECKS_API_KEY")
    if hk:
        code, j = http("GET", HC_URL + "/api/v3/checks/", ["X-Api-Key: " + hk])
        checks = (j or {}).get("checks", [])
        if code != 200 or not checks:
            row("FAIL", "prod", "Healthchecks: HTTP %s, %d checks" % (code, len(checks)))
        for c in checks:
            stt = c.get("status")
            if stt in ("up", "new"):
                continue
            row("FAIL" if stt == "down" else "WARN", "prod", "Healthchecks %s: %s" % (c.get("name"), stt))
        if code == 200 and checks:
            notup = ["%s (%s)" % (c.get("slug") or c.get("name"), c.get("status")) for c in checks if c.get("status") != "up"]
            row("OK", "prod", "Healthchecks: %d checks read, %d not up%s" % (
                len(checks), len(notup), (": " + ", ".join(notup) + "; new = never pinged yet") if notup else ""))
    else:
        row("SKIP", "prod", "HEALTHCHECKS_API_KEY not in sops")

    chk = st.d.get("check")
    if chk:
        row("OK" if chk.get("result") == "pass" else "WARN", "check",
            "last `check` at %s: %s" % (chk.get("at"), chk.get("result")))
        row("OK", "drill-log", chk.get("drill_row", ""))
    else:
        row("WARN", "check", "`check` was not run on this drill")
    try:
        t0 = datetime.datetime.fromisoformat(st.get("start"))
        mins = (datetime.datetime.now(datetime.timezone.utc) - t0).total_seconds() / 60
        row("OK", "elapsed", "%.0f minutes since prepare" % mins)
    except (TypeError, ValueError):
        row("WARN", "elapsed", "no start time in the state file")
    if st.d.get("ts_key"):
        st.d["ts_key"]["value"] = None
    st.save()
    row("TODO", "password", "if you set a root password for the drill (--root-password), delete it from the password manager")


# ---------------------------------------------------------------- main

def main():
    ap = argparse.ArgumentParser(add_help=False)
    ap.add_argument("cmd", choices=["prepare", "up", "rescue", "boot", "check", "down", "status"])
    ap.add_argument("--drill-host", default=os.environ.get("PTT_DRILL_HOST", DRILL_NAME))
    ap.add_argument("--state", default=os.path.join(root, ".drill/restore-state.json"))
    ap.add_argument("--ssh-host", default=os.environ.get("PTT_SSH_HOST", "ptt-prod"))
    ap.add_argument("--iso-id", default=None)
    ap.add_argument("--yes", action="store_true", default=False)
    ap.add_argument("--full", action="store_true")
    ap.add_argument("--root-password", action="store_true")
    a = ap.parse_args()
    st = State(a.state)
    try:
        {"prepare": cmd_prepare, "up": cmd_up, "rescue": cmd_rescue, "boot": cmd_boot,
         "check": cmd_check, "down": cmd_down, "status": cmd_status}[a.cmd](a, st)
    except Stop:
        pass
    except RuntimeError as e:
        row("FAIL", "guard", str(e))
    except Exception as e:  # never lose the summary (and never print secrets: type and message only)
        row("FAIL", "internal", "%s: %s" % (type(e).__name__, str(e)[:200]))
    return finish()


if __name__ == "__main__":
    sys.exit(main())
