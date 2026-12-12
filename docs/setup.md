# Setup guide: from nothing to a running, monitored server and a signed Android release

One linear procedure. Do the steps in order; each says what it needs, what to run, what success
looks like, and which `infra/secrets/github.sops.yaml` field it fills. The design is in
[spec.md](spec.md); day-to-day operation and recovery are in
[runbooks/operations.md](runbooks/operations.md). Placeholders: `<owner>/<repo>` (the GitHub
repository), `<your-domain>` and `<server-name>` (the public DNS zone and the record the app uses),
`<state-bucket>` (the tofu state bucket), `<aws-profile>`, `<admin>` (your login on the server).

**The one rule: save every one-time value the moment you see it.** A console shows an API key, an
OAuth secret or a service-account key once. The moment a step hands you one, put it into sops
with `scripts/sops-prompt.sh NAME` (step 1 explains how) before you close the page. The steps
below repeat this where it applies. If a value is lost, you create a new one and rotate; there is
no recovery.

Contents: [0 Prerequisites](#0-prerequisites-and-tools) - [1 sops](#1-admin-age-key-and-the-sops-file) -
[2 Accounts](#2-accounts-and-console-steps) - [3 Bootstrap](#3-bootstrap-tofu-and-local-config) -
[4 GitHub](#4-github) - [5 Production](#5-production-apply-ansible-and-the-first-deploy) -
[6 Monitoring](#6-monitoring) - [7 Android](#7-android) - [8 Verify](#8-verify) -
[9 Adding an admin](#9-adding-an-admin)

## 0. Prerequisites and tools

Why first: every later step runs these tools, and the git hooks keep secrets out of the public repo.

You need: a Linux or macOS workstation, a clone of the repository, and admin access to the GitHub
repository, an AWS account that holds the public Route 53 zone for `<your-domain>`, a Vultr
account, a Tailscale tailnet, a Google account for Firebase, and a Healthchecks.io account.

Tools: `git`, `gh` (logged in: `gh auth login`), `sops`, `age`, OpenTofu 1.13.x (`tofu`), AWS CLI
v2, `ansible`, `shellcheck`, `jq`, `python3` with PyYAML, `keytool` (any JDK), `dig`, `nc`, and the
Tailscale client on the workstation.

```sh
sudo apt install -y bind9-dnsutils netcat-openbsd jq shellcheck
curl -fsSL https://tailscale.com/install.sh | sh && sudo tailscale up   # join the tailnet
scripts/setup-hooks.sh        # once per clone: secret and personal-data hooks, private denylist
```

Never bypass a hook with `--no-verify`; fix the content instead. The repo is public: no real
domain, names, emails, IPs, account ids or keys in anything you commit.

Success: `scripts/doctor.sh --only tools --quick` shows every tool OK. Fills: nothing.

## 1. Admin age key and the sops file

Why now: every secret and variable value lives in `infra/secrets/github.sops.yaml` (encrypted to
your admin age key only; [ADR 0015](adr/0015-github-secrets-in-sops.md)). Later steps write into
it, so it must work before the first console step. The plaintext `github-inventory.yaml` beside it
describes every field (scope, where its value comes from).

```sh
mkdir -p ~/.config/sops/age
age-keygen -o ~/.config/sops/age/keys.txt     # prints the public key; the file is the secret
chmod 600 ~/.config/sops/age/keys.txt
```

Back up `keys.txt` in your password manager now: without it nothing under `infra/secrets/` can be
decrypted. The public key (`age1...`) is safe to publish. A first admin puts it into `.sops.yaml`
(the rule for `github.sops.yaml` and the rule for all other files); a later admin sends the public
key to an existing admin, who adds it and runs `sops updatekeys <file>` per file
([infra/secrets/README.md](../infra/secrets/README.md), [ADR 0008](adr/0008-sops-secrets-one-admin-recipient.md)).

Putting values in:

- `scripts/sops-prompt.sh NAME [NAME...]` reads each value with echo off and stores it in
  `github.sops.yaml` (multiline values end with a line holding only `.`; an already-set field asks
  `replace? [y/N]`). It never puts a value on a command line.
- `sops edit infra/secrets/github.sops.yaml` for anything else. Never leave a decrypted copy
  around (`*.dec.*` and `*.plain.*` are gitignored, delete them anyway).

Success: `sops decrypt infra/secrets/github.sops.yaml >/dev/null && echo ok` prints `ok`.
Fills: nothing yet.

## 2. Accounts and console steps

Why now: these console steps produce the one-time values (marked **save**) that steps 3 to 6 use.
Do them together, saving each into sops as you go. Keep the sops commands next to the console.

### 2.1 Vultr API keys

First sign in (or create the account), enable two-factor authentication and add a payment method.
Then Vultr console > Account > API. Two keys, each for its own API user, because the plan key runs on
every pull request and must not be able to create anything. If your account uses Vultr's newer
organization roles and policies instead of the classic ACL, create the equivalent minimal policy.

| Key | Vultr user | ACL | sops field |
| --- | --- | --- | --- |
| apply | `ptt-opentofu-apply` | `subscriptions_view`, `subscriptions`, `provisioning`, `firewall`. No billing, user, DNS, object storage or support | `VULTR_API_KEY` |
| plan | `ptt-opentofu-plan` | `subscriptions_view`, `firewall` | `VULTR_API_KEY_PLAN` |

**Save:** `scripts/sops-prompt.sh VULTR_API_KEY VULTR_API_KEY_PLAN`.

**Access Control:** GitHub-hosted runners use a large, changing set of addresses, so in each CI
key's Access Control add "allow all IPv4" and "allow all IPv6". Vultr has no read-only firewall
permission, so the plan key can still change firewall groups (known residual risk). Keep a third
key, restricted to your home IP, for laptop use; it never goes into GitHub.

If the first `tofu apply` (5.1) or the first CI plan fails with a permission error, add only the
permission it names (or the equivalent policy on newer organization roles).

### 2.2 AWS check

Why: tofu keeps state in S3 and the zone is in Route 53, so confirm the right account first.

```sh
export AWS_PROFILE=<aws-profile>
aws sso login
aws sts get-caller-identity                              # the account you expect
aws route53 list-hosted-zones-by-name --dns-name <your-domain>   # must list <your-domain>. as a public zone
aws iam list-open-id-connect-providers                   # is token.actions.githubusercontent.com present?
```

If the GitHub OIDC provider already exists, set `create_github_oidc_provider = false` in the
bootstrap tfvars in step 3. No sops field is filled here.

### 2.3 Tailscale

Console: <https://login.tailscale.com/admin>. The server is reachable only over the tailnet (SSH is
not public), and CI joins it through an OAuth client.

1. Your admin login names go into sops (`scripts/sops-prompt.sh TAILSCALE_ADMIN_LOGINS`): a
   comma-separated list as Tailscale shows them (a GitHub login may look like `<user>@github`).
   Confirm yours with `tailscale status --json | jq -r '.User[(.Self.UserID|tostring)].LoginName'`;
   a mismatch fails silently and locks you out of the policy.
2. **Admin OAuth client** (lets the policy script edit the policy): Settings > OAuth clients >
   Generate OAuth client (newer consoles: Settings > Trust credentials). Scope **Policy File:
   Write** only. **Save:** `scripts/sops-prompt.sh TAILSCALE_OAUTH_CLIENT_ID TAILSCALE_OAUTH_SECRET`.
3. **Policy as code** (`infra/tailscale/policy.hujson`): `scripts/tailscale-policy-sync.sh` shows
   the difference to the live policy (exit 1 if it differs), then `scripts/tailscale-policy-sync.sh --apply`
   validates it, runs its `tests`, and replaces the live policy. **Warning:** this also replaces
   the default allow-all rule, so check that your own login is in the policy first. A console edit
   is ported back with `--pull <new-file>` and by hand into the policy file.
4. **CI OAuth client** (lets GitHub Actions join the tailnet for deploys): generate another OAuth
   client, description `ptt GitHub Actions`, scope **Keys > Auth Keys: Write** only, tag `tag:ci`
   only. The policy already owns `tag:ci` and allows `tag:ci` to `tag:ptt-server:22`.
   **Save:** `scripts/sops-prompt.sh TS_OAUTH_CLIENT_ID TS_OAUTH_SECRET`. Rotate it yearly
   ([operations](runbooks/operations.md#tailscale-oauth-clients)).

The one-time server auth key (`TS_SERVER_AUTH_KEY`) is created in step 5, just before the apply,
because it expires after a day.

### 2.4 Firebase and the FCM service account

Why: `pttd` wakes phones through FCM, and the Android build needs the project's identifiers.

1. <https://console.firebase.google.com> > Add project. Decline Analytics.
2. Add an Android app with the exact application id (package name) of the release build. Do **not**
   download `google-services.json` into the repository (there is no google-services plugin; if you
   download it, keep it outside the repo and pass it to step 3's `--google-services`).
3. In Google Cloud (the same project) enable the **Firebase Cloud Messaging API**, then
   IAM > Service accounts > create `fcm-sender`. Give it only a custom role holding
   `cloudmessaging.messages.create`, or `roles/firebasecloudmessaging.admin`. Never the default
   Admin SDK account, Editor or Owner.
4. Keys > Add key > JSON. This download is the only copy. If key creation is refused, the
   organization policy `iam.disableServiceAccountKeyCreation` is on.
5. The key file is encrypted in step 4.4 (it needs the CI age key, which does not exist yet). Keep
   the downloaded JSON in a private directory until then, outside the repository; do not lose it.

### 2.5 Healthchecks.io project

Both admins take part: one creates the project, the other accepts the team invitation.

1. <https://healthchecks.io>: create one project, for example `ptt` (the free plan is enough).
2. Project Settings > API Access: create a **read-write** API key. **Save:**
   `scripts/sops-prompt.sh HEALTHCHECKS_API_KEY`.
3. Project > Integrations > Email: add each admin's address as its own integration (one per
   admin, so each can be muted alone). Settings > Team: invite the other admin.
4. Project > Settings > Ping key: create it, then keep the page open: step 4.4 encrypts it into
   `infra/secrets/healthchecks-ping-key.sops.txt` (it has no sops field of its own; it is
   re-readable from the same page, so it cannot be lost).
5. Each admin: Account settings > Email reports > reminders **daily**. Healthchecks.io emails once
   on a state change, and the daily reminder is what makes a check that stays down speak up again.
   These reminders go to each account's own email address, not to the project integrations.
   Check the spam folder once and allow mail from Healthchecks.io.
6. Create the checks now, so they exist before the first pings (5.3 onward):
   `scripts/healthchecks-sync.sh --apply`. It reads `HEALTHCHECKS_API_KEY` from sops and talks to
   the real Healthchecks.io project, so run it only once step 2 above is done.

Success: all sub-steps done; sops now holds the fields named in bold above. Check with
`scripts/doctor.sh --only sops --quick`.

## 3. Bootstrap tofu and local config

Why now: the bootstrap module creates the S3 state bucket, KMS key and the two IAM roles CI assumes
through OIDC. It needs the AWS check (2.2) and nothing from GitHub. Do it before GitHub, because
the role ARNs it outputs are secrets you push in step 4.

All paths from the repo root. The tfvars files are gitignored and hold real values.

1. **GitHub OIDC claim** ([ADR 0006](adr/0006-immutable-oidc-subject-claims.md)): the IAM trust uses
   the immutable subject prefix:
   `gh api repos/<owner>/<repo>/actions/oidc/customization/sub --jq .sub_claim_prefix`
   returns `repo:<owner>@<owner-id>/<repo>@<repo-id>`. It goes only into the gitignored tfvars.
2. Configure and apply with **local** state first (the bucket does not exist yet):

   ```sh
   cd infra/tofu
   cp backend.hcl.example backend.hcl                  # set bucket = "<state-bucket>"
   cd bootstrap
   cp terraform.tfvars.example terraform.tfvars        # github_repository, github_oidc_subject_prefix,
                                                       # state_bucket_name, zone_name, record_name
   cp local_backend_override.tf.example local_backend_override.tf
   tofu init && tofu plan && tofu apply
   ```

   The plan must create only one S3 bucket and its settings, one KMS key and alias, optionally
   the OIDC provider, and two IAM roles with inline policies. Anything else: stop.
3. Move the state into the bucket ([ADR 0002](adr/0002-kms-for-opentofu-state-encryption.md): no
   encryption block on the bootstrap module):

   ```sh
   rm local_backend_override.tf
   tofu init -migrate-state -backend-config=../backend.hcl
   tofu plan                                        # must say: No changes
   aws s3 ls s3://<state-bucket>/bootstrap/         # the state object is there
   rm -f terraform.tfstate terraform.tfstate.backup
   ```
4. Prod configuration (not applied yet):

   ```sh
   cd ../prod
   cp terraform.tfvars.example terraform.tfvars     # zone_name, record_name, admin_users
   tofu init -backend-config=../backend.hcl
   ```

   `admin_users` is a list of `{name, ssh_public_keys}`, one entry per admin who may SSH in.
5. Ansible site variables: `cp infra/ansible/inventory/group_vars/prod/site.yml.example
   infra/ansible/inventory/group_vars/prod/site.yml` and set `ptt_domain`, `base_admin_users` and
   `base_deploy_ssh_keys` (leave the deploy key list for step 5.2; the file is gitignored and is the
   source of `ANSIBLE_SITE_VARS`). Update the secret whenever this file changes, or the next
   infra run reverts it.
6. **Fill sops from local config:**

   ```sh
   scripts/secrets-fill-local.sh                    # prints one line per field, never a value
   ```

   It fills the empty fields `TOFU_STATE_BUCKET`, `TOFU_ZONE_NAME`, `TOFU_RECORD_NAME`,
   `TOFU_ADMIN_USERS`, `ANSIBLE_SITE_VARS` and, from the bootstrap state (needs AWS credentials),
   `AWS_TOFU_PLAN_ROLE_ARN` and `AWS_TOFU_APPLY_ROLE_ARN`. The `PTT_FIREBASE_*` fields are filled in
   step 7. Re-run it with `--only NAME` or `--force` after a change.

Success: `tofu plan` in bootstrap says "No changes", and the script reports the fields filled.

## 4. GitHub

Why this order: the repo settings and environments must exist before secrets can be scoped to them,
the CI age key must exist before any non-GitHub file is encrypted, and the scheduled workflows are
enabled only once their secrets exist.

### 4.1 Repository, environments and rules

```sh
scripts/github-configure.sh          # report: shows drift, exits non-zero on drift or BLOCKED
scripts/github-configure.sh --apply  # sets what infra/github/settings.yaml says
```

It manages (desired state in `infra/github/settings.yaml`): squash merge; branch protection on
`main` (PR, required checks plus `waivers`; `OpenTofu plan (prod)` is conditional so it is not
required; no force pushes or deletion); Actions settings (all actions allowed because third-party
actions are pinned by SHA, read-only `GITHUB_TOKEN`, create and approve PRs on, approval for fork
PRs from all outside contributors); a tag ruleset on `server-v*` and `android-v*` (no update or
deletion, admin bypass); and three environments:

| Environment | Holds | Reviewers | Deploys from |
| --- | --- | --- | --- |
| `production` | deploy, infra and server secrets | the admins (self-review allowed; the settings file can turn on two-person approval) | `main`, `server-v*`, `android-v*` |
| `release` | the Android signing keystore and Firebase identifiers | the admins (first of two approvals for an Android release) | `main`, `android-v*` |
| `maintenance` | secret copies for the scheduled deploy ([ADR 0012](adr/0012-weekly-maintenance-deploys-without-approval.md)) | none | `main` only |

Admins come from the local `GITHUB_ADMIN_LOGINS` (empty means the repo owner). If the script says
`UNKNOWN` for the fork-approval setting, set it by hand in Settings > Actions. The scheduled
workflows (`weekly-maintenance`, `nightly-security`) are enabled by `--only workflows` later, once
the maintenance environment, its secrets and `HC_PING_KEY` exist (4.5). `renovate-retry` is not
gated: it runs as soon as it is on `main` (without `HC_PING_KEY` it only skips its ping).

**Warning:** anyone who can change a workflow on `main` can deploy through `maintenance` without
approval. Keep `main` protected and the admin list short.

### 4.2 Secrets and variables

```sh
scripts/gh-secrets-sync.sh           # report: what differs from sops
scripts/gh-secrets-sync.sh --apply   # push every value to its scope
```

`github.sops.yaml` is the single source of truth: the inventory says which scope (repository,
`production`, `release`, `maintenance`) gets each field, and the script keeps them in step. Never
set a secret by hand in the console. Repository secrets and variables are not public-safe by
accident: every identifying value (zone, bucket, domain, role ARNs) is a secret, not a variable,
because the repository is public. Run it again after every sops change, with
`--only NAME,..` to push a few fields; `--check` only compares. `TOFU_ENABLED` and `ANSIBLE_ENABLED`
(variables) stay off until 5.1 and 5.3.

### 4.3 The deploy SSH key

The first deploy key is created and installed by the rotation script with the server's first
Ansible run (5.3 explains why it needs the server). Nothing to do here except note that the key
lands in `DEPLOY_SSH_KEY` in sops and in `base_deploy_ssh_keys` in `site.yml`; later rotations are
[Deploy key](runbooks/operations.md#deploy-key).

### 4.4 The CI age key and the encrypted secrets

CI decrypts the other `infra/secrets/*.sops.*` files during deploys, so CI needs its own age key
(never an admin's: a leaked CI key must not expose the GitHub credentials).

```sh
age-keygen -o ci-age.key                         # prints the public key age1...
```

1. Save the whole file in the password manager. **Save:** `scripts/sops-prompt.sh SOPS_AGE_KEY`
   (paste the file, finish with a line holding `.`), then delete `ci-age.key`.
2. Put the CI public key in `.sops.yaml` as the second recipient of `infra/secrets/.*\.sops\..*`
   (not the `github.sops.yaml` rule). Existing files: `sops updatekeys <file>`.
3. Encrypt the FCM key from 2.4 and the ping key from 2.5. Run from the repository root; only the
   CI recipient from step 2 is needed (the files are encrypted to the admin and CI keys by the
   `.sops.yaml` path rules). Neither plaintext may land in the repository.

   ```sh
   sops --encrypt --filename-override infra/secrets/fcm-service-account.sops.json \
     --input-type json --output-type json /path/to/private/fcm-key.json \
     > infra/secrets/fcm-service-account.sops.json
   shred -u /path/to/private/fcm-key.json
   grep -c 'PRIVATE KEY' infra/secrets/fcm-service-account.sops.json   # must print 0

   # ping key: a bare value with no trailing newline, so encrypt it as binary.
   # Paste the key at the silent prompt (nothing is written to disk in plaintext).
   read -rsp 'ping key: ' k; echo
   printf %s "$k" | sops --encrypt --filename-override infra/secrets/healthchecks-ping-key.sops.txt \
     --input-type binary --output-type binary /dev/stdin \
     > infra/secrets/healthchecks-ping-key.sops.txt; unset k
   ```

   Never commit a plaintext. Both files are already listed in `app_secrets` in
   `infra/ansible/inventory/group_vars/prod/main.yml` (`dest: fcm-service-account.json` and
   `dest: healthchecks-ping-key`; nothing to uncomment), so the first Ansible run (5.3) needs them
   to exist. The FCM entry makes the app role write `PTTD_FCM_CREDENTIALS_FILE` into the compose
   `.env`. Commit both in a PR.
4. `scripts/gh-secrets-sync.sh --apply --only SOPS_AGE_KEY` pushes it to `production` and
   `maintenance`. Then, once the ping key file is merged, `scripts/gh-secrets-sync.sh --apply
   --only HC_PING_KEY` pushes the ping key to GitHub (it is read from the encrypted file).

### 4.5 The Healthchecks ping key secret

`HC_PING_KEY` is a repository secret read by `weekly-maintenance`, `nightly-security` and
`renovate-retry`. Without it they warn and skip the ping, and the check goes down. It is pushed
from the encrypted file in 4.4 (step 4); nothing else to do here. The scheduled workflows are
switched on in 6.4.

## 5. Production apply, Ansible and the first deploy

### 5.1 First prod apply

Why: this creates the server. Do it once the bootstrap, GitHub and sops are done, so a failure here
does not leave half of the setup missing.

1. Create the one-time server auth key just before applying (it expires in a day). Tailscale > Settings >
   Keys > Generate auth key: description `ptt-prod first boot`, reusable **off**, expiry 1 day,
   ephemeral **off**, pre-approved **on**, tag `tag:ptt-server`. Use it right away (not stored in
   sops; it is transient, and lands in the encrypted prod state). Tagged nodes have key expiry off.
2. Apply:

   ```sh
   cd infra/tofu/prod
   export AWS_PROFILE=<aws-profile>
   read -rs VULTR_API_KEY && export VULTR_API_KEY            # the apply key; prompt keeps it off the command line
   read -rs TF_VAR_tailscale_auth_key && export TF_VAR_tailscale_auth_key
   tofu plan -out=prod.tfplan
   ```

   The plan must create exactly: 1 firewall group, 4 firewall rules (TCP 80 and 443, v4 and v6),
   1 reserved IPv4, 1 instance and 2 Route 53 records (A and AAAA). Then
   `tofu apply prod.tfplan; tofu output; rm -f prod.tfplan; unset TF_VAR_tailscale_auth_key VULTR_API_KEY`.
3. Wait 3 to 5 minutes for first boot, then verify:

   ```sh
   dig +short A <server-name>; dig +short AAAA <server-name>   # the reserved addresses
   nc -vz -w 5 <reserved_ipv4> 22                               # must TIME OUT: SSH is not public
   tailscale status | grep ptt-prod
   ssh <admin>@ptt-prod 'sudo -n true && echo ok'
   ```

   In the Tailscale console check the node carries `tag:ptt-server`, then **revoke the auth key**.
   In Vultr confirm automatic backups are on and the firewall group is attached. If the node never
   joins, read `/var/log/cloud-init-output.log` from the Vultr web console.
4. Turn on plan comments: set the repository variable `TOFU_ENABLED=true`
   (`sops edit` the field, then `scripts/gh-secrets-sync.sh --apply --only TOFU_ENABLED`). A trivial
   PR touching `infra/tofu/` should now show a "No changes" comment from `OpenTofu plan (prod)`;
   close it. Leave the auth key unset for later plans, unless a plan creates or replaces the instance.

### 5.2 The deploy key (generate it before the first Ansible run)

Run `scripts/rotate-deploy-key.sh start` now: it generates the CI deploy key, adds its public half
to `base_deploy_ssh_keys` in `site.yml`, stores the private half (`DEPLOY_SSH_KEY_NEXT`) and pushes
`ANSIBLE_SITE_VARS`. The server does not know the key yet, so 5.3 runs the first `site.yml` from
your laptop and then finishes the rotation.

### 5.3 First Ansible run

Why from a laptop: CI cannot log in until the `deploy` user and its key exist. Do these in order:

1. **Laptop `site.yml`.** Follow [infra/ansible/README.md](../infra/ansible/README.md#first-run-after-tofu-apply-creates-the-host):
   from a tailnet machine run `site.yml` as yourself. It creates the `deploy` user, installs the
   deploy key and writes `/opt/ptt`. The encrypted FCM and ping key files from 4.4 must already be
   merged, because `app_secrets` lists them. CI passes its `GITHUB_TOKEN` to Ansible as
   `GHCR_TOKEN`; a laptop run needs its own `GHCR_TOKEN` only if the image is private (5.4.3).
2. **Prove CI's login.** The private key lives only in sops (`DEPLOY_SSH_KEY_NEXT`), so extract it
   to a private temporary file, test, and delete it:

   ```sh
   k="$(mktemp)"; chmod 600 "$k"
   sops -d --extract '["DEPLOY_SSH_KEY_NEXT"]' infra/secrets/github.sops.yaml > "$k"
   ssh -i "$k" -o IdentitiesOnly=yes deploy@ptt-prod true && echo login-ok
   shred -u "$k"
   ```

3. **Finish the rotation:** `scripts/rotate-deploy-key.sh finish --i-ran-site-yml`. It copies
   `DEPLOY_SSH_KEY_NEXT` into `DEPLOY_SSH_KEY` and pushes it (its green-run check is overridden
   because CI did not run `site.yml`).
4. **Switch Ansible on:** set `ANSIBLE_ENABLED=true` (`sops edit`, then
   `scripts/gh-secrets-sync.sh --apply --only ANSIBLE_ENABLED`).
5. **Actions > infra > Run workflow** on `main` (this is also the "run the infra job once more"
   that `finish` asks for): the plan shows no changes; approve the `ansible` job in `production`.
   A green run proves the OAuth client, the deploy key and the site vars together.

### 5.4 First deploy

1. Merge a `feat:` or `fix:` PR that touches `server/`. release-please opens a **release PR**.
   Close and reopen it (or push an empty commit) before merging, and again whenever release-please updates it
   ([ADR 0005](adr/0005-release-please-calls-server-release.md)): merging the unreopened PR does not start CI.
2. Merging creates the tag `server-vX.Y.Z` and calls `server-release`. Approve
   `deploy (production)`. The deploy waits for `https://<your-domain>/healthz` and runs
   `deploy/smoke.sh`; the job summary shows the version, the image digest and a `cosign verify`
   command. A failed deploy rolls back by itself when an earlier release was deployed
   ([operations](runbooks/operations.md#a-bad-release-or-a-bad-migration)); a failed first deploy
   has nothing to roll back to and only fails, so fix the cause and re-run it.
3. The first push of `ghcr.io/<owner>/<repo>/pttd` creates the package. Set its visibility: **public**
   is recommended. If private, add the repository under the package's Manage Actions access, and a
   laptop Ansible run needs a `GHCR_TOKEN` with `read:packages`.
4. FCM check (after 4.4): `sudo docker compose -f /opt/ptt/compose.yaml logs --tail 50 pttd | grep -i fcm`
   shows no "FCM is not configured" warning. The admin test push needs an enrolled phone, so do
   it after 7.4 (7.3 re-checks): `... exec pttd /pttd admin devices`, then
   `... admin test-push <device-id>`.

   | Message | Cause |
   | --- | --- |
   | `FCM is not configured` | secret or `.env` line missing: is the file in `app_secrets`, and was infra run? |
   | `no FCM token` | open the app once on that phone |
   | `revoked`, `no such device` | wrong device id |
   | `permanent fcm failure` | wrong account or project, API not enabled, or package/config mismatch |

   Unregistered tokens are cleared automatically.

Success: `https://<your-domain>/healthz` answers 200 and `scripts/doctor.sh --only deploy` is OK.

## 6. Monitoring

Why after the first deploy: the scheduled workflows need a deployed release (the `deployed` tag)
and the ping key must reach the server and CI.

1. **Checks** (already created in 2.5; re-run to confirm or to attach new integrations):
   `scripts/healthchecks-sync.sh` (report) then `scripts/healthchecks-sync.sh --apply`.
   It creates the seven checks in `infra/healthchecks/checks.yaml` (`ptt-uptime`, `ptt-fcm`,
   `ptt-phones`, `ptt-snapshot`, `ptt-weekly`, `ptt-security`, `ptt-renovate`), attaches every
   email integration to each, and never deletes or pauses a check. Add integrations (2.5) first,
   or re-run to attach them. If the yaml and the table in
   [operations.md](operations.md#healthchecksio) differ, the table wins.
2. **Ping key.** Already encrypted and pushed in 4.4 (it lets anyone mark our checks up or down;
   treat it like the FCM key). Nothing to do here; if the pings fail, check that file and
   `HC_PING_KEY` first.
3. **Deployed already:** the first Ansible run (5.3) wrote the ping key file and the `.env` line,
   and the `snapshot` role installed the nightly snapshot timer. After a later change to the ping
   key, merge it and approve `ansible` in `production` on the `infra` workflow; the `app` role
   recreates `pttd`.
4. **Seed the `deployed` tag if needed, then enable the schedule.** A deployed release creates the
   `deployed` tag; see the [operating notes](runbooks/operations.md#notes) to seed it by hand. Then:
   `scripts/github-configure.sh --apply --only workflows` and run `weekly-maintenance`,
   `nightly-security` and `renovate-retry` once each by hand at a quiet time (the weekly run
   deploys).
5. **Confirm each check goes green** (on the server, `ssh <admin>@ptt-prod`):
   `sudo docker compose -f /opt/ptt/compose.yaml logs --tail 50 pttd | grep -i -E 'healthchecks|ping'`
   must show no unset-key or `ping failed` lines. Also
   `sudo docker compose -f /opt/ptt/compose.yaml exec pttd /pttd admin status`.

   | Check | Goes green | Make it happen now |
   | --- | --- | --- |
   | `ptt-uptime` | within about 5 minutes of the `pttd` restart | wait |
   | `ptt-fcm` | about 1 minute after the restart; red `fcm not configured` if FCM is unset | wait (set up FCM first) |
   | `ptt-phones` | about 5 minutes after the restart | wait; red with a list of devices means a phone needs attention |
   | `ptt-snapshot` | after 02:00 Pacific | `sudo systemctl start ptt-snapshot.service` |
   | `ptt-weekly` | after a Monday 03:07 Pacific run | Actions > weekly-maintenance > Run workflow |
   | `ptt-security` | after the daily run | Actions > nightly-security > Run workflow |
   | `ptt-renovate` | after the daily run (03:41 or 04:41 Pacific) | Actions > renovate-retry > Run workflow |

6. **Alert test, both admins.** Send a failure ping on the server; the key is read from its file and
   passed on stdin, so it stays off the command line:

   ```sh
   sudo sh -c 'printf "url = \"https://hc-ping.com/%s/ptt-snapshot/fail\"\n" "$(tr -d "[:space:]" < /opt/ptt/secrets/healthchecks-ping-key)"' \
     | curl -fsS -m 10 --data-raw 'alert test, ignore' -K - -o /dev/null
   ```

   Both admins must receive a "down" email naming `ptt-snapshot`. Then
   `sudo systemctl start ptt-snapshot.service` sends a good ping and both get an "up" email. Do
   **not** test by pausing: a paused check sends nothing, and a forgotten pause hides real outages.

   Optional, a truly missed ping: `sudo systemctl stop ptt-snapshot.timer`; after the next 02:00
   Pacific plus the 1 hour grace, `ptt-snapshot` goes down and both admins are emailed. Then
   `sudo systemctl start ptt-snapshot.timer`. (Do not stop `pttd` for this: it takes the family's
   pages down.) The [rollback drill](runbooks/rollback-drill.md) also proves the whole alert path
   end to end: both admins get a `ptt-uptime` "down" and "up" email.

## 7. Android

Why last: it needs the Firebase identifiers (2.4), a running server to enroll against, and the
release keystore whose SHA-1 the API key restriction needs.

1. **Release keystore** (once):

   ```sh
   scripts/new-release-keystore.sh      # needs keytool
   ```

   It creates the key in a temp directory and stores `ANDROID_KEYSTORE_BASE64`,
   `ANDROID_KEYSTORE_PASSWORD`, `ANDROID_KEY_ALIAS` (`ptt`) and `ANDROID_SIGNING_CERT_SHA256` in sops
   (`ANDROID_KEY_PASSWORD` stays empty), and prints the SHA-1 and SHA-256. **Write down the
   SHA-1 for the next step.** **Warning:** it refuses when the keystore is already set (and
   has no `--force`). Replacing the key breaks updates on every installed phone; a lost keystore means a new
   app identity and a reinstall on every phone
   ([operations](runbooks/operations.md#signing-keystore-lost)). The keystore lives only in sops (the
   script deletes its temp directory), so its backup is the admin age key from step 1.
2. **Firebase identifiers.** Fill the four `PTT_FIREBASE_*` fields from `google-services.json`
   (downloaded to a private directory, not the repo) or from `~/.gradle/gradle.properties`:

   ```sh
   scripts/secrets-fill-local.sh --only PTT_FIREBASE_PROJECT_ID,PTT_FIREBASE_APP_ID,PTT_FIREBASE_API_KEY,PTT_FIREBASE_SENDER_ID \
     --google-services /path/to/google-services.json
   ```

   If the file lists several Android clients, add `--firebase-package NAME` (the app's package name)
   to pick the right one.

   Sources in the JSON: `project_info.project_id`, `client[0].client_info.mobilesdk_app_id`,
   `client[0].api_key[0].current_key`, `project_info.project_number`. The build fails if one of the
   four is missing in the `release` environment. For local builds, the same four go in
   `~/.gradle/gradle.properties` as `ptt.firebase.project-id`, `ptt.firebase.app-id`,
   `ptt.firebase.api-key`, `ptt.firebase.sender-id` (empty values make the app skip Firebase init;
   see [android/README.md](../android/README.md)). Then push everything:
   `scripts/gh-secrets-sync.sh --apply`.
3. **Restrict the Android API key.** Google Cloud > APIs & Services > Credentials > the
   auto-created "Android key": Application restriction **Android apps** with the package name plus the
   **release** SHA-1 from step 1 (add the debug SHA-1 only if needed, ideally on a separate key);
   API restriction **Firebase Installations API** and **Firebase Cloud Messaging Registration API**.
   Re-check FCM from a release build (`admin test-push`, 5.4).
4. **First Android release.** Merge a `feat:`/`fix:` PR touching `android/`, close and reopen the
   android release PR (ADR 0005), merge it. This creates `android-vX.Y.Z` and calls
   `android-release`: approve `release` (build and sign), then `production` (publish to the server;
   phones pick it up within a day). If publish fails, re-run the failed job. A manual rebuild is
   Actions > android-release > Run workflow with an existing tag; a differing APK fails because
   versions are immutable. `allow_older` is only for re-pointing `latest`
   ([operations](operations.md#publishing-an-apk)).

Success: the release workflow is green, the APK is published
([operations](operations.md#publishing-an-apk)), and a phone installs the signed APK and enrolls.

## 8. Verify

```sh
scripts/doctor.sh
```

Every row must be OK (WARN and SKIP are acceptable only with a reason). It checks tools, sops,
that GitHub matches sops, repository settings, a pending deploy-key rotation, local config files,
the deployed release, the public health endpoint and every Healthchecks.io check.

Then run the two drills once, at a quiet time (both cause downtime or touch production):

- [Rollback drill](runbooks/rollback-drill.md): proves a failed deploy rolls back and both admins
  get the alerts.
- [Restore drill](runbooks/restore-drill.md): proves a Vultr backup restores onto a scratch VPS.

Repeat both yearly ([maintenance calendar](runbooks/operations.md#maintenance-calendar)). Key
rotations: [runbooks/operations.md](runbooks/operations.md#key-rotation).

Operating notes (the `deployed` tag, deploy concurrency, redeploys, scheduled workflows) are in
[runbooks/operations.md](runbooks/operations.md#notes).

## 9. Adding an admin

A second parent is an admin of the family in the app (Settings: Add device, "Make them an admin"). They
also need operator access. Do these with an existing admin present.

| Access | Procedure |
| --- | --- |
| Age key (decrypt secrets) | They create a key (section 1) and send the public key to you. Add it to `.sops.yaml`, then `sops updatekeys <file>` for every file (section 1; [../infra/secrets/README.md](../infra/secrets/README.md)). The re-encrypted files are committed through a PR |
| Tailscale SSH | In the Tailscale console (Users > Invite) invite them to the tailnet first. Then 2.3: `TAILSCALE_ADMIN_LOGINS` and `scripts/tailscale-policy-sync.sh --apply`. Check their login is in the policy first |
| Server SSH key | Tofu ignores `user_data` changes on the running server (`infra/tofu/prod/main.tf`), so Ansible manages users. Add `{name, ssh_keys}` to `base_admin_users` in the `ANSIBLE_SITE_VARS` field (`sops edit infra/secrets/github.sops.yaml`; keep `infra/ansible/inventory/group_vars/prod/site.yml` in step). Push it with `scripts/gh-secrets-sync.sh --apply --only ANSIBLE_SITE_VARS`. Apply it with `gh workflow run infra.yml --ref main` and approve `ansible (site.yml)`, or `ansible-playbook -i inventory/prod.yml site.yml --tags base` ([../infra/ansible/README.md](../infra/ansible/README.md)). Also add them to `TOFU_ADMIN_USERS` so a rebuilt VPS creates them |
| GitHub admin and required reviewer | Add them in the repo Settings > Collaborators > Add people (on a personal repo a collaborator cannot be admin; the reviewer role only needs collaborator). Then 4.1: `GITHUB_ADMIN_LOGINS`, then `scripts/github-configure.sh --apply`. It sets the environment reviewers on `production` and `release`; `maintenance` has none |
| Healthchecks team and email | 2.5 ("Both admins take part"). After they add their email integration, run `scripts/healthchecks-sync.sh --apply` |
| Password-manager vault (keys) | Each admin stores their own `~/.config/sops/age/keys.txt` in their password manager (section 1). The CI age key is saved per 4.4 step 1. The keystore is in `github.sops.yaml`, which is encrypted to the admin age keys only, so with both admins as recipients either can recover it from sops |

Verify. The new admin runs `scripts/secrets-fill-local.sh` to create the local config files. Then
`scripts/doctor.sh` from their own machine shows 0 FAIL.
