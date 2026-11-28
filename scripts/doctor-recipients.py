#!/usr/bin/env python3
"""Compare each infra/secrets/*.sops.* file's age recipients with the matching .sops.yaml rule.

Used by scripts/doctor.sh (check "sops"). Reads only the unencrypted `sops` metadata block of each
file; nothing is decrypted. Prints one line per file: "ok <name>" or "bad <name>: <reason>".
Usage: python3 -I scripts/doctor-recipients.py ROOT [SECRETS_DIR]
Exit codes: 0 all match, 1 a mismatch or unreadable file, 2 bad usage.
"""
import json
import re
import sys
from pathlib import Path

import yaml


def recipients_of(path: Path):
    text = path.read_text()
    try:
        doc = json.loads(text)
    except ValueError:
        doc = yaml.safe_load(text)
    return {e["recipient"] for e in doc["sops"]["age"]}


def rule_recipients(rule):
    return {r.strip() for r in re.split(r"[,\s]+", rule.get("age", "")) if r.strip()}


def main(argv):
    if len(argv) not in (2, 3):
        print("usage: doctor-recipients.py ROOT [SECRETS_DIR]", file=sys.stderr)
        return 2
    root = Path(argv[1])
    secrets = Path(argv[2]) if len(argv) == 3 else root / "infra/secrets"
    rules = yaml.safe_load((root / ".sops.yaml").read_text())["creation_rules"]
    bad = 0
    files = sorted(p for p in secrets.glob("*.sops.*") if p.is_file())
    if not files:
        print("bad (none): no *.sops.* files found")
        return 1
    for f in files:
        rel = f"infra/secrets/{f.name}"
        rule = next((r for r in rules if re.search(r["path_regex"], rel)), None)
        try:
            have = recipients_of(f)
        except Exception as e:  # noqa: BLE001 - report any parse failure per file
            print(f"bad {f.name}: cannot read sops metadata ({type(e).__name__})")
            bad += 1
            continue
        if rule is None:
            print(f"bad {f.name}: no creation rule matches")
            bad += 1
            continue
        want = rule_recipients(rule)
        if have == want:
            print(f"ok {f.name}")
        else:
            print(f"bad {f.name}: recipients differ from .sops.yaml "
                  f"({len(have - want)} extra, {len(want - have)} missing); run sops updatekeys")
            bad += 1
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
