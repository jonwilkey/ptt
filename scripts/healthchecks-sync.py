#!/usr/bin/env python3
"""Helper for scripts/healthchecks-sync.sh: report or apply infra/healthchecks/checks.yaml.

Reads the API key as the first line of stdin. Never prints it (it is only sent as a header).
Run as `python3 -I`; needs PyYAML.
Switching a check between simple and cron relies on Healthchecks.io switching its kind when the update
carries schedule+tz (or timeout); upstream does, untested here.
"""
import argparse
import json
import sys
import urllib.error
import urllib.request

import yaml

BODY_CAP = 300


class Fail(Exception):
    pass


class Api:
    def __init__(self, base, key):
        self.base = base.rstrip("/")
        self.key = key

    def call(self, method, path, body=None):
        """Return (status, parsed JSON). Raises Fail on a transport error."""
        data = None if body is None else json.dumps(body).encode()
        req = urllib.request.Request(
            f"{self.base}/{path}", data=data, method=method,
            headers={"X-Api-Key": self.key, "Content-Type": "application/json"},
        )
        try:
            with urllib.request.urlopen(req, timeout=20) as r:
                status, raw = r.status, r.read()
        except urllib.error.HTTPError as e:
            status, raw = e.code, e.read()
        except (urllib.error.URLError, OSError) as e:
            raise Fail(f"{method} /{path}: no response ({type(e).__name__})")
        text = raw.decode("utf-8", "replace")
        try:
            return status, json.loads(text) if text.strip() else None
        except ValueError:
            return status, text


def snippet(payload):
    text = payload if isinstance(payload, str) else json.dumps(payload)
    return text[:BODY_CAP]


def read_get(api, path):
    status, payload = api.call("GET", path)
    if status == 401:
        raise Fail("HTTP 401: key rejected (use the project's API key from Project Settings > API Access)")
    if status != 200:
        raise Fail(f"GET /{path}: HTTP {status} {snippet(payload)}")
    if not isinstance(payload, dict):
        raise Fail(f"GET /{path}: HTTP 200 but the body is not a JSON object: {snippet(payload)}")
    return payload


def desired_fields(check):
    if "schedule" in check:
        return ["name", "schedule", "tz", "grace"]
    return ["name", "timeout", "grace"]


def desired_value(check, field):
    return check["slug"] if field == "name" else check[field]


def desired_body(check, channels):
    body = {"name": check["slug"], "slug": check["slug"], "grace": check["grace"], "channels": channels}
    if "schedule" in check:
        body.update(schedule=check["schedule"], tz=check["tz"])
    else:
        body["timeout"] = check["timeout"]
    return body


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--checks", required=True)
    ap.add_argument("--api", required=True)
    ap.add_argument("--apply", action="store_true")
    ap.add_argument("--only", default="")
    a = ap.parse_args()

    key = sys.stdin.readline().strip()
    with open(a.checks) as f:
        spec = yaml.safe_load(f)
    channels = spec.get("channels", "*")
    wanted = {c["slug"]: c for c in spec["checks"]}
    only = [s for s in a.only.split(",") if s]
    for s in only:
        if s not in wanted:
            print(f"unknown slug: {s} (known: {', '.join(wanted)})", file=sys.stderr)
            return 2
    slugs = [s for s in wanted if not only or s in only]

    api = Api(a.api, key)
    try:
        listing = read_get(api, "checks/").get("checks", [])
    except Fail as e:
        print(f"healthchecks: {e}", file=sys.stderr)
        return 1
    by_slug = {c.get("slug"): c for c in listing}
    readonly = any("uuid" not in c for c in listing)

    all_channels = None
    if not readonly:
        try:
            all_channels = {c["id"] for c in read_get(api, "channels/").get("channels", [])}
        except Fail as e:
            msg = str(e)
            if msg.startswith("HTTP 401") and not listing:
                msg = ("HTTP 401 on /channels/: the key may be read-only; use a read-write key "
                       "from Project Settings > API Access")
            print(f"healthchecks: {msg}", file=sys.stderr)
            return 1

    drift = False
    todo = []  # (slug, "create" | uuid)
    for slug in slugs:
        want = wanted[slug]
        have = by_slug.get(slug)
        if have is None:
            print(f"CREATE {slug}")
            drift = True
            todo.append((slug, None))
            continue
        diffs = []
        for field in desired_fields(want):
            actual, desired = have.get(field), desired_value(want, field)
            if actual == desired:
                print(f"OK     {slug} {field} {actual}")
            else:
                print(f"UPDATE {slug} {field}: {actual} -> {desired}")
                diffs.append(field)
        if channels == "*":
            if readonly:
                print(f"OK     {slug} channels (not visible to a read-only key)")
            else:
                have_ch = {c for c in (have.get("channels") or "").split(",") if c}
                missing = all_channels - have_ch
                if missing:
                    print(f"UPDATE {slug} channels: {len(have_ch & all_channels)} -> all {len(all_channels)}")
                    diffs.append("channels")
                else:
                    print(f"OK     {slug} channels all {len(all_channels)}")
        if diffs:
            drift = True
            todo.append((slug, have.get("uuid")))
    if not only:
        for slug in sorted(set(by_slug) - set(wanted)):
            print(f"EXTRA  {slug} (in the project, not in the file; left alone)")

    if not a.apply:
        if drift:
            print("out of date; run scripts/healthchecks-sync.sh --apply")
        return 1 if drift else 0
    if not todo:
        print("nothing to apply")
        return 0
    if readonly:
        print("healthchecks: --apply needs a read-write API key; this key is read-only "
              "(Project Settings > API Access, then scripts/sops-prompt.sh HEALTHCHECKS_API_KEY)",
              file=sys.stderr)
        return 1
    for slug, uuid in todo:
        body = desired_body(wanted[slug], channels)
        path = "checks/" if uuid is None else f"checks/{uuid}"
        try:
            status, payload = api.call("POST", path, body)
        except Fail as e:
            print(f"healthchecks: {slug}: {e}", file=sys.stderr)
            return 1
        if status not in (200, 201):
            print(f"healthchecks: {slug}: POST /{path.split('/')[0]}/ failed: HTTP {status} {snippet(payload)}",
                  file=sys.stderr)
            return 1
        print(f"APPLIED {'create' if uuid is None else 'update'} {slug}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
