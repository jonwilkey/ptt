# 0026. CI reruns jobs that failed on a transient upstream error; CI pulls through mirrors

- Status: Accepted
- Date: 2026-12-16

## Context

[ADR 0021](0021-renovate-auto-merges-tools-collections-providers.md) made dependency updates merge
themselves, with a daily `renovate-retry` job for PRs broken by something later fixed on `main`.
Renovate PRs and `main` kept failing anyway. Of the failed `ci` runs from 2026-12-12 to
2026-12-16, roughly half failed without anything being wrong with the change: an upstream
registry had refused or dropped a request. The rest were real (flaky tests, a port clash, a bad
wrapper checksum), and those should stay red. The transient ones:

- Docker Hub answering `429 Too Many Requests` to `docker/setup-buildx-action` pulling
  `moby/buildkit`, and to base-image pulls. Anonymous Docker Hub limits are per IP address, and
  GitHub-hosted runners share addresses.
- Maven Central answering `429` to Gradle (plugin and buildSrc resolution with a cold cache). The
  Robolectric jars already come from Google's Central mirror for this reason (#85). Other groups
  do not.

Nothing retried those runs. ADR 0021's job ticks the rebase/retry box only when `main` has commits
the PR lacks. A PR that hit a 429 while already on current `main` stays red, and after two days it
is reported as stuck. A `push` run on `main` that hits a 429 is never rerun at all. Each case
needed a person to press "Re-run failed jobs".

## Decision

1. **Automatic rerun.** A new workflow, `ci-retry`, runs when a `ci` run completes with
   `failure` (`workflow_run`), for runs whose head repository is this repository. It reads the
   failed jobs' logs. When **every** failed job's log matches a transient-failure signature
   (HTTP 429 or 5xx from a registry or download, rate-limit messages, connection
   reset/refused/timeout to an HTTPS host, TLS handshake timeout), it reruns the failed jobs after
   a short wait. Each signature is tied to a fetch, since test output can say "status code 500"
   too. One exception: Gradle's `Plugin Repositories (could not resolve plugin artifact ...)`
   hides its cause and reads the same for a missing plugin, but every one seen passed on another
   runner with the same tree, so it counts as transient. It allows at most 3 attempts in total; a
   rerun started with `GITHUB_TOKEN` may not raise another `workflow_run` event, so in practice a
   run may get one automatic rerun. A run with any failure that does not match is left red, so
   real failures and flaky tests stay visible. `ci-retry` never checks out or runs code from the
   run it inspects.
2. **renovate-retry also reruns.** This **amends ADR 0021 point 3.** For a failing Renovate PR
   that is already on current `main`, `renovate-retry` applies the same classification to the
   PR's latest failed `ci` run. If the failure is transient, it reruns the failed jobs, with a
   higher attempt cap than `ci-retry`. This is the backstop when a registry stays unavailable for
   longer than `ci-retry`'s attempts last. A PR rerun that day is not counted stuck by the 2-day
   rule; the 7-day rule still applies.
3. **Fewer requests to rate-limited registries.** CI pulls Docker Hub images through Google's
   pull-through mirror `mirror.gcr.io` (BuildKit's registry mirror and the Docker daemon's
   `registry-mirrors`). Gradle resolves every Maven Central group, not only `org.robolectric`,
   from Google's Central mirror first. Plugins try the Gradle Plugin Portal before Central,
   because only a 404 moves Gradle on to the next repository: a 429 on that probe fails
   resolution and disables the repository for the build. buildSrc declares the same repositories
   in its own settings. Both mirrors fall back to the origin registry when they lack an artifact.
   Integrity does not depend on the mirror: images are pinned by digest, and Gradle checks
   `gradle/verification-metadata.xml` (and buildSrc's own copy).

## Consequences

- A rate-limited or dropped download costs minutes instead of a person's attention. Renovate PRs
  that pass on rerun auto-merge as ADR 0021 intended.
- A real failure whose log happens to contain a transient signature (for example, a plugin
  version that does not exist) is rerun up to the cap before it stays red. That costs CI minutes
  but hides nothing: the final attempt is red.
- A flaky test still needs a fix. It does not match the signatures and is not rerun.
- The signature list lives in one script, which `ci-retry` and `renovate-retry` share. A new kind
  of transient failure is one pattern added there, with a test.
- `ci-retry` needs `actions: write` to rerun jobs. It runs on `workflow_run` with the base
  repository's token, so it must never execute code from the inspected run.
- CI depends on `mirror.gcr.io` and Google's Maven mirror only for speed and rate limits. If
  either is down, the fallback is the origin registry.
