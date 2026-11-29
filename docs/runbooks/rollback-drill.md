# Runbook: rollback drill

Proves that a deliberately broken release rolls back by itself (milestone 6 exit check, then once
a year with the [restore drill](restore-drill.md)). The drill deploys a build of the release
production already runs, plus one extra migration and a `/healthz` that answers `503`. The
deploy must migrate, fail health, restore the pre-migration snapshot, and put the previous image
back. Design and rules: [docs/operations.md](../operations.md#proving-it-the-rollback-drill).

Production is **down for a few minutes**, so pick a quiet time and tell the family first. Every
admin gets a `ptt-uptime` "down" email (and an "up" email if their integration notifies on up):
that is expected, and it proves the alert path ([setup guide, monitoring](../setup.md#6-monitoring)).
Do not pause the check.

## Before you start

`scripts/rollback-drill.sh` does the checking and the comparing. It needs `gh` (logged in), `ssh` to
the production host, `curl` and `python3`; `sops` is required (the domain
comes from `TOFU_RECORD_NAME`; only a missing `HEALTHCHECKS_API_KEY` skips the Healthchecks check). The ssh host defaults to `ptt-prod`; set `--ssh-host` or `PTT_SSH_HOST` to change it.
The ssh user comes from your own ssh config (`~/.ssh/config`), not from the script.

```sh
scripts/rollback-drill.sh pre
```

`pre` is read-only, apart from writing `.drill/rollback-state.json` (git-ignored; `--state FILE`
overrides). It checks that:

- `gh` is authenticated and the repository resolves.
- The release behind the GHCR `deployed` tag **contains the drill build** (the drill SQL and Go
  files and the `GO_TAGS` build argument). A release cut before they merged does not; merge the
  pending server release PR and approve its deploy first.
- No `infra`, `rollback-drill`, `server-release`, `weekly-maintenance` or `release-please` run is
  active (in progress, queued, pending, requested or waiting). `deploy-prod` is not checked: it only
  runs inside those workflows.
- Production reports `database: ok` and **no active sessions** (wait if a phone is mid-session).
- `https://<server-name>/healthz` answers 200.

It records the `version` and `schema version` to compare afterwards. Fix every `FAIL` row first.

## Run it

1. Start it. This runs `pre` again, then asks you to type `break production` (there is no
   `--yes`), dispatches `rollback-drill.yml` on `main` and stores the run id:

   ```sh
   scripts/rollback-drill.sh start
   ```

2. The `build` job builds the drill image (a few minutes). Then the deploy job waits for an
   approval of the `production` environment: approve it (**Review deployments**) when the family
   has been told.
3. The deploy job waits for no active sessions, runs Ansible with the drill image (the new `pttd`
   migrates to schema 99999 and answers `503`), fails health within 2 minutes, and rolls back:
   restores the snapshot taken at the start of this deploy and redeploys the previous image.
   Allow 10 to 15 minutes in all.
4. Verify. `--wait` follows the run (`gh run watch`) first; without it, a run that has not
   finished exits 1 with "still running, rerun verify later":

   ```sh
   scripts/rollback-drill.sh verify --wait
   ```

## What success looks like

`verify` is read-only and exits 0 only if every row is `OK`, `WARN` or `SKIP` (no `FAIL`):

- The run finished with conclusion **success**. In this mode the deploy job passes only if the
  rollback happened, so a green run means the rollback ran, a snapshot taken at or after the
  deploy's start was restored, and production is healthy on the previous image.
- The run's annotations carry no warning about a missing pre-migration snapshot.
- `/healthz` answers 200, and `admin status` shows `database: ok`, the recorded `schema version`
  (not `99999`) and the recorded `version`. Without a state file the equality checks are a `WARN`;
  `99999` still fails.
- On the host there is exactly one `restored-pre-migrate-*` in `/data/snapshots` and at least one
  `/data/rolled-back-*` directory (the failed database, kept for inspection), both newer than the
  run's start.
- The Healthchecks `ptt-uptime` check flipped down and back up since the run started (`SKIP` if
  `HEALTHCHECKS_API_KEY` is unavailable).

Two things the script cannot see are printed as `TODO` rows. Check them yourself:

- Every admin received the `ptt-uptime` "down" email (and the "up" email, for integrations set to
  notify on up). If one did not, fix that admin's Healthchecks.io integration before calling the
  drill done. `verify`'s `hc` row proves the check itself went down and back up.
- An enrolled phone still works afterwards (send a page; or Test alert in its setup checklist).

On success `verify` prints a ready-to-paste [drill log](#drill-log) row. It does not edit this file.

### Manual fallback

If the script cannot run, the same checks by hand (`<admin>` is your ssh user):

```sh
gh workflow run rollback-drill.yml --ref main -f confirm='break production'
gh run list --workflow rollback-drill.yml --limit 1   # then: gh run watch <run-id>
curl -fsS https://<server-name>/healthz
ssh <admin>@ptt-prod 'sudo docker compose -f /opt/ptt/compose.yaml exec -T pttd /pttd admin status'
ssh <admin>@ptt-prod 'sudo ls /data/snapshots | grep restored-; sudo ls -d /data/rolled-back-*'
```

Compare `version` and `schema version` with the values from before the drill (note them first),
and look for a `NO PRE-MIGRATION SNAPSHOT` warning in the run summary.

## Afterwards

- Delete the `drill-<run id>` image tag from the GHCR package (`pttd`) if you like; it is never
  deployed again.
- Delete `/data/rolled-back-<timestamp>/` when you have looked at it, or leave it: the next
  rollback replaces it.
- Record the date and result in the [drill log](#drill-log) below.

## If the drill fails

| Symptom | Meaning and next step |
| --- | --- |
| Fails in the first step | `confirm` was not exactly `break production`, or the run is not on `main`, or the `deployed` tag is missing or older than the drill: see "Before you start" |
| Failed, production healthy on the previous image | The rollback ran but a check (restored snapshot, schema version) did not hold. Read the summary; production is fine, the drill is not proven |
| Production still down after the run | The rollback itself failed: follow "Server down, VPS reachable" in [operations.md](operations.md#server-down-vps-reachable) |
| `schema version` is `99999` or `newer than binary's` | The restore did not happen. Treat as an incident: restore the newest `pre-migrate-*` snapshot by hand ([operations.md](operations.md#a-bad-release-or-a-bad-migration)) and tell the other admin |

## Drill log

Add a row after each drill (dates and durations only; no names or addresses).

| Date | Run id | Result and notes |
| --- | --- | --- |
| 2026-11-29 | 46234565539 | success; 3 min deploy and rollback (about 16 min with the approval wait); rolled back to 0.5.2, schema 5. `ptt-uptime` down 06:54Z, up 06:56Z; down email received (integration notifies on down only). Phone check not done. First run: `verify` needed #101 (live Healthchecks flips shape) |
