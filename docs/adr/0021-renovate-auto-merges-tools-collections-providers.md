# 0021. Renovate auto-merges CLI tool pins, Ansible collections and OpenTofu providers; a daily job retries failed PRs

- Status: Accepted
- Date: 2026-12-11

## Context

Dependency maintenance was meant to run itself: Renovate opens a PR, CI passes, GitHub merges it
(`platformAutomerge`). In the ten days before this decision, 24 of the 47 merged Renovate PRs were
merged by hand. Two causes:

- The auto-merge rules in `renovate.json` covered only GitHub Actions, Go modules, Dockerfile base
  images and Caddy ([ADR 0018](0018-caddy-auto-merge-nightly-scan-and-tool-pins.md)). Everything
  else defaulted to a manual merge: the CLI tool pins read by the regex custom manager
  (golangci-lint, sqlc, govulncheck, actionlint, Trivy, cosign, syft, Tailscale, ansible-lint,
  yamllint, ...), the Ansible Galaxy collections in `infra/ansible/requirements.yml`, and the
  OpenTofu providers.
- `rebaseWhen` is `conflicted` on purpose: with `auto`, Renovate rebased every auto-merge PR each
  time `main` moved, cancelling its CI, and one PR was rebased five times in 15 minutes without
  ever finishing. The side effect is that a PR which failed because of something later fixed on
  `main` stays red until a person ticks Renovate's "rebase/retry" checkbox.

## Decision

1. `renovate.json` lists the general auto-merge rules first and the manual exceptions after them
   (Renovate applies later matches over earlier ones), with "major versions are never
   auto-merged" last.
2. Minor and patch updates auto-merge when CI passes for:
   - every regex-managed CLI tool pin, except the pins that carry a hash next to the version
     (`getsops/sops` in `.github/scripts/install-sops.sh`, `gitleaks/gitleaks` with
     `GITLEAKS_SHA256` in `ci.yml`: CI fails until a person copies the new hash) and the pins that
     apply to production (the OpenTofu CLI and ansible-core groups of ADR 0018). This includes
     ansible-lint and yamllint, which **amends ADR 0018 point 3**: they only lint in CI, and a
     release that flags our code fails CI, which blocks the merge;
   - Ansible Galaxy collections (manager `ansible-galaxy`);
   - OpenTofu providers and modules (manager `terraform`, dep types `provider`,
     `required_provider` and `module`). The `required_version` constraint tracks the OpenTofu CLI
     and stays manual with it.

   The argument for the infra updates is the one ADR 0018 made for Caddy: a merge that touches
   `infra/**` starts `infra.yml`, whose `apply` and `ansible` jobs run in the `production`
   environment and wait for a person's approval, so nothing is applied or deployed unattended. On
   the PR, CI runs the Ansible syntax check and ansible-lint against the new collections, and
   `tofu-plan` posts the prod plan for a provider bump.
3. `rebaseWhen` stays `conflicted`. A daily workflow, `renovate-retry`, ticks the rebase/retry
   checkbox of every open Renovate PR whose CI has failed while `main` has commits the PR lacks,
   and Renovate rebases and reruns it. A failing Renovate PR opened more than two days ago that is
   already on current `main`, or that was opened more than seven days ago and is still failing, is
   stuck: the run fails the `ptt-renovate` Healthchecks.io check with the PR numbers
   ([ADR 0013](0013-healthchecks-carries-every-alert.md)).

## Consequences

- Tool, collection and provider bumps reach `main` without a person, and a PR broken by a problem
  fixed later on `main` retries itself within a day.
- Some pins are used only outside CI: cosign and syft (release and weekly maintenance) and
  Tailscale (deploy, infra, APK publish). A bad release of one of them merges and surfaces at the
  next release, deploy or Monday maintenance run, where it fails loudly before anything changes
  on the host; reverting is one PR.
- A provider bump in `infra/tofu/bootstrap` is validated by CI but applied only at the next manual
  bootstrap apply.
- Each infra auto-merge leaves an `infra` run waiting for approval; approving it (usually a no-op
  plan and an idempotent `site.yml`) is the remaining manual step.
- Manual PRs that fail by design until a person acts (the sops and gitleaks hash bumps) turn
  `ptt-renovate` down after two days, which is the reminder to finish them.
