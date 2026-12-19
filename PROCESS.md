# How a change ships — every FreeScoopDev app

This is the process for every app. Each app's `CLAUDE.md` imports this file
(`@~/.claude/toolkit/PROCESS.md`) and adds only what is specific to that app:
its required check names, its release details, its traps. Change the process
here, once, and every app follows. Agreed with Joe 2026-09-23; auto-merge and
`changelog.d/` since 2026-09-27.

**Joe decides what ships. Claude does the git work and the bookkeeping. Checks
run by themselves, and a change that passes them merges itself.**

## Every change: no Joe step

`main` is protected by a "Protect main" ruleset: pull requests only, squash
merge only, no force-push, no deletion, and the required checks listed in the
app's `.claude/app.json` (`requiredChecks`). `bin/repo-check.sh <repo>` in
this toolkit verifies that GitHub still matches this standard.

Claude, in a worktree of its own for each branch:

1. `git fetch`, then creates the branch in a new worktree from `origin/main`,
   never a local `main`:
   `git worktree add -b <branch> ~/Desktop/Apps/<App>-claude/<branch, / as -> origin/main`
   (`<App>` is `app` in `.claude/app.json`; `feat/route-store` lives in
   `PlowR-claude/feat-route-store`). One worktree per branch is what lets
   several sessions work on one app at once: two sessions sharing a folder
   overwrite each other's branch. Run side by side only what won't collide at
   merge: different apps, or clearly separate areas of one app. Local test
   runs of one app take turns on the simulator (`bin/test.sh` waits for the
   other run), because two at once kill each other's test host. A local
   `main` goes stale, and a branch cut from it silently leaves out
   merged work. One change per branch, prefixed `feat/`, `fix/`, `chore/`,
   `docs/` or `test/`. **Never stack a PR on another branch.** The test
   workflows (GitHub Actions `tests.yml`, Xcode Cloud `CI Tests`) only run
   PRs whose base is `main`, so a stacked PR gets no check until retargeted.
2. **On a major change, writes the spec before any code** (see "Major changes"
   below): what the change is for, numbered acceptance criteria, and every
   "must not" stated explicitly. It goes in the private specs repo,
   `~/Desktop/Apps/specs/<App>/<branch-name>.md` (`<App>` is `app` in
   `.claude/app.json`), committed and pushed straight to its `main`: no PR,
   no CI. The repo's `README.md` has the shape.
3. Makes the change, adds its **changelog entry as a new file in
   `changelog.d/`** (format in that folder's README), and runs
   `scripts/test.sh`.
4. Merges `origin/main` in, pushes the branch and opens the PR. The
   description says how each claim is known (see "Verifying claims").
5. **On a major change, runs the critic.** Spawns the `critic` agent with the
   repo path, the diff range (`origin/main...HEAD`) and the spec file; fixes
   every BLOCK finding, pushes, and runs it once more on the fixes until the
   verdict is not BLOCK. It runs once the branch is a stable build (slice
   complete, checks green), not after each intermediate push. Records the final
   verdict in the PR description's `**Critic verdict:** <KIND> @ <sha>` line,
   where `<sha>` is the commit the critic reports it reviewed. After a later
   push, runs the critic again only if counted code changed since that commit
   (release notes, docs and tests-only edits do not need a second review); a
   build that was blocked and then fixed gets a second round on the fixed head.
   Records the spec's path (the path only: the specs repo is
   private, so never a link) on the `**Spec:**` line. Appends each run's
   findings to the spec file under `## Critic` and pushes it. If the PR adds
   or changes tests, also runs `test-auditor` on them and fixes what it finds.
