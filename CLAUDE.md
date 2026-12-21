# Family Push-to-Talk

This repo is for a family push-to-talk Android app. The full spec is in docs/spec.md. Follow its
decisions table; record any deviation as an ADR in docs/adr/ before making it. Work in small PRs.

The implementation is over-seen by an orchestrator. If you are the orchestrator, you dispatch
subagents to accomplish each task and have the full spec in context. You create two types of
subagents:

1. implementer: receives a fully scoped task to implement with just the context needed to
  accomplish that task. The brief names the data shape (types and signatures) the change
  introduces or alters, chosen by the orchestrator before the implementer writes logic
2. reviewer: checks the implementers work, has all of the context that the orchestrator deems
  necessary to rigorously review the implementers work and ensure that it meets all requirements

The implementer iterates on feedback from the reviewer until the reviewer is satisfied with the
quality of the implementation. The orchestrator may make doc-only or one-line edits itself, without
an implementer or reviewer.

Brief the implementer precisely the first time, and don't redo its work once it reports back.
Run implementers in parallel only for genuinely independent tracks, and never two that run Gradle
at once (see "Build daemons").

## Pull requests

Keep `server/` and `android/` changes in separate PRs. release-please lists a squash commit under
every package whose path it touches, so a mixed PR puts the same entry in both release notes.

Before an android release that touches alerting, answering or audio, run the release device tests in
docs/runbooks/phones.md.

## Build daemons

Gradle and Kotlin daemons outlive the builds that start them, and leftovers from several agents
have exhausted the dev machine's memory. After any subagent finishes work that ran Gradle (and
before dispatching the next one), stop them with `scripts/stop-daemons.sh`.

`--stop` only reaches daemons of its own Gradle version, so pass any worktree whose wrapper pins a
different version: `scripts/stop-daemons.sh <worktree>...`. Daemons it still lists as "still running"
are not killed by default (an orphan looks like a live build); once no build is running, use
`scripts/stop-daemons.sh --kill`. A daemon that has been told to stop may run cache cleanup for
minutes (listed as "shutting down"); let it finish rather than kill it (`--kill` spares it).

A build with an empty `--gradle-user-home` (the lockfile/checksum refresh) does not read
`~/.gradle/gradle.properties`, so it runs without memory limits; one such run crashed the WSL VM.
Always copy `android/gradle/cold-home.properties` into the new home as `gradle.properties` first
(android/README.md, "Dependency locking and verification"), delete the home afterwards (6-8 GB
each), and never run two Gradle builds at once. `scripts/refresh-locks.sh` does all of this.

## Agent working conventions

Large tool outputs are the main token cost. Keep them small.

- Output budget: no command output over ~300 lines. Never `cat` whole files, or several files at
  once, to read code: `grep -n` to locate, then a narrow `sed -n a,bp` (or Read with offset/limit).
  Run `git diff --stat` first, then diff one file at a time.
- Go (server/): find definitions, references and types with the LSP tool (gopls, enabled by the
  project's `gopls-lsp` plugin) before grep + sed, and check its diagnostics after edits. It needs
  `gopls` on PATH: `GOBIN=$HOME/.local/bin go install golang.org/x/tools/gopls@latest`.
- docs/spec.md and docs/protocol.md are large: list headings with `grep -n '^#' <file>` and read
  only the section you need.
- Run checks with `scripts/check.sh <server|android|buildsrc|all> [--stop]` (read the log file it
  names only around the failure); poll PRs with `scripts/pr-status.sh <pr>`; stop daemons with
  `scripts/stop-daemons.sh` (it lists survivors of other Gradle versions; `--kill` kills them,
  only when no build is running). Pass `--stop` on the last check of a task.
- Long checks (check.sh android, refresh-locks.sh ~12 min) exceed the Bash tool's 2-minute
  default: give them a long timeout or run_in_background (a killed process group skips EXIT traps).
- Edit files with the editor tool, not ad-hoc python/sed replace scripts. When a procedure recurs,
  write a reusable script in scripts/.
- To verify an app change on the emulator, use docs/runbooks/emulator.md (`scripts/emulator.sh`,
  `scripts/dev-server.sh`); stop the emulator (`scripts/emulator.sh stop`) when done.
- The shell environment (JDK, Android SDK, ~/.local/bin) is preset; don't source profiles.

## Public repo hygiene

The repo is public. Never commit personal names, email addresses, the real domain, account IDs,
IP addresses or keys. Use `example.com` placeholders in docs and examples, and GitHub Actions
variables/secrets or gitignored local files for real values. Local git hooks (installed by
`scripts/setup-hooks.sh`) enforce this: if a hook rejects a commit or push, fix the content;
never use `--no-verify`.
