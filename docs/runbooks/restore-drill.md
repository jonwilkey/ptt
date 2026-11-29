# Runbook: restore drill (Vultr backup onto a scratch VPS)

Proves that the newest Vultr backup boots, holds a consistent database with every device and the
current roster, has a recent nightly snapshot beside it, and that `pttd` from that disk starts and
serves it. It is the milestone 6 exit check and a yearly item in the maintenance calendar
([operations.md](operations.md#maintenance-calendar)). The design and the reasoning for the
isolation steps are in
[docs/operations.md](../operations.md#restore-drill-a-vultr-backup-onto-a-scratch-vps).

The spec's target for a real restore is **under 60 minutes**; the clock starts at `prepare` and
`check` reports the elapsed minutes against it.

**The restored disk is a copy of production.** On its own it would rejoin the tailnet as
`ptt-prod`, push to the family's phones with the real FCM key, ping Healthchecks.io with the real
key (masking a real outage), and ask Let's Encrypt for the real name. The `rescue` step removes
all of that before the disk boots normally, and `check` proves it did. Do not skip or reorder the
steps: the disk must never boot before `rescue` has run, and `pttd` is only started by `check`,
after the identity is proven stripped.

You need: Vultr account access, the Tailscale admin console, `ssh` from a machine on the tailnet,
and about two hours the first time. The scratch instance costs a few cents.

`scripts/restore-drill.sh` runs the whole procedure. It writes only to resources it created
(label `ptt-drill`, ids recorded in `.drill/restore-state.json`) and never to production; the
only things it does to production are GET calls and read-only `ssh` commands in `prepare`. Every
command prints one row per check: `OK`, `WARN`, `FAIL`, `SKIP` or `TODO`. Exit code 0 means no
`FAIL`.

**Tailscale scopes.** To let it manage Tailscale, the OAuth client behind the sops file needs two
more scopes: `auth_keys` (with tag `tag:ptt-server`) and `devices:core` write. Without them the
auth key and device rows are `TODO`: create a one-day, single-use, non-reusable, non-ephemeral,
pre-approved `tag:ptt-server` key named `ptt-drill` in the Tailscale console (**Settings > Keys**),
use it in the console step, and remove the `ptt-drill` machine and the key by hand in `down`.

## 1. `prepare`

```sh
scripts/restore-drill.sh prepare
```

Checks the tools and sops fields, finds the production instance and its newest automatic backup,
records production's reference values over read-only `ssh` (device count, a hash of the stable
`admin devices --json` columns and the device ids, no names; schema version, snapshot names), creates the one-shot auth key and starts the clock.
Rows: `tools`, `sops`, `instance`, `backup`, `reference`, `authkey`, `tsprod`.

On `FAIL`: no backup or an unreachable production is the thing to fix first (a backup older than
25 hours is a `WARN`: the automatic backups may have stopped). Nothing else has changed yet, so
rerun after fixing. `prepare` changes nothing but the state file and the auth key.

## 2. `up`

```sh
scripts/restore-drill.sh up
```

Creates a firewall group with no rules and a scratch instance labelled `ptt-drill` (production's
region and plan, no reserved IP, no automatic backups, no DNS record), attaches a rescue ISO, waits
for it to mount, then restores the backup onto the scratch instance and waits for the restore. Rows:
`firewall`, `instance`, `iso`, `restore`. Use `--iso-id ID` to choose the ISO. The instance boots
the ISO, so the restored disk does not run.

On `FAIL`: the row names what stopped. If it stops after the instance exists, rerun `up` (it picks
up the recorded ids) or run `down` and start again. Never create the instance by hand to get past
a failure.

**If Vultr refuses to restore a backup onto another instance:** in the Vultr portal convert the
backup to a snapshot, then restore that snapshot (`snapshot_id`) onto the ISO-mounted scratch
instance. Never deploy a new instance from the snapshot: it would boot the disk without the ISO.
(`up` has no `--snapshot-id` option; do this step in the portal and continue at `rescue`.)

> If the scratch instance booted the restored disk by mistake: power it off at once, then check
> that the real `ptt-prod` shows as connected in the Tailscale console (`status` below reports a
> second `ptt-prod` device as a `FAIL`, but only once the disk has joined the tailnet, so it
> cannot catch a boot that never reached Tailscale, nor a push or ping already sent), that
> `ptt-uptime` is green in Healthchecks.io, confirm SSH to `ptt-prod` still works (the same node
> key briefly ran twice), and tell the other admin. Then reboot into the ISO and continue at
> `rescue`, or run `down` and start again at `prepare`.

## 3. `rescue` (console paste)

```sh
scripts/restore-drill.sh rescue
```

Prints a short command to paste into the **Vultr web console** of the scratch instance, which is
sitting in the rescue ISO. It downloads `restore-drill-rescue.sh` from the pushed `origin/main`
commit and checks its sha256 before running it (`--full` prints the whole script instead,
`--root-password` adds the console password fallback). In the rescue shell it mounts the root
filesystem and removes production's identity: the Tailscale state, the tailnet-only sshd listener,
the FCM and ping key files and their `.env` lines, the snapshot timer, and the old Docker
containers (parked, so `restart: unless-stopped` cannot bring back Caddy), and installs a one-shot
unit that joins the tailnet as `ptt-drill` on first boot with the auth key.

On a failure in the console: the script stops at the first error and says which. `ABORT: expected
exactly one partition of <disk> holding opt/ptt/.env, found N` means it could not pick the root
filesystem on its own (N is 0 or more than one): follow appendix step 3 by hand (`lsblk`, mount
the right partition). Do not boot the disk until it finishes. Fall back to the manual
commands in the appendix if the download or the checksum fails.

## 4. `boot`

```sh
scripts/restore-drill.sh boot
```

Type `boot ptt-drill` when asked. Detaches the ISO and reboots the scratch instance from its disk.
Row: `boot`. The host firewall allows port 22 from `tailscale0` only and the Vultr group
has nothing open, so sshd listening everywhere on the scratch box is not reachable from outside
([infra/ansible/README.md](../../infra/ansible/README.md), "Lock-out recovery").

On `FAIL`: the row says which call failed; detach the ISO in the portal (**Settings > Custom
ISO > Detach**) and reboot there, then continue.

## 5. `status`

```sh
scripts/restore-drill.sh status
```

Read-only; run it as often as you like while the node joins. Rows: `instance`, `iso`, `firewall`,
`tailscale`, `drill-ip`, `identity`, `prod-endpoints`. It shows the scratch instance, the ISO
attachment, the firewall group and whether a `ptt-drill` device is online in the tailnet;
`drill-ip` proves that device is the scratch instance (its Tailscale endpoints include the
instance's IP), which is what you trust before accepting its new ssh host key in step 6. A second `ptt-prod` device is a `FAIL`: the restored
disk booted with production's identity (follow the recovery block above, then remove that device
in the Tailscale console). It only sees the tailnet and the Vultr API, so it cannot prove the
disk is clean; `check` does that. If `ptt-drill` does not appear after a few minutes, look in the
Vultr web console (the one-shot unit logs there); if the machine is under another name, remove it
in the Tailscale console, rerun `rescue` from the ISO and start over from there. If the join was
a `TODO` (no scopes), do it by hand in the console:

```sh
tailscale up --auth-key=tskey-auth-EXAMPLE --advertise-tags=tag:ptt-server --hostname=ptt-drill --accept-dns=false
```

## 6. `check`

```sh
scripts/restore-drill.sh check
```

**First, the ssh host key.** `ptt-drill` offers a **new** host key, not production's: cloud-init
regenerates host keys when it sees a new instance id. `check` then fails with "unknown ssh host
key". Before accepting it, run `scripts/restore-drill.sh status`: its `drill-ip` row must be `OK`
(the tailnet's `ptt-drill` has the scratch instance's IP among its endpoints). Then
`ssh-keyscan -t ed25519 ptt-drill | ssh-keygen -lf -`, `ssh ptt-drill true`, check that the
fingerprint ssh shows is the same, answer `yes`, and rerun `check`. After the drill,
`ssh-keygen -R ptt-drill`.

Runs over `ssh` to the **scratch host only**: `ptt-drill` by default (`--drill-host` or
`PTT_DRILL_HOST`). It refuses a drill host equal to the production ssh host or starting with
`ptt-prod`, or starting with `-`, and first proves the node's Tailscale HostName is `ptt-drill` and
that the Vultr metadata instance id matches the scratch instance `prepare`/`up` recorded (a
leftover `ptt-drill` from an earlier drill fails; unreachable metadata is a `WARN`), stopping with
a `FAIL` otherwise. Every remote command is fixed, and Caddy is never started. Admin logins are the
production ones (the disk is a copy). Rows, in order:

| Row | What it proves |
| --- | --- |
| `guard`, `identity` | The host is the scratch node, `ptt-drill`, online |
| `isolation` | No `20-ptt-listen.conf`, empty `/opt/ptt/secrets`, empty FCM and ping `.env` values, snapshot timer not enabled, no Caddy container |
| `schema` | `migrate status`: every migration applied, top version equals `prepare`'s (`WARN` if it differs only because production deployed a newer schema after the backup) |
| `devices` | `admin devices --json`: count and a hash of the stable columns (id, person, admin, name, test flag, revoked time; not last seen or version) equal `prepare`'s. Devices revoked on production after the backup are a `WARN`, any other difference a `FAIL` naming ids only |
| `snapshot` | Newest `nightly-*.db` is at most 24 h older than the backup; its age is shown |
| `backup-age` | Backup age at restore time (`WARN` over 25 h) |
| `serve`, `status` | Starts `pttd` alone, polls `admin status --json` (database ok, same schema version) for up to 60 s (`PTT_DRILL_CHECK_TIMEOUT`), then `/internal/status` answers |
| `containers` | `docker ps` shows only `pttd` |
| `logs` | The startup lines "FCM is not configured" and "healthchecks ping key not set" are present; "FCM not configured" push failures are counted as proof the stripping worked; any other push or ping failure line is a `FAIL` |
| `timing` | Minutes since `prepare` against the 60-minute target (`WARN` over) |
| `drill-log` | A ready-to-paste drill-log row |

If compose reports an existing endpoint or network the check retries once after
`docker network rm ptt_default` (scratch box only) and shows that as a `WARN`.

The results are saved in the state file for `down` to print, including after a `FAIL` once the
identity is proven.

On `FAIL`:

- `guard` or `identity`: nothing ran on the host; fix the name or the node (see `status`).
- `isolation` ("identity not stripped"): the named item is still on the disk. Do not leave `pttd`
  running; reboot into the rescue ISO (portal), rerun `rescue` and `boot`.
- `schema` or `devices`: the restored data differs from what `prepare` recorded, and the row names
  the ids or versions. A device enrolled or changed on production after the backup, or a schema
  newer than the nightly's, is expected drift: run `prepare` again and a new drill if you want a
  clean pass. A restored device missing from production, or a schema older than the backup's, is a
  real finding to investigate.
- `snapshot`: the nightly snapshots had stopped; check the `ptt-snapshot` Healthchecks.io check.
- `serve`: read `docker compose logs pttd` on the scratch box, and note the cause in the drill log.
- `logs`: only failed attempts are logged. Pushes that fail with "FCM not configured" are
  expected and count as proof the stripping worked. A `FAIL` means either a push or ping failed
  for another reason (`roster push`, `check_in push`, `page push`, `healthchecks ping failed`), or
  a startup line ("FCM is not configured", "healthchecks ping key not set") is missing; both mean
  the keys may be present: stop and treat it like the recovery block above. The `isolation` row
  is the proof that nothing could succeed.

Because `PTTD_FCM_CREDENTIALS_FILE` is empty, `admin test-push` on the scratch box reports FCM is
not configured; do not try to make it work.

## 7. `down`

```sh
scripts/restore-drill.sh down
```

Type `destroy ptt-drill` (or pass `--yes`). Prints `check`'s summary and the drill-log row (a
`WARN` if `check` never ran), deletes the scratch instance, firewall group, the `ptt-drill` device
and the auth key (each only after a re-GET proves it is the one the script created), then checks
production is untouched: `ptt-prod` connected, and the Healthchecks.io checks unchanged. Rows:
`instance`, `firewall`, `tailscale`, `authkey`, `prod`, `check` (a `WARN` if `check` never ran),
`drill-log`, `elapsed`, `password`.

On `FAIL` or `TODO`: finish the named deletion by hand in the Vultr or Tailscale console, and
confirm production in Tailscale and Healthchecks.io. Finally, paste the drill-log row below,
delete any copy of the auth key and the drill root password from the password manager, and delete
`.drill/restore-state.json`.

## What to verify (summary)

| Check | Pass | Proven by |
| --- | --- | --- |
| Backup restored | The newest automatic backup is the source; recent (under about 25 hours) | `prepare` `backup`, `check` `backup-age` |
| Identity stripped | Node is `ptt-drill`; Caddy never started; no secrets on the disk | `check` `identity`, `isolation`, `containers`, `logs`; `status` for a second `ptt-prod` |
| Schema | `migrate status` all applied; equals production's version | `check` `schema` |
| Roster | `admin devices` matches production's devices and people | `check` `devices` |
| Snapshot | A `nightly-*.db` at most 24 hours older than the backup | `check` `snapshot` |
| Serves | `admin status` healthy; `/internal/status` healthy | `check` `serve` |
| Time | Under 60 minutes from `prepare` | `check` `timing` |
| Production | Untouched; checks green; no emails | `down` `prod`, `prod-endpoints` |

## Drill log

Add a row after each drill (dates and durations only; no names or addresses). `check` prints the
row as `| date | age h | min | result |`; add your notes to it.

| Date | Backup age | Minutes | Result and notes |
| --- | --- | --- | --- |
| 2026-11-29 | 22 h | 32 | pass. First real run: restoring a backup onto another instance works, and the ISO stays attached through the restore. `check` needed the `instance-v2-id` metadata fix and a by-hand host-key accept (new key from cloud-init). The `ptt-drill` device was removed by hand because the admin client had only `devices:core` read |

## Appendix: without the scripts

The same procedure by hand, in the Vultr portal (**outside OpenTofu**; nothing here may be added
to `infra/tofu/`), the Tailscale console and the consoles of the scratch instance.

1. **Prepare.** Use production's region and plan. Create a Tailscale auth key (**Settings > Keys**):
   description `ptt-drill`, **Reusable off**, **Expiration 1 day**, **Ephemeral off**,
   **Pre-approved on**, tag `tag:ptt-server`. Record production's reference values:

   ```sh
   ssh <admin>@ptt-prod 'sudo docker compose -f /opt/ptt/compose.yaml exec pttd /pttd admin devices'
   ssh <admin>@ptt-prod 'sudo docker compose -f /opt/ptt/compose.yaml exec pttd /pttd admin status'
   ssh <admin>@ptt-prod 'sudo ls -l /data/snapshots'
   ```

2. **Instance.** Deploy a new instance (same region and plan, hostname `ptt-drill`, no reserved IP,
   no automatic backups, no DNS record) with a **new firewall group with no rules**. Add a rescue
   ISO (**Settings > Custom ISO**) and confirm in the web console that it boots the ISO **before**
   restoring. Restore the newest automatic backup onto the scratch instance (**Backups > Restore**)
   and watch the console in case it boots the disk. Reboot from the ISO.
3. **Strip identity** in the rescue shell (the root filesystem is usually the first partition;
   `lsblk` shows it, adjust `/dev/vda1`):

   ```sh
   mount /dev/vda1 /mnt
   test -f /mnt/opt/ptt/.env || echo "wrong partition"   # the first partition may be the EFI one; try vda2
   rm -rf /mnt/var/lib/tailscale
   rm -f /mnt/etc/ssh/sshd_config.d/20-ptt-listen.conf
   rm -f /mnt/opt/ptt/secrets/*
   sed -i -e 's|^PTTD_FCM_CREDENTIALS_FILE=.*|PTTD_FCM_CREDENTIALS_FILE=|' \
          -e 's|^PTTD_HEALTHCHECKS_PING_KEY_FILE=.*|PTTD_HEALTHCHECKS_PING_KEY_FILE=|' \
          /mnt/opt/ptt/.env
   rm -f /mnt/etc/systemd/system/timers.target.wants/ptt-snapshot.timer
   # Park the old containers so restart: unless-stopped cannot bring back Caddy and pttd.
   mv /mnt/var/lib/docker/containers /mnt/var/lib/docker/containers.parked
   grep -E '^PTTD_(FCM|HEALTHCHECKS)' /mnt/opt/ptt/.env     # empty values
   chroot /mnt passwd root   # one-time drill password
   umount /mnt
   ```

   Detach the ISO (**Settings > Custom ISO > Detach**) and reboot from the disk.
4. **Join the tailnet** from the Vultr web console (log in as `root`):

   ```sh
   tailscale up --auth-key=tskey-auth-EXAMPLE --advertise-tags=tag:ptt-server --hostname=ptt-drill --accept-dns=false
   tailscale status | head -3
   ```

   The node must appear as `ptt-drill`, **not** `ptt-prod` or `ptt-prod-1`; otherwise remove it in
   the console, `rm -rf /var/lib/tailscale` and start over from step 3. Then
   `ssh <admin>@ptt-drill 'sudo -n true && echo ok'`.
5. **Check the data** (no `sqlite3` needed):

   ```sh
   sudo docker compose -f /opt/ptt/compose.yaml run --rm --no-deps pttd migrate status
   sudo docker compose -f /opt/ptt/compose.yaml run --rm --no-deps pttd admin devices
   sudo ls -l /data/snapshots
   ```

   Pass: every migration is applied (a schema newer on production than here is fine if the newest
   nightly matches this one); the same device count and names as step 1 (ignore last seen and
   version; a device revoked since the backup is fine); the newest nightly is at most 24 h older
   than the backup. Otherwise compare against the summary table.

6. **Start `pttd` alone** (if compose reports an existing endpoint or network, run
   `sudo docker network rm ptt_default` on the scratch box and rerun). **Never start Caddy.**

   ```sh
   sudo docker compose -f /opt/ptt/compose.yaml up -d --no-deps pttd
   sudo docker compose -f /opt/ptt/compose.yaml exec pttd /pttd admin status
   curl -fsS 127.0.0.1:9090/internal/status
   sudo docker compose -f /opt/ptt/compose.yaml logs --tail 30 pttd
   ```

   Pass: `admin status` shows database ok and the same schema version, `/internal/status`
   answers, and the logs show "FCM is not configured" and "healthchecks ping key not set" with no
   other push or ping failure. Otherwise compare against the summary table.

7. **Tear down.** Destroy the instance (**Settings > Destroy**), then its firewall group; remove the
   machine `ptt-drill` and revoke the auth key in Tailscale; confirm `ptt-prod` is connected and
   the Healthchecks.io checks are as before; delete the key and the drill root password from the
   password manager; fill in the drill log.
