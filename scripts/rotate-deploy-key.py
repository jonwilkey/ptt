#!/usr/bin/env python3
"""Helper for rotate-deploy-key.sh: text edits of the base_deploy_ssh_keys list in site.yml.

Only the list entries (lines "  - ssh-... comment" under a column-0 "base_deploy_ssh_keys:"; the
items may be indented or sit at column 0) are added or removed; every other byte of the file, comments and formatting included, is left alone.
The result is verified with PyYAML before and after writing: the list must be exactly the expected
entries and every other top-level key must be unchanged; otherwise the file is restored (or never
written) and the exit code is non-zero. Files are written atomically (temp file in the same
directory, then os.replace). A file with CRLF line endings is refused.

Subcommands (FILE is the site.yml path):
  list FILE                 one line per entry: "<comment>\t<key type and blob>" (comment may be "-")
  add FILE "<type> <blob> <comment>"    append the entry after the last one (no-op when present)
  keep-newest FILE          keep only the newest entry whose comment is ptt-ci-deploy-<YYYYMMDD>;
                            EVERY other entry (any non-dated comment, extra deploy keys) is dropped
  runs-after - T            gh "run list" JSON on stdin: ids of runs updated at or after T, newest first
  updated-at - NAME         gh "secret list --json name,updatedAt" JSON on stdin: updatedAt of NAME
  job-green - T             gh "run view --json jobs" JSON on stdin: exit 0 when the job named
                            "ansible (site.yml)" concluded success (skipped does not count) and
                            started after T (secrets are resolved when the job starts)
Exit codes: 0 done, 1 failed (message on stderr; FILE unchanged or restored), 2 bad usage.
"""

import json
import os
import re
import sys
import tempfile
from datetime import datetime, timedelta

import yaml

KEY = "base_deploy_ssh_keys"
HEADER = re.compile(r"^" + KEY + r":[ \t]*(#.*)?$")
ITEM = re.compile(r"^([ \t]*)-[ \t]+(\S.*?)[ \t]*$")
DATED = re.compile(r"^ptt-ci-deploy-(\d{8})$")


class Fail(Exception):
    pass


def locate(lines):
    """Return (header index, [(line index, indent, entry text)])."""
    if "\r" in "".join(lines):
        raise Fail("site.yml has CRLF line endings; convert it to LF first (e.g. dos2unix)")
    heads = [i for i, ln in enumerate(lines) if HEADER.match(ln.rstrip("\n"))]
    if len(heads) != 1:
        if re.search(r"^" + KEY + r":[ \t]*[\[\"'|>]", "".join(lines), re.M):
            raise Fail(f"{KEY} is not a plain block list; edit it by hand")
        raise Fail(f"{KEY}: expected exactly one block list, found {len(heads)}")
    items = []
    for i in range(heads[0] + 1, len(lines)):
        ln = lines[i].rstrip("\n")
        if not ln.strip() or ln.lstrip().startswith("#"):
            continue
        m = ITEM.match(ln)
        if not m:
            break
        items.append((i, m.group(1), m.group(2)))
    if not items:
        raise Fail(f"{KEY} has no entries to work from")
    return heads[0], items


def comment_of(entry):
    parts = entry.split(None, 2)
    return parts[2] if len(parts) > 2 else ""


def blob_of(entry):
    return " ".join(entry.split(None, 2)[:2])


def load(text):
    try:
        data = yaml.safe_load(text)
    except yaml.YAMLError as e:
        raise Fail(f"site.yml does not parse: {type(e).__name__}") from None
    if not isinstance(data, dict) or not isinstance(data.get(KEY), list):
        raise Fail(f"site.yml has no {KEY} list")
    return data


def verify(old_text, new_text, expected):
    old, new = load(old_text), load(new_text)
    if new[KEY] != expected:
        raise Fail(f"verification failed: {KEY} is not the expected list")
    for k in set(old) | set(new):
        if k != KEY and old.get(k) != new.get(k):
            raise Fail(f"verification failed: top-level key {k} changed")


