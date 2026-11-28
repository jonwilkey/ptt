# Runbook: GitHub settings for CI/CD

The repository settings, secrets, and variables that the `ci`, `release-please`,
`server-release` (with `deploy-prod`), `android-release`, `rollback-drill`, `weekly-maintenance`, `nightly-security`,
and `infra` workflows need, and the
order of the first deploy. Values come from [infra-bootstrap.md](infra-bootstrap.md) and the
steps below; keep each one in the shared password-manager vault, never in the repository.

The repository and its Actions logs are public, so every identifying value is a **secret**
(GitHub masks secret values in logs), even ones that are not confidential (bucket name, domain,
user names). Only the two on/off switches are variables.

## 1. Repository settings

**Settings > General > Pull Requests**: allow squash merging (Conventional Commit PR titles
become the changelog).

**Settings > Branches** (or a ruleset) for `main`:

- Require a pull request before merging.
- Require status checks to pass: `server`, `server-image`, `actionlint`, `osv-scanner`,
  `gitleaks`, `OpenTofu fmt and validate`, `Ansible (syntax check, ansible-lint)`,
  `compose-smoke`. (`OpenTofu plan (prod)` is conditional; do not require it.)
- Do not allow force pushes or deletion.

**Settings > Actions > General**:

- Actions permissions: allow actions and reusable workflows (every third-party action is pinned
  by commit SHA).
- Workflow permissions: **Read repository contents and packages permissions** (the default for
  `GITHUB_TOKEN`; each job asks for what it needs).
- **Allow GitHub Actions to create and approve pull requests: on.** release-please opens its
  release PRs with `GITHUB_TOKEN`.
- Fork pull request workflows: **Require approval for all external contributors**.

**Settings > Rules > Rulesets > New tag ruleset** (optional): target `server-v*` and
`android-v*`, restrict updates and deletions, and add the repository admin role to the bypass
list. A pushed `server-v*` tag starts a release; with only admins having write access this is
already limited to admins. Do not restrict creations unless release-please (acting as GitHub
Actions) can still create tags, or releases stop.

## 2. The `production` environment

**Settings > Environments > New environment** `production` (if
[infra-bootstrap.md](infra-bootstrap.md) step 7 already created it, edit it):

