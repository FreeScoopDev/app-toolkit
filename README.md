# Shared app toolkit

The shared pipeline for Joe's apps, iOS and Godot. Created 2026-09-27. It
lives here, outside the app repos, so no app depends on another: each repo
carries a small config, thin wrappers, and a `CLAUDE.md` that imports `PROCESS.md` from here.

GitHub: `FreeScoopDev/app-toolkit`, public since 2026-09-27 (scripts and docs
only; nothing private goes in). Checked out at `~/.claude/toolkit`.

| Start here | For |
| --- | --- |
| `PROCESS.md` | How every change and every release ships, for every app |
| `NEW-APP.md` | Starting a new app, from Xcode to the first auto-merged PR |
| `HELP.md` | Help content: drafted at every release, applied only after Joe approves |

## Layout

| Path | What |
| --- | --- |
| `bin/test.sh <repo> [--unit-only \| --ui-only]` | Runs the scheme's tests (or one target: CI runs the two as parallel jobs, `TEST_XCODEBUILD_ARGS` adding arguments for one run); verdict from exit code + `** TEST SUCCEEDED **` + the xcresult bundle; 0 tests = failure. `TEST_OUTPUT_DIR=<dir>` keeps the log and bundle under `<dir>` for CI to upload (Apple's `mktemp -t` ignores `TMPDIR`). Locally, one run per app per simulator: a second waits, because two installs of one app kill each other's test host |
| `bin/lint.sh <repo> [--fix]` | SwiftLint from the repo root, with the exclusions proved in effect |
| `bin/ci_pick_simulator.sh` | Prints the UDID of the newest available iPhone simulator |
| `bin/repo-check.sh <repo> [--apply]` | Compares the GitHub repo with the standard (public, squash only, auto-merge, secret scanning and push protection on, "Protect main" requiring `requiredChecks`); `--apply` fixes it, except visibility |
| `bin/new-app.sh <repo> <owner/name> [--local-only]` | Adds `templates/app` to a fresh Xcode project, commits, creates the public repo, applies the standard |
| `bin/cloudkit-schema-check.sh <repo> [schema.ckdb]` | Lists the fields each CloudKit record type needs for the repo's SwiftData models, with CloudKit Console's count; given a schema exported from the Console, names each missing record type, field or wrong type. Exit 1 when something is missing, 2 when it meets Swift it can't read |
| `bin/release-build-check.sh <repo> <commit>` | Says whether a build's commit is the release PR's merge commit; lists the unlisted commits when it is not. `bin/ship.sh`'s preflight runs it on HEAD; by hand it checks an Xcode Cloud Release Flow build |
| `bin/session-start.sh` | Claude Code SessionStart hook: says when the session's checkout is behind `origin/main` and prints the current `CLAUDE.md`; says when this toolkit checkout is behind. Silent when everything is current |
| `bin/lint-hook.sh` | Claude Code PostToolUse hook: after Claude edits or writes a `.swift` file, runs SwiftLint on that file from its repo root with the repo's config and hands the violations to Claude. Report only, never `--fix`; silent otherwise |
| `bin/install-hooks.sh` | Registers both hooks in `~/.claude/settings.json`, once each; run after cloning the toolkit, and again after a pull that adds a hook |
| `bin/ship.sh <repo> [--prepare \| --no-upload \| --upload-only <folder> \| --verify-only \| --rehearse \| --prepare-only [--step S]]` | Ships a version: preflight, tests, build, export, upload, verify, tag, report, with the per-app values from `app.json`'s `ship` section. One ship at a time on the Mac; scratch builds deleted after every run; `--no-upload` keeps one `.ipa` that a later `--upload-only` sends unchanged; `--verify-only` finishes a build already uploaded; `--rehearse` is the dry run on any clean commit (a release PR branch), with no App Store Connect call, no upload or tag, and nothing kept. `--prepare` (or `--prepare-only` for a build already shipped; `--step` for one write) then creates the App Store version, sets What's New from the release PR's Ship Card, attaches the build, and sets the build's TestFlight What to Test from the card; it never submits. Two backends, chosen by `ship.engine`: Godot (`lib/ship-godot.sh`) and Xcode for native Swift apps (`lib/ship-xcode.sh`: project checks, extra preflight commands such as a QA pre-pass, `xcodebuild archive` signed in with the key). Stages, keys and failures in `docs/ship.md` |
| `bin/ship-status.sh [--offline] [<repo>...]` | Where each app's releases stand: live version, version in review or being prepared, newest build, newest `v<version>` tag, the repo's build number, and FLAG lines for a live version with no tag, a build newer than any tag, a tag App Store Connect does not list, a repo build number not above App Store Connect's, an unfinished ship, or a kept `--no-upload` build. A tag on a commit the clone has not fetched gets a FETCH line (fetch first), not a FLAG. Reads only (`asc.py versions` and `builds`, git without fetching, the ship cache); `--offline` makes no network call. The repo list comes from the arguments, `SHIP_STATUS_REPOS`, or `~/.config/app-toolkit/ship-status`, never from this repo (`docs/ship.md`) |
| `bin/asc.py <command>` | App Store Connect API client: reads builds, versions and TestFlight feedback; creates a version, sets What's New, attaches a build, reads and sets a build's TestFlight What to Test, starts an Xcode Cloud build, submits, and upserts Game Center items. Writes need `--yes`; `--dry-run` prints the requests. Setup and limits in `docs/asc.md`, with the table of which commands have run live (the reads, and the writes a release uses) and which have not |
| `bin/scorecard.py [--week YYYY-MM-DD]` | One page a week of downloads, trial starts and subscribers per app, from Apple's daily reports, with a reports-only key. Read-only; `--dry-run` prints the requests. Setup and what each number means in `docs/scorecard.md` |
| `lib/ship_status.py` | `bin/ship-status.sh` itself (the shell file only starts it) |
| `lib/ship.py`, `lib/ship-godot.sh`, `lib/ship-xcode.sh` | `bin/ship.sh`'s helpers (config, checks, Xcode project reading, manifest, archive, export and upload with scrubbed output) and its Godot and Xcode backends |
| `lib/app_config.py <repo>` | Reads `<repo>/.claude/app.json`, prints shell assignments; rejects unknown keys |
| `templates/app/` | The standard files a new app starts with; `__APP__`-style placeholders |
| `agents/` | Joe's subagents; `~/.claude/agents/*.md` are symlinks to these |
| `tests/test_asc.py` | Unit tests for `bin/asc.py` (request building, token signing), no network; run by the self-test |
| `tests/test_scorecard.py` | Unit tests for `bin/scorecard.py` with invented reports, no network; run by the self-test |
| `tests/test_ship.sh` | `bin/ship.sh` end to end with fake `godot`, `xcodebuild`, `xcrun`, `gh` and `asc.py`, on a Godot fixture app and a native Xcode fixture app; run by the self-test (`tests/fixtures/` holds a real Godot 4.7 export's privacy manifest) |
| `tests/test_ship_status.sh` | `bin/ship-status.sh` with a fake `asc.py` and temp repos: every flag, numeric order, iOS rows only, an unfetched clone, `--offline`, one app failing, a withheld message, reads only (`.git` included), no credential printed; run by the self-test |
| `tests/selftest.sh` | The toolkit's required check: runs every script on Linux, including the cases that must refuse and write nothing |

## Per-app config: `<repo>/.claude/app.json`

```json
{
  "app": "PlowR",
  "project": "PlowR.xcodeproj",
  "scheme": "PlowR",
  "unitTestTarget": "PlowRTests",
  "uiTestTarget": null,
  "xcodebuildExtraArgs": ["CODE_SIGNING_ALLOWED=NO"],
  "lintExcluded": ["PlowRTests", "docs"],
  "versionSource": "project.pbxproj",
  "github": "FreeScoopDev/PlowR",
  "requiredChecks": ["Unit tests (iOS)", "Service-language guard", "SwiftLint", "Critic verdict"],
  "criticMinLines": 40,
  "criticPaths": [],
  "reviewFocus": ["what the critic should check every time for this app"],
  "notes": "free text"
}
```

Required: `app`, `project`, `scheme`, `unitTestTarget`, `lintExcluded`.
`repo-check.sh` also needs `github` and `requiredChecks`. `criticMinLines`
defines a major change (PROCESS.md, "Major changes") for the process and for
the repo's "Critic verdict" check, which refuses to run without it.
`criticPaths` (optional, default none) is a list of plain paths or globs, such
as `["Sources/Purchases/**"]` (no `:!` exclude or other `:` magic pathspecs;
they are refused): a change touching any of them is major whatever its size or
branch name. The check reads both this file and the base branch's copy and
uses the stricter (lower limit, union of paths, test targets named by both). `scripts/critic_verdict.py` counts Swift (`*.swift`) plus
`criticPaths`, so it is Swift-only: a repo with no Swift relies on `criticPaths`.
`ship` holds what `bin/ship.sh` needs: team, bundle id, test command,
engine and its settings (`docs/ship.md`). An app with one ships through
`bin/ship.sh`; one without it ships through Xcode Cloud Release Flow until
it moves (PROCESS.md, "Shipping a version"). A new app gets one (NEW-APP.md).
The repos are public, so nothing private goes in this file.

## Each repo's wrappers

`scripts/test.sh`, `scripts/lint.sh` and `scripts/ci_pick_simulator.sh` in each
repo only forward to `bin/` here, passing the repo root. CI never calls them:
`.github/workflows/tests.yml` checks this toolkit out at a pinned commit and
calls `bin/test.sh` itself, and `guards.yml` runs SwiftLint directly, so a
clone without this toolkit still builds and passes CI. The wrappers just say
where the toolkit is expected if it's missing.

`scripts/critic_verdict.py` is the exception: it is CI's own, run by
`.github/workflows/critic-verdict.yml`, so it carries its logic rather than
forwarding here. The self-test runs the template copy; a change to it reaches
an existing app only by copying it into that repo.

## Agents

`agents/` holds Joe's six subagents: `critic`, `test-auditor`,
`release-checker`, `crash-triage`, `aso-writer` and `help-drafter`. Moved here 2026-09-27, so
they are backed up and change through PRs like everything else. Claude Code
loads them from `~/.claude/agents/`, where each is a symlink to this folder.
After editing one here, the change reaches new sessions once the PR merges and
`~/.claude/toolkit` is pulled. They read the repo's `app.json` and `CLAUDE.md`
instead of naming an app. The self-test checks each file still loads: its
frontmatter, and a `name` that matches the file name.

A new agent needs its symlink once, after its PR merges and the toolkit is
pulled: `ln -s ~/.claude/toolkit/agents/<name>.md ~/.claude/agents/<name>.md`.

Each agent lists its `tools`, except one that needs a connector (Notion): a
connector's tool names carry an account-specific id, which has no place in a
public repo, so `help-drafter` inherits the session's tools and names what it
may not use in `disallowedTools` instead. The self-test accepts either.

## The session-start hook

A session started in Joe's own checkout of an app reads that folder's
`CLAUDE.md`. Claude never updates that folder (PROCESS.md, git rules), so the
file drifts from `main`: on 2026-09-28 Wockett's was 13 commits behind and a
session was handed a process replaced the day before. `bin/session-start.sh`
runs at every session start (Claude Code adds its output to the session's
context). When the checkout is behind `origin/main` it says so; when its
`CLAUDE.md` also differs, it prints the current one from `origin/main`. It also
says when `~/.claude/toolkit` itself is behind, with the fast-forward command.
Up to date, it prints nothing. It never fails a session start: no `set -e`, a
15 s watchdog on the fetch, exit 0 on every path.

Install it once: `bin/install-hooks.sh` adds the hook to
`~/.claude/settings.json` (idempotent, touches nothing else). The self-test
proves the hook by building a repo that is behind its origin and checking the
banner and the printed file, and proves the installer by running it twice.

## The lint hook

A lint error used to show up only when the PR's SwiftLint check went red,
which cost a push and a wait. `bin/lint-hook.sh` runs after every Edit or
Write. For a `.swift` file in a repo that has a `.swiftlint.yml`, it lints that
one file the way `bin/lint.sh` does: from the repo root, with the in-place
config, and with `--force-exclude`, because SwiftLint lints a file named on the
command line even when the config excludes it (checked 2026-10-09 with a force
unwrap in `PlowRTests`). Violations reach Claude as `additionalContext` next to
the tool result. It never blocks: no block decision, no exit 2, exit 0 on every
path. It never runs `--fix`, which has broken builds. The CI check is still the
judge, because local and CI SwiftLint have disagreed before.

The self-test proves it with a fake `swiftlint` that records where and how it
was called, so it runs on Linux.

## Changing anything here

Work in a worktree of this repo, never in `~/.claude/toolkit` itself: that
checkout is what every app's scripts run from, and what every app's
`CLAUDE.md` imports. Change it through a PR, like an app: `tests/selftest.sh`
is the required check (`.claude/app.json`). **Every PR here is major, so
the critic reviews it before Claude merges it** (PROCESS.md, "Who merges";
a documentation-only PR is read back as a diff instead), because these
scripts run on Joe's Mac in every session and `main` merged unreviewed until
the 2026-10-12 audit. Then pull it into `~/.claude/toolkit`, after Joe has
seen what is coming (PROCESS.md, "Git rules"). Run both apps' `scripts/test.sh` and
`scripts/lint.sh` (with `APP_TOOLKIT` pointing at the worktree) before calling
a change done, because it affects every app at once.
