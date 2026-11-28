# infra/secrets/

Production secrets encrypted with sops using age keys (one per admin). Only encrypted files are
ever committed here — **never commit plaintext**. Decrypted working copies (`*.dec.*`,
`*.plain.*`) are git-ignored.

Contents: the FCM service-account key, `fcm-service-account.sops.json`, created by
[docs/runbooks/firebase-setup.md](../../docs/runbooks/firebase-setup.md), and the Healthchecks.io
project ping key, `healthchecks-ping-key.sops.txt` (a bare value, listed with
`dest: healthchecks-ping-key`; see docs/operations.md, "Configuration"). `github.sops.yaml` holds every GitHub secret and variable value;
`github-inventory.yaml` (plaintext, no values) says what each field is, and
`scripts/gh-secrets-sync.sh` pushes them to GitHub (report by default, `--apply` to set).
Each deployed file is listed in
`app_secrets` (see `infra/ansible/inventory/group_vars/prod/main.yml`) to be deployed. Removing
an entry from `app_secrets` does not remove the decrypted file from `/opt/ptt/secrets/` on the
host; delete it by hand (this applies to the FCM key too).

Name each file `<name>.sops.<ext>`, where `<ext>` is the plaintext's format, because sops picks
its file format from the extension: `.json` for a JSON document (stored as encrypted JSON
values), `.txt` for a bare value such as a token (`.txt` is not a format sops knows, so it stores
the whole file as one encrypted blob and decrypts it byte for byte). Encrypt with
`sops --encrypt --filename-override infra/secrets/<name>.sops.<ext> --output <name>.sops.<ext> <plaintext>`:
the root `.sops.yaml` picks the recipients by path, and sops matches that path against the input
file, not `--output`, so the override is required. `github.sops.yaml` goes to the admin age key only (CI never needs it, and a
leaked CI key must not expose every credential; [ADR 0015](../../docs/adr/0015-github-secrets-in-sops.md));
every other `infra/secrets/*.sops.*` file goes to the admin key plus the CI key (docs/runbooks/github-setup.md,
"The CI age key"), because CI decrypts those during deploys (only one admin key for now:
[ADR 0008](../../docs/adr/0008-sops-secrets-one-admin-recipient.md)). Each encrypted file records its
recipients' age public keys in its `sops` metadata; public keys are safe to publish. After
changing a rule or a recipient in `.sops.yaml`, re-encrypt each affected file with
`sops updatekeys <file>`. The ping key is a bare value with no trailing newline, so
encrypt it as binary:
`sops -e --filename-override infra/secrets/healthchecks-ping-key.sops.txt --input-type binary --output-type binary <plain> > infra/secrets/healthchecks-ping-key.sops.txt`.
Edit later with `sops edit <name>.sops.<ext>`. Name decrypted working copies `*.dec.*` or `*.plain.*` so git ignores
them, and delete them when done.
