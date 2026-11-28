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

## Filling `github.sops.yaml` from local config

`scripts/secrets-fill-local.sh [--force] [--only NAME,..] [--google-services PATH]` fills the
fields whose values already exist on the admin's machine: `TOFU_STATE_BUCKET`, `TOFU_ZONE_NAME`,
`TOFU_RECORD_NAME` and `TOFU_ADMIN_USERS` (from the gitignored bootstrap and prod
`terraform.tfvars`, parsed with `tofu console`), `ANSIBLE_SITE_VARS` (the byte-exact `site.yml`),
`AWS_TOFU_PLAN_ROLE_ARN` and `AWS_TOFU_APPLY_ROLE_ARN` (read-only `tofu output` of the bootstrap
state, with a private `TF_DATA_DIR`; needs AWS credentials, skip with `--only`) and
`PTT_FIREBASE_*` (from `--google-services` or `ptt.firebase.*` in `~/.gradle/gradle.properties`).
By default only empty fields are filled; `--force` overwrites. It prints one line per field and
never a value. The tofu steps run on a copy of the bootstrap module (its `*.tf` files and lock
file, no override files, no state) with `TF_CLI_ARGS*`, `TF_WORKSPACE`, `TF_ENCRYPTION` and
`TF_CLI_CONFIG_FILE` removed from the environment. If `google-services.json` has several
clients, pass `--firebase-package NAME` to pick one. `PTT_FILL_DEBUG=1` echoes tofu's stderr on
failure, and HCL diagnostics can quote lines of the tfvars, so that output may contain values:
use it only on a private terminal.

## Generating the release keystore

`scripts/new-release-keystore.sh` creates the Android release key in a temporary directory and
stores `ANDROID_KEYSTORE_BASE64`, `ANDROID_KEYSTORE_PASSWORD`, `ANDROID_KEY_ALIAS` and
`ANDROID_SIGNING_CERT_SHA256` in `github.sops.yaml` (`ANDROID_KEY_PASSWORD` stays empty). It
refuses when the keystore field is already set and has no `--force`: replacing the release key
breaks updates for every installed phone. It prints the public SHA-1 and SHA-256 fingerprints
for the Firebase API key restriction.
