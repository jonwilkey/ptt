#!/usr/bin/env python3
"""Helper for scripts/tailscale-policy-sync.sh: report, apply or pull the policy.

Reads secrets itself with `sops -d --extract` (argv carries only field names) and sends them only
in HTTPS request bodies; never prints them. Run as `python3 -I`; needs PyYAML.
"""
import argparse
import difflib
import json
import os
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request

import yaml

BODY_CAP = 600
PLACEHOLDER_FMT = "${%s}"
ADMIN_FIELD = "TAILSCALE_ADMIN_LOGINS"


class Fail(Exception):
    pass


# ---- HuJSON reading and rendering -------------------------------------------------------------

def scan(text):
    """Split HuJSON text into (kind, start, end): kind is string, comment or other (one char)."""
    out = []
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if c == '"':
            j = i + 1
            while j < n and text[j] != '"':
                j += 2 if text[j] == "\\" else 1
            if j >= n:
                raise Fail("unterminated string in policy file")
            out.append(("string", i, j + 1))
            i = j + 1
        elif text.startswith("//", i):
            j = text.find("\n", i)
            j = n if j < 0 else j
            out.append(("comment", i, j))
            i = j
        elif text.startswith("/*", i):
            j = text.find("*/", i + 2)
            if j < 0:
                raise Fail("unterminated /* comment in policy file")
            out.append(("comment", i, j + 2))
            i = j + 2
        else:
            out.append(("other", i, i + 1))
            i += 1
    return out


def hujson_to_json(text):
    """Return plain JSON text: comments removed, trailing commas dropped."""
    toks = [(k, text[s:e]) for k, s, e in scan(text) if k != "comment"]
    parts = []
    for idx, (kind, piece) in enumerate(toks):
        if kind == "other" and piece == ",":
            nxt = next((p for k, p in toks[idx + 1:] if not (k == "other" and p.isspace())), "")
            if nxt in ("]", "}"):
                continue
        parts.append(piece)
    return "".join(parts)


def parse_hujson(text):
    try:
        return json.loads(hujson_to_json(text))
    except ValueError as e:
        raise Fail(f"policy file is not valid HuJSON: {e}")


def placeholders(text):
    """Return [(start, end, name)] for string elements that are a ${NAME} placeholder.

    A string containing "${" that is not a whole array element is an error.
    """
    toks = [t for t in scan(text) if t[0] != "comment" and not text[t[1]:t[2]].isspace()]
    found = []
    for idx, (kind, s, e) in enumerate(toks):
        if kind != "string" or "${" not in text[s:e]:
            continue
        raw = text[s:e]
        prev = text[toks[idx - 1][1]:toks[idx - 1][2]] if idx else ""
        nxt = text[toks[idx + 1][1]:toks[idx + 1][2]] if idx + 1 < len(toks) else ""
        if not (raw.startswith('"${') and raw.endswith('}"') and raw.count("${") == 1
                and prev in ("[", ",") and nxt in (",", "]")):
            raise Fail(f"unsupported placeholder {raw}: it must be a whole array element")
        found.append((s, e, raw[3:-2]))
    return found


def render(text, values):
    """Expand each "${FIELD}" element to the quoted values; values maps name -> [str]."""
    for s, e, name in reversed(placeholders(text)):
        vals = values.get(name)
        if not vals:
            raise Fail(f"placeholder ${{{name}}} has no values")
        text = text[:s] + ", ".join(json.dumps(v) for v in vals) + text[e:]
    return text


def pretty(obj):
    return json.dumps(obj, indent=2, sort_keys=True) + "\n"


def diff(live, want):
    return "".join(difflib.unified_diff(
        pretty(live).splitlines(True), pretty(want).splitlines(True), "live", "file"))


def unrender(obj, logins):
    """Replace every array element that is one of logins by the placeholder (once per array)."""
    if isinstance(obj, dict):
        return {k: unrender(v, logins) for k, v in obj.items()}
    if isinstance(obj, list):
        out = []
        for v in obj:
            if isinstance(v, str) and v in logins:
                v = PLACEHOLDER_FMT % ADMIN_FIELD
                if v in out:
                    continue
            out.append(unrender(v, logins))
        return out
    return obj


