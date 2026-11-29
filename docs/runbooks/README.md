# docs/runbooks/

Step-by-step operational runbooks, expanding the runbook table in `docs/spec.md`.

| Runbook | When |
| --- | --- |
| [../setup.md](../setup.md) | Once: the one ordered setup guide (lives in `docs/` because it is the entry point rather than an incident procedure) |
| [operations.md](operations.md) | When something breaks, for key rotation, and the maintenance calendar |
| [rollback-drill.md](rollback-drill.md) | Milestone 6 exit check, then yearly: break production on purpose and watch it roll back |
| [restore-drill.md](restore-drill.md) | Milestone 6 exit check, then yearly: restore a Vultr backup onto an isolated scratch VPS |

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
| `tailscale-policy-sync.sh` | Keeps the tailnet policy equal to `infra/tailscale/policy.hujson` | Report; `--apply` writes to Tailscale | Setup, and after a policy change |
| `rollback-drill.sh` | `pre`, `start`, `verify` for the [rollback drill](rollback-drill.md) | `pre` and `verify` read-only; `start` dispatches the drill | Yearly drill |
| `restore-drill.sh` | `prepare`, `up`, `rescue`, `boot`, `status`, `check`, `down` for the [restore drill](restore-drill.md) | Creates and removes only the scratch VPS and auth key it made; `status` and `check` read-only | Yearly drill |
| `check-doc-links.py` | Checks relative links and anchors in every tracked Markdown file | Read-only | Before a docs change; runs in `test-scripts.sh` |
| `check.sh`, `stop-daemons.sh`, `refresh-locks.sh`, `pr-status.sh` | Developer tooling for builds, Gradle daemons, lockfiles and PRs (see `CLAUDE.md`) | Local only (`pr-status.sh` reads GitHub) | While developing |