6. Merges its own PR, without waiting for Joe: queues it with
   `gh pr merge <N> --auto --squash` once the critic's verdict is not BLOCK
   (a change that is not major needs no verdict). The exceptions are under
   "Who merges" below: the release PR and help PRs. Gives Joe the link.
   If Claude Code's auto-mode safety check refuses it, Claude does not retry
   or look for a way around it: it tells Joe, and he clicks **Squash and
   merge** once every required check is green. (The check queued #93–#106
   on Wockett, then refused #107 and #108 on 2026-09-28; why is not known.)
7. About 2 minutes later, confirms every check named in the app's
   `requiredChecks` (`.claude/app.json`) has appeared on the PR
   (`gh pr checks <N>`). A check that never appears means its provider never
   got the event: re-fire with `gh pr close <N> && gh pr reopen <N>`, which
   re-sends the pull-request event to GitHub Actions and Xcode Cloud alike.
   Then check the merge is still queued
   (`gh pr view <N> --json autoMergeRequest`) and queue it again if not.
8. Fixes anything that blocks the merge: a red check, or a conflict (merge
   `origin/main` in, run `scripts/test.sh`, push). GitHub squash-merges once
   every required check is green, and deletes the branch.
9. After the merge, removes the branch's worktree (`git worktree remove`),
   deletes the local branch, and deletes the worktree's DerivedData folder:
   the one in `~/Library/Developer/Xcode/DerivedData/` whose `info.plist`
   `WorkspacePath` is the worktree's `.xcodeproj`
   (`/usr/libexec/PlistBuddy -c 'Print :WorkspacePath' <folder>/info.plist`).
   `git worktree remove` leaves it behind, about 290 MB a branch; ten of them
   were found on a nearly full disk on 2026-10-12. Only that folder: other
   sessions may be building in the rest.

### Major changes

A change is **major** when its branch starts with `feat/`, or it changes more
than `criticMinLines` lines of Swift (added plus deleted, from `.claude/app.json`;
the template starts at 40) outside the test targets (`unitTestTarget`,
`uiTestTarget`), or it touches any of the app's `criticPaths` (plain paths or
globs in `.claude/app.json`, none by default; exclude and `:` magic pathspecs
are refused). The number is a starting point, not a
measured threshold: change it in the app's `app.json`, and the process and the
check follow. `criticPaths` is consequence, not size: changes to money or
purchases, privacy or data collection, persistence or migrations,
authentication, or the verification gates themselves are major whatever their
size, so each app lists where those live.

