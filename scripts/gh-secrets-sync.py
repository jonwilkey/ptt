#!/usr/bin/env python3
"""Helper for gh-secrets-sync.sh: report on, or apply, the inventory against GitHub.

Reads the decrypted github.sops.yaml as JSON on stdin. Never prints a value, not even in errors.
A failed gh or sops call gets its own UNKNOWN or ERROR status and a non-zero exit; it is never
reported as "env missing" or "EMPTY".
"""
import argparse
import json
import subprocess
import sys

import yaml

ORDER = ["repository", "production", "release", "maintenance", "local"]


def run(cmd, value=None):
    """Run a command, returning (rc, stdout, stderr). A value goes in on stdin only."""
    p = subprocess.run(
        cmd, input=value, capture_output=True, text=True, check=False
    )
    return p.returncode, p.stdout, p.stderr


def gh_names(repo, kind, scope):
    """Names present in GitHub for this kind and scope, or None when gh failed."""
    sub = "secret" if kind == "secret" else "variable"
    cmd = ["gh", sub, "list", "--json", "name,updatedAt", "-R", repo]
    if scope != "repository":
        cmd += ["--env", scope]
    rc, out, _ = run(cmd)
    if rc != 0:
        return None
    try:
        return {e["name"] for e in json.loads(out or "[]")}
    except (ValueError, KeyError, TypeError):
        return None


def gh_vars(repo, scope):
    """{name: value} of the variables in GitHub for this scope, or None when gh failed."""
    cmd = ["gh", "variable", "list", "--json", "name,value", "-R", repo]
    if scope != "repository":
        cmd += ["--env", scope]
    rc, out, _ = run(cmd)
    if rc != 0:
        return None
    try:
        return {e["name"]: e.get("value", "") for e in json.loads(out or "[]")}
    except (ValueError, KeyError, TypeError):
        return None


class SopsError(Exception):
    pass


def as_text(v):
    if v is None:
        return ""
    if isinstance(v, str):
        return v
    return json.dumps(v)  # an unquoted true/false/number keeps its YAML spelling


