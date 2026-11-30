# docs/runbooks/

Step-by-step operational runbooks, expanding the runbook table in `docs/spec.md`.

| Runbook | When |
| --- | --- |
| [../setup.md](../setup.md) | Once: the one ordered setup guide (lives in `docs/` because it is the entry point rather than an incident procedure) |
| [operations.md](operations.md) | When something breaks, for key rotation, and the maintenance calendar |
| [rollback-drill.md](rollback-drill.md) | Yearly: break production on purpose and watch it roll back |
| [restore-drill.md](restore-drill.md) | Yearly: restore a Vultr backup onto an isolated scratch VPS |
| [phones.md](phones.md) | When a phone is added or replaced; before releases that touch alerting, answering or audio |
| [emulator.md](emulator.md) | When verifying an app change locally: headless emulator against a local server |
| [../how-to-use.md](../how-to-use.md) | One printed page for the family: how to page, answer and talk |

## Scripts

All scripts are in `scripts/`; each prints its usage with `--help`. "Read-only" means it changes nothing
unless the flag in the third column is given.

| Script | What it does | Read-only or writes | When to run |
| --- | --- | --- | --- |
| `doctor.sh` | One OK/WARN/FAIL/SKIP row per check: tools, sops, secrets, github, rotation, local, deploy, public, healthchecks (`--quick`, `--only`) | Read-only | Before and after infra or secrets work, and monthly |
| `gh-secrets-sync.sh` | Compares `infra/secrets/github.sops.yaml` with GitHub secrets and variables | Report; `--apply` writes to GitHub | After any change to the encrypted secrets |
| `secrets-fill-local.sh` | Fills empty fields of the encrypted secrets from values already on the admin's machine | Writes the encrypted file (empty fields only) | During setup |
| `sops-prompt.sh` | Types console-issued secrets into the encrypted file without clipboard or shell history | Writes the encrypted file | Setup and key rotation |
| `new-release-keystore.sh` | Generates the Android release signing key and stores it in the encrypted secrets | Writes the encrypted file | Once, at setup |
| `rotate-deploy-key.sh` | Two-phase rotation of the CI deploy SSH key | Writes local config, GitHub and the VPS | Yearly, or when the key leaks |
| `github-configure.sh` | Makes repository settings match `infra/github/settings.yaml` | Report; `--apply` writes to GitHub | Setup, and after a settings change |
| `healthchecks-sync.sh` | Makes the Healthchecks.io checks match `infra/healthchecks/checks.yaml` | Report; `--apply` writes to Healthchecks.io | Setup, and after a check change |
| `tailscale-policy-sync.sh` | Keeps the tailnet policy equal to `infra/tailscale/policy.hujson` | Report; `--apply` writes to Tailscale; `--pull PATH` writes a local file | Setup, and after a policy change |
| `rollback-drill.sh` | `pre`, `start`, `verify` for the [rollback drill](rollback-drill.md) | `pre` and `verify` read-only; `start` dispatches the drill | Yearly drill |
| `restore-drill.sh` | `prepare`, `up`, `rescue`, `boot`, `status`, `check`, `down` for the [restore drill](restore-drill.md) | Creates and removes only what it made: `prepare` writes local state and a Tailscale auth key, `up` creates the firewall group and the scratch instance, `down` removes them; `status` is read-only; `check` is not read-only (it starts `pttd` on the scratch host) | Yearly drill |
| `restore-drill-rescue.sh` | Runs inside the rescue ISO on the scratch instance only: strips production's identity from the restored disk (`restore-drill.sh rescue` prints the command) | Writes the scratch disk only | Yearly drill, step 3 |
| `emulator.sh` | Headless Android emulator helper: `setup`, `start`, `stop`, `install`, `launch`, `reset-app`, `shot`, `ui`, `tap`, `type`, `wait-text`, `push`, `notifications` (see [emulator.md](emulator.md)) | Writes the AVD and SDK packages (`setup`), `.scratch/emulator/`, and app data on the emulator | When verifying an app change |
| `dev-server.sh` | Local `pttd` with fake FCM: `start`, `stop`, `status`, `bootstrap`, `fake-fcm`, `logs` | Writes `.scratch/dev-server/` only | With `emulator.sh` |
| `emulator-smoke.sh` | End-to-end emulator check: enroll, fake urgent page, cancel, screenshot | Starts the emulator and a fresh local server; wipes the app's data on the emulator | Before trusting an app change, or after touching the harness |
| `setup-hooks.sh` | Installs the git hooks (public-repo hygiene) into the clone's shared hooks directory | Writes the clone's hooks | Once per clone, and when `.githooks/` changes |
| `check-secrets-inventory.py` | Fails when the secrets inventory, the workflows and `github.sops.yaml` disagree | Read-only | Before a secrets or workflow change; runs in `test-scripts.sh` |
| `check-doc-links.py` | Checks relative links and anchors in every tracked Markdown file | Read-only | Before a docs change; runs in `test-scripts.sh` |
| `check.sh`, `stop-daemons.sh`, `refresh-locks.sh`, `pr-status.sh` | Developer tooling for builds, Gradle daemons, lockfiles and PRs (see `CLAUDE.md`) | Local only (`pr-status.sh` reads GitHub) | While developing |
