# 0018. Caddy auto-merges non-major updates, is scanned nightly, and CI tool pins are tracked

- Status: Accepted
- Date: 2026-12-01

## Context

Renovate now runs on the repo. An audit found three gaps:

- The Caddy image in `deploy/compose.yaml` gets Renovate PRs, but the auto-merge rule covers only
  GitHub Actions, Go modules and Dockerfiles, so Caddy updates wait for a person.
- `nightly-security` scans the deployed pttd image, but not the Caddy image that runs beside it.
- OpenTofu, ansible-core, ansible-lint and yamllint were pinned inline, without `# renovate:`
  annotations, in several workflows, so Renovate never proposed a bump and the copies could drift.

## Decision

1. Caddy minor, patch, digest and pinDigest updates auto-merge when CI passes. Majors stay manual.
   Merging a compose change triggers `infra.yml`, which waits for a person's approval before
   `site.yml` deploys, so a deploy never happens unattended.
2. `nightly-security` runs Trivy on the Caddy ref read from `main`'s `deploy/compose.yaml`, with
   the same severity gate and `.trivyignore.yaml` waivers as the pttd scan. Findings use the
   package prefix `caddy:`, so issues and markers differ from the pttd image's. A failed scan makes
   the run incomplete and the `ptt-security` ping fails. Permissions are unchanged.
3. The OpenTofu, ansible-core, ansible-lint and yamllint versions are annotated workflow `env`
   entries (`ci.yml`, `infra.yml`, `deploy-prod.yml`). Renovate groups the copies of OpenTofu and
   of ansible-core into one PR each. These PRs are never auto-merged, because they apply to
   production. (Amended by [ADR 0021](0021-renovate-auto-merges-tools-collections-providers.md):
   ansible-lint and yamllint only lint in CI, so their minor and patch updates auto-merge.)

## Consequences

- Caddy security fixes reach `main` without a manual merge. A person still approves every deploy.
- A Caddy CVE opens a `security: <id> in caddy:<ecosystem>/<package>` issue the next night.
- The `ci.yml`, `infra.yml` and `deploy-prod.yml` copies of a tool version must stay equal; the
  grouped PR keeps them so.