def first_line(text, value):
    # Check the whole stderr before truncating, against every line of the value, so neither a
    # multi-line value nor truncation can let a fragment through.
    parts = [p.strip() for p in value.splitlines() if len(p.strip()) >= 4]
    if any(p in text for p in parts):
        return "[redacted]"
    return (text.strip().splitlines() or [""])[0][:200]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--repo", required=True)
    ap.add_argument("--inventory", required=True)
    ap.add_argument("--root", required=True)
    ap.add_argument("--apply", action="store_true")
    ap.add_argument("--only", default="")
    ap.add_argument("--check", action="store_true")
    a = ap.parse_args()
    if a.check and a.apply:
        print("--check and --apply are exclusive", file=sys.stderr)
        return 2

    try:
        stored = json.load(sys.stdin) or {}
    except ValueError:
        print("sops -d failed (no age key? see infra/secrets/README.md)", file=sys.stderr)
        return 1
    inv = yaml.safe_load(open(a.inventory))

    only = [n for n in a.only.split(",") if n]
    unknown = [n for n in only if n not in inv]
    if unknown:
        print("unknown name(s) in --only: " + ", ".join(unknown), file=sys.stderr)
        return 2

    def value_of(name, seen=()):
        """The value, or "" when there is none. Raises SopsError when a from_file decrypt fails."""
        if name in seen:
            return ""
        e = inv[name]
        if e.get("store") == "none":
            return ""
        if e.get("same_as"):
            return value_of(e["same_as"], seen + (name,))
        if e.get("from_file"):
            rc, out, _ = run(["sops", "-d", f"{a.root}/{e['from_file']}"])
            if rc != 0:
                raise SopsError(e["from_file"])
            return out
        return as_text(stored.get(name))

    rc, out, _ = run(["gh", "api", f"repos/{a.repo}/environments", "--paginate",
                      "--jq", ".environments[].name"])
    envs = set(out.split()) if rc == 0 else None

    cache = {}

    def present(kind, scope):
        k = (kind, scope)
        if k not in cache:
            cache[k] = gh_names(a.repo, kind, scope)
        return cache[k]

    vcache = {}

    def vars_in(scope):
        if scope not in vcache:
            vcache[scope] = gh_vars(a.repo, scope)
        return vcache[scope]

    rows = []
    for name, e in inv.items():
        if only and name not in only:
            continue
        for scope in e["scopes"]:
            rows.append((ORDER.index(scope) if scope in ORDER else 99, name, scope, e))
    rows.sort(key=lambda r: (r[0], r[1]))

    counts = {}
    problems = 0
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
        sub = "secret" if kind == "secret" else "variable"
        try:
            val = "" if e.get("store") == "none" else value_of(name)
            err = None
        except SopsError as ex:
            val, err = "", str(ex)
        if scope == "local":
            if err:
                status = f"ERROR (sops -d {err} failed)"
            else:
                status = "local, set in sops" if val.strip() else "optional, empty"
        elif e.get("store") == "none":
            status = "transient (never stored; set by hand when needed)"
        elif scope != "repository" and envs is None:
            status = "UNKNOWN (environments list failed)"
        elif scope != "repository" and scope not in envs:
            if err:
                status = f"ERROR (sops -d {err} failed; environment also missing)"
            else:
                have = "yes" if val.strip() else "no"
                status = f"env missing (value in sops: {have}; create the environment first)"
        elif err:
            status = f"ERROR (sops -d {err} failed)"
        elif val.strip() and a.check:
            if kind == "variable":
                have = vars_in(scope)
                if have is None:
                    status = "UNKNOWN (gh variable list failed)"
                elif name not in have:
                    status = "would set (missing in GitHub)"
                elif have[name] != val:
                    status = "would set (differs from GitHub)"
                else:
                    status = "in sync"
            else:
                names = present(kind, scope)
                if names is None:
                    status = f"UNKNOWN (gh {sub} list failed)"
                elif name in names:
                    status = "in sync"
                else:
                    status = "would set (missing in GitHub)"
        elif val.strip():
            status = "ok-to-set"
            if a.apply:
                cmd = ["gh", sub, "set", name, "-R", a.repo]
                if scope != "repository":
                    cmd += ["--env", scope]
                rc, _, errtxt = run(cmd, val)
                if rc == 0:
                    status = "set"
                else:
                    status = f"FAILED (gh exit {rc}: {first_line(errtxt, val)})"
        else:
            names = present(kind, scope)
            if names is None:
                status = f"UNKNOWN (gh {sub} list failed)"
            elif name in names and kind == "variable" and a.check:
                status = (f"empty in sops but present in GitHub (copy it into sops: "
                          f"gh variable get {name} | scripts/sops-prompt.sh {name})")
            elif name in names and kind == "variable":
                status = f"present in GitHub (readable: gh variable get {name})"
            elif name in names:
                status = ("EMPTY but present in GitHub; value may be lost: "
                          "re-enter or rotate")
            elif not e.get("required", True):
                status = "optional, empty"
            else:
                status = "EMPTY (not in sops)"
        key = status.split(" (")[0].split(";")[0].split(",")[0]
        if key.startswith("EMPTY but"):
            key = "EMPTY but present in GitHub"
        if key.split(" ")[0] in ("UNKNOWN", "ERROR", "FAILED"):
            problems += 1
        elif a.check and (key in ("would set", "EMPTY", "empty in sops but present in GitHub")
                          or key.startswith("EMPTY but")
                          or (key == "env missing" and (val.strip() or e.get("required", True)))):
            problems += 1
        counts[key] = counts.get(key, 0) + 1
        emit(scope, name, kind, status)

    print()
    print("summary (%s): %d entries" % ("apply" if a.apply else "check" if a.check else "report", len(rows)))
    for k in sorted(counts):
        print(f"  {counts[k]:3d}  {k}")
    if problems:
        what = "are not in sync" if a.check else "could not be checked or set; fix the cause and re-run"
        print(f"{problems} entries {what}", file=sys.stderr)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
