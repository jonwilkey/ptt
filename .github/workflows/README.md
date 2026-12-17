# .github/workflows/

GitHub Actions workflows. Actions are pinned by commit digest (Renovate keeps them current).

| Workflow | Trigger | What it does |
| --- | --- | --- |
| `ci` | Every PR and push to `main` | Lint, tests, scans, `tofu plan` summary, Ansible lint, compose smoke test |
| `release-please` | Push to `main` | Release PRs; on a server release, calls `server-release` ([ADR 0005](../../docs/adr/0005-release-please-calls-server-release.md)) |
| `server-release` | Called by `release-please`, tag `server-v*`, or manual (tag input) | Image to GHCR, Trivy, smoke test of the pushed image, SBOM and cosign signature, then `deploy-prod` after approval |
| `android-release` | Called by `release-please`, tag `android-v*`, or manual (tag input, `allow_older`) | `build` (environment `release`: the keystore, Firebase values and repository variable `ANDROID_SIGNING_CERT_SHA256`) signs `assembleRelease` and checks the signer and version code; `attach` puts `ptt-<v>.apk` and its `.sha256` on the GitHub Release; `publish` (environment `production`, group `deploy-production`) copies the APK to the host with `publish-apk.sh` and checks `app_latest`. Two approvals ([ADR 0011](../../docs/adr/0011-apk-published-over-the-deploy-path.md)) |
| `deploy-prod` | Called by `server-release` and `rollback-drill` (`workflow_call`) | Deploys an image with Ansible, checks health and runs the smoke test, rolls back automatically on failure, and moves the GHCR tag `deployed` after a successful deploy |
| `rollback-drill` | Manual only, from `main`, input `confirm: break production` | Deploys a deliberately broken build of the running release and passes only if production rolled back ([docs/operations.md](../../docs/operations.md#proving-it-the-rollback-drill)) |
| `weekly-maintenance` | Mondays 03:07 America/Los_Angeles (two UTC crons plus a DST check), or manual from `main` | Rebuilds the running release (the `deployed` image's version, `+maint` dropped) with refreshed base-image digests, same gates as a release, deploys through `deploy-prod` in the reviewer-free `maintenance` environment ([ADR 0012](../../docs/adr/0012-weekly-maintenance-deploys-without-approval.md)), pings `ptt-weekly` |
| `nightly-security` | Daily 13:17 UTC, or manual | Trivy on the `deployed` image, OSV-Scanner and `govulncheck` on `main`; opens, closes and reopens `security` issues for findings a release gate would fail ([ADR 0014](../../docs/adr/0014-nightly-security-reports-release-gate-findings.md)); pings `ptt-security` |
| `ci-retry` | A `ci` run from this repository completes with `failure` (`workflow_run`) | Reruns the failed jobs when every failed job's log shows a transient upstream error (HTTP 429, 5xx, reset or timed-out connection), up to 3 attempts; runs only `main`'s scripts ([ADR 0026](../../docs/adr/0026-ci-reruns-transient-failures.md)) |
| `renovate-retry` | Daily 11:41 UTC, or manual from `main` | Ticks Renovate's rebase/retry checkbox on open Renovate PRs that failed while `main` moved on (`rebaseWhen` is `conflicted`), reruns the failed `ci` jobs of a PR on current `main` that failed on a transient upstream error (up to 6 attempts), pings `ptt-renovate` with the PRs still stuck ([ADR 0021](../../docs/adr/0021-renovate-auto-merges-tools-collections-providers.md), [ADR 0026](../../docs/adr/0026-ci-reruns-transient-failures.md)) |
| `infra` | Push to `main` touching `infra/` (or `deploy/compose.yaml`, `deploy/Caddyfile`), or manual | `tofu plan`, `tofu apply` after approval (only with changes), then `site.yml` after approval |

Shared pieces:

- `.github/actions/docker-daemon-prod` and `.github/actions/compose-smoke` (the compose smoke test
  used by `ci` and `server-release`).
- `.github/actions/setup-buildx` (use it instead of `docker/setup-buildx-action`) and
  `.github/actions/docker-hub-mirror` (jobs that pull Docker Hub images without Buildx): Docker Hub
  pulls go through `mirror.gcr.io`, because anonymous pulls from shared runner IPs hit 429s
  ([ADR 0026](../../docs/adr/0026-ci-reruns-transient-failures.md)), falling back to Docker Hub
  when the mirror fails (`nightly-security` scans Caddy the same way). Both restart Docker,
  as does `docker-daemon-prod`, so run `setup-buildx` after it (a restart breaks an existing
  Buildx builder). Jobs that check out an older tag take them from main
  (`./_main/.github/actions/...`).
- `.github/scripts/`, one script per job step (SSH over Tailscale, rollback, APK publish, health
  check, scheduled-run gates, nightly findings, Renovate retries). Each script's header says what
  it does and `scheduled-test.sh`, `rollback-host-test.sh` and `publish-apk-test.sh` test the ones with logic.

`weekly-maintenance`'s `build`, `scan`, `smoke` and `sign` jobs are copies of `server-release`'s.
When one changes (a Trivy flag, the smoke steps, the signing commands), change the other in the
same pull request; only what is built (the tag's tree with refreshed base digests, version
`<T>+maint.<YYYYMMDD>`) and the signing identity differ.

Repository settings, environments, secrets, and variables: [docs/setup.md](../../docs/setup.md#4-github).
