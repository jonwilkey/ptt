#!/usr/bin/env python3
"""Helper for gh-secrets-sync.sh: report on, or apply, the inventory against GitHub.

Reads the decrypted github.sops.yaml as JSON on stdin. Never prints a value, not even in errors.
"""
import argparse
import json
import subprocess
import sys

import yaml

ORDER = ["repository", "production", "release", "maintenance", "local"]


def run(cmd, value=None):
    """Run a command, returning (rc, stdout). A value goes in on stdin only."""
    p = subprocess.run(
        cmd, input=value, capture_output=True, text=True, check=False
    )
    return p.returncode, p.stdout


def gh_names(repo, kind, scope):
    sub = "secret" if kind == "secret" else "variable"
    cmd = ["gh", sub, "list", "--json", "name,updatedAt", "-R", repo]
    if scope != "repository":
        cmd += ["--env", scope]
    rc, out = run(cmd)
    if rc != 0:
        return None
    return {e["name"] for e in json.loads(out or "[]")}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--repo", required=True)
    ap.add_argument("--inventory", required=True)
    ap.add_argument("--root", required=True)
    ap.add_argument("--apply", action="store_true")
    ap.add_argument("--only", default="")
    a = ap.parse_args()

    stored = json.load(sys.stdin) or {}
    inv = yaml.safe_load(open(a.inventory))

    only = [n for n in a.only.split(",") if n]
    unknown = [n for n in only if n not in inv]
    if unknown:
        print("unknown name(s) in --only: " + ", ".join(unknown), file=sys.stderr)
        return 2

    def value_of(name, seen=()):
        if name in seen:
            return ""
        e = inv[name]
        if e.get("store") == "none":
            return ""
        if e.get("same_as"):
            return value_of(e["same_as"], seen + (name,))
        if e.get("from_file"):
            rc, out = run(["sops", "-d", f"{a.root}/{e['from_file']}"])
            return out if rc == 0 else ""
        v = stored.get(name, "")
        return v if isinstance(v, str) else str(v)

    rc, out = run(["gh", "api", f"repos/{a.repo}/environments", "--paginate",
                   "--jq", ".environments[].name"])
    envs = set(out.split()) if rc == 0 else set()

    cache = {}

    def present(kind, scope):
        k = (kind, scope)
        if k not in cache:
            cache[k] = gh_names(a.repo, kind, scope)
        return cache[k]

    rows = []
    for name, e in inv.items():
        if only and name not in only:
            continue
        for scope in e["scopes"]:
            rows.append((ORDER.index(scope) if scope in ORDER else 99, name, scope, e))
    rows.sort(key=lambda r: (r[0], r[1]))

    counts = {}
    failed = 0
    width = max((len(r[1]) for r in rows), default=10)
    last_scope = None

    def emit(scope, name, kind, status):
        nonlocal last_scope
        if scope != last_scope:
            print(f"== {scope}")
            last_scope = scope
        print(f"  {name:<{width}}  {kind:<8}  {status}")

    for _, name, scope, e in rows:
        kind = e["kind"]
        if scope == "local":
            status = ("local, set in sops" if value_of(name).strip()
                      else "optional, empty")
        elif e.get("store") == "none":
            status = "transient (never stored; set by hand when needed)"
        elif scope != "repository" and scope not in envs:
            status = "env missing (skipped; create the environment first)"
        else:
            val = value_of(name)
            if val.strip():
                status = "ok-to-set"
                if a.apply:
                    sub = "secret" if kind == "secret" else "variable"
                    cmd = ["gh", sub, "set", name, "-R", a.repo]
                    if scope != "repository":
                        cmd += ["--env", scope]
                    rc, _ = run(cmd, val)
                    if rc == 0:
                        status = "set"
                    else:
                        status = f"FAILED (gh exit {rc})"
                        failed += 1
            else:
                names = present(kind, scope)
                if names is not None and name in names:
                    status = ("EMPTY but present in GitHub — value may be lost: "
                              "re-enter or rotate")
                elif not e.get("required", True):
                    status = "optional, empty"
                else:
                    status = "EMPTY (not in sops)"
        key = status.split(" (")[0].split(" —")[0].split(",")[0]
        counts[key] = counts.get(key, 0) + 1
        emit(scope, name, kind, status)

    print()
    print("summary (%s): %d entries" % ("apply" if a.apply else "report", len(rows)))
    for k in sorted(counts):
        print(f"  {counts[k]:3d}  {k}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
