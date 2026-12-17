# Architecture Decision Records

An ADR is a short Markdown note recording one significant decision: the context that forced it,
what we decided, and what follows from it. ADRs are never deleted; a changed decision gets a new
ADR that supersedes the old one.

## Rules

- **Any deviation from the "Decisions already made" table in [docs/spec.md](../spec.md) needs an
  ADR before the change is made.** The ADR lands in its own PR (or first in the PR that makes the
  change) and must be Accepted before the deviating code merges.
- Other choices worth explaining to a future reader (a library, a protocol detail, a trade-off)
  may also get an ADR.

## Format

- File name: `NNNN-kebab-title.md`, numbered sequentially from `0001`
  (for example `0002-use-sqlite-wal-mode.md`). Copy [0000-template.md](0000-template.md).
- Status is one of:
  - **Proposed** — under discussion in a PR.
  - **Accepted** — in force.
  - **Superseded by [NNNN](NNNN-title.md)** — replaced; kept for history.
- When superseding, update the old ADR's Status line and link both ways.

## Index

- [0001 — Record architecture decisions](0001-record-architecture-decisions.md)
- [0002 — AWS KMS as the OpenTofu state-encryption key provider](0002-kms-for-opentofu-state-encryption.md)
- [0003 — Public repository](0003-public-repository.md)
- [0004 — The AAAA record follows the instance's IPv6 address (no reserved IPv6)](0004-ipv6-not-reserved.md)
- [0005 — release-please calls server-release directly instead of relying on the tag push](0005-release-please-calls-server-release.md)
- [0006 — Trust GitHub's immutable OIDC subject claims](0006-immutable-oidc-subject-claims.md)
- [0007 — The outbox abandons rows after a send window](0007-outbox-send-window.md)
- [0008 — sops secrets are encrypted to one admin key until the second admin has one](0008-sops-secrets-one-admin-recipient.md)
- [0009 — Firebase Installations may use the system CAs](0009-firebase-installations-trust-exception.md)
- [0010 — The sender wraps the session key for itself](0010-sender-wraps-session-key-for-itself.md)
- [0011 — Release APKs reach the server over the deploy path](0011-apk-published-over-the-deploy-path.md)
- [0012 — Weekly maintenance deploys through an environment without reviewers](0012-weekly-maintenance-deploys-without-approval.md)
- [0013 — Healthchecks.io carries every alert, by email only](0013-healthchecks-carries-every-alert.md)
- [0014 — nightly-security opens issues only for findings a release gate would fail](0014-nightly-security-reports-release-gate-findings.md)
- [0015 — Every GitHub secret and variable value lives in one sops file](0015-github-secrets-in-sops.md)
- [0016 — Retire talk protocol 1](0016-retire-talk-protocol-1.md)
- [0017 — Per-phone alert settings; the app plays page sounds and vibration itself](0017-per-phone-alert-settings.md)
- [0018 — Caddy auto-merges non-major updates, is scanned nightly, and CI tool pins are tracked](0018-caddy-auto-merge-nightly-scan-and-tool-pins.md)
- [0019 — Alert repeat and urgent gap are sliders](0019-alert-repeat-sliders.md)
- [0020 — govulncheck fails CI only on the server release PR](0020-govulncheck-gates-only-the-server-release-pr.md)
- [0021 — Renovate auto-merges CLI tool pins, Ansible collections and OpenTofu providers; a daily job retries failed PRs](0021-renovate-auto-merges-tools-collections-providers.md)
- [0022 — Call and text pages hand off to the phone's own Phone and SMS apps](0022-call-and-text-pages.md)
- [0023 — Family phone numbers live in the signed roster](0023-phone-numbers-in-the-signed-roster.md)
- [0024 — Call and text pages ship in one Android release](0024-call-and-text-pages-ship-in-one-android-release.md)
- [0025 — A text page says "I sent you a text"; the app sends no SMS](0025-text-page-without-sending-sms.md)
- [0026 — CI reruns jobs that failed on a transient upstream error; CI pulls through mirrors](0026-ci-reruns-transient-failures.md)