def count_at(obj):
    if isinstance(obj, dict):
        return sum(count_at(v) for v in obj.values())
    if isinstance(obj, list):
        return sum(count_at(v) for v in obj)
    return 1 if isinstance(obj, str) and "@" in obj else 0


# ---- secrets ------------------------------------------------------------------------------------

def sops_field(sops_file, name):
    """The field's value; "" when it is empty. Fail when sops itself fails (no key, bad file)."""
    try:
        r = subprocess.run(["sops", "-d", "--extract", f'["{name}"]', sops_file],
                           capture_output=True, text=True, timeout=60)
    except (OSError, subprocess.TimeoutExpired):
        raise Fail(f"sops -d failed for {name} (not run); check your age key")
    if r.returncode != 0 and f"component ['{name}'] not found" in r.stderr:
        return ""  # a local field may be absent from sops; callers treat it as empty
    if r.returncode != 0:
        raise Fail(f"sops -d failed for {name} (rc {r.returncode}); check your age key")
    return r.stdout.strip()


def local_fields(inventory):
    with open(inventory) as f:
        inv = yaml.safe_load(f) or {}
    return {k for k, v in inv.items() if isinstance(v, dict) and v.get("scopes") == ["local"]}


def field_values(sops_file, local, name):
    if name not in local:
        raise Fail(f"unknown placeholder ${{{name}}}: not an inventory entry with scopes: [local]")
    vals = [v.strip() for v in sops_field(sops_file, name).split(",") if v.strip()]
    if not vals:
        raise Fail(f"{name} is empty; fill it with: scripts/sops-prompt.sh {name}")
    if name == ADMIN_FIELD and any("@" not in v for v in vals):
        print(f"warning: a {name} entry has no @ (a mistyped login?)", file=sys.stderr)
    return vals


# ---- API ----------------------------------------------------------------------------------------

def snippet(raw):
    return raw.decode("utf-8", "replace")[:BODY_CAP]


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        raise urllib.error.HTTPError(req.full_url, code, msg, headers, fp)


OPENER = urllib.request.build_opener(NoRedirect)


class Api:
    def __init__(self, base):
        self.base = base.rstrip("/")
        self.token = None

    def call(self, method, path, body=None, headers=None):
        """Return (status, response headers, raw body). Raises Fail on a transport error."""
        h = dict(headers or {})
        if self.token:
            h["Authorization"] = "Bearer " + self.token
        req = urllib.request.Request(self.base + path, data=body, method=method, headers=h)
        try:
            with OPENER.open(req, timeout=30) as r:
                return r.status, r.headers, r.read()
        except urllib.error.HTTPError as e:
            if 300 <= e.code < 400:
                raise Fail(f"{method} {path}: unexpected redirect (HTTP {e.code}); not following")
            return e.code, e.headers, e.read()
        except (urllib.error.URLError, OSError) as e:
            raise Fail(f"{method} {path}: no response ({type(e).__name__})")

    def login(self, client_id, secret):
        body = urllib.parse.urlencode({
            "grant_type": "client_credentials", "client_id": client_id, "client_secret": secret,
        }).encode()
        status, _, raw = self.call(
            "POST", "/api/v2/oauth/token", body,
            {"Content-Type": "application/x-www-form-urlencoded"})
        try:
            token = json.loads(raw)["access_token"]
        except (ValueError, KeyError, TypeError):
            raise Fail(f"OAuth token request failed: HTTP {status} (check the OAuth client)")
        if status != 200 or not token:
            raise Fail(f"OAuth token request failed: HTTP {status}")
        self.token = token

    def get_policy(self):
        status, headers, raw = self.call(
            "GET", "/api/v2/tailnet/-/acl", headers={"Accept": "application/json"})
        if status != 200:
            raise Fail(f"GET policy: HTTP {status} {snippet(raw)}")
        etag = headers.get("ETag")
        try:
            return json.loads(raw), etag
        except ValueError:
            raise Fail("GET policy: response is not JSON")

    def validate(self, text):
        """Pass only on 200 with an empty body or a JSON object without message/data/errors."""
        status, _, raw = self.call(
            "POST", "/api/v2/tailnet/-/acl/validate", text.encode(),
            {"Content-Type": "application/hujson"})
        msg = snippet(raw)
        if status != 200:
            raise Fail(f"validate failed: HTTP {status} {msg}")
        try:
            data = json.loads(raw) if raw.strip() else {}
        except ValueError:
            raise Fail(f"validate: unexpected response {msg}")
        if not isinstance(data, dict):
            raise Fail(f"validate: unexpected response {msg}")
        if any(k in data for k in ("message", "data", "errors")):
            raise Fail(f"validate failed: {msg}")

    def post_policy(self, text, etag):
        headers = {"Content-Type": "application/hujson", "If-Match": etag}
        status, _, raw = self.call("POST", "/api/v2/tailnet/-/acl", text.encode(), headers)
        if status == 412:
            raise Fail("HTTP 412: the policy was edited (console?) since it was read; "
                       "run again to see the new diff")
        if status != 200:
            raise Fail(f"POST policy: HTTP {status} {snippet(raw)}")