- **Required reviewers:** both admins. Any one approval releases the job (spec: "either admin's
  approval").
- **Prevent self-review: off.** With it on, the admin who merged a release PR could not approve
  its deploy, so a deploy would always need the other admin. Turn it on if you want two-person
  approval and accept that one admin alone cannot ship.
- **Deployment branches and tags: Selected branches and tags**, with two rules:
  - Branch `main`: release-please's calls of `server-release`, manual `server-release` runs
    (they run from `main`), `rollback-drill`, and the `infra` workflow.
  - Tag `server-v*`: `server-release` runs started by pushing a tag.
  - Tag `android-v*`: `android-release` runs started by pushing a tag (its `publish` job). Its
    runs from release-please and by hand run from `main`.

Jobs that use it: `deploy-prod` / `deploy (production)` (called by `server-release` and
`rollback-drill`), `android-release` / `publish to the server`, `infra` / `apply`,
`infra` / `ansible`. Each waits for an approval before it
starts.

## 2a. The `release` environment

Holds the Android signing keystore. **Settings > Environments > New environment** `release`:

- **Required reviewers:** both admins (the first of the two approvals an Android release needs;
  the second is `production`, which publishes the APK).
- **Prevent self-review: off**, for the same reason as `production`.
- **Deployment branches and tags: Selected branches and tags**, with two rules:
  - Branch `main`: release-please's calls of `android-release` and manual runs.
  - Tag `android-v*`: runs started by pushing a tag.

Jobs that use it: `android-release` / `build and sign`. Only that job can read the environment
secrets below, and nothing else in the repository can read them.

Also add the tag rule `android-v*` to the `production` environment (section 2): `android-release`
/ `publish to the server` runs there.

**Create the release keystore** on a trusted laptop (once; the APK's signing certificate can
never change without every phone reinstalling the app):

```sh
cd "$(mktemp -d)"
keytool -genkeypair -keystore ptt-release.jks -alias ptt -keyalg RSA -keysize 4096 \
  -validity 10000 -dname "CN=Family PTT"
keytool -list -keystore ptt-release.jks -alias ptt | grep SHA-256   # certificate fingerprint
base64 -w0 ptt-release.jks                                           # ANDROID_KEYSTORE_BASE64
```

Keep `ptt-release.jks` and its passwords in the password-manager vault (a lost keystore means a
new app identity), then delete the local copy.

## 3. Secrets and variables

Create repository secrets under **Settings > Secrets and variables > Actions > Secrets**, and
environment secrets under **Settings > Environments > production > Environment secrets**.
Environment secrets are readable only by jobs that passed the approval gate.

| Name | Scope | Used by | Value comes from |
| --- | --- | --- | --- |
| `VULTR_API_KEY_PLAN` | Repository secret | `ci` tofu-plan, `infra` plan | infra-bootstrap.md step 1.3 (plan key) |
| `AWS_TOFU_PLAN_ROLE_ARN` | Repository secret | `ci` tofu-plan, `infra` plan | `plan_role_arn` from the bootstrap `tofu output` |
| `TOFU_STATE_BUCKET` | Repository secret | `ci` tofu-plan, `infra` plan and apply | The state bucket name |
| `TOFU_ZONE_NAME` | Repository secret | `ci` tofu-plan, `infra` plan and apply | The Route 53 zone, e.g. `example.com` |
| `TOFU_RECORD_NAME` | Repository secret | `ci` tofu-plan, `infra` plan and apply | The server's name, e.g. `ptt.example.com` |
| `TOFU_ADMIN_USERS` | Repository secret | `ci` tofu-plan, `infra` plan and apply | JSON list, infra-bootstrap.md step 7 |
| `VULTR_API_KEY` | `production` secret | `infra` apply | infra-bootstrap.md step 1.2 (apply key) |
| `AWS_TOFU_APPLY_ROLE_ARN` | `production` secret | `infra` apply | `apply_role_arn` from the bootstrap `tofu output` |
| `TS_SERVER_AUTH_KEY` | `production` secret, **optional** | `infra` apply (`TF_VAR_tailscale_auth_key`) | A one-time `tag:ptt-server` auth key (infra-bootstrap.md step 6). Create it only just before an apply that creates or replaces the server, and delete it afterwards. |
| `TS_OAUTH_CLIENT_ID` | `production` secret | `deploy-prod` deploy, `infra` ansible | Section 4 |
| `TS_OAUTH_SECRET` | `production` secret | `deploy-prod` deploy, `infra` ansible | Section 4 |
| `DEPLOY_SSH_KEY` | `production` secret | `deploy-prod` deploy, `infra` ansible | Section 5 (private half) |
| `PTT_DOMAIN` | `production` secret | `deploy-prod` deploy (Ansible `ptt_domain`, `/healthz`, smoke test), `infra` ansible (`/healthz`, smoke test) | The server's name, the same value as `TOFU_RECORD_NAME` |
| `ANSIBLE_SITE_VARS` | `production` secret | `infra` ansible | The full YAML content of `infra/ansible/inventory/group_vars/prod/site.yml` (section 6) |
| `SOPS_AGE_KEY` | `production` secret, **required** (prod `app_secrets` lists the FCM key) | `deploy-prod` deploy, `infra` ansible (only the `ansible-playbook` step) | The CI age identity (section 6, "The CI age key") |
| `ANDROID_KEYSTORE_BASE64` | `release` secret | `android-release` build | `base64 -w0` of the release keystore (section 2a) |
| `ANDROID_KEYSTORE_PASSWORD` | `release` secret | `android-release` build | The keystore password |
| `ANDROID_KEY_ALIAS` | `release` secret | `android-release` build | The key alias (`ptt` in section 2a) |
| `ANDROID_KEY_PASSWORD` | `release` secret, **optional** | `android-release` build | The key password; leave unset when it equals the keystore password |
| `PTT_FIREBASE_PROJECT_ID`, `PTT_FIREBASE_APP_ID`, `PTT_FIREBASE_API_KEY`, `PTT_FIREBASE_SENDER_ID` | `release` secrets (four) | `android-release` build | firebase-setup.md, step 7; the build fails if one is missing, because an APK without them cannot receive pages |

Repository **variables** (**Settings > Secrets and variables > Actions > Variables**):

| Name | Value | Effect |
| --- | --- | --- |
| `TOFU_ENABLED` | `true` after infra-bootstrap.md step 11 | Turns on `tofu plan` in `ci` and the `infra` plan/apply jobs |
| `ANSIBLE_ENABLED` | `true` after the first manual `site.yml` run (section 7) | Turns on the `infra` workflow's Ansible job |
| `ANDROID_SIGNING_CERT_SHA256` | The release certificate's SHA-256 fingerprint (`keytool -list` output, colons optional), section 2a | `android-release` refuses an APK signed by any other certificate |

`GITHUB_TOKEN` is automatic. The deploy jobs pass it to Ansible as `GHCR_TOKEN` (with
`packages: read`) so the server can pull the image while the job runs.

## 4. Tailscale OAuth client for CI

CI joins the tailnet as an ephemeral node tagged `tag:ci`, which the tailnet policy from
infra-bootstrap.md step 5 lets reach only `tag:ptt-server:22`.

1. Check that the policy file has `tag:ci` under `tagOwners` and the `tag:ci` →
   `tag:ptt-server:22` rule (infra-bootstrap.md step 5).
2. Tailscale admin console, **Settings > OAuth clients > Generate OAuth client** (on newer
   consoles, **Settings > Trust credentials**):
   - Description: `ptt GitHub Actions`
   - Scopes: **Keys > Auth Keys: Write** only.
   - Tags: **`tag:ci`** only.
3. Type the values into the sops file (echo off; the secret is shown once) and push them:

   ```sh
   scripts/sops-prompt.sh TS_OAUTH_CLIENT_ID TS_OAUTH_SECRET
   scripts/gh-secrets-sync.sh --apply --only TS_OAUTH_CLIENT_ID,TS_OAUTH_SECRET
   ```

4. Run a deploy or the `infra` ansible job to prove the new client works. When replacing an
   existing client, revoke the old one in the console only after that run is green.

The `tailscale/github-action` step mints a pre-authorized, ephemeral auth key with this client
for each job; the node leaves the tailnet when the job ends. Rotate the client yearly (generate a
new one, update both secrets, revoke the old one).

## 5. Deploy SSH key

CI logs in to the server as the `deploy` user with a key used for nothing else. The public half
lives in `base_deploy_ssh_keys` in your local `site.yml` (and so in `ANSIBLE_SITE_VARS`); the
private half is the secret `DEPLOY_SSH_KEY`. `scripts/rotate-deploy-key.sh` creates and rotates
the pair without ever showing the private key (see `infra/secrets/README.md`):

```sh
scripts/rotate-deploy-key.sh start     # new key pair; old public key kept; pushes ANSIBLE_SITE_VARS
gh workflow run infra.yml --ref main     # approve tofu apply first if the plan has changes, then "ansible (site.yml)"; wait for green
scripts/rotate-deploy-key.sh finish    # refuses unless that ansible job was green; pushes DEPLOY_SSH_KEY, drops the old public key
gh workflow run infra.yml --ref main     # approve again; it logs in with the new key, must be green
scripts/rotate-deploy-key.sh status
```

The very first deploy key is not rotated: bootstrap it by running `site.yml` from the laptop, see
`docs/runbooks/infra-bootstrap.md`.

## 6. `ANSIBLE_SITE_VARS`

The exact content of your local `infra/ansible/inventory/group_vars/prod/site.yml` (copied from
`site.yml.example`): `ptt_domain`, `base_admin_users` with every admin's keys, and
`base_deploy_ssh_keys`. Paste the whole YAML file as the secret. The `infra` workflow writes it
to a mode-0600 file, passes it with `-e @file`, masks every value in it, and deletes it at the end
of the job.

Whenever you change your local `site.yml`, update the secret in the same sitting, or the next
`infra` run puts the old values back (for example, a removed admin key).

### The CI age key (`SOPS_AGE_KEY`)

The Ansible `app` role decrypts the sops-encrypted files in `app_secrets` (the FCM key, see
[firebase-setup.md](firebase-setup.md)) on the runner, so CI needs its own age identity. Both
workflows install a pinned, checksum-verified `sops` and pass `SOPS_AGE_KEY` to the
`ansible-playbook` step only. Prod `app_secrets` lists the FCM key, so deploys fail without the
secret.

1. On your workstation, create a dedicated key (not one of the admins' keys):

   ```sh
   age-keygen -o ci-age.key        # prints "Public key: age1..."
   ```

2. Save the whole file in the shared password-manager vault. Its `age1...` public key is a
   **recipient**: every file in `infra/secrets/` must be encrypted to both admins' keys **and**
   this one (the `--age a,b,c` list in [firebase-setup.md](firebase-setup.md)). Re-encrypt
   existing files after adding it: `sops -r -i --add-age <key> <file>` (`sops updatekeys` would
   need a `.sops.yaml`, and none is committed).
3. **Settings > Environments > production > Environment secrets**: add `SOPS_AGE_KEY` with the
   full contents of `ci-age.key` (the `# created` / `# public key` comment lines and the
   `AGE-SECRET-KEY-...` line). It is an environment secret, so only jobs past the approval gate
   can read it.
4. Delete `ci-age.key` from the workstation.

To rotate it, generate a new key, re-encrypt every secret with the new recipient list, replace
the environment secret, and merge.

## 7. GHCR package

`server-release` pushes `ghcr.io/<owner>/<repo>/pttd:<version>` (lowercased). The first push
creates the package, linked to this repository.

After the first release, open the package (**your profile or organization > Packages > pttd >
Package settings**) and choose its visibility:

- **Public** (recommended): the image holds nothing secret, anyone can verify its signature, and
  an admin can re-pull it on the server without a token.
- **Private**: also works; every job that pulls (scan, smoke, SBOM, deploy) logs in with its own
  `GITHUB_TOKEN`, and the package's **Manage Actions access** must list this repository (it does
  when the package was created by this repository's workflow). An admin running Ansible from a
  laptop then needs `GHCR_TOKEN` set to a token with `read:packages` if the image has to be pulled.

Either way the deploy pulls with the deploy job's token, which expires when the job ends.

## 8. Release PRs

release-please opens one release PR per component (`server`, `android`) and keeps it up to date.
Because it uses `GITHUB_TOKEN`, GitHub does not run `ci` on it by itself (ADR 0005): **before
merging a release PR, close it and reopen it** (or push an empty commit to its branch). That
event comes from you, so `ci` runs and the required checks report. Then merge it.

Every time release-please updates the PR (each push to `main` with a releasable change rewrites
its branch), the new head has no checks again: close and reopen it once more right before you
merge.

Merging the server release PR makes release-please tag `server-vX.Y.Z`, create the GitHub
release, and call `server-release` in the same run.

Merging the android release PR makes release-please tag `android-vX.Y.Z`, create the GitHub
release, and call `android-release`: approve the `release` environment (build and sign; the APK
and its checksum are attached to the release), then the `production` environment (publish to
the server; phones pick it up within a day). If `publish` fails, re-run the failed job (it reuses
the built APK). **Actions > android-release > Run workflow** with an existing tag rebuilds it; a
rebuilt APK that differs from the one already attached or published fails, because versions are
immutable. `allow_older` is only for re-pointing `latest` after deleting a bad release from the
server by hand ([operations.md](../operations.md#publishing-an-apk)).

To rebuild and redeploy an existing server release (for example after a failed deploy, or to go back to
an older release): **Actions > server-release > Run workflow**, branch `main`, tag
`server-vX.Y.Z`. It rebuilds and redeploys the tag as-is, with the same pinned base images from
that tag's Dockerfile; base-image updates ship as a new release (Renovate PRs; the
`weekly-maintenance` workflow, section 10). The rebuilt image has a new digest, and the
version tag in GHCR moves to it.

Redeploying an **older** tag also copies that tag's `deploy/compose.yaml` and `deploy/Caddyfile`
to the server, undoing later runtime changes until the next release or `infra` run (which uses
`main`'s files).

## 9. First deploy

In order:

1. [infra-bootstrap.md](infra-bootstrap.md) steps 1–11: state bucket, roles, the server (first
   `tofu apply` from a laptop), DNS, and `TOFU_ENABLED=true`.
2. Sections 1–6 here: repository settings, the `production` environment, the secrets, the
   Tailscale OAuth client, and the deploy key.
3. First `site.yml` run from a laptop, as yourself (infra/ansible/README.md, "First run"). It
   creates the `deploy` user with the deploy key and writes `/opt/ptt`, but starts nothing (no
   release yet). Check `ssh -i <private key> deploy@ptt-prod true` works from a tailnet machine.
4. Set the variable `ANSIBLE_ENABLED=true`.
5. First `infra` run: **Actions > infra > Run workflow** on `main`. The plan job should show no
   changes (so apply is skipped); approve the `ansible` job. It must finish with no failures,
   which proves Tailscale OAuth, the deploy key, and `ANSIBLE_SITE_VARS`.
6. First release: merge a `feat:` or `fix:` change touching `server/`, wait for release-please's
   server release PR, close and reopen it, let `ci` pass, and merge it.
7. The `release-please` run calls `server-release`: build, Trivy, smoke test, SBOM and signature.
   Approve the `deploy (production)` job when it asks.
8. The deploy job skips the session wait (nothing is deployed yet), runs `deploy.yml`, waits for
   `https://<domain>/healthz`, and runs `deploy/smoke.sh` against production. Its job summary
   shows the version, the digest, and the `cosign verify` command.
9. Section 7: set the package visibility.

That is the milestone 1 exit check: a merged change passed the CI smoke tests and deployed to
production after approval.

## 10. Scheduled workflows: the `maintenance` environment and the ping key

`weekly-maintenance` deploys at 03:00 on Mondays, when nobody can approve, so it deploys through a
second environment without reviewers ([ADR 0012](../adr/0012-weekly-maintenance-deploys-without-approval.md)).
Both admins accepted this on 2026-11-02. **Do this before merging the scheduled-workflows pull
request**: scheduled workflows run from the default branch as soon as they are merged, and the
first 03:00 Monday or 13:00 UTC run would fail without the environment and the secret. If the pull
request is merged first, disable both workflows right away (**Actions > weekly-maintenance >
... > Disable workflow**, and the same for `nightly-security`) and enable them once this section
is done.

### The `maintenance` environment

**Settings > Environments > New environment** `maintenance`:

GitHub creates an environment automatically the first time a workflow names it, with no
deployment branch rule and no secrets. If `maintenance` already exists (a workflow run or a
pull request's checks may have created it), edit it rather than creating it, and make sure the
settings below are all in place; an environment without the `main` rule is open to every branch.

- **Required reviewers: none.** That is the point of the environment.
- **Deployment branches and tags: Selected branches and tags**, one rule: branch `main`. No tag
  rule: only `main` may use it, and `weekly-maintenance` refuses to run from anywhere else.
- **Environment secrets:** copies of the `production` environment's `TS_OAUTH_CLIENT_ID`,
  `TS_OAUTH_SECRET`, `DEPLOY_SSH_KEY`, `PTT_DOMAIN` and `SOPS_AGE_KEY` (the same values, from the
  password-manager vault; sections 4 to 6 say where each comes from). Nothing else: not
  `ANSIBLE_SITE_VARS`, `VULTR_API_KEY`, or the AWS role, which only `infra` uses.

The only job that uses it is `deploy-prod` / `deploy (maintenance)`, called by
`weekly-maintenance`. **Rotations update both environments**: when you rotate the Tailscale OAuth
client (section 4), the deploy key (section 5), the CI age key (section 6) or change the domain,
replace the secret under `production` and under `maintenance`, or the next weekly run fails (and
alerts, through `ptt-weekly`) with the old value.

Anyone who can change a workflow on `main` can now deploy without an approval; keep `main`
protected (section 1) and the admin list short.

### The `HC_PING_KEY` repository secret

`weekly-maintenance` and `nightly-security` ping their Healthchecks.io checks (`ptt-weekly`,
`ptt-security`) with the project's ping key. **Settings > Secrets and variables > Actions >
Secrets**: add `HC_PING_KEY` with the project's ping key (Healthchecks.io project settings >
Ping key; [docs/operations.md](../operations.md#healthchecksio)). It is a repository secret, not
an environment secret, because the nightly workflow uses no environment. The scripts never print
it, and Actions masks it. Create the two checks first (period and grace in operations.md); if the
secret is missing, the workflows warn and skip the ping, and the check goes down on its own
because the ping is missing, which is the alert.

The `nightly-security` workflow opens issues with the label `security`; it creates the label
the first time. Both admins watching the repository get the emails.

### Before the first scheduled run

- A release has been deployed through `deploy-prod` (so the `deployed` tag exists), or the tag is
  seeded by hand (Notes below). Otherwise `weekly-maintenance` fails in its first step and pings
  `ptt-weekly/fail`, and `nightly-security` pings `ptt-security/fail` with no image scan.
- **Actions > weekly-maintenance > Run workflow** on `main` once by hand at a quiet time, and
  **nightly-security** the same, and watch both finish. A manual weekly run deploys.
- GitHub disables scheduled workflows in a repository with no activity for 60 days; a push or
  any manual run re-enables them. The `ptt-weekly` and `ptt-security` checks go down if that
  happens, which is how it is noticed.

## Notes

- `server-release`'s deploy job and `infra`'s Ansible job share the concurrency group
  `deploy-production`, so they never change the host at the same time. GitHub keeps at most one
  waiting job per group: if a third arrives while one runs and one waits, the waiting one is
  cancelled. Re-run it if it was the one you wanted.
- A failed deploy (Ansible, or the health check and smoke test) rolls back automatically:
  `deploy-prod` restores the deploy's pre-migration snapshot if it migrated, redeploys the
  previous image with its own release's deploy files, checks health again, and fails the job with
  a summary of what it did ([docs/operations.md](../operations.md#the-rollback)). A failed first
  deploy has nothing to roll back to and only fails.
- After each successful deploy, `deploy-prod` moves the GHCR tag `pttd:deployed` to the deployed
  digest. If no release has been deployed through `deploy-prod` yet, seed it by hand from the
  digest `.github/scripts/deployed-image.sh` prints (or `PTTD_IMAGE` in `/opt/ptt/.env`):
  `docker buildx imagetools create --prefer-index=false --tag ghcr.io/<owner>/<repo>/pttd:deployed
  ghcr.io/<owner>/<repo>/pttd@sha256:<digest>`.
- If the `tag deployed` job fails after a good deploy (a GHCR hiccup), re-run that job before the
  next `weekly-maintenance` run: until then the tag names the older release, and
  `weekly-maintenance` would rebuild and deploy that one.
- The rollback drill ([rollback-drill.md](rollback-drill.md); milestone 6 exit check): **Actions > rollback-drill > Run workflow** on
  `main`, `confirm` = `break production`, then approve its deploy. Production is down for a few
  minutes and both admins get a "down" and an "up" email; run it at a quiet time. It passes only
  if production rolled back to the previous image and schema with the snapshot restored.
- The deploy job, and the `infra` Ansible job when a release is deployed, wait up to 10 minutes
  for active sessions to end and fail without changing the host if they do not; re-run the job
  later. A refused connection to pttd's internal port (pttd not running) does not block them.
- After `site.yml`, the `infra` Ansible job also checks `/healthz` and runs the production smoke
  test, once a release has been deployed.
