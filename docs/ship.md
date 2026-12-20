# `bin/ship.sh`: one ship command for every app

Takes the release PR's merge commit to a processed TestFlight build and a
`v<version>` tag, in one run, with no step by hand. Claude runs it after Joe
says "ship it". It never submits for review: that stays Joe's click.

**Status: slices 1 to 4: the Godot backend, the prepare stage, the Xcode
backend (native Swift apps), and one release process for every app (PROCESS.md, "Shipping a
version"), with `bin/ship-status.sh` below.** The Xcode backend's first real
run, a `--rehearse` of a Swift app on 2026-12-16, passed preflight (the QA
pre-pass included), the unit tests, the archive, and the export; nothing was
uploaded. The first real release through `bin/ship.sh` (a Swift app,
2026-12-18) then ran every step live, one at a time, each result read
before the next, and each passed: the upload, verify, and tag as a run
without `--prepare`, then each of the prepare stage's four `asc.py` writes
as `--prepare-only --step <write>` (`docs/asc.md` has the table).
`--prepare` as one run has not been made yet. An app with no `ship` section
still ships through Xcode Cloud Release Flow (PROCESS.md says how).

**Known shortfalls, accepted.** `bin/ship-status.sh` cannot read Notion: it
prints a `CHECK` reminder for each live version, and Claude checks that
version's Releases row in Notion itself. The Xcode Cloud fallback for a
Swift app on `ship.sh` (PROCESS.md, "The Xcode Cloud fallback") is written
down but has never been exercised.

## How to run

From a clean worktree of the app at the release PR's merge commit (never
Joe's own folder: the run fetches and pushes a tag):

```bash
~/.claude/toolkit/bin/ship.sh <repo>                         # build, upload, verify, tag
~/.claude/toolkit/bin/ship.sh <repo> --no-upload             # build only; keeps the .ipa
~/.claude/toolkit/bin/ship.sh <repo> --upload-only <folder>  # upload what --no-upload kept
~/.claude/toolkit/bin/ship.sh <repo> --verify-only           # finish a build already uploaded
~/.claude/toolkit/bin/ship.sh <repo> --rehearse              # dry run on any clean commit; keeps nothing
~/.claude/toolkit/bin/ship.sh <repo> --prepare               # full ship, then fill in App Store Connect
~/.claude/toolkit/bin/ship.sh <repo> --prepare-only          # fill in App Store Connect for a build already shipped
~/.claude/toolkit/bin/ship.sh <repo> --prepare-only --step what-to-test     # one write only
~/.claude/toolkit/bin/ship.sh <repo> --prepare-only --accept-card-edit      # use a card edited after the merge
```

`--rehearse` is the dry run before a release PR merges (the games' old
"archive with no flag, check the `.ipa` size" step), and the way to prove the
script on today's `main`. It runs on any clean, committed HEAD: a release PR
branch, `main`, anything. It skips exactly four preflight checks: HEAD on
`origin/main`, HEAD the release PR's merge commit, `changelog.d/` empty (a
release PR branch may be mid-fold), and the build number above App Store
Connect's highest. It makes no App Store Connect call at all and checks no
credentials, so it needs none. Every other preflight check, the tests, the
build and its checks, and the export and its `.ipa` checks run exactly as in
a real ship. Then it deletes the `.ipa` with the rest of the scratch folder:
it keeps no `.ipa` and writes no `ship.json` and no upload marker, so no
`--upload-only` or `--verify-only` run can use anything it did. It never
uploads or tags, and it cannot be combined with any other mode flag (a usage
error, exit 2). Its report line is
`ship: report: REHEARSAL: <App> <version> (<build>), commit <sha>, .ipa <size>; nothing was uploaded, tagged, or kept`.

## The prepare stage (`--prepare`, `--prepare-only`)

Off by default. It writes to App Store Connect, so it runs only when asked:
`--prepare` on a full ship (after the tag, before the report), or
`--prepare-only` on its own. `--prepare` with any other mode flag, and
`--prepare-only` with any other mode flag, is a usage error (exit 2), as is
`--step` without `--prepare-only`, and `--accept-card-edit` without
`--prepare` or `--prepare-only`. It never submits for review: nothing in
`bin/ship.sh` calls `asc.py submit`, and a test fails if any run does.

It makes four writes, in this order, each through `bin/asc.py ... --yes`
with the everyday key (`~/.config/asc/config.json`, never `signing.json`):

| Step (`--step`) | What it does | Already done when |
| --- | --- | --- |
| `create-version` | Reads `asc.py versions`; creates the iOS App Store version `<version>` if App Store Connect lists none (`asc.py create-version`) | the version exists in a state that can still be edited (`PREPARE_FOR_SUBMISSION`, `DEVELOPER_REJECTED`, `REJECTED`, `METADATA_REJECTED`, `INVALID_BINARY`). Any other state (in review, live) stops the stage with no write |
| `whats-new` | Prints the Ship Card's What's New exactly, then sets it (`asc.py set-whats-new --file`, with `--locale ship.locale` when set) | the text already matches (`asc.py` sends nothing and writes `unchanged` to its `--status-file`) |
| `attach-build` | Attaches the shipped build (`asc.py attach-build --build <build>`), replacing any other build attached | that build is already attached (`unchanged` in the status file) |
| `what-to-test` | Prints the Ship Card's What to Test exactly, then sets it as the shipped build's TestFlight What to Test (`asc.py set-what-to-test --build <build> --version <version> --file`, with `--locale ship.locale` when set) | the text already matches (`unchanged` in the status file) |

The editable states above are `asc.py`'s `EDITABLE_STATES`, the one list:
`ship.sh` asks `lib/ship.py editable <state>`, which reads it from `asc.py`.

Each step prints one line: `ship: prepare: <step>: created …`, `set`,
`attached build N`, `replaced build M with N` (another build was attached),
or `already set`. "Already set" and the build replaced come from the file
`asc.py` writes with `--status-file` (`changed`, `changed previous=<build>`
or `previous=none`, or `unchanged`), never from its printed output, which
echoes the card's text: a card line that reads "already matches" cannot
make a write look done. Re-running after a partial failure is
safe: it never makes a second version, and a write already made is "already
set". The run then prints the usual report line and a block for Joe: what is
now filled in (What to Test included), what is left for him (review the
version page, Add for Review, Submit), and a link to the version page
(`https://appstoreconnect.apple.com/apps/<ship.appleId>/distribution/ios/version/inflight`,
or the Apps page when `ship.appleId` is not set; the link is not checked
against Apple). There is nothing left to paste.

