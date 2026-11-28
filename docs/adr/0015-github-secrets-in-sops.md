# 0015. Every GitHub secret and variable value lives in one sops file

- Status: Accepted
- Date: 2026-11-27

## Context

GitHub Actions secrets are write-only: once pasted into the settings page, a value cannot be read
back. The runbooks had the admin paste one-time values (API keys, role ARNs, the signing
keystore's passwords, Firebase IDs) straight into GitHub, and only some steps said to keep a copy
in the password manager. Values have been lost this way, and rebuilding the repository's settings
from scratch meant re-deriving or rotating each one.

## Decision

Every GitHub Actions secret and variable value is kept in `infra/secrets/github.sops.yaml`, a
flat YAML mapping encrypted with sops. `infra/secrets/github-inventory.yaml` (plaintext, no
values) lists every name with its kind, scopes (repository or environment), whether it is
required, and where its value comes from. `scripts/gh-secrets-sync.sh` is the only path by which
values reach GitHub: by default it reports what it would do, with `--apply` it sets every
non-empty value, and it never deletes anything. Values with another home (the Healthchecks ping
key in its own sops file) or that are copies of another entry are not duplicated, and a transient
value (`TS_SERVER_AUTH_KEY`) is listed but never stored. A `local` scope holds credentials that
later automation needs but that never go to GitHub.

This amends [0008](0008-sops-secrets-one-admin-recipient.md): `github.sops.yaml` is the exception
to "files under `infra/secrets/` go to admin plus CI". When the second admin key is added, it goes
to this file too, but the CI key never does.

The file is encrypted to the admins' age keys only, not the CI key (`.sops.yaml` creation rules).
CI never needs this file, and a leaked CI key must not expose every credential. The other files
in `infra/secrets/` keep admin plus CI recipients because deploys decrypt them. A CI check
(`scripts/check-secrets-inventory.py`) fails when the workflows, the inventory and the file's
keys disagree.

This amends the spec's "Secrets" section: GitHub-held secrets are sourced from this file.

## Consequences

- One place holds every value, so a lost GitHub setting is re-applied with the sync script
  instead of being re-created by hand. The script's report also shows which values are already
  lost (present in GitHub but empty in sops).
- The repository is public, so the ciphertext is public. This is the same accepted pattern as the
  FCM key ([0008](0008-sops-secrets-one-admin-recipient.md)): the values are safe as long as no
  admin age private key leaks, and key names are visible in plaintext.
- Adding a secret means editing the inventory, the sops file and the workflow together; CI
  enforces it.
- Creating environments, and rewriting the runbooks around this flow, are later changes.
