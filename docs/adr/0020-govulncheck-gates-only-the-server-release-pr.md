# 0020. govulncheck fails CI only on the server release PR

- Status: Accepted
- Date: 2026-12-11

## Context

The spec's supply-chain section says CI runs `govulncheck` and findings fail the build. It ran in
`ci` / `server`, a required check, on every PR and every push to `main`. `govulncheck` queries the
live Go vulnerability database, so a newly published advisory for a reachable symbol turns the
required check red on every open PR at once, including Renovate PRs that touch only Ansible or
workflow files. Renovate auto-merge stops until a person ships a fix. A new advisory is a
property of the outside world, not of the PR being checked.

`nightly-security` already runs `govulncheck` on `main` and opens an issue for every finding
([ADR 0014](0014-nightly-security-reports-release-gate-findings.md)), so the finding is tracked
without CI having to block unrelated work.

## Decision

The `govulncheck` step in `ci` / `server` fails the job only on release-please's server release
PR, whose head branch is `release-please--branches--main--components--server`. Server releases
are normally cut from that PR, so a reachable vulnerability known when its `ci` runs keeps a
release-please server release from shipping, which is the build the spec's gate protects.

On every other run (other PRs, pushes to `main`) the step still runs, with `continue-on-error`
keyed on `github.head_ref`. If it finds something, the next step writes a warning annotation and
a note in the job summary: the finding does not block this run, `nightly-security` opens an issue
for it, and it blocks the server release PR until it is fixed.

Alternatives considered:

- A separate, non-required `govulncheck` job. Rejected: GitHub cannot require a check only on some
  PRs, and it must be required on the release PR.
- Comparing reachable findings against the base branch, failing only on new ones. Rejected: the
  complexity is not worth it for a two-admin project with a nightly scan.

## Consequences

- A new advisory no longer blocks unrelated PRs or Renovate auto-merge. The fix PR Renovate opens
  (`osvVulnerabilityAlerts`) can auto-merge even while another finding, such as one fixed only by
  a separate Go toolchain bump, is still open.
- A PR that newly makes a vulnerable symbol reachable, or a Go module bump to a vulnerable
  version, can merge to `main` with only a warning. `nightly-security` opens an issue the same
  night, and the server release PR stays red until it is fixed, so a release through
  release-please cannot ship a known reachable finding.
- The gate covers only that path. A manually pushed `server-v*` tag or a manual run of
  `server-release` bypasses it (neither runs `govulncheck`), and an advisory published after the
  release PR's last `ci` run is caught only by `nightly-security`.
- The release branch name is part of the rule. If release-please's branch naming changes, the
  gate silently stops applying; the name is kept in one place, the `server` job's
  `SERVER_RELEASE_BRANCH`.