The **Critic verdict** check (`.github/workflows/critic-verdict.yml`, logic in
`scripts/critic_verdict.py`) applies the same definition to every PR and fails
a major one whose description has no verdict line, or whose verdict is BLOCK.
When the verdict carries `@ <sha>`, the check also fails if that commit is not
an ancestor of the PR head, or if counted code (the Swift and `criticPaths`
rule above) changed after it; a verdict with no sha still passes, with a
warning. Merging main in after the review adds nothing; only the PR's own
commits (and a merge's conflict resolutions) count. The check is Swift-only
(it counts `*.swift` plus `criticPaths`), and it reads `criticMinLines`,
`criticPaths` and the test targets from both the base and the head, using the
lower limit, the union of paths, and only the test directories both name. It
cannot police an edit to its own script. Listing `scripts/critic_verdict.py`
and `.claude/app.json` in `criticPaths` makes accidental edits major (for
`app.json` because the base's `criticPaths` are unioned in), but the critic is
the control for a deliberate one. Editing the description re-runs it. It proves a
verdict was recorded for this code, not that the review was good. An app with no remote has no PR and no check: the spec
file's `## Critic` section is the record.

**Findings become standing checks.** When the critic finds the same class of
problem twice in an app, Claude adds that class to the app's `reviewFocus` in
`.claude/app.json`, which the critic checks on every run, and says so in the
PR.

Why: routine PRs merge themselves and nobody reads the code, so the critic is
the only reviewer. Before 2026-10-09 it ran when a session chose to, and plans
lived only in the chat that made them, so the critic's first finding was
often that there was no spec to check against.

**Hold.** If Joe says "hold #N", Claude runs `gh pr merge <N> --disable-auto`,
and that PR waits for Joe's own **Squash and merge**.

**Who merges.** Claude merges its own PRs once the critic passes and every
required check is green, in every repo, `app-toolkit` included (Joe,
2026-12-09). It never merges past a failing or missing check. Two kinds of
PR still wait for Joe's own **Squash and merge**, and Claude says so in the
description:

- **The release PR.** Merging it is Joe's approval of the Ship Card. For an
  app on `ship.sh`, nothing is uploaded until he then says "ship it"; for an
  app still on Xcode Cloud Release Flow, his **Start Build** makes the
  upload (see "Shipping a version").
- **Help PRs** (`HELP.md`): they publish to a live site with no critic
  round, so they stay Joe's merge until he says otherwise.

**Always major.** A PR that touches an app's privacy policy or terms,
`docs/staff/**`, an `apple-app-site-association` file or any
`.github/workflows/` file is major whatever its size, and so is every
`app-toolkit` PR except a documentation-only one (only `*.md` files outside
`agents/`), which Claude reads back as a diff before merging. Until
2026-12-09 these waited for Joe's click instead. Why they still get the
critic: `docs/` is live on the website minutes after a merge, a workflow
change can rewrite the checks that guard every later PR, and toolkit scripts
run on Joe's Mac in every session (2026-10-12 audit, security findings 11 and
12). The **Critic verdict** check does not know these paths unless the app
lists them in `criticPaths`, and `app-toolkit` has no such check: there the
rule is Claude's to follow, and the verdict line in the PR description is the
record. A merged toolkit change still reaches Joe's Mac only after he sees
what is coming (see "Git rules").

Why Claude merges: by the time Joe clicked Merge, the required checks had already
passed, and he was not reviewing code, so the click added only waiting. `main`
is not what users get; the gate that matters is the release, which stays Joe's.

Why `changelog.d/`: every open PR used to add its entry at the same line of
`CHANGELOG.md`, so the second to land always conflicted (Wockett #90, #91,
#92 in one afternoon), and a conflicted PR cannot auto-merge.

## Shipping a version

One flow for every app, built on the toolkit's ship command, `bin/ship.sh`
(`docs/ship.md`), which the app's `.claude/app.json` configures in its `ship`
section. Claude runs it; it never submits for review. An app whose
`app.json` has no `ship` section has not moved to it yet (today: Wockett),
and follows "Xcode Cloud Release Flow (until the app moves to ship.sh)" at
the end of this section instead of "ship it".

**Joe's steps, all of them:**

1. **Approves the wording on the Ship Card**: What's New and What to Test
   go to App Store Connect exactly as written there.
2. **Merges the release PR.** It is never auto-merged. The merge approves
   the Ship Card; it is not yet the decision to ship.
3. **Says "ship it"** when Claude asks. That is the decision to ship. The
   console steps, if the Ship Card lists any, are done before it, never
   after.
4. **QA on a device**: adds the build to his TestFlight tester group if it
   is not there already, installs it, works through the QA cards, and tells
   Claude which passed and which failed ("all passed" is enough). Tester
   groups stay Joe's: Claude sets What to Test, and never assigns a build
   to a group or changes one.
5. **Presses Submit in App Store Connect himself**: first the Help Content
   **Needs your call** view in Notion (each row Approved, Keep as is or
   Draft an update, `HELP.md`), then the version page link Claude gave him
   → check it → **Add for Review** → **Submit**. Tells Claude "submitted".

Everything else is Claude's, below. Claude asks Joe for what only he can
see or do (new crashes in Organizer, TestFlight feedback, a CloudKit schema
export) as a question, not as a step.

**Before the release PR, crashes and feedback.** Claude runs the
`crash-triage` agent on every crash file in `~/Desktop/Apps/crashlogs/`
(`.ips`, `.crash`, `.xccrashpoint`, MetricKit `.json`) for this app that is
newer than the last release tag's commit (`git log -1 --format=%cI <tag>`),
passing the files and the repo path. It also asks Joe for anything only he can
see: new crashes in Xcode Organizer (Window → Organizer → Crashes, this app,
since the last version) and new TestFlight feedback (App Store Connect →
the app → TestFlight → Feedback). Each real problem goes back through "Every
change" before the cut, or onto the Ship Card as a known issue Joe accepts.
Nothing new is a fine answer, and the Ship Card says so. This replaces the
weekly QA pass, which ran on a timer with nothing new to read.

**ship-status.** Claude runs `bin/ship-status.sh <repo>` (`docs/ship.md`,
"ship-status") at the start of any release work on an app, and again before
each release PR, and deals with, or tells Joe, each FLAG it prints: an
untagged build, a live version with no tag, or an unfinished ship belongs to
the last release, not this one. A `FETCH` line means the clone is behind
origin's tags: Claude fetches and runs it again. It is not part of session
start.

Claude opens the **release PR**: it moves every `changelog.d/` entry into
`CHANGELOG.md` under the new version's headings, deletes those files (the
README stays), bumps the version, bumps the build number with the app's
bump script (see "Tags and build numbers"), and runs the `release-checker`
agent. For an app that syncs with CloudKit, Claude also asks Joe for an export
of the Production schema (CloudKit Console → the container → Production →
Export Schema…) and checks it with `bin/cloudkit-schema-check.sh`. When
Production lacks a field the models need, a record of that type that sets it
can't sync from a TestFlight or App Store build (every record of the type, for
a field that's always set), and nothing in the code shows it (PlowR 1.2.0 had
ten). An app whose `ship` section requires the export (`requiredIfChanged`)
commits it in the release PR. Its ship stops without it when a file the
check guards has changed since the previous release's tag, or when there is
no earlier tag; otherwise that check is skipped (`docs/ship.md`,
`requiredIfChanged`). On the release
PR's head Claude runs **`bin/ship.sh <repo> --rehearse`** (through the app's
wrapper), from a clean worktree of the branch: every check, the tests, the
build, and the export, with nothing uploaded, tagged, or kept. A failure is
fixed before the merge. **The release PR is never auto-merged. Merging it
is Joe's approval of the Ship Card.** Its description starts with a **Ship
Card**. Each part is written
under its own heading, with exactly the heading text below (any level), so
every part ends where the next heading starts; a part that is omitted has no
heading:

- `What's New (App Store)`: App Store copy covering everything users have not
  seen since the version that is *live* (check `https://itunes.apple.com/lookup?id=<Apple
  ID>`), not just since the last cut.
- `What to Test (TestFlight)`: TestFlight copy.
- `QA cards`: the Testing/QA cards from the Notion Releases page. The
  regression card includes the release-checker's **For the regression QA
  card** steps (Dynamic Type at the largest sizes, contrast in light and dark
  mode), which can only be checked on a device.
- `QA pre-pass`, for an app that has one (its `CLAUDE.md` says so; PlowR:
  `scripts/qa_prepass.sh <commit>`, which `--rehearse` runs): Claude runs it on the release branch's
  head and gives the result, check by check, with the run folder. A failing
  check is fixed through "Every change" or listed as a known issue Joe
  accepts. The steps the app's pre-pass document marks device only are
  listed as **untested**, unless Joe ran them: a pass never covers them.
- `Rehearsal`: the `--rehearse` report line (version, build, commit, and
  the `.ipa` size, compared with the last release's), and any
  `REHEARSAL WARNING` line it printed.
- `Console steps`: anything only Joe can do (a CloudKit schema deploy, an
  App Store Connect product), written as exact clicks. Joe does them before
  he says "ship it". Omitted when none.
- `Release check`: the `release-checker` report.
- `Crashes and feedback`: what `crash-triage` found and what Joe reported
  from Organizer and TestFlight, with what was done about each, or "nothing
  new since vX.Y".

Note: `bin/ship.sh --prepare` sends the What's New and What to Test parts of
the merged card to App Store Connect exactly as written, so both are plain
text: no Markdown or HTML (`docs/ship.md` has the format and what is refused).
An edit to the description after the merge stops it unless Joe accepts it.
**Nothing edits a release PR's description after it is merged**, for any
app: results that come later (the QA pre-pass on the merge commit, the build
number, the commit checked) go on the Notion Releases row and in Claude's
confirmation message to Joe.

After the release sync has made the Notion Releases row, Claude spawns the
`help-drafter` agent with the app, repo path, version, release PR and that
row's URL. It drafts the help changes the release needs into the Help Content
database for Joe; nothing reaches a site until he approves (`HELP.md`).
PlowR's in-app help ships in the build, so its rows need Joe's call before
he merges the release PR.

**After the merge, "ship it".** Merging the release PR approves the Ship
Card; "ship it" is the decision to ship. When Joe merges the release PR,
Claude asks him once, after any console steps on the card are done: "Ship
<App> <version> (build N)?". Until he says "ship it",
Claude makes no upload and no App Store Connect write for that release.
Then, without further questions:

1. Makes a fresh, detached worktree of the release PR's merge commit, never
   Joe's folder: `git fetch`, then
   `git worktree add --detach ~/Desktop/Apps/<App>-claude/ship-<version> <merge commit>`.
2. Runs the ship there, through the app's wrapper: `bin/ship.sh <repo>
   --prepare`. It checks HEAD is the release PR's merge commit on
   `origin/main` and the build number is above every build App Store
   Connect holds, runs the tests (and, for an app that has them, its extra
   preflight checks, such as the QA pre-pass, again on that commit), builds
   once, uploads, waits until the build is `VALID`, pushes the tag, then
   creates the version, sets What's New, attaches the build, and sets What
   to Test from the merged Ship Card. Every one of those steps has run live
   and passed (`docs/asc.md` has the table; a Swift app, 2026-12-18; a
   Godot app's build has not gone through a real ship yet), each by itself:
   `bin/ship.sh <repo>` with no `--prepare` (the upload, verify, and tag),
   then `bin/ship.sh <repo> --prepare-only --step <step>` for
   `create-version`, `whats-new`, `attach-build`, and `what-to-test`, in
   that order. **`--prepare` as one run has not been made yet: the first
   time, Claude reads the whole output before telling Joe anything is
   done**, and after a failure finishes with `--prepare-only --step`. A
   step `docs/asc.md` still marks "not yet" is run by itself the same way,
   and recorded there after its first live success (a toolkit PR).
3. Confirms to Joe what is uploaded and filled in: version, build, commit,
   tag, What's New and What to Test set, build attached, with the direct
   link to the version page that the run printed, and the QA pre-pass
   result for that commit where the app has one. It tells Joe the build is
   ready for his tester group: Claude does not assume it reaches his
   TestFlight by itself. The same goes on the Notion Releases row (build
   number, commit), and the worktree is removed.

**QA, Submit, and the Notion row.** When Joe reports QA, Claude sets each
card to Passed or Failed in Notion, and puts the QA result on the Releases
row. **A QA failure**: the fix goes through "Every change" and merges; then
Claude opens a new, small release PR for the same version that bumps the
build, with the Ship Card carried over (updated where the fix changes it,
since its ship reads this PR's card); Joe merges it
and says "ship it" again. Its ship moves the tag to the new merge commit.
When Joe says he submitted, Claude sets the Notion Releases row to
`In Review` with the build number and the commit. When App Store Connect
shows the version live (`bin/ship-status.sh`, or `asc.py versions`),
Claude sets the row to `Published`. `bin/ship-status.sh` cannot read
Notion: it prints a `CHECK` reminder for each live version, and Claude
checks that version's Releases row in Notion itself.

**Tags and build numbers.**

- **Tag**: lightweight `v<version>`, where `<version>` is the app's own
  version string (`v2.1.0`, `v1.22`), on the shipped commit. `bin/ship.sh`
  pushes it at upload, once the build is `VALID`. It moves only when the
  same version is shipped again (a rebuild after a QA failure), to the new
  commit; no other tag is ever moved, and there are no extra build tags.
  Claude never makes or moves a tag by hand, except where the two Xcode
  Cloud paths below say so.
- **Build number**: lives in the repo (the `.xcconfig` named by
  `ship.xcode.versionFile`, or the Godot iOS preset's
  `application/version`), and is bumped by the app's bump script
  (`scripts/bump_build.sh`) in the release PR, before it merges, so the
  merge commit carries it. It must be above every build App Store Connect
  holds for the app: `bin/ship.sh` stops at preflight otherwise, and
  nothing is ever reused or lowered.

**When a ship stops.** The run's last line says which stage failed and,
where there is one, the exact command to run next. The first three rows
run from the same ship worktree and repeat nothing already done:

| What happened | What Claude runs |
| --- | --- |
| The build went up, but verify timed out or the upload tool reported an error | `bin/ship.sh <repo> --verify-only`: needs the upload marker of that commit; never builds or uploads; then tags |
| A prepare write failed (the upload, verify, and tag are kept) | `bin/ship.sh <repo> --prepare-only` (or the `--step` the failure line names), once the cause is fixed |
| The Ship Card was edited after the merge | Checks the card is still what Joe approved (asks him if anything changed), then adds `--accept-card-edit` |
| Anything before the upload, a passing glitch (a network error, the lock held by another ship, a timeout) | Runs the same command again once the glitch has passed |
| Anything before the upload, a real defect (a check, the tests, the build) | Fixes it through "Every change", then a new release PR, which Joe merges, and he says "ship it" again |
| Signing or the build fails before the upload in a way that cannot be fixed on the Mac, and the release cannot wait | "The Xcode Cloud fallback" below (a Swift app only) |

**Engines.** The flow is the same; only these differ (`docs/ship.md` has
the rest):

| | Godot games | Native Swift apps |
| --- | --- | --- |
| Wrapper | `scripts/archive_ios.sh` | `scripts/ship.sh` |
| Version | `project.godot`, `application/config/version` | `ship.xcode.versionFile` (`MARKETING_VERSION`) |
| Build number | iOS preset, `application/version` | the same file (`CURRENT_PROJECT_VERSION`) |
| Extra checks | Game Center and purchase plugin, the pack's contents | every shipped target; `ship.xcode.preflight` (QA pre-pass, CloudKit schema check) |
| If the Mac cannot build | The release waits: there is no Xcode Cloud workflow for a Godot project | "The Xcode Cloud fallback" below |

**The Xcode Cloud fallback** (a Swift app on `ship.sh` whose ship cannot
build or sign on the Mac). Only when `bin/ship.sh` cannot build or sign on
the Mac (the archive or export refused at signing, the Mac unavailable) and
the release cannot wait for a fix; Claude says which, and Joe agrees.
Everything before the build still applies: the merged Ship Card, the
`release-checker` report, the crash step.

1. Claude reads App Store Connect's highest build for the app
   (`asc.py builds <app>`) and gives Joe a number above it: the build
   number the release PR set, or that highest plus one if it is higher, so
   the fallback build carries the release's own number where it can.
2. Joe checks Xcode Cloud → **Usage** has hours left (one pool of 25 for
   every app), then sets **Next Build Number** above it: App Store Connect →
   Apps → the app → **Xcode Cloud** tab → **Settings** → **Build Number**
   tab → **Edit** next to **Next Build Number** → the number Claude gave →
   **Save**. Xcode Cloud numbers its builds from its own counter and never
   reads the repo, so without this it may offer a number App Store Connect
   already holds.
3. Release Flow archives `main` as it is when started. If anything has
   merged since the release PR, the build will not match; Claude says so
   first, and the release needs a fresh cut. Otherwise Claude stops its own
   PRs from merging (`gh pr merge <N> --disable-auto`) and Joe clicks
   **Start Build** on Release Flow, then gives Claude the build number and
   the commit from the Slack post.
4. Claude runs `bin/release-build-check.sh <repo> <commit>`: the build
   must be the release PR's merge commit. A mismatch means no QA on that
   build. Claude re-queues its PRs' merges once the commit is confirmed.
5. **The tag, by hand, first: the documented exception.** `bin/ship.sh
   --verify-only` cannot tag this build: it needs the upload marker that
   only ship.sh's own upload writes. Once the commit is confirmed and App
   Store Connect lists the build as `VALID`, Claude pushes
   `git push origin <merge commit>:refs/tags/v<version>` (lightweight). If
   `v<version>` exists on another commit, this is a re-ship of the same
   version and the push is `+<merge commit>:refs/tags/v<version>`, the one
   forced push allowed, for that tag only.
6. **Then App Store Connect, by Claude** when the fallback build carries
   the repo's build number: from a ship worktree at the merge commit,
   Claude runs `bin/ship.sh <repo> --prepare-only`. It needs no upload
   marker; it needs HEAD to be the release PR's merge commit on
   `origin/main`, App Store Connect to list the repo's build number as
   `VALID`, and `v<version>` on HEAD at origin (step 5). Until `docs/asc.md`
   records a step as run live, it goes one `--step` at a time, as in "ship
   it" above. **Only when the fallback build's number differs from the
   repo's** (`--prepare-only` would attach and describe the repo's number,
   not this build) does Joe fill it in by hand: new version → Add Build →
   paste What's New, and What to Test on the build, from the merged Ship
   Card. Claude puts on the Notion Releases row, and in its confirmation
   message, that the build is a Release Flow fallback build, with its
   number and commit.
7. QA and Submit as above (Joe's tester group included).
8. **Back in line afterwards**: if the fallback build's number is not the
   one the release PR set, the repo's build number is now below App Store
   Connect's highest. The next release PR's bump then sets it past the
   fallback build (`scripts/bump_build.sh <that build + 1>`) instead of
   the plain +1. If it is forgotten, `bin/ship.sh` stops at preflight
   ("not higher") before anything is built, and `bin/ship-status.sh` flags
   it.

**Never exercised** (2026-12-16): this fallback as a whole. Setting Next
Build Number, a Release Flow build after any local upload, the hand tag in
step 5, `--prepare-only` on a build ship.sh did not upload, and the bump in
step 8 have never run. What has run: Release Flow builds and `bin/release-build-check.sh` on
them, for every Swift release up to the move to `ship.sh`. Whether Xcode
Cloud's counter moves by itself after a local upload is not documented by
Apple, so step 2 assumes it does not.

### Xcode Cloud Release Flow (until the app moves to ship.sh)

For an app with no `ship` section (today: Wockett). Its build number comes
from Xcode Cloud's counter, not the repo. Joe's steps 1 and 2 and Claude's
steps up to the release PR are the same, except that there is no
`--rehearse` and no `Rehearsal` part on the Ship Card, and the release PR
bumps only the version. Then, in place of "ship it":

1. Joe does the console steps, if the Ship Card lists any.
2. First, App Store Connect → Xcode Cloud → **Usage**: look at the hours
   left this period. Every app shares one pool of 25, and it ran out around
   2026-10-10. If it is nearly empty, or Start Build is refused, tell Claude
   and follow "Release Flow unavailable" below. Otherwise App Store Connect →
   Apps → the app → Xcode Cloud → Release Flow → **Start
   Build**, right after the release PR merges: Release Flow archives whatever
   `main` is at that moment, and routine PRs merge themselves. Waits for the
   app's Slack release channel and gives Claude the build number **and the
   commit named in the post**. Never predict the number: Xcode Cloud uses one
   counter across all workflows, and every PR's `CI Tests` run consumes one.
   Claude then runs `bin/release-build-check.sh <repo> <commit>`: the build
   must be the release PR's merge commit, or it carries changes the Ship Card
   never listed. A mismatch means no QA on that build; Claude lists the extra
   commits and the next step is a fresh build or a fresh cut.
   Once the commit is confirmed, Claude runs the QA pre-pass again on that
   merge commit, for an app that has one, and puts the result on the
   Notion Releases row and in its message to Joe, beside the branch's
   result on the Ship Card (the merged description is never edited): that
   commit is what the build was made from.
3. QA on a device, as Joe's step 4 above. Claude sets each card to Passed
   or Failed in Notion, and puts the build number, the checked commit and
   the QA result on the Releases row. A failure
   goes back through "Every change", then step 2 again.
4. Joe reviews the Help Content **Needs your call** view in Notion and sets
   each row Approved, Keep as is or Draft an update (`HELP.md`). Then App
   Store Connect → Distribution → new version → Add Build → pastes What's
   New → Add for Review → Submit. Tells Claude "submitted build N".

After step 4, Claude tags the build's commit `v<version>` (lightweight) and
pushes the tag, sets the Notion Releases row to `In Review` with the build
number and the commit the check confirmed, and to `Published` when App
Store Connect shows the version live.

**Release Flow unavailable** (Xcode Cloud down, or its hours used up): only
the build in step 2 changes. Claude makes a fresh worktree of the release
PR's merge commit
(`git worktree add --detach ~/Desktop/Apps/<App>-claude/release-<version> <merge commit>`)
and Joe archives that folder in Xcode (Product → Archive → Distribute App),
never his own folder if it can be avoided: it builds whatever is on disk
there, which is how Wockett build 84 shipped without a merged fix. The app's
`CLAUDE.md` says how a manual archive gets its build number. Everything else
still applies: the Ship Card, the `release-checker` report, the crash step,
and `bin/release-build-check.sh <repo> <commit archived> --merge-commit <merge
commit>`, with the merge commit passed explicitly, since no Slack post names
one. Joe states which commit he archived, and the Notion Releases row records
that the build is a manual archive (not Release Flow) and from which commit. PlowR 1.7.0 went out this way on 2026-10-11 with none of
those, and the record had to be rebuilt afterwards.

## Token budget

Claude's usage has a 5-hour and a weekly limit. One night of parallel
branch builds on 2026-10-20 used an outsized share of it, most of it in
subagents that each re-read a context of several hundred thousand tokens on
every call, all on the most expensive model. These rules keep that down;
they apply to every app.

1. **Builders run on Opus; otherwise the best model for the task.** A
   subagent that implements a branch from its spec runs on Opus (Joe,
   2026-11-10: "better and more efficient"; pass `model: opus` on a build
   subagent). Mechanical checks may stay on Sonnet: `test-auditor` and
   `release-checker` are set that way in `agents/`. Anything else gets the
   model that suits its complexity and consequence. The `critic` stays on a
   strong model and independent of the builder. Escalate to a stronger model,
   or a fresh agent, when a build fails twice on the same problem, or review
   findings show it is not converging, handing over the spec, the commit, the
   evidence and what was tried, rather than letting it loop.
2. **Small, finishing builds.** One build subagent gets one slice, not a
   whole milestone: it commits, pushes and stops. Past about 300K tokens of
   context, or 150 tool calls with no push, end it and start a fresh agent
   with a short handoff note.
3. **Claude restarts the orchestrating session itself.** After a milestone
   merges, or at about 250K context, Claude writes a handoff note (state,
   open PRs, next step) and carries on in a fresh session, without asking
   Joe (his decision, 2026-12-09). Evidence: in the 2026-12-09 usage review,
   about 63% of 14 days' spend came from calls above 300K context.
4. **The critic runs once per stable build** (see "Major changes"), not on
   every push. It stays on Opus, the strong model of rule 1: it is the only reviewer, so this rule cuts
   how often it runs, not how well.
5. **Few parallel builds.** Separate worktrees are still how independent
   slices run side by side, but start the fewest that keep Joe unblocked,
   and stagger a batch when the 5-hour window is above about 60%
   (`get_usage` shows it).
6. **No long waits in a big context.** Every check on a background job
   resends the agent's whole context, and a gap of more than a few minutes
   between calls expires the cache, so the next call rebuilds all of it at
   full price. An agent past about 150K tokens of context must not wait on
   a job that runs longer than about 10 minutes (balance sweeps, full test
   suites, long exports). It commits what it has, writes the exact command
   and where its output lands into its handoff note, and stops. A fresh
   agent, or a Cloud session for read-only runs, picks up the result. A
   short wait uses one `Monitor` with a long timeout, never a sleep or
   `until` loop re-run every few minutes. Builders keep rule 2's limits
   while waiting: waiting is not an exception to them.
7. **Report the cost.** A build or critic subagent's final summary includes
   its call count and whether it hit a limit above, so the next brief is
   sized from real numbers.

## Ready queue

Each app keeps an ordered list of slices that are specified and ready to
build, in the private specs repo at `specs/<App>/QUEUE.md`. One line per
slice: the spec's path, its size (S, M or L), and anything it waits on. An
idle window takes the top item that waits on nothing, and removes its line
when the PR opens. One builder at a time unless Joe says otherwise. Why: on
2026-12-09 Joe said his bigger problem was plan capacity going unused, and a
session with nothing specified has nothing it can safely start.

## Git rules

- Claude commits, pushes branches, merges its own PRs (queued auto-merge) and
  pushes release tags. It never pushes to `main`, never force-pushes, never
  merges past a failing or missing check, and never merges the release PR or
  a help PR (see "Who merges").
- **Joe's folder** (`~/Desktop/Apps/<App>`) is his. Git there is read-only,
  with `--no-optional-locks`: no `switch`, `checkout`, `merge`, `pull` or
  `commit`. If it needs updating before an emergency archive, give Joe the
  command. Cost: a fast-forward that landed 14 s into a manual archive shipped
  a build without a merged fix (Wockett build 84).
- **A session started in Joe's folder still gets the current rules.** That
  folder is often behind `main`, and its `CLAUDE.md` with it. The toolkit's
  SessionStart hook (`bin/session-start.sh`, installed once by
  `bin/install-hooks.sh`) prints a STALE CHECKOUT banner with the current
  `CLAUDE.md` from `origin/main` when that happens, and a TOOLKIT BEHIND
  line when `~/.claude/toolkit` needs a fast-forward. If the banner is in
  the session's context, follow the printed file, not the one on disk.
- **The toolkit is pulled only after Joe sees what's coming.** Its scripts
  run on Joe's Mac in every session, so the TOOLKIT BEHIND line lists the
  incoming commits and files. Claude shows Joe that list and fast-forwards
  `~/.claude/toolkit` only after he says yes.
- Every branch is pushed. A repo with no remote has no copy when a disk or a
  sync goes wrong (the 2026-09-26 iCloud move cost one project its history).
- In multi-step shell, `set -euo pipefail`. A failing guard does not stop a
  `&&` chain on the next line.

**Private repos.** A repo may be public or private; the rules above assume a
public one, and a private one differs as follows. On GitHub's free plan a
private repo can have no ruleset or branch protection (the API answers 403)
and no auto-merge, so nothing on GitHub enforces the gate and the steps
above that rely on it do not apply.
The gate is then a rule: a branch merges only after `scripts/test.sh`
passes locally and its Linux checks are green, and the app's `CLAUDE.md`
says who merges. Never add a macOS job to a private repo casually: GitHub
bills macOS minutes there at 10x, which adds up fast at a live app's CI
load.

## Verifying claims

A cheap check is almost always available. Before stating a finding, ask what
would make it false and whether that can be checked in under two minutes.

| How it is known | Worth |
| --- | --- |
| Read the source | A hypothesis. Say so. |
| Inspected the built artifact | Real, for anything about what ships |
| Ran it | Real, for behaviour |
| Broke it on purpose and watched it fail | The only proof a guard guards anything |

**An assertion that cannot fail is worse than none**, because it is counted as
coverage. Before claiming a test or a script guards something, break the
thing on purpose and watch it go red.

## Working with Joe

- Give the reasoning alongside the instruction; he is learning the system.
- Anything Joe has to do is written as numbered steps: where to click, what
  to type, what he should see, and what to do if he doesn't. If a risk can be
  removed on Claude's side instead, remove it rather than handing Joe a rule.
- Terminal commands as one complete copy-paste block, with a plain-English
  note on what it does.
- When Joe asks for something (a command, a link, a file), put the thing
  itself in the reply, even if it was given earlier, and repeat it in the
  turn's final message: text between tool calls in a long turn gets missed.
- Anything for Joe's clipboard goes through `LC_ALL=en_US.UTF-8 pbcopy`
  (and `pbpaste`). Claude's shell has no `LANG`, so plain `pbcopy` garbled
  "·" into "¬∑", and the pasted text landed in a real database.
- Delete build copies (scratch DerivedData, archives, mutant copies, result
  bundles) as soon as their check is done, and check
  `df -h /System/Volumes/Data` before a batch of builds: they once filled
  Joe's disk and broke his iPhone build. Never clear the shared DerivedData or
  another session's files without asking.