**What to Test has no length check here.** Apple states no limit for the
field, so none is invented (`docs/asc.md`): if Apple refuses the text, that
one write fails with Apple's reason (below). Without `ship.locale`, the
build must have exactly one What to Test localization already; otherwise
the write is refused with the reason, and setting `ship.locale` fixes it.

**`--prepare-only`** is for a build already uploaded, verified, and tagged. Its
preflight is `--verify-only`'s without the upload marker, plus: App Store
Connect lists the build exactly once and as `VALID`, and `v<version>` on
`origin` points at HEAD. It skips tests, build, export, upload, verify, and
tag. `--step create-version|whats-new|attach-build|what-to-test` runs exactly one write:
the way each write's first live run was made (2026-12-18), one at a time,
output read in between, and the way to redo one write by itself.

**Where the text comes from.** Only the merged release PR's Ship Card, which
Joe approved by merging it. Preflight (of `--prepare` and `--prepare-only`)
takes the PR number `bin/release-build-check.sh` found, reads the PR with
`gh pr view <n> --json number,body,mergeCommit`, checks its merge commit is
HEAD, and parses the description. A card that does not parse stops the run
at preflight, before anything is built, uploaded, or written, with one line
saying why. Nothing is invented, trimmed, or reworded.

**An edit after the merge stops the run.** `gh pr view` gives the
description as it is now, not as merged. So preflight then reads its edit
history with `gh api graphql` (`lib/ship.py edits-query`): the pull
request's `mergedAt`, `lastEditedAt` ("the moment the editor made the last
edit"), and `userContentEdits` ("a list of edits to this content", each
edit's `editedAt`), all documented on the `PullRequest` object in GitHub's
GraphQL reference (<https://docs.github.com/en/graphql/reference/pulls>)
and listed by the API's own schema (`__type(name: "UserContentEdit")`). If
the latest of those edit times is at or after `mergedAt`, preflight stops:
`the Ship Card was edited after the merge (last edit <time>, merged <time>)`.
Check the description is still what Joe approved, then run again with
`--accept-card-edit`: the run goes on, prints
`ship: preflight: WARNING: the Ship Card was edited after the merge (…); --accept-card-edit: using it as it is now`,
and says it again in the report. If the history cannot be read (gh fails,
GitHub returns errors, a field is missing, or more than 100 edits are
listed), preflight stops too: a card is never assumed unedited. The
history is read after the body, so an edit in between shows up as an edit
after the merge. The flag is not carried into the "run next" commands a
failure prints: add it again only after checking the card again.

### The Ship Card format the parser accepts

- Two headings, each exactly once, at any level (`#` to `######`), with
  exactly this text: `What's New (App Store)` and `What to Test (TestFlight)`
  (straight apostrophe). Headings inside fenced code blocks are ignored.
- A section is every line after its heading up to the next heading. That next
  heading may be at the same or a higher level, or be the other section's
  heading at any level; any other deeper heading (a sub-heading) is refused,
  since the text would stop short of what Joe read. So every other part of
  the card (QA cards, QA pre-pass, Rehearsal, Console steps, Release check,
  Crashes and feedback) goes under its own heading, as PROCESS.md says: text after a
  section with no heading of its own would be sent as part of it.
- The text is the section with the blank lines around it removed (Python's
  `strip()`); Windows line endings (`\r\n`, which GitHub keeps for text typed
  in the browser) are read as `\n`. Every other byte goes to App Store
  Connect as written: quotes, emoji, `$`, backslashes, a leading `-`, and
  `- ` or `1. ` list lines (Apple shows them as typed).
- Refused, with the reason: a missing, duplicated, or empty section; a
  placeholder (`TBD`, `TODO`, `FIXME`, `XXX`, `lorem ipsum`, any case); a
  code block, horizontal rule, or setext underline in a section; What's New
  over 4000 characters (App Store Connect Help: "Limited to 4000
  characters").
- Also refused, in either section, is Markdown or HTML GitHub renders but
  Apple would show as typed or hide from Joe. The line names what was found
  and its line number in the description:
  - HTML: `<` followed by a letter, `/`, or `!` (tags, `<details>`, `<br>`,
    `</p>`, and `<!--` comments, which GitHub hides);
  - an HTML entity: `&name;`, `&#123;`, or `&#x1F;`;
  - a task-list box at the start of a list item: `- [ ]`, `* [x]`, `1. [X]`;
  - a block quote: a line starting with `>`;
  - a table: a line starting with `|`, or a separator such as `---|---`;
  - `**`, `__`, `~~`, a backtick, or a `](` link;
  - a backslash before Markdown punctuation (`\.`, `\*`, `\_`, `\\`, and so on);
  - `*text*` or `_text_` emphasis (an opening mark before a non-space, a
    closing one after a non-space, within one paragraph; `_` never inside a
    word).
- Plain store text passes: `-`, `•`, and numbered lists; `&` on its own
  ("Tips & tricks"); a lone `*` or `_` ("5 * 3", "snake_case_word", a
  footnote star); `<3` and "a < b"; arithmetic; emoji; a URL written as
  plain text; a backslash before a letter (`C:\Users`). A line that starts
  with `>` or `|` is refused even when meant as plain text: reword it.
- Everything else in the description (other sections, notes) is not read.

Example (made up):

```markdown
## What's New (App Store)
A new night mode for the garden planner.

Fixed: seed packets sort by sowing date again.

## What to Test (TestFlight)
1. Turn on night mode in Settings.
2. Sort the seed list by sowing date.

## QA cards
...
```

### When a prepare write fails

The upload, verify, and tag already happened and are kept. The run ends
with exit 1 and one line:
`ship: FAILED at prepare: uploaded, verified, and tagged; prepare failed at <step>: <reason>; run next: <toolkit>/bin/ship.sh <repo> --prepare-only`
(with `--step <step>` kept when the run was one step). Just before that
line comes all of `asc.py`'s error output, between
`---- asc.py error output ----` and `----`, with the App Store Connect key's
values replaced by `[redacted]`; the reason is its last line. Fix the cause (the
reason is `asc.py`'s, or App Store Connect's own), then run that command:
writes already made report "already set". A failure before any write (the
version list, a version past preparing) says the same. A card that does not
parse fails at preflight instead, before the build.

What to Test is the last write. When it fails on a full run, the three App
Store writes before it are done, and the line says so:
`ship: FAILED at prepare: uploaded, verified, and tagged; the three App Store writes (create-version, whats-new, attach-build) succeeded; prepare failed at what-to-test: <Apple's reason>; run next: <toolkit>/bin/ship.sh <repo> --prepare-only --step what-to-test`.
(A `--step what-to-test` run that fails makes no claim about the other
writes.) Just before that line it prints the Ship Card's What to Test,
exactly, so Joe can paste it by hand instead (TestFlight → the build → Test
Details).

`--no-upload` stops after export and keeps the `.ipa` and its `ship.json`
(app, bundle id, commit, version, build, sha256, size) in
`~/Library/Caches/app-toolkit/ship/<App>-<version>-<build>/`, outside every
repo. Its last line is the exact `--upload-only` command. `--upload-only`
runs every preflight check again, then uploads that same file, after
checking its sha256, commit, version, build, and bundle id against
`ship.json` and the repo. It never rebuilds. After a successful upload it
deletes the kept folder; after a failed one it keeps it for a retry.

`--verify-only` finishes a run whose build reached App Store Connect but
did not get its tag: verify timed out, or altool reported an error although
the build went up. Both failure lines end with the exact `--verify-only`
command to run next and the full commit SHA HEAD must still be at. It runs
every preflight check except one: instead of "the build number is higher
than App Store Connect's highest", App Store Connect must list exactly the
source's build number, once (`asc.py builds` has no version column, so the
version is the source's). It also needs the upload marker (below) to name
this app, bundle id, version, build, and HEAD's commit; with no marker, or
one that differs, it fails at preflight with one line and moves no tag. It
skips tests, build, export, and upload, then runs verify, tag, and report.
It never uploads. (A kept folder of that build is already gone by then: App
Store Connect lists the build, so the startup sweep deleted it.)

**The upload marker.** App Store Connect lists build numbers, not commits,
so nothing else ties HEAD to what went up: without the marker, a later
release commit that kept the same version and build, or a new version that
forgot to bump the build, would pass `--verify-only` and take (or move) the
tag. The upload stage writes
`~/Library/Caches/app-toolkit/ship/upload-<App>.json` just before altool
runs, with the app, bundle id, version, build, full commit SHA, and the
`.ipa`'s sha256, and no credentials. There is one per app: the next upload
of that app replaces it, whatever its build. It is deleted only once the tag
stage has pushed the tag (a full run, `--upload-only`, or `--verify-only`),
so a failed upload or a verify timeout leaves it for `--verify-only`, and an
`--upload-only` retry writes it again. Neither startup sweep (killed
`run-*` folders, stale kept folders) ever touches it.

At startup, once App Store Connect's highest build is known, every kept
folder of the app whose `ship.json` build is at or below it is deleted, one
`ship: deleting the kept build <folder>` line each: such a build can never be
uploaded. (The folder an `--upload-only` run names is left for its own check
to refuse.)

Every stage prints `ship: <stage>: started` and `ship: <stage>: passed` (or
`skipped`, with why). The first failure prints the last lines of the failing
tool's output, then one line, `ship: FAILED at <stage>: <reason>`, and exits
1; every command in a stage that can fail has its own reason. A usage or `app.json` error exits 2. A run only succeeds by reaching its
end: if it exits 0 any earlier (macOS's bash 3.2 aborts that way on an
unbound variable), the exit trap prints a FAILED line and exits 1.

## Stages

| Stage | What it does | Fails when |
| --- | --- | --- |
| (setup) | Reads `app.json`'s `ship` section; takes the one ship lock for this Mac (`~/Library/Caches/app-toolkit/ship.lock`); deletes any scratch folder a killed run left | the section is missing, malformed, or has an unknown key; the engine has no backend; another ship is running (a lock whose process is gone is taken over) |
| preflight | Checks the repo and App Store Connect before anything is built; then, last, a backend's slow checks (Xcode: `ship.xcode.preflight`'s commands, in the scratch copy, only in runs that build: a full ship, `--no-upload`, `--rehearse`) | the tree has uncommitted or untracked files; HEAD is not on `origin/main`; HEAD is not the release PR's merge commit (`bin/release-build-check.sh`, which looks the PR up with `gh`); the version or build is missing, or differs between the source files; `changelog.d/` (when the repo has one) holds anything but `README.md`; the build number is not higher than the highest build `asc.py builds` lists for the bundle id (`--verify-only`: the build number is not listed exactly once, or there is no upload marker for this app, bundle id, version, build, and commit); `asc.py` cannot list builds; the upload credentials or `altool` are missing (not checked with `--no-upload` or `--rehearse`). `--rehearse` skips the `origin/main`, merge-commit, `changelog.d/`, and App Store Connect checks and runs the rest. Godot: the preset's bundle id or team differs from `app.json`; its `min_ios_version` is below `minIOS`; the shop file cannot be read. Xcode: any check in "The Xcode backend" below, or a `ship.xcode.preflight` command fails. `--upload-only`: the kept `.ipa` changed, or was built from another commit, version, build, or bundle id |
| tests | Copies the commit to a scratch folder (`git clone --shared`, nothing written to the repo) and runs `ship.testCommand` there (a backend's preflight commands may have made the copy already, and it was put back to the commit after them), with `TEST_OUTPUT_DIR` set to a folder in the scratch folder, so the toolkit's `bin/test.sh` keeps its log and result bundle (kept after a failure) there and not in `$TMPDIR`; then resets any tracked file the tests touched and deletes every file they wrote, ignored ones too (`git clean -ffdx`). Xcode: the DerivedData the tests' `xcodebuild` made for the scratch copy is deleted when the run ends, pass or fail; a run that was killed leaves it, so each run, holding the lock, first deletes the DerivedData folders whose `WorkspacePath` is inside a `run-*` folder of `SHIP_HOME` (nothing else in DerivedData) | the tests fail |
| build | The engine's backend makes an `.xcarchive` from the scratch copy (Godot and Xcode below) | any backend check; the archive fails |
| export | `xcodebuild -exportArchive`, method `app-store-connect`, destination `export` (nothing leaves the Mac), automatic signing with `ship.teamId`. Distribution signing is cloud-managed: the export signs in with the App Store Connect key when one is configured, taking a separate signing key from `~/.config/asc/signing.json` (or `ASC_SIGNING_CONFIG`; same shape as `config.json`) when that file exists, else the everyday key; a key that is configured but cannot be loaded stops the export; if Apple refuses the key (cloud signing needs an Admin key) it tries again with the Xcode account from Xcode's Accounts settings; reads the `.ipa`'s own `Info.plist`; Xcode: also every app and extension inside the app | the export fails; it makes no `.ipa` or more than one; the `.ipa`'s bundle id, version, or build is not the source's. Xcode: an embedded app or extension has another version or build, the app's `Info.plist` does not say `ITSAppUsesNonExemptEncryption` NO, the app has no `PrivacyInfo.xcprivacy`, or a `.xctest` bundle is inside |
| upload | Checks the `.ipa`'s sha256 against `ship.json`, writes the upload marker, then `xcrun altool --upload-package <ipa> --api-key … --api-issuer … --p8-file-path … --output-format json` | altool fails |
| verify | Polls `asc.py builds` every 60 s until the build shows `VALID` | the build shows `INVALID` or `FAILED`; or it is not `VALID` after `ship.verifyTimeoutMinutes` (default 60), with the last state seen, the commit, and the `--verify-only` command (on a `--prepare` run: the `--verify-only` command, then the `--prepare-only` command, both in full) |
| tag | Pushes a lightweight `v<version>` tag on the shipped commit, updates the local copy, and deletes the upload marker | the push fails |
| prepare | Only with `--prepare` or `--prepare-only` (above): creates the version, sets What's New from the Ship Card, attaches the build, sets the build's TestFlight What to Test from the Ship Card; never submits | any write fails (the line says upload, verify, and tag were kept, and names the `--prepare-only` command); the version is past preparing. The Ship Card is read and checked in preflight, which fails when gh cannot read the release PR or its edit history, its merge commit is not HEAD, its description was edited after the merge (unless `--accept-card-edit`), or the card does not parse |
| report | One line: app, version, build, commit, `.ipa` size, and what was done (`REHEARSAL` for `--rehearse`, which skips upload, verify, and tag); after prepare, the block for Joe | |

Scratch builds live in `~/Library/Caches/app-toolkit/ship/run-<App>.*` and are
deleted when the run ends, pass or fail (a `--rehearse` run deletes its `.ipa`
as soon as it has checked and measured it). Only a `--no-upload` run keeps a
build: the `.ipa` and `ship.json`, which its report names. The only other
file left there is the upload marker of an upload not yet tagged.

`bin/ship.sh` runs under macOS's `/bin/bash` (3.2). There, `"${a[@]}"` on an
empty array aborts under `set -u`, so every array that may be empty is
expanded as `${a[@]+"${a[@]}"}`.

**Tags.** A version's tag is pushed when its build is uploaded and VALID. If
`v<version>` already exists on another commit, this is a re-ship of the same
version and the tag moves to the new commit (`git push origin
+<sha>:refs/tags/v<version>`). That is the only forced push the script makes,
and no other tag is ever touched.

**Credentials.** The upload reads the App Store Connect key exactly as
`bin/asc.py` does (`ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_KEY_PATH`, or
`~/.config/asc/config.json`; `docs/asc.md`), inside `lib/ship.py` only. The
values are passed to altool as arguments and never printed: altool's output
is shown with the key ID, issuer ID, key path, and key contents replaced by
`[redacted]`. An App Manager key may upload builds: the first live upload
(2026-12-18) was made with one. altool printed an ERROR line on that
successful upload, `Failed to create URL for
'CDUploaderStateInfoResumeFilePath'`; it is harmless (`docs/asc.md`), and
the verify stage, which waits for the build to read `VALID`, is what says
the upload worked.

## The Godot backend (`lib/ship-godot.sh`)

In the scratch copy, never in the repo:

1. Runs `ship.godot.prepare` (e.g. the pinned Game Center plugin installer).
2. If `ship.godot.iap` is set and its shop file says `"enabled": true`, runs
   `iap.build` (every failure is fatal) and adds `iap.presetOptions` to the
   preset. With the shop off, the build has no purchase plugin at all.
3. Adds `ship.godot.editorPlugins` to `project.godot`'s enabled list, then
   reads both files back.
4. `godot --headless --import`, then `--export-release <preset>`, which
   writes the Xcode project. Then runs `ship.godot.afterExport`, each command
   from the copy's root with `SHIP_XCODE_DIR` (the folder holding
   `<exportName>.xcodeproj` and `<exportName>/`) and `SHIP_EXPORT_NAME`
   (`exportName`) set: the app's own edits to the exported project, such as
   alternate app icons, which Godot's export cannot add. A command that fails
   stops the run before anything is archived. The checks in step 5 see the
   edited project.
5. Checks the exported project: `MARKETING_VERSION` and
   `CURRENT_PROJECT_VERSION` match the source; every `requiredInProject`
   entry is linked (Game Center); with the shop on, every
   `iap.requiredInProject` entry is linked and every
   `IPHONEOS_DEPLOYMENT_TARGET` is present and equal to `minIOS`; with the
   shop off, `iap.marker` is absent; `ITSAppUsesNonExemptEncryption` is NO;
   the privacy manifest has tracking off, no collected data, and a reason
   for each required-reason API the engine calls (file timestamp `C617.1`,
   system boot time `35F9.1`, disk space `E174.1`); the 1024 icon exists,
   is 1024x1024, and has no alpha channel (read from the PNG header, so it
   runs anywhere); the `.pck` exists and holds none of `packForbidden` (GUT's
   `addons/gut/GutScene` always, plus the app's own). **Alternate app
   icons**, only when the project sets
   `ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES`: every configuration that
   sets `ASSETCATALOG_COMPILER_APPICON_NAME` lists the same alternate names,
   and each name has `<exportName>/Images.xcassets/<name>.appiconset/Contents.json`
   with a `1024x1024` image with no appearance whose file exists and has no
   alpha channel (dark and tinted ones may be transparent;
   `lib/ship.py godot-alt-icons`; the project file is parsed, so it must be
   a well-formed `project.pbxproj`).
6. `xcodebuild archive`, Release, generic iOS device, automatic signing with
   `ship.teamId`, `-allowProvisioningUpdates` (the Xcode account signs; the
   API key only uploads). With alternate icons, the archived app's
   `Info.plist` (binary or XML, read with Python's `plistlib`) must list
   every one under `CFBundleIcons` → `CFBundleAlternateIcons`, or the run
   stops: "the archive does not include the alternate icon X"
   (`lib/ship.py archive-alt-icons`). App Store Connect's product page
   optimization can only test icons the binary carries.

The version is `application/config/version` in `project.godot`; the build is
the preset's `application/version`, a whole number; the preset's
`application/short_version` must be empty or equal to the version. `GODOT`
names the Godot binary (default `godot`).

## The Xcode backend (`lib/ship-xcode.sh`)

For a native Swift app whose Xcode project is in the repo (PlowR; Wockett
later). Everything that is not build-specific (preflight's shared checks,
tests, export, upload, verify, tag, prepare, report) is the shared code
above; the backend adds the checks below, the archive, and two hooks.

**Preflight, from the source.** `lib/ship.py` reads `project.pbxproj` (an
old-style property list) and the `.xcconfig` files its configurations are
based on itself, never through `xcodebuild`, so every check runs before
anything is built, and on Linux in CI. A setting is resolved as Xcode
resolves it: the target's configuration, the target's `.xcconfig`, the
project's configuration, the project's `.xcconfig`; `$(inherited)` goes one
level up. Inside an `.xcconfig`, `#include` files are read in place, a later
line wins, and a later `$(inherited)` is the value an earlier line or
include gave the same key (as Xcode reads it); only with none does it go a
level up. A value it cannot resolve for certain (another `$(VARIABLE)`, a
conditional `KEY[sdk=…]`) stops the run rather than being guessed.

- **Version and build.** `ship.xcode.versionFile` sets `versionKey` and
  `buildKey` exactly once each; the version is one to three whole numbers
  (`2.1.0`), the build one whole number. Every target that ships in the app
  (the app target and every target that is not a test bundle, framework,
  library, plain bundle, or tool: extensions, widgets, a watch app) resolves
  both to the same values in every configuration (Debug too), and an
  `Info.plist` file of such a target that writes `CFBundleShortVersionString`
  or `CFBundleVersion` holds `$(KEY)` or the same value. App Store Connect
  refuses an upload whose extensions differ from the app.
- **Bundle id and team.** The app target's Release `PRODUCT_BUNDLE_IDENTIFIER`
  is `ship.bundleId`; every other shipped target's is under it
  (`<bundleId>.…`); every shipped target's Release `DEVELOPMENT_TEAM` is
  `ship.teamId`.
- **Export compliance.** `ITSAppUsesNonExemptEncryption` for the app target
  (Release) is set and NO: the build setting
  `INFOPLIST_KEY_ITSAppUsesNonExemptEncryption` (read when
  `GENERATE_INFOPLIST_FILE` is YES) and the `Info.plist` file's key are each
  NO where present, and at least one is present.
- **Privacy manifest.** The app target holds exactly one
  `PrivacyInfo.xcprivacy` (in its synchronized folders, less their
  membership exceptions, or its resources phase); it can be read, and each
  required-reason API it lists has a reason.
- **App Store icon.** The app target's icon set
  (`ASSETCATALOG_COMPILER_APPICON_NAME`, default `AppIcon`) has a 1024x1024
  image with no appearance, and that PNG has no alpha channel (dark and
  tinted variants may be transparent). An Icon Composer `.icon` is noted and
  not checked.
- **`ship.xcode.preflight` commands**, last, in the scratch copy of the
  commit (`{commit}` and `{toolkit}` replaced); one with `ifExists` runs
  only when that file is in the commit, else a `skipped` line says so.
  With `requiredIfChanged` as well (below), a missing file is a failure
  when files the command guards changed since the last release. Each
  one's output goes to the run's log; a failure stops the run with
  `preflight command failed: <command>`. The copy is then put back to the
  commit, as after the tests. They run only in runs that build: an
  `--upload-only` build ran them in its `--no-upload` run, and
  `--verify-only` and `--prepare-only` build nothing.

**Build.** One `xcodebuild archive`, through `lib/ship.py` (as the export
is), from the scratch copy at the release commit:

```
xcodebuild archive -project <copy>/<project> -scheme <scheme> -configuration Release \
  -destination generic/platform=iOS -archivePath <scratch>/<scheme>.xcarchive \
  -derivedDataPath <scratch>/DerivedData -allowProvisioningUpdates \
  -authenticationKeyPath … -authenticationKeyID … -authenticationKeyIssuerID …
```

(`-workspace` instead of `-project` when `ship.xcode.workspace` is set.) It
signs in with the App Store Connect key exactly as the export does: the
signing key in `~/.config/asc/signing.json` when that file exists, else the
everyday key; a configured key that cannot be loaded stops the archive; if
the archive fails with the key at signing, it is made again with the Xcode
account; any other failure (a compile error) stops the run after one
archive. "At signing" means a line of the output that says `error` matches
one of `SIGNING_FAILURE_PATTERNS` in `lib/ship.py` (cloud signing
permission, no signing certificate, no profiles, a missing provisioning
profile, no accounts, no development team, or the key refused: an
authentication failure, 401, or 403). The export is tried again with the
Xcode account on any failure: it is quick, and its failures are almost
always sign-in. When either fails for good, its `error:` lines, taken from
the whole output, are repeated at the end, where the run's last lines of
the log show them. The key's values never reach the shell script, and the
output is scrubbed.
The flags are the ones `xcodebuild -help` lists in Xcode 27.3. Signing
settings are the project's own (no `DEVELOPMENT_TEAM` or
`CODE_SIGN_STYLE` override: preflight checked the team). The archive and
its DerivedData are in the scratch folder, so nothing is written to the
repo or to Xcode's Archives folder, and both go with the folder. The build
line says which sign-in made the archive.

**Hooks.** A backend may define, besides `backend_source`,
`backend_preflight`, and `backend_build`: `backend_preflight_slow` (end of
preflight, runs that build only), `backend_check_ipa <ipa>` (after the
shared `.ipa` checks), `backend_sweep` (at startup, holding the lock,
before the stale `run-*` folders are deleted), and `backend_cleanup` (on
every exit; must print nothing and never fail). The Godot backend defines none of them.

**From the Godot backend's checks to the Xcode ones.**

| Godot check | Xcode backend |
| --- | --- |
| Preset bundle id is `bundleId` | App target's `PRODUCT_BUNDLE_IDENTIFIER` (Release) is `bundleId`; every other shipped target's is under it |
| Preset team is `teamId` | Every shipped target's `DEVELOPMENT_TEAM` (Release) is `teamId` |
| Version in `project.godot`, build in the preset, `short_version` empty or equal | Version and build in `versionFile`, the same in every configuration of every shipped target and in any `Info.plist` that writes them |
| Exported project's `MARKETING_VERSION` / `CURRENT_PROJECT_VERSION` match | Covered by the line above (the project is the source); the `.ipa`'s app and every embedded app or extension carry them |
| `ITSAppUsesNonExemptEncryption` NO in the exported `Info.plist` | NO in the build setting and/or the `Info.plist` file (one must be there); NO in the `.ipa`'s `Info.plist` |
| Privacy manifest: tracking off, no collected data, the engine's three reasons | One manifest in the app target, readable, a reason for each API it lists; present in the `.ipa`. Tracking and collected data are the app's own to declare (PlowR declares location), and the engine's reasons are Godot's |
| 1024 icon without alpha | The icon set's 1024 image with no appearance has no alpha |
| Alternate app icons (only when the project sets them): each set has a 1024 image with no appearance and without alpha, every configuration lists the same names, the archive's `Info.plist` lists them | Not checked yet |
| No test files in the `.pck` | No `.xctest` bundle in the `.ipa` (Swift tests are separate bundles, never in the app's files) |
| `min_ios_version` at least `minIOS`; with the shop on, every deployment target equals it | Does not apply: the floor protected Godot's prebuilt engine and purchase plugin; a native project's deployment target is compiled against, so a call it does not allow fails the build |
| Purchase plugin built and linked with the shop on, absent with it off; shop file readable | Does not apply: StoreKit is called from the app's own code; there is no plugin to add or leave out |
| `requiredInProject` (Game Center linked), editor plugins, `prepare` and `afterExport` commands | Does not apply: the project links what its code imports; nothing is generated before the archive. `ship.xcode.preflight` is the place for an app's own checks |
| Godot export made the `.xcodeproj` and `.pck` | The archive is made (`xcodebuild archive` succeeded and the `.xcarchive` exists) |

## `app.json` keys

All under one `ship` object in `<repo>/.claude/app.json`. The values below
are made up; each app's real ones live only in its own repo.

```json
"ship": {
  "engine": "godot",
  "teamId": "ABCDE12345",
  "bundleId": "com.example.game",
  "testCommand": ["scripts/test.sh", "fast"],
  "verifyTimeoutMinutes": 60,
  "appleId": "1234567890",
  "locale": "en-US",
  "godot": {
    "preset": "iOS",
    "exportName": "ExampleGame",
    "minIOS": "15.0",
    "prepare": [["scripts/fetch_plugin.sh"]],
    "afterExport": [["scripts/add_alternate_icons.py"]],
    "editorPlugins": ["res://addons/gamecenter/plugin.cfg"],
    "requiredInProject": ["GameKit.framework", "libgamecenter.ios.xcframework"],
    "packForbidden": ["tests/unit/some_test_helper.gd"],
    "iap": {
      "shopFile": "data/shop.json",
      "build": [["scripts/build_iap.sh"]],
      "presetOptions": ["plugins/IOSInAppPurchase=true"],
      "requiredInProject": ["StoreKit.framework", "ios-in-app-purchase"],
      "marker": "ios-in-app-purchase"
    }
  }
}
```

| Key | Required | Meaning |
| --- | --- | --- |
| `engine` | yes | `godot` or `xcode`; only that engine's section (`godot` or `xcode`) may be present |
| `teamId` | yes | The 10-character Apple team that signs; must match the Godot preset's `application/app_store_team_id` |
| `bundleId` | yes | The app's bundle id: the preset's, the `.ipa`'s, and the one `asc.py builds` is asked about |
| `testCommand` | yes | The app's fast test suite, as a command list, run from the repo root of the scratch copy |
| `verifyTimeoutMinutes` | no, 60 | How long verify waits for `VALID` (1 to 240) |
| `appleId` | no | The app's numeric Apple ID, as a string; only used for the version page link the prepare stage prints (no live call needed). Without it the link is App Store Connect's Apps page |
| `locale` | no | The locale What's New is set in (`--locale`); needed when the version has more than one localization |
| `godot.preset` | no, `scheme` | The export preset's name |
| `godot.exportName` | no, `app` | The name Godot gives the Xcode project, scheme, and `.pck` |
| `godot.minIOS` | no, `15.0` | The lowest `min_ios_version` allowed, and the deployment target a purchase build must have |
| `godot.prepare` | no | Commands run before the export (install pinned plugins) |
| `godot.afterExport` | no | Commands run after the export and before its checks and the archive, in the copy's root, with `SHIP_XCODE_DIR` and `SHIP_EXPORT_NAME` set (edit the exported project, e.g. add alternate app icons). Same format as `prepare` |
| `godot.editorPlugins` | no | Editor plugins enabled for the export only (Game Center's export plugin links GameKit) |
| `godot.requiredInProject` | yes, may be `[]` | Strings the exported `project.pbxproj` must contain |
| `godot.packForbidden` | no | File names that must not be in the `.pck`, added to GUT's own |
| `godot.iap` | no | In-app purchases; leave out for an app with none. `shopFile` (JSON with `"enabled"`), `build` (commands, run only with the shop on), `presetOptions` (`key=value` lines added to the preset), `requiredInProject` (linked when on), `marker` (must be absent when off) |

For engine `xcode` (values made up):

```json
"ship": {
  "engine": "xcode",
  "teamId": "ABCDE12345",
  "bundleId": "com.example.app",
  "testCommand": ["scripts/test.sh", "--unit-only"],
  "xcode": {
    "project": "Example.xcodeproj",
    "scheme": "Example",
    "appTarget": "Example",
    "versionFile": "Versions.xcconfig",
    "versionKey": "MARKETING_VERSION",
    "buildKey": "CURRENT_PROJECT_VERSION",
    "preflight": [
      {"command": ["{toolkit}/bin/cloudkit-schema-check.sh", ".", "cloudkit/production-schema.ckdb"],
       "ifExists": "cloudkit/production-schema.ckdb",
       "requiredIfChanged": ["Example/Models/**/*.swift"]},
      ["scripts/qa_prepass.sh", "{commit}"]
    ]
  }
}
```

| Key | Required | Meaning |
| --- | --- | --- |
| `xcode.project` | no, `project` | The `.xcodeproj`, relative to the repo root; its `project.pbxproj` is what preflight reads |
| `xcode.workspace` | no | An `.xcworkspace` to archive instead of the project (the checks still read `project`) |
| `xcode.scheme` | no, `scheme` | The scheme archived |
| `xcode.appTarget` | no, the scheme | The application target: its bundle id, encryption key, privacy manifest, and icon are checked |
| `xcode.versionFile` | no, `versionSource` | The `.xcconfig` that holds the version and build |
| `xcode.versionKey` | no, `MARKETING_VERSION` | The setting that is the version (`CFBundleShortVersionString`) |
| `xcode.buildKey` | no, `CURRENT_PROJECT_VERSION` | The setting that is the build (`CFBundleVersion`); a whole number, bumped by the release PR |
| `xcode.preflight` | no | Commands run last in preflight, in the scratch copy, each a list of strings or `{"command": [...], "ifExists": "<path in the repo>", "requiredIfChanged": ["<glob>", ...]}`; `{commit}` (the full SHA) and `{toolkit}` (the toolkit's folder) are replaced, any other `{word}` is refused |
| `xcode.preflight[].requiredIfChanged` | no, only with `ifExists` | Path globs (from the repo root; `*` and `?` stay inside one folder, `**` spans any number, `[...]` a set). When the `ifExists` file is not in the commit and any file matching a glob differs between HEAD and the previous release tag (the newest `v*` tag, by version, that is an ancestor of HEAD and not on HEAD itself; with no such tag every matching file counts as changed), a full ship and `--no-upload` fail at preflight: `<command> is required: no <file> in the commit, and <n> file(s) matching requiredIfChanged changed since <tag>`. When nothing matching changed it is skipped, and the `skipped` line says so. `--rehearse` never fails for it: it prints `REHEARSAL WARNING: a real ship would fail here: …` (or says a real ship would skip it too), so the release PR's author sees it before the merge. `--upload-only` runs no preflight command: its `--no-upload` run did |

`lib/app_config.py` accepts the `ship` key; `lib/ship.py config` checks it and
refuses an unknown key, since a typo would otherwise switch a check off.

## What each app keeps

A thin wrapper that calls `bin/ship.sh` with its own root (the games:
`scripts/archive_ios.sh`; a Swift app: `scripts/ship.sh`), and the `ship`
section. The per-app checks and steps the old scripts made are
now `app.json` values, so the apps cannot drift apart again.

## ship-status: where every app's releases stand

```bash
~/.claude/toolkit/bin/ship-status.sh                       # the apps in the list file
~/.claude/toolkit/bin/ship-status.sh <repo> [<repo>...]    # these repos
~/.claude/toolkit/bin/ship-status.sh --offline [<repo>...] # git and the ship cache only, no network
```

For each app it prints one block: how it ships (`ship.sh` and its engine,
or Xcode Cloud Release Flow when `app.json` has no `ship` section), the live
version, any version in review or being prepared, the newest build with its
state, App Store Connect's highest build, the newest `v<version>` tag and
its commit, and the repo's build number (at `origin/main` as last fetched,
or `HEAD`; nothing is fetched). Then a `FLAG:` line for each of:

| FLAG | Means |
| --- | --- |
| `live version X has no tag vX` | The tag was never pushed (or has another shape). Versions are compared as numbers, so a trailing `.0` is no difference: App Store Connect lists 3.4 for the version tagged `v3.4.0`, and neither this FLAG nor the "does not list" one below is raised for that |
| `build N is newer than any tag` | An upload was never tagged. The build a tag shipped is the repo's build number at the tag's commit, or the build App Store Connect lists with that commit (Xcode Cloud builds), whichever is higher; with no `v<version>` tag at all, any build is flagged |
| `tag vX names a version App Store Connect does not list` | A wrong tag, or a ship between its upload and `--prepare`'s `create-version` |
| `tags vX and vX.0 name the same version` | Two or more tags name the same version number (such as `v3.4` and `v3.4.0`), on the same commit or not: all but one are mistakes. Raised from the tags alone, so `--offline` raises it too |
| `the repo's build number N is below App Store Connect's highest M` | The next release PR's bump must go above M (after an Xcode Cloud fallback build) |
| `the repo's build number N is not above App Store Connect's highest N, and no tag shipped it` | An untagged upload used the repo's number; when a tag did ship it, a `note:` line says so instead (the state right after every ship, which the next release PR's bump ends) |
| `unfinished ship: the upload marker ... is left` | An upload was never tagged: `--verify-only` from a worktree at the commit it names |
| `kept --no-upload build <folder>` | A kept `.ipa`: upload it with `--upload-only`, or delete the folder |

Tags are read from origin, but the build number a tag shipped is read from
the tag's commit in the local clone. When origin has a `v<version>` tag on a
commit the clone does not have (another clone shipped and this one has not
fetched), that is not a FLAG: a `FETCH:` line names the tag and the
`git fetch` to run, and the checks that need that commit (`build N is newer
than any tag` and the repo build number checks) are skipped for the app
until then. ship-status never fetches.

Apps without a `ship` section get only the checks that do not need the
build number in the repo. Each block ends with a `CHECK:` line for the live
version: its Notion Releases row should be `Published`. ship-status cannot
read Notion, so this is a reminder: Claude checks that version's Releases
row in Notion itself.

It reads App Store Connect only with `asc.py versions` and `asc.py builds`
(any other command is refused before it runs), tags with
`git ls-remote --tags origin` (local tags with `--offline`, or when origin
cannot be read), and the ship cache (`SHIP_HOME`, default
`~/Library/Caches/app-toolkit/ship`). It writes nothing anywhere. An app
that fails (no `app.json`, `asc.py` refused, not a git repo) gets an
`ERROR:` line in its block and the others still print; `asc.py`'s message
is scrubbed of the key's values, or withheld if the key cannot be loaded to
scrub it. Exit 0 when nothing is flagged, 1 for any `FLAG` or `ERROR`, 2 for
a usage error or no repos, and 3 when nothing is flagged but some app has a
`FETCH` line (its skipped checks have not run, so this is not a clean 0; a
`FLAG` or `ERROR` anywhere still makes it 1).

**Which repos.** The toolkit is public, so the list is not in it: the
arguments; else `SHIP_STATUS_REPOS` (paths separated by `:`); else the file
`~/.config/app-toolkit/ship-status` (or `SHIP_STATUS_CONFIG`), one repo
path per line, `#` comments, `~` expanded. For an app with no `ship`
section, App Store Connect is asked about the `app` name in `app.json`; when
that is not the app's exact App Store Connect name, put a tab and its
bundle id after the path in the file.

**Not in the session-start hook.** `bin/session-start.sh` runs at every
session start in every project and must never wait on the network; this
makes two App Store Connect reads per app (`builds` also asks Xcode Cloud
for commits), and its time has never been measured live. It is not part of
session start in any form. Claude runs it at the start of any release work
on an app and again before each release PR (PROCESS.md, "Shipping a
version"), and when checking whether a version went live; `--offline` is the
quick look.

## Self-test

`tests/test_ship.sh` (run by `tests/selftest.sh`) runs the whole script on
Linux with fake `godot`, `xcodebuild`, `xcrun`, `gh`, and `asc.py` on `PATH`,
fake credentials, and a temp git repo with a bare origin. A second fixture
app is a native Xcode project shaped like PlowR's (an app and a widget
extension in synchronized folders, a unit-test target, every configuration
based on `Versions.xcconfig`): each Xcode preflight check has a case that
breaks it and must stop the run before any preflight command, test, or
build; failing preflight commands, an `ifExists` command skipped and run,
`requiredIfChanged` (nothing matching changed: skipped; a match at any
depth of `**`: a failure, and a warning in `--rehearse`; a tag on HEAD;
no earlier tag), a failing test run, a compile error in the archive (one
archive, no second try, its error line shown though far from the end, the
key's values scrubbed), an archive the key cannot sign (retried with the
Xcode account) and one neither can, a broken `signing.json`, and each
`.ipa` check stop it too; `.xcconfig` `#include` (a later line wins, a
later `$(inherited)` is the included value, a missing include and a loop
stop the check); a killed run's DerivedData deleted by the next run, and
nothing else in DerivedData; the `--rehearse`, `--no-upload` then
`--upload-only`, full ship, and `--verify-only` paths run end to end, and
no run leaves a scratch folder, a lock, or the test run's DerivedData of the
copy. Each check above
has a case that breaks it and must stop the run before the upload; the
`--no-upload` then `--upload-only` case proves the uploaded bytes are the
built bytes; the upload marker cases prove `--verify-only` refuses a later
commit of a tagged build, an unbumped build, another app's marker, and no
marker at all, without moving a tag; the `--rehearse` cases prove it passes off
`origin/main`, at a commit that is not a release merge commit, with
`changelog.d/` entries and a build not above App Store Connect's, still stops
on a dirty tree, a preflight check, failing tests, a build check, and an
`.ipa` check, never calls `asc.py` or the upload tool, leaves nothing in
`SHIP_HOME`, tags nothing, needs no credentials (the export uses the key if there is one), and refuses every other mode
flag beside it; `afterExport` is read into the config (and a malformed one
refused), runs once in the scratch copy after the export with both
variables, before the checks (which see its edits) and the archive, and a
failing one stops the run before `xcodebuild`; two alternate icon sets pass
(also with a transparent dark variant), and a missing set, a missing image,
an icon with alpha, a set with only a dark image, configurations that list
different icons, and an archive whose `Info.plist` lacks one each stop the
run, while a project without the setting reports nothing; `godot-alt-icons`
refuses a name that is not an icon set name, a configuration without the
names, a 512 px image, an empty setting, and a project with no
`ASSETCATALOG_COMPILER_APPICON_NAME`; the privacy check runs on a real Godot 4.7 export's manifest
(`tests/fixtures/`) and on copies missing each required reason; the tag, lock, and cleanup cases run for
real against the temp repo; the prepare cases (a fake `asc.py` that keeps
versions, text, and attached builds and writes `--status-file`, and a fake
`gh pr view` and `gh api graphql`) prove the order
of the four writes, `--yes` on each, both texts reaching `asc.py` byte for
byte, "already set" on a re-run with no second version, single-step mode
(`--step what-to-test` included), the failure line and its retry command
(What to Test's own line, its `--step what-to-test` retry, and the text
printed to paste), the `--prepare-only` preflight, every
card refusal (each markup pattern, with its line number) and a pass for each
kind of plain store text, the edit-history rule (not edited, edited before
the merge, edited after it with and without `--accept-card-edit`, and an
unreadable history), "already set" that card text cannot forge, a replaced
build, the full scrubbed error output, the verify-timeout hint of a
`--prepare` run, the everyday key, and that no run calls `asc.py submit`; and no
run may print a credential value. On macOS it runs `bin/ship.sh`
with `/bin/bash`, so the smallest-config case (empty `requiredInProject`, no
`editorPlugins` or `presetOptions`) proves the bash 3.2 expansions; on CI's
bash 5 a copy of the toolkit whose backend exits 0 mid-build proves the
early-exit check.

`tests/test_ship_status.sh` (also run by `tests/selftest.sh`) runs
`bin/ship-status.sh` against a fake `asc.py` that logs every call and temp
repos with bare origins: a clean Xcode app and a clean Godot app flag
nothing; each FLAG has a case that raises it; versions and builds compare
as numbers (v1.22 above v1.9.0, build 10 above 9), and a trailing `.0` is
no difference (a version listed without the `.0` its tag has flags nothing; a different patch number still does; two tags that differ only in a trailing `.0` are flagged, on one commit or two, and with `--offline`); only the iOS rows of
`asc.py versions` count; a clone that has not fetched a tag another clone
pushed gets a `FETCH` line, no FLAG, and exit 3, and flags nothing once
fetched; `asc.py`'s message is withheld when the key cannot be loaded; an Xcode Cloud app's tags
are tied to builds by commit; `--offline` makes no `asc.py` call and still
checks git and the ship cache; an app whose `asc.py` fails and a folder with
no `app.json` print `ERROR` lines while the next app still prints; no
credential value appears; every `asc.py` write is refused before it runs;
and no repo file, nothing under `.git` (refs, `FETCH_HEAD`, checked on a
clone whose origin has moved on), and no ship-cache file changes.
