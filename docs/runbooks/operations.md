# Runbook: operating the system

What to do when something goes wrong, and the routine upkeep, as concrete commands. It expands
the Runbook and Maintenance-calendar tables of [docs/spec.md](../spec.md#operations); the design
of the checks, the rollback and the scheduled workflows is in [docs/operations.md](../operations.md)
and is not repeated here. The scripts used below are listed in the [runbooks README](README.md#scripts).

Conventions. `<admin>` is your login on the server. Commands that start with `ssh` run from a
machine on the tailnet; the rest run on the server after `ssh <admin>@ptt-prod`. `dc` stands for
the compose command, which you can define once per session:

```sh
dc() { sudo docker compose -f /opt/ptt/compose.yaml "$@"; }
```

`dc exec pttd /pttd admin ...` reaches the running server; `dc run --rm --no-deps pttd ...` runs
the image once without it (the image's entrypoint is already `/pttd`).

## Reading an alert

Alerts are emails from Healthchecks.io naming a check. Both admins get them; agree who acts.
The email shows the last ping's body, which says what is wrong. Daily reminders repeat while a
check stays down.

**First, from your workstation, run `scripts/doctor.sh`.** It is read-only and prints one row per
check (OK, WARN, FAIL, SKIP). The rows that matter in an incident:

| Row | What it tells you |
| --- | --- |
| `public` | Whether production `/healthz` answers 200 from outside |
| `healthchecks` | Which of the seven Healthchecks.io checks are down |
| `deploy` | Whether the latest `server-v*` release is the deployed image, and the latest result of each scheduled workflow |
| `secrets`, `sops`, `github` | Drift between sops, GitHub secrets and repository settings (usually not the cause of an outage) |

`scripts/doctor.sh --only public,healthchecks,deploy` is the short form. Then find the check in this
table:

| Check | Means | Go to |
| --- | --- | --- |
| `ptt-uptime` | `pttd` is down, unhealthy, or the host or network is down | [Server down, VPS reachable](#server-down-vps-reachable); if the host does not answer, [VPS lost or corrupted](#vps-lost-or-corrupted) |
| `ptt-fcm` | The FCM key is rejected, or FCM is not configured | [FCM key leaked or expiring](#fcm-key-leaked-or-expiring) |
| `ptt-phones` | A phone needs attention; the body names it | [A phone is reported by ptt-phones](#a-phone-is-reported-by-ptt-phones) |
| `ptt-snapshot` | The nightly snapshot failed or did not run | [The nightly snapshot failed](#the-nightly-snapshot-failed) |
| `ptt-weekly` | The Monday maintenance run failed, rolled back, or did not run | [The weekly maintenance run failed](#the-weekly-maintenance-run-failed) |
| `ptt-security` | The nightly scan failed or the `deployed` tag is missing (findings are GitHub issues, not this check) | [The nightly security scan failed](#the-nightly-security-scan-failed) |
| `ptt-renovate` | A Renovate PR is stuck failing (the body names it), or the daily retry run failed or did not run | [A Renovate PR is stuck](#a-renovate-pr-is-stuck) |

A quick look at the server itself: `ssh <admin>@ptt-prod 'sudo docker compose -f /opt/ptt/compose.yaml exec -T pttd /pttd admin status'`
(version, uptime, database, schema version, active sessions and pages, published app version).

## Server down, VPS reachable

First `scripts/doctor.sh --only public,healthchecks,deploy`: `public` FAIL with `healthchecks` showing
`ptt-uptime` down confirms an outage; a `deploy` row showing a failed or cancelled `server-release` points
at a bad deploy. Then on the server:

```sh
ssh <admin>@ptt-prod
dc ps
dc logs --tail 100 pttd
dc exec pttd /pttd admin status
curl -fsS 127.0.0.1:9090/internal/status
```

1. `pttd` not running or restarting: read the log lines for the reason (database path, schema
   newer than the binary, a bad secret file). Restart it: `dc restart pttd`, or
   `dc up -d pttd` if the container is gone.
2. `database: ok` false or `schema version ... BEHIND`: the database or a migration is the
   problem; use [A bad release or a bad migration](#a-bad-release-or-a-bad-migration).
3. `pttd` is healthy but the app cannot connect: check Caddy (`dc logs --tail 50 caddy`),
   `curl -fsS https://<server-name>/healthz` from outside, and the certificate. `dc restart caddy`.
4. The host is up but Docker is not: `sudo systemctl status docker`, `sudo systemctl restart docker`,
   then `dc ps`.
5. Disk full: `df -h /data /var/lib/docker`; `sudo docker system prune` is safe for unused
   images; snapshots are in `/data/snapshots`.
6. If the last deploy is the suspect and was not rolled back automatically (a cancelled or
   timed-out deploy gets no rollback), rerun the **previous** release's deploy: **Actions >
   server-release > Run workflow** with the previous `server-v<version>` tag, and approve it
   (or `gh workflow run server-release.yml -f tag=server-v<previous>`).
7. If the host does not answer over Tailscale at all, use the Vultr web console
   ([infra/ansible/README.md](../../infra/ansible/README.md), "Lock-out recovery"), or go to
   [VPS lost or corrupted](#vps-lost-or-corrupted).

## A bad release or a bad migration

**Inventory and secrets come from the tag.** `deploy-prod` deploys the tag's own
`infra/ansible/inventory` and `infra/secrets`, and overlays only `.github/scripts` from the
workflow's commit (main). So redeploying a tag older than an inventory or secret change on main
undoes that change on the server. The automatic rollback uses the previous tag's inventory but the
failed release's `infra/secrets`, so it undoes inventory changes only. After changing inventory or
secrets on main, cut a server release. release-please proposes one only for a `fix` or `feat`
commit under `server/`.

First `scripts/doctor.sh --only deploy,public`: it shows whether the deployed image is the latest
`server-v*` release and how the last `server-release` run ended.

**How the rollback works.** A failed `deploy-prod` rolls itself back and its job summary says what it
restored. It re-points the host to the previous image, and, if the deploy migrated the database,
restores the `pre-migrate-*-v<schema>.db` snapshot that was taken at the start of that deploy
(renamed to `restored-*`; the failed database is kept in `/data/rolled-back-*`). Design details:
[Server deploys and automatic rollback](../operations.md#server-deploys-and-automatic-rollback).
Check that production is healthy on the previous image:

```sh
gh run list --workflow server-release.yml --limit 5     # the failed run; gh run view <id> --log-failed
gh run list --workflow weekly-maintenance.yml --limit 5 # a bad deploy can come from the weekly run too
ssh <admin>@ptt-prod 'sudo docker compose -f /opt/ptt/compose.yaml exec -T pttd /pttd admin status'
```

If the summary warns in capitals that a migrated deploy had **no qualifying snapshot** (or could
not tell whether it migrated), the image was restored but the database was not; the old binary runs
on the newer schema ("rollback mode"), which is safe for expand-then-contract migrations. A person
decides whether to restore data:

```sh
dc exec pttd /pttd admin status        # "schema version: N (newer than binary's M; rollback mode)"
sudo ls -l /data/snapshots             # pre-migrate-*-v<schema>.db, nightly-*.db, restored-*
```

To restore a snapshot by hand (this loses everything written since the snapshot; announce it and
make sure no one is mid-session):

```sh
dc stop pttd
sudo mkdir -p /data/rolled-back-manual
sudo mv /data/pttd.db /data/pttd.db-wal /data/pttd.db-shm /data/rolled-back-manual/ 2>/dev/null
sudo install -o 65532 -g 65532 -m 0600 /data/snapshots/<chosen-snapshot>.db /data/pttd.db
dc up -d pttd
dc exec pttd /pttd admin status
```

Pick the newest `pre-migrate-*` snapshot of the schema version before the bad deploy, or the
newest `nightly-*` one. Keep `/data/rolled-back-manual` until you are sure. Then fix the release and
publish a new one; do not redeploy the bad tag.

## VPS lost or corrupted

Target: under 60 minutes. First `scripts/doctor.sh --only public,healthchecks,deploy`, and try
`ssh <admin>@ptt-prod` and the Vultr console: a dead host means `public` FAIL and `ptt-uptime`
down. If the host answers, use [Server down, VPS reachable](#server-down-vps-reachable) instead.

Choose one:

**A. Restore the latest Vultr backup** (preferred; keeps data). This is exactly the procedure the
[restore drill](restore-drill.md) rehearses, without the rescue-ISO isolation steps (the rescue ISO is
drill-only). Restore the newest automatic backup onto the instance (Vultr console > ptt-prod >
Backups > Restore), then boot normally. Do not use `scripts/restore-drill.sh` here: it only targets a
scratch instance. Do **not**
remove `ptt-prod` from the tailnet: the restored disk is the same node (it carries production's
`/var/lib/tailscale`, the same `100.x` addresses that `20-ptt-listen.conf` and node-exporter rely
on), and removing it first locks admins and CI out. Make sure the old instance is destroyed or
powered off first, because two copies of one node key conflict. Prefer restoring onto the existing
instance (its **Backups > Restore**): this keeps the reserved IP, the firewall group and the OpenTofu
state. Only if the instance is gone, restore onto a new one, move the reserved IP to it, and expect
`tofu plan` drift. Then run the Ansible play and deploy (steps 1 and 2 below).

**B. A fresh VPS from OpenTofu.** `tofu apply` in `infra/tofu/prod` recreates the instance and
reuses the reserved IP ([setup guide](../setup.md#5-production-apply-ansible-and-the-first-deploy), section 5).
It needs a fresh one-time Tailscale auth key and the Vultr apply key, and the lost node removed from
the tailnet first. If your local config files are gone, `scripts/doctor.sh --only local` names the sops
field for each missing file; recreate each from its field in `infra/secrets/github.sops.yaml`:

- `infra/ansible/inventory/group_vars/prod/site.yml` is the whole of field `ANSIBLE_SITE_VARS` (a
  multi-line string):
  `sops --decrypt --extract '["ANSIBLE_SITE_VARS"]' infra/secrets/github.sops.yaml > infra/ansible/inventory/group_vars/prod/site.yml`
- `infra/tofu/backend.hcl` is one line, `bucket = "<TOFU_STATE_BUCKET>"` (see `infra/tofu/backend.hcl.example`).
- `infra/tofu/prod/terraform.tfvars` is assembled from several fields: `zone_name` = `TOFU_ZONE_NAME`,
  `record_name` = `TOFU_RECORD_NAME`, `admin_users` = `TOFU_ADMIN_USERS` (stored as a JSON list; HCL
  accepts it as written). The other variables in `terraform.tfvars.example` are not in sops.
- `infra/tofu/bootstrap/terraform.tfvars` takes `state_bucket_name` = `TOFU_STATE_BUCKET`, plus
  `zone_name` and `record_name` as above; `github_repository` and `github_oidc_subject_prefix` are
  not in sops ([setup guide](../setup.md), section 2).

Extract a single value with `sops --decrypt --extract '["TOFU_ZONE_NAME"]' infra/secrets/github.sops.yaml`.
Note that `scripts/secrets-fill-local.sh` copies the other way (local files into sops); it does not
restore files. Check with `scripts/doctor.sh --only local`. The
database is empty: restore it from a snapshot copied off the old disk if you still have one, or use C.

Then, for A and B:

1. `ssh-keygen -R ptt-prod` (B only: the host key changed; A restores the same host keys), then run the Ansible play:
   **Actions > infra > Run workflow**, approve the plan and the Ansible job. It writes `/opt/ptt`,
   the secrets (including the Healthchecks.io ping key) and the snapshot timer.
2. Deploy the digest production should run: **Actions > server-release > Run workflow** with the
   current `server-v<version>` tag and approve it. `.github/scripts/deployed-image.sh` prints the image
   the host runs (`PTTD_IMAGE` in `/opt/ptt/.env`, over ssh); it is empty on a fresh disk. The GHCR
   `deployed` tag may name an image the host no longer has; the deploy moves the tag.
3. Check `dc exec pttd /pttd admin status` and `dc exec pttd /pttd admin devices`, then
   `scripts/doctor.sh` (all rows OK, and `healthchecks` up within about 10 minutes).

**C. No backup is usable.** Start over with a fresh server and re-enroll every phone (about
5 minutes each):

```sh
dc exec pttd /pttd admin bootstrap --reset <your-name>   # prints a QR to enroll the first admin
```

`--reset` revokes every device and deletes the roster; the family must enroll again. An admin
phone that still holds the signed roster can re-upload it to a rebuilt server instead, which
avoids re-enrolling everyone.

## Phone not receiving pages

Check `scripts/doctor.sh --only healthchecks`: `ptt-fcm` down means the cause is the key, not the phone
(use [FCM key leaked or expiring](#fcm-key-leaked-or-expiring)). Otherwise:

1. On the phone, open the app's setup checklist; fix every red item. Run **Test alert**.
2. Check the phone's OEM battery settings (restricted background use, "optimized" battery for the
   app, Do Not Disturb exceptions).
3. From the server:

   ```sh
   dc exec pttd /pttd admin devices                 # find the device id and last seen
   dc exec pttd /pttd admin test-push <device-id>
   ```

   The errors `test-push` can print are listed in [the setup guide](../setup.md#54-first-deploy).
   `no FCM token` means the phone has not registered: open the app once. Silent phones show an old
   `LAST SEEN`.

## A phone is reported by ptt-phones

The alert body has one line per phone: person, device name, device id, the reason (silent, red
checklist item, no push token) and the app version. The state of every device:
`dc exec pttd /pttd admin devices`.

| Reason | Action |
| --- | --- |
| silent for 48 h | Ask the person to open the app and check the setup checklist. If the phone is lost, use [Lost or stolen phone](#lost-or-stolen-phone). A phone that is switched off or abroad is not an error: it clears when seen |
| red checklist item | The line names the item (for example `battery`, `full_screen`); the person fixes it in the app's setup checklist |
| no push token | Open the app once so it registers with FCM; if it does not, `dc exec pttd /pttd admin test-push <device-id>` |

The check clears when no phone needs attention. A retired device that will never come back:
`dc exec pttd /pttd admin revoke <device-id>`.

## Lost or stolen phone

Revoke it from either admin phone (the app's family list), or from the server:

```sh
dc exec pttd /pttd admin devices
dc exec pttd /pttd admin revoke <device-id>
```

Then enroll the replacement phone. If the lost phone was an admin's, the **other admin revokes it
and enrolls the replacement as an admin**. If **both admin phones are lost**, start a new roster:
`dc exec pttd /pttd admin bootstrap --reset <your-name>` and re-enroll every phone.

## FCM key leaked or expiring

First `scripts/doctor.sh --only healthchecks` (`ptt-fcm` down confirms a rejected key). The
procedure, with every command, is [Key rotation: Firebase key](#firebase-key). In short: a new
key, merged so `infra` deploys it, `admin test-push`, then **delete the old key** in Google Cloud.
`ptt-fcm` goes green again within 6 hours of the redeploy (restart `pttd`, and it pings about a
minute later).

## Signing keystore lost

There is no recovery: release with a new key, and **reinstall the app on every phone and enroll it
again**, because Android refuses an update signed with a different key and the self-update check
requires the old certificate. The steps are [Key rotation: Keystore](#keystore).

## The nightly snapshot failed

First `scripts/doctor.sh --only healthchecks` (`ptt-snapshot` down), then on the server:

```sh
systemctl status ptt-snapshot.timer ptt-snapshot.service
journalctl -u ptt-snapshot.service -n 50 --no-pager
sudo ls -l /data/snapshots | grep nightly-
```

The alert body holds the last lines of the output. Usual causes: `pttd` was not running at 02:00
(a deploy or a crash: fix that, then `sudo systemctl start ptt-snapshot.service`), a full disk
(`df -h /data`), or a failed integrity check (`quick_check` not `ok`: treat the database as
suspect and look at `dc logs pttd`). After the fix, `sudo systemctl start ptt-snapshot.service`
sends a good ping and clears the alert.

## The weekly maintenance run failed

**Inventory and secrets come from the tag.** `deploy-prod` overlays only `.github/scripts` from main.
It deploys the release tag's own `infra/ansible/inventory` and `infra/secrets`. The weekly rebuild
of a tag older than an inventory or secret change on main therefore undoes that change on the
server. After changing inventory or secrets on main, cut a server release (see "A bad release or a
bad migration").

First `scripts/doctor.sh --only deploy,healthchecks` (the `deploy` row shows the latest
`weekly-maintenance` result), then read why:

```sh
gh run list --workflow weekly-maintenance.yml --limit 5
gh run view <run-id> --log-failed          # its first lines say where it stopped
```

| Message | Meaning and action |
| --- | --- |
| `deployed` tag does not exist | Deploy a release through `server-release` first, or seed the tag ([notes](#notes)) |
| production changed since this run resolved it | An approved release deployed meanwhile; nothing was changed. Next Monday rebuilds the new release. Nothing to do |
| build, Trivy, smoke or signing failed | Read the step. A new base-image CVE with no fix needs a waiver PR or a wait; rerun with `gh workflow run weekly-maintenance.yml --ref main` when fixed |
| deploy failed and rolled back | The job summary says what was restored. Production runs the previous image; use [A bad release or a bad migration](#a-bad-release-or-a-bad-migration) to check it |
| no run at all (the check went down by itself) | GitHub dropped that run (it does under load), disabled the schedule after 60 days without repository activity, or the workflow was disabled. `gh workflow enable weekly-maintenance.yml` (harmless if enabled), then `gh workflow run weekly-maintenance.yml --ref main` |

## The nightly security scan failed

First `scripts/doctor.sh --only deploy,healthchecks`, then:

```sh
gh run list --workflow nightly-security.yml --limit 5
gh run view <run-id> --log-failed
gh issue list --label security             # findings are issues, not alerts on this check
```

- `no deployed tag`: deploy a release through `server-release`.
- A failed scan job: read the run, then rerun it with `gh workflow run nightly-security.yml --ref main`.
- **No run at all** (the check went down by itself, nothing in `gh run list`): GitHub delays or drops
  scheduled runs under load, and disables schedules in a public repository after 60 days without
  repository activity. `gh workflow enable nightly-security.yml` (harmless if enabled), then
  `gh workflow run nightly-security.yml --ref main`. A single late or missing night is GitHub's
  side; the check's grace period absorbs most of them.
- A **finding** is a GitHub issue labelled `security`, not an alert on this check. Fix it, or
  waive it with an expiring entry in `.trivyignore.yaml` or `osv-scanner.toml`
  ([operations.md](../operations.md#security-scans-as-hard-gates)).

## A Renovate PR is stuck

The `ptt-renovate` body lists the stuck PRs: still failing after a retry on current `main`, or
failing for 7 days ([operations.md](../operations.md#renovate-retry)). Nothing is broken in
production; dependency updates have stopped flowing for those packages.

```sh
gh pr checks <pr>
gh run view <run-id> --log-failed
gh run list --workflow renovate-retry.yml --limit 5    # when the body says the run itself failed
```

- A sops or gitleaks bump: copy the new hash from the release's checksums file into
  `.github/scripts/install-sops.sh` (`SOPS_SHA256`) or `ci.yml` (`GITLEAKS_SHA256`) on the PR
  branch, then merge.
- A new lint finding or a breaking change: fix the code on the PR branch (or in a PR to `main`,
  after which the next daily run retries the Renovate PR), or close the PR: Renovate then skips
  that version and opens a new PR for the next one.
- The run failed or did not run: read it, then `gh workflow run renovate-retry.yml --ref main`.
  `.github/scripts/renovate-retry.sh --dry-run` shows what it would do without changing anything.

## Android release

1. Close and reopen the android release PR (release-please) so `ci` runs (ADR 0005), then merge
   it. `android-release` starts. Approve the `release` environment (signs), then the `production`
   environment (publishes).
   `scripts/pr-status.sh <pr>` shows the PR's checks.
2. Check: `dc exec pttd /pttd admin status` shows `app latest: <version>`, and a phone's
   self-update installs it within a day (or on the next app start).
3. A bad release: do not re-point `latest` older unless you have to; publish a fixed patch
   release instead. To re-point after removing a bad release from the server by hand, run
   `android-release` manually with the tag and `allow_older` true
   (`gh workflow run android-release.yml -f tag=android-v<version> -f allow_older=true`).
4. To force old apps to update: raise `android/min-supported-version.txt` in a deliberate PR.

## Key rotation

Every value lives in `infra/secrets/github.sops.yaml` ([ADR 0015](../adr/0015-github-secrets-in-sops.md)).
Rotate there, then push with `scripts/gh-secrets-sync.sh --apply --only NAME,..`. A new one-time value goes
into sops at once with `scripts/sops-prompt.sh NAME`. Revoke the old credential only after the new one is
proven. `scripts/doctor.sh --only rotation` only reports a pending deploy-key rotation; the yearly
rotations in the [maintenance calendar](#maintenance-calendar) are yours to remember.
`gh-secrets-sync.sh` pushes every scope, so each rotation updates both the `production` and the
`maintenance` copies ([ADR 0012](../adr/0012-weekly-maintenance-deploys-without-approval.md)).

### Firebase key

Yearly, and immediately if the key file may have been copied.

1. Google Cloud console > Service Accounts > `fcm-sender` > Keys: create a **new** JSON key. Keep the old
   one until the new one works.
2. Encrypt it over the old file (the setup guide's [CI age key step](../setup.md#44-the-ci-age-key-and-the-encrypted-secrets)
   has the `sops --encrypt --filename-override infra/secrets/fcm-service-account.sops.json ...` command;
   `grep -c 'PRIVATE KEY'` on the result must print 0) and merge the change, so `infra` redeploys and
   `pttd` restarts with the new file.
3. Check with `dc exec pttd /pttd admin test-push <device-id>`.
4. **Delete the old key** in the console. After a suspected leak, look in Logs Explorer for unexpected
   `google.firebase.fcm` calls and review the account's activity.
5. Shred every plaintext copy. If the service account itself may be compromised, delete it, create a new
   one with the same single role, and repeat.

### Healthchecks key

The read-write API key (`HEALTHCHECKS_API_KEY`, used by `scripts/healthchecks-sync.sh`): create a new one in
Project Settings > API Access, `scripts/sops-prompt.sh HEALTHCHECKS_API_KEY`, run
`scripts/healthchecks-sync.sh` (report only) to prove it, then revoke the old one.

The ping key (after a suspected leak, or when an admin leaves): create a new one in Project Settings > Ping
key, re-encrypt it into `infra/secrets/healthchecks-ping-key.sops.txt` (setup guide,
[ping key](../setup.md#44-the-ci-age-key-and-the-encrypted-secrets)), `scripts/gh-secrets-sync.sh --apply --only HC_PING_KEY`, let `infra`
deploy it, check that all seven checks still receive pings, then revoke the old key.

### Deploy key

`scripts/rotate-deploy-key.sh start`, then `gh workflow run infra.yml --ref main`. If the plan shows
changes, approve `tofu apply (prod)` first, then `ansible (site.yml)`. Then
`scripts/rotate-deploy-key.sh finish` (it refuses unless that ansible job was green; after a laptop
`site.yml` run use `--i-ran-site-yml`), run the infra workflow once more, and check with `scripts/rotate-deploy-key.sh status`. If `finish` fails part-way, re-run
it. If CI's `ANSIBLE_SITE_VARS` and the local file drifted:
`scripts/secrets-fill-local.sh --force --only ANSIBLE_SITE_VARS && scripts/gh-secrets-sync.sh --apply --only ANSIBLE_SITE_VARS`,
then `finish` again.

### Tailscale OAuth clients

Two clients, both yearly. Create the new one in the admin console, put it into sops, push it, prove it,
then revoke the old one.

- CI client (scope Keys > Auth Keys: Write, tag `tag:ci`): `scripts/sops-prompt.sh TS_OAUTH_CLIENT_ID TS_OAUTH_SECRET`,
  then `scripts/gh-secrets-sync.sh --apply --only TS_OAUTH_CLIENT_ID,TS_OAUTH_SECRET`. It is stored in both
  `production` and `maintenance`, so the sync updates both. Run the `infra` ansible job to prove it.
- Admin client (scope Policy File: Write, used by `scripts/tailscale-policy-sync.sh`):
  `scripts/sops-prompt.sh TAILSCALE_OAUTH_CLIENT_ID TAILSCALE_OAUTH_SECRET`, then
  `scripts/tailscale-policy-sync.sh` (report only) to prove it.

### Vultr keys

Yearly. Two keys: `VULTR_API_KEY` (apply, production) and `VULTR_API_KEY_PLAN` (a repository secret for plans; it
has `subscriptions_view` and `firewall`, so it can also change firewall groups). In the
Vultr console create the replacement with the same access restrictions, `scripts/sops-prompt.sh <NAME>`,
`scripts/gh-secrets-sync.sh --apply --only <NAME>`, run the `infra` workflow (plan, and apply if it
shows changes), then delete the old key.

### CI age key

Order matters, so CI can always decrypt:

1. `age-keygen -o ci-age.key`. Add the new public key to `.sops.yaml` as an **extra** recipient (keep the
   old one) and `sops updatekeys` every `infra/secrets/*.sops.*` file except `github.sops.yaml`. Merge.
2. Put the new identity in sops (`scripts/sops-prompt.sh SOPS_AGE_KEY`), delete `ci-age.key`, and push it:
   `scripts/gh-secrets-sync.sh --apply --only SOPS_AGE_KEY`.
3. Run the `infra` workflow to prove CI decrypts with the new key.
4. Remove the old public key from `.sops.yaml`, `sops updatekeys` the same files again, and merge.

After a **leak** of the old key, `updatekeys` keeps the data key, and the old ciphertext is in git history,
so rotate every secret those files contain too: the FCM key, the ping key and each other sops value.

### Keystore

Not rotated: a different signing key breaks updates on every installed phone. Only if it is lost or
compromised there is no recovery, and you release with a new key:

1. Clear the `ANDROID_KEYSTORE_*` fields in sops (`scripts/new-release-keystore.sh` refuses to replace an
   existing keystore), then run `scripts/new-release-keystore.sh`. It writes only sops
   (`ANDROID_KEYSTORE_BASE64`, `ANDROID_KEYSTORE_PASSWORD`, `ANDROID_KEY_ALIAS` and
   `ANDROID_SIGNING_CERT_SHA256`; see the [setup guide](../setup.md#7-android)); push them with
   `scripts/gh-secrets-sync.sh --apply`. Put the new release SHA-1 (the script prints it) into the
   Firebase Android API key restriction (setup guide, section 7 step 3), or the newly signed app
   cannot register with FCM.
2. Publish a release (see [Android release](#android-release)).
3. **Reinstall the app on every phone and enroll it again**: Android refuses an update signed with a
   different key, and the self-update check requires the old certificate.

## Maintenance calendar

Each row is a command or a dated action. `scripts/doctor.sh` is read-only.

| When | Task | Command |
| --- | --- | --- |
| Weekly | Nothing manual | `weekly-maintenance` ships the maintenance release; `ptt-weekly` alerts if it fails |
| Monthly | Health report and the grouped Android dependency PR | `scripts/doctor.sh`; review and merge the Renovate PR (`scripts/pr-status.sh <pr>`); `dc exec pttd /pttd admin status`; the monthly 30 minutes |
| Quarterly | Run Test alert on every phone; confirm every checklist is green | The app's setup checklist and **Test alert** on each phone; `dc exec pttd /pttd admin devices` for last-seen times |
| Yearly | Raise `targetSdk` | Do the reminder issue Renovate raises; review new background, notification and lock-screen restrictions |
| Yearly | Rotate the FCM key, Vultr keys, Tailscale OAuth clients, deploy key | [Key rotation](#key-rotation): `scripts/rotate-deploy-key.sh start`, `scripts/sops-prompt.sh <NAME>`, `scripts/gh-secrets-sync.sh --apply --only <NAME>`; the Healthchecks.io keys if in doubt |
| Yearly | Restore a Vultr backup onto a scratch VPS | `scripts/restore-drill.sh prepare`, then `up`, `rescue`, `boot`, `check`, `down` ([restore-drill.md](restore-drill.md)) |
| Yearly | Rollback drill (same week as the restore drill) | `scripts/rollback-drill.sh pre`, `start`, `verify` ([rollback-drill.md](rollback-drill.md)) |
| Yearly | Review costs | Vultr, Route 53, Healthchecks.io plan limits; the estimate is in [spec.md](../spec.md#operations) |

## Notes

- **The `deployed` tag.** The weekly and nightly workflows read the GHCR tag `deployed`. A normal
  `server-release` deploy sets it; if the `tag deployed` job fails, re-run it before the next weekly
  run. To seed it by hand (digest from `.github/scripts/deployed-image.sh`, or `PTTD_IMAGE` in
  `/opt/ptt/.env`):
  `docker buildx imagetools create --prefer-index=false --tag ghcr.io/<owner>/<repo>/pttd:deployed ghcr.io/<owner>/<repo>/pttd@sha256:<digest>`.
- **Concurrency.** The deploy jobs share the group `deploy-production`. One runs, at most one
  waits, and a third cancels the waiting one. The deploy and infra-ansible jobs wait up to 10 minutes for
  active sessions to end, then fail without changing the host.
- **A failed first deploy has nothing to roll back to.** There is no previous release, so the host
  is left as it was. Fix the cause and run the workflow again.
- **Redeploy a release.** Actions > server-release > Run workflow, branch `main`, tag
  `server-vX.Y.Z`. The rebuilt image has a new digest; an older tag also copies that tag's
  `compose.yaml` and `Caddyfile`.
- **Scheduled workflows** are disabled by GitHub after 60 days without repository activity:
  `gh workflow enable <file>`, then run it once by hand.
- **Rollback drill caution.** Actions > rollback-drill > Run workflow, `confirm` = `break production`,
  causes a few minutes of downtime.
- **The infra ansible job** runs the health and smoke checks after `site.yml` once a release is deployed.
