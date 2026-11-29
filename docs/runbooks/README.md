# docs/runbooks/

Step-by-step operational runbooks (server down, VPS rebuild, lost phone, key rotation, and so
on), expanding the runbook table in `docs/spec.md`.

Written alongside the features they cover, mostly in milestone 6 (hardening and operations).

| Runbook | When |
| --- | --- |
| [infra-bootstrap.md](infra-bootstrap.md) | Once: from nothing to a running server with DNS |
| [firebase-setup.md](firebase-setup.md) | Once, then yearly: Firebase project, FCM service-account key, and its rotation |
| [github-setup.md](github-setup.md) | Once: repository settings, `production` environment, secrets, and the first deploy |
| [healthchecks-setup.md](healthchecks-setup.md) | Once: the Healthchecks.io project, six checks, both admins' email, the ping key, and an alert test |
| [rollback-drill.md](rollback-drill.md) | Milestone 6 exit check, then yearly: break production on purpose and watch it roll back |
| [restore-drill.md](restore-drill.md) | Milestone 6 exit check, then yearly: restore a Vultr backup onto an isolated scratch VPS |
| [operations.md](operations.md) | When something breaks, and the maintenance calendar: concrete commands for each situation |

Run `scripts/doctor.sh` (read-only; `--quick` skips the checks that reach hosts other than GitHub) before and after any infra or secrets work, and monthly. It prints one OK/WARN/FAIL/SKIP row per check: tools, sops, GitHub secrets and settings, pending key rotation, local config files, deployed version, production health, and Healthchecks.io.

Run `scripts/rollback-drill.sh pre`, then `start`, then `verify` for the [rollback drill](rollback-drill.md): it checks that production is idle and on a release with the drill build, dispatches the drill after you type `break production`, and afterwards checks the run, the restored snapshot, the schema version and the Healthchecks flips. `pre` and `verify` are read-only.

Run `scripts/restore-drill.sh prepare`, then `up`, `rescue`, `boot`, `status`, `check` and finally `down` for the whole [restore drill](restore-drill.md): it creates and removes the scratch VPS and Tailscale auth key, only ever writing to resources it created itself, and `check` proves over ssh to the scratch host (never production) that the identity is stripped, the data matches and `pttd` serves alone. `prepare` changes nothing but the local state file and the auth key, and `status` changes nothing at all.
