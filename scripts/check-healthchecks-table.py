#!/usr/bin/env python3
"""Fail when infra/healthchecks/checks.yaml differs from the operations.md Healthchecks.io table.

Usage: python3 -I scripts/check-healthchecks-table.py <checks.yaml> <operations.md>
Reads the Slug, Schedule and Grace columns ("period 5 min", "cron `0 2 * * *`, America/Los_Angeles",
"1 h"). Exit codes: 0 match, 1 mismatch or unparsable table.
"""
import re
import sys

import yaml

UNITS = {"min": 60, "h": 3600}


def seconds(text):
    m = re.fullmatch(r"(\d+) (min|h)", text.strip())
    if not m:
        raise ValueError(f"cannot parse duration {text!r}")
    return int(m.group(1)) * UNITS[m.group(2)]


def table_rows(md):
    rows, on, cols = [], False, {}
    for line in md.splitlines():
        if line.startswith("| Slug |"):
            on = True
            cols = {c.strip(): i for i, c in enumerate(line.strip().strip("|").split("|"))}
            continue
        if on:
            if not line.startswith("|"):
                break
            cells = [c.strip() for c in line.strip().strip("|").split("|")]
            if cells[0].startswith("---"):
                continue
            rows.append({name: cells[i] for name, i in cols.items()})
    return rows


def main():
    with open(sys.argv[1]) as f:
        spec = yaml.safe_load(f)
    with open(sys.argv[2]) as f:
        rows = table_rows(f.read())
    want = {}
    for row in rows:
        slug = row["Slug"].strip("`")
        sched, grace = row["Schedule"], row["Grace"]
        m = re.fullmatch(r"cron `([^`]+)`, (\S+)", sched)
        if m:
            want[slug] = {"schedule": m.group(1), "tz": m.group(2), "grace": seconds(grace)}
        else:
            m = re.fullmatch(r"period (.+)", sched)
            if not m:
                print(f"cannot parse schedule {sched!r} for {slug}", file=sys.stderr)
                return 1
            want[slug] = {"timeout": seconds(m.group(1)), "grace": seconds(grace)}
    have = {c["slug"]: {k: v for k, v in c.items() if k != "slug"} for c in spec["checks"]}
    if not want:
        print("no Healthchecks.io table found", file=sys.stderr)
        return 1
    bad = False
    for slug in sorted(set(want) | set(have)):
        if want.get(slug) != have.get(slug):
            print(f"mismatch {slug}: operations.md {want.get(slug)} vs checks.yaml {have.get(slug)}")
            bad = True
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
