#!/usr/bin/env python3
"""Keep infra/secrets/github-inventory.yaml, the workflows and github.sops.yaml in step (ADR 0015).

Fails when: a secrets.X / vars.X used by a workflow is missing from the inventory or has the wrong
kind; a non-local entry is used by no workflow; github.sops.yaml's keys differ from the stored
entries; a same_as / from_file target is missing; a scope is invalid. Prints names only.
Run with: python3 -I scripts/check-secrets-inventory.py
"""
import re
import sys
from pathlib import Path

import yaml

root = Path(__file__).resolve().parent.parent
SCOPES = {"repository", "production", "release", "maintenance", "local"}
errors = []

inv = yaml.safe_load((root / "infra/secrets/github-inventory.yaml").read_text())
sops = yaml.safe_load((root / "infra/secrets/github.sops.yaml").read_text())

used = {}
for wf in sorted((root / ".github/workflows").glob("*.y*ml")):
    for m in re.finditer(r"\b(secrets|vars)\.([A-Z][A-Z0-9_]*)\b", wf.read_text()):
        if m.group(2) != "GITHUB_TOKEN":
            used.setdefault(m.group(2), set()).add("secret" if m.group(1) == "secrets" else "variable")

for name, kinds in sorted(used.items()):
    if name not in inv:
        errors.append(f"{name}: used by a workflow but missing from the inventory")
    elif inv[name].get("kind") not in kinds or len(kinds) > 1:
        errors.append(f"{name}: kind {inv[name].get('kind')} does not match workflow use {sorted(kinds)}")

stored = set()
for name, e in inv.items():
    if e.get("kind") not in ("secret", "variable"):
        errors.append(f"{name}: kind must be secret or variable")
    scopes = e.get("scopes") or []
    if not scopes or not set(scopes) <= SCOPES:
        errors.append(f"{name}: invalid scopes {scopes}")
    if "local" in scopes and scopes != ["local"]:
        errors.append(f"{name}: local cannot be combined with other scopes")
    if "local" not in scopes and name not in used:
        errors.append(f"{name}: in the inventory but used by no workflow")
    if "same_as" in e and e["same_as"] not in inv:
        errors.append(f"{name}: same_as target {e['same_as']} is not in the inventory")
    if "from_file" in e and not (root / e["from_file"]).is_file():
        errors.append(f"{name}: from_file {e['from_file']} does not exist")
    if not any(k in e for k in ("from_file", "same_as")) and e.get("store") != "none":
        stored.add(name)

keys = {k for k in sops if k != "sops"}
for k in sorted(keys - stored):
    errors.append(f"{k}: in github.sops.yaml but not a stored inventory entry")
for k in sorted(stored - keys):
    if inv[k].get("scopes") == ["local"]:
        continue  # a local entry may be absent from sops (the scripts treat it as empty)
    errors.append(f"{k}: stored inventory entry missing from github.sops.yaml")

if errors:
    print("secrets inventory drift:")
    for e in errors:
        print("  " + e)
    sys.exit(1)
print(f"secrets inventory ok: {len(inv)} entries, {len(used)} used by workflows, {len(stored)} stored")
