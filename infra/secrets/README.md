# infra/secrets/

Production secrets encrypted with sops using age keys (one per admin). Only encrypted files are
ever committed here — **never commit plaintext**. Decrypted working copies (`*.dec.*`,
`*.plain.*`) are git-ignored.

Contents: the FCM service-account key, `fcm-service-account.sops.json`, created by
[docs/setup.md](../../docs/setup.md#24-firebase-and-the-fcm-service-account), and the Healthchecks.io
project ping key, `healthchecks-ping-key.sops.txt` (a bare value, listed with
`dest: healthchecks-ping-key`; see docs/operations.md, "Configuration"). `github.sops.yaml` holds every GitHub secret and variable value;
`github-inventory.yaml` (plaintext, no values) says what each field is, and
`scripts/gh-secrets-sync.sh` pushes them to GitHub (report by default, `--apply` to set).
`scripts/github-configure.sh` sets the repository, branch, ruleset, environment and workflow
settings the same way (desired state in `infra/github/settings.yaml`; the environment admins come
from the local `GITHUB_ADMIN_LOGINS`, empty = the repo owner); secrets go in with the sync
script.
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
every other `infra/secrets/*.sops.*` file goes to the admin key plus the CI key (docs/setup.md section 4.4,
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

## Typing a console-issued secret into sops

`scripts/sops-prompt.sh NAME [NAME...]` reads each value from the terminal with echo off and
stores it in `github.sops.yaml` (`sops set`, never via argv). Each NAME must be a stored field
in the inventory (not `transient`, `from_file` or `same_as`). Fields marked `multiline: true`
in the inventory are read until a line holding a single `.` or end of input. Trailing
whitespace on every line is stripped (it prints a warning, never the value), empty input is
refused, and an already-set field asks `replace? [y/N]` first. Use it for any value a console
shows once (Tailscale OAuth client, cloud API keys), then push with
`scripts/gh-secrets-sync.sh --apply --only NAME,..`.

## Rotating the deploy SSH key

`scripts/rotate-deploy-key.sh start|finish|status [--yes]` rotates the CI deploy key in two
phases so CI can log in at every step. The base role installs `base_deploy_ssh_keys`
exclusively, and the `infra` workflow runs `site.yml` from the GitHub secret `ANSIBLE_SITE_VARS`,
so the server must learn the new public key before GitHub gets the new private key.

1. `start`: generates an ed25519 pair (comment `ptt-ci-deploy-<YYYYMMDD>`) in a temp dir,
   appends the public key to `base_deploy_ssh_keys` in the local `site.yml` (old key kept),
   stores the private key in the local-scope sops field `DEPLOY_SSH_KEY_NEXT` (never pushed by a
   full `gh-secrets-sync.sh --apply`; `--yes` replaces a stale one that has no dated entry),
   refreshes `ANSIBLE_SITE_VARS` in sops and pushes only that secret. After a successful push
   it records GitHub's own `updatedAt` of that secret in the local sops field
   `DEPLOY_SSH_KEY_NEXT_PUSHED_AT`. `start --resume` redoes the refresh, push and record after
   a failure; until it succeeds `finish` refuses.
2. Run the infra workflow: `gh workflow run infra.yml --ref main`. If the plan shows changes,
   approve the `tofu apply (prod)` job FIRST, otherwise `ansible (site.yml)` is skipped. Then
   approve `ansible (site.yml)` in `production` and wait until it is green.
3. `finish`: first checks (read-only, via `gh`) that `ansible (site.yml)` concluded `success`
   (skipped does not count) in a main run whose job started after `DEPLOY_SSH_KEY_NEXT_PUSHED_AT`;
   otherwise it refuses before pushing anything. It also refuses unless PUSHED_AT is set, the
   production secret is not older than it, and sops `ANSIBLE_SITE_VARS` holds the new key. The job
   must have started at least 60 s after PUSHED_AT (a runner gets its secrets a moment before the
   reported start). `--i-ran-site-yml` overrides only the green-run check (prints a warning) for a
   `site.yml` run made from a laptop. It then copies NEXT to `DEPLOY_SSH_KEY`, pushes it,
   keeps only the newest `ptt-ci-deploy-*` entry, refreshes and pushes `ANSIBLE_SITE_VARS`, and
   empties PUSHED_AT and then NEXT. If it fails after that point it prints the recovery command
   `scripts/secrets-fill-local.sh --force --only ANSIBLE_SITE_VARS && scripts/gh-secrets-sync.sh --apply --only ANSIBLE_SITE_VARS`;
   after running it you still re-run `finish` (it resumes, then empties NEXT and PUSHED_AT);
   `status` shows the rotation as pending until then. Run infra once more; it logs in with the new key and removes
   the old public key. Confirm it is green.
4. `status` lists the entries by comment and fingerprint, whether the sops private keys match
   one, and any extra entries.

`keep-newest` drops every entry that is not a dated `ptt-ci-deploy-*` one, so a second deploy
key in `base_deploy_ssh_keys` is removed by `finish`; `status` lists it under "extra entries".
When the `maintenance` environment does not exist yet, the scripts remind you to sync
`DEPLOY_SSH_KEY` and `TS_OAUTH_*` there once it does. CRLF `site.yml` files are refused; zero-indent
list items are supported.

`site.yml` is edited as text, touching only the `base_deploy_ssh_keys` item lines (comments and
the rest of the file stay byte-identical; `base_admin_users[].ssh_keys` is never touched). Each edit
is verified with PyYAML (expected list, all other keys unchanged); on failure the file is
restored. Paths are overridable with `PTT_SITE_VARS` and `PTT_SOPS_FILE`.
