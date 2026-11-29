#!/usr/bin/env python3
"""Parsing helpers for scripts/rollback-drill.sh (run as python3 -I). Reads JSON on stdin.

Each subcommand prints simple lines on stdout; exit 0 means the input parsed, 1 means it did not.
  manifest             image manifest: "config <digest>"; image index: "child <digest>" (first real platform)
  label                image config: the release version from org.opencontainers.image.version
  status               admin status --json: key=value lines (db_ok, schema, binary_schema, version, sessions)
  state-get FILE KEY   one string/number from the state file (empty when missing)
  state-set FILE K=V.. merge the pairs into the state file (mode 600)
  pick-run SINCE       run id of the OLDEST run created at or after SINCE (ISO UTC) in a gh run list JSON
  busy NAME...         gh run list JSON (workflowName,status): "name(status)" for active runs of the NAMEs
  jobids               run jobs JSON: the job ids, one per line
  jobspan              run jobs JSON: whole minutes from the deploy jobs' first start to last completion
  runinfo              gh run view JSON: "status conclusion createdAt updatedAt url"
  annotations          check-run annotations JSON: "snapshot", "unknown" or "none" per the deploy scripts' warnings;
                       "error" (exit 1) when the input is not a JSON array
  flips START          Healthchecks flips JSON: "ok" when a down flip is followed by an up flip, else
                       "nodown" (no down flip) or "noup" (down but no up flip yet)
  find-check NAME      Healthchecks checks list JSON: the check's uuid or unique_key
  minutes A B          whole minutes between two ISO UTC times
"""

import json
import os
import re
import sys
from datetime import datetime, timezone

VERSION_RE = re.compile(r"^([0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?)(\+.*)?$")


def load():
    try:
        return json.load(sys.stdin)
    except ValueError:
        sys.exit(1)


def ts(s):
    return datetime.fromisoformat(s.replace("Z", "+00:00")).astimezone(timezone.utc)


def main(argv):
    cmd, args = argv[1], argv[2:]
    if cmd == "manifest":
        d = load()
        if isinstance(d.get("config"), dict) and d["config"].get("digest"):
            print("config", d["config"]["digest"])
            return 0
        for m in d.get("manifests", []):
            plat = m.get("platform", {})
            if plat.get("os") not in (None, "unknown") and m.get("digest"):
                print("child", m["digest"])
                return 0
        return 1
    if cmd == "label":
        d = load()
        label = (d.get("config", {}).get("Labels") or {}).get("org.opencontainers.image.version", "")
        m = VERSION_RE.match(label)
        if not m:
            print("bad-label")
            return 1
        print(m.group(1))
        return 0
    if cmd == "status":
        d = load()
        print("db_ok=%s" % ("1" if d.get("db_ok") is True else "0"))
        print("schema=%s" % d.get("schema_version", ""))
        print("binary_schema=%s" % d.get("binary_schema_version", ""))
        print("version=%s" % d.get("version", ""))
        print("sessions=%s" % d.get("active_sessions", ""))
        return 0
    if cmd == "state-get":
        try:
            with open(args[0]) as f:
                v = json.load(f).get(args[1], "")
        except (OSError, ValueError):
            v = ""
        print(v)
        return 0
    if cmd == "state-set":
        path = args[0]
        try:
            with open(path) as f:
                d = json.load(f)
        except (OSError, ValueError):
            d = {}
        for pair in args[1:]:
            k, _, v = pair.partition("=")
            d[k] = v
        os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as f:
            json.dump(d, f, indent=2, sort_keys=True)
            f.write("\n")
        return 0
    if cmd == "pick-run":
        since = ts(args[0])
        best = None
        for r in load():
            created = ts(r["createdAt"])
            if created >= since and (best is None or created < best[0]):
                best = (created, r["databaseId"])
        if best is None:
            return 1
        print(best[1])
        return 0
    if cmd == "runinfo":
        d = load()
        print(d.get("status", ""), d.get("conclusion") or "-", d.get("createdAt", ""), d.get("updatedAt", ""), d.get("url", ""))
        return 0
    if cmd == "annotations":
        found = "none"
        try:
            data = json.load(sys.stdin)
        except ValueError:
            data = None
        if not isinstance(data, list):
            print("error")
            return 1
        for a in data:
            msg = (a.get("message") or "") + " " + (a.get("title") or "")
            if "NO PRE-MIGRATION SNAPSHOT" in msg:
                found = "snapshot"
                break
            if "COULD NOT TELL WHETHER THE DEPLOY MIGRATED" in msg:
                found = "unknown"
        print(found)
        return 0
    if cmd == "flips":
        start = ts(args[0])
        seen_down = False
        data = load()
        # The live v3 API wraps the list ({"flips": [...]}); the docs show a bare list. Accept both.
        if isinstance(data, dict):
            data = data.get("flips")
        if not isinstance(data, list) or not all(isinstance(f, dict) and "timestamp" in f for f in data):
            return 1
        for f in sorted(data, key=lambda x: ts(x["timestamp"])):
            if ts(f["timestamp"]) < start:
                continue
            if f.get("up") == 0:
                seen_down = True
            elif f.get("up") == 1 and seen_down:
                print("ok")
                return 0
        print("noup" if seen_down else "nodown")
        return 0
    if cmd == "busy":
        names = set(args)
        states = {"in_progress", "queued", "pending", "requested", "waiting"}
        out = []
        for r in load():
            if r.get("workflowName") in names and r.get("status") in states:
                out.append("%s(%s)" % (r["workflowName"], r["status"]))
        print(" ".join(sorted(set(out))))
        return 0
    if cmd == "jobids":
        for j in load().get("jobs", []):
            print(j["id"])
        return 0
    if cmd == "jobspan":
        # Minutes from the first start to the last completion of the deploy jobs (the approval wait
        # is not part of a job's started_at..completed_at).
        spans = [j for j in load().get("jobs", []) if str(j.get("name", "")).startswith("deploy") and j.get("started_at") and j.get("completed_at")]
        if not spans:
            return 1
        first = min(ts(j["started_at"]) for j in spans)
        last = max(ts(j["completed_at"]) for j in spans)
        print(max(0, round((last - first).total_seconds() / 60)))
        return 0
    if cmd == "find-check":
        for c in load().get("checks", []):
            if c.get("name") == args[0] or c.get("slug") == args[0]:
                ident = c.get("uuid") or c.get("unique_key") or ""
                if ident:
                    print(ident)
                    return 0
        return 1
    if cmd == "minutes":
        print(max(0, round((ts(args[1]) - ts(args[0])).total_seconds() / 60)))
        return 0
    return 2


if __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.exit(2)
    sys.exit(main(sys.argv))