def write(path, old_text, new_text, expected):
    verify(old_text, new_text, expected)
    path = os.path.realpath(path)  # a symlinked site.yml stays a symlink to the updated file
    d = os.path.dirname(path)
    fd, tmp = tempfile.mkstemp(dir=d, prefix=".site.yml.")
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="") as f:
            f.write(new_text)
        os.chmod(tmp, os.stat(path).st_mode & 0o7777)
        with open(tmp, encoding="utf-8", newline="") as f:
            verify(old_text, f.read(), expected)
        os.replace(tmp, path)
    except BaseException:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise


JOB = "ansible (site.yml)"


def runs_after(raw, t):
    """Ids of runs updated at or after t, newest first (ISO-8601 UTC strings compare
    lexicographically). A job that started after t belongs to a run updated after t."""
    runs = json.loads(raw)
    return [str(r["databaseId"]) for r in sorted(runs, key=lambda r: r["updatedAt"], reverse=True)
            if r["updatedAt"] >= t]


def updated_at(raw, name):
    for sec in json.loads(raw):
        if sec.get("name") == name:
            return sec["updatedAt"]
    raise KeyError(name)


def _ts(s):
    return datetime.fromisoformat(str(s).replace("Z", "+00:00"))


def job_green(raw, t):
    """A successful ansible job that started at least 60 s after t: a job gets its secrets when
    a runner takes it, a second or more before the startedAt it reports."""
    jobs = json.loads(raw).get("jobs", [])
    limit = _ts(t) + timedelta(seconds=60)
    return any(j.get("name") == JOB and j.get("conclusion") == "success"
               and _ts(j.get("startedAt", "")) >= limit for j in jobs)


def main(argv):
    if len(argv) < 3:
        print(__doc__, file=sys.stderr)
        return 2
    cmd, path = argv[1], argv[2]
    if cmd == "runs-after" and len(argv) == 4:
        try:
            print("\n".join(runs_after(sys.stdin.read(), argv[3])))
        except (ValueError, KeyError, TypeError) as e:
            print(f"rotate-deploy-key: bad gh run list JSON: {type(e).__name__}", file=sys.stderr)
            return 1
        return 0
    if cmd == "updated-at" and len(argv) == 4:
        try:
            print(updated_at(sys.stdin.read(), argv[3]))
        except (ValueError, KeyError, TypeError, AttributeError) as e:
            print(f"rotate-deploy-key: cannot find {argv[3]} in the gh secret list "
                  f"({type(e).__name__})", file=sys.stderr)
            return 1
        return 0
    if cmd == "job-green" and len(argv) == 4:
        try:
            return 0 if job_green(sys.stdin.read(), argv[3]) else 1
        except (ValueError, AttributeError, TypeError):
            return 1
    try:
        with open(path, encoding="utf-8", newline="") as f:
            text = f.read()
        lines = text.splitlines(keepends=True)
        _, items = locate(lines)
        entries = [e for _, _, e in items]
        if load(text)[KEY] != entries:
            raise Fail(f"{KEY} entries are not plain scalars; edit it by hand")
        if cmd == "list" and len(argv) == 3:
            for e in entries:
                print(f"{comment_of(e) or '-'}\t{blob_of(e)}")
            return 0
        if cmd == "add" and len(argv) == 4:
            new = " ".join(argv[3].split())
            if len(new.split()) < 2:
                raise Fail("not a public key line")
            if blob_of(new) in [blob_of(e) for e in entries]:
                return 0
            last_i, indent, _ = items[-1]
            ln = lines[last_i]
            if not ln.endswith("\n"):
                lines[last_i] = ln + "\n"
            lines.insert(last_i + 1, f"{indent}- {new}\n")
            write(path, text, "".join(lines), entries + [new])
            return 0
        if cmd == "keep-newest" and len(argv) == 3:
            dated = [(DATED.match(comment_of(e)).group(1), n, e)
                     for n, (_, _, e) in enumerate(items) if DATED.match(comment_of(e))]
            if not dated:
                raise Fail("no ptt-ci-deploy-<date> entry to keep")
            keep = max(dated)[2]
            drop = {i for i, _, e in items if e != keep}
            new_lines = [ln for i, ln in enumerate(lines) if i not in drop]
            write(path, text, "".join(new_lines), [keep])
            return 0
        print(__doc__, file=sys.stderr)
        return 2
    except (Fail, OSError) as e:
        print(f"rotate-deploy-key: {e}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