# ---- main ---------------------------------------------------------------------------------------

def connect(args):
    cid = sops_field(args.sops_file, "TAILSCALE_OAUTH_CLIENT_ID")
    sec = sops_field(args.sops_file, "TAILSCALE_OAUTH_SECRET")
    if not cid or not sec:
        raise Fail("no OAuth client; fill it with: scripts/sops-prompt.sh "
                   "TAILSCALE_OAUTH_CLIENT_ID TAILSCALE_OAUTH_SECRET")
    api = Api(args.api)
    api.login(cid, sec)
    return api


def run(args):
    local = local_fields(args.inventory)
    if args.mode == "pull":
        logins = set(field_values(args.sops_file, local, ADMIN_FIELD))
        if os.path.exists(args.pull_path):
            raise Fail(f"{args.pull_path} exists; not overwriting")
        live, _ = connect(args).get_policy()
        try:
            fd = os.open(args.pull_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        except OSError as e:
            raise Fail(f"cannot create {args.pull_path}: {e.strerror}")
        pulled = unrender(live, logins)
        with os.fdopen(fd, "w") as f:
            f.write(pretty(pulled))
        left = count_at(pulled)
        if left:
            print(f"warning: {left} strings with @ remain (logins not in {ADMIN_FIELD}?); "
                  "replace them before committing", file=sys.stderr)
        print(f"wrote {args.pull_path} (comments are not kept; merge the changes into the file)")
        return 0

    with open(args.policy) as f:
        src = f.read()
    values = {name: field_values(args.sops_file, local, name) for _, _, name in placeholders(src)}
    text = render(src, values)
    want = parse_hujson(text)
    api = connect(args)
    live, etag = api.get_policy()
    if live == want:
        print("OK: the live policy matches infra/tailscale/policy.hujson")
        return 0
    print(diff(live, want), end="")
    if args.mode == "report":
        print("DRIFT: the live policy differs; "
              "scripts/tailscale-policy-sync.sh --apply replaces it")
        return 1
    if not etag:
        raise Fail("GET policy: no ETag; refusing an unconditional replace")
    api.validate(text)
    print("validate: OK (policy tests passed)")
    api.post_policy(text, etag)
    print("applied: the live policy now matches infra/tailscale/policy.hujson")
    return 0


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--mode", choices=["report", "apply", "pull"], required=True)
    p.add_argument("--policy", required=True)
    p.add_argument("--inventory", required=True)
    p.add_argument("--sops-file", required=True)
    p.add_argument("--api", required=True)
    p.add_argument("--pull-path")
    args = p.parse_args()
    try:
        return run(args)
    except Fail as e:
        print(f"error: {e}", file=sys.stderr)
        return 1
    except OSError as e:
        print(f"error: {e.strerror}: {e.filename}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
