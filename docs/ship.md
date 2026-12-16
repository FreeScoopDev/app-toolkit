# `bin/ship.sh`: one ship command for every app

Takes the release PR's merge commit to a processed TestFlight build and a
`v<version>` tag, in one run, with no step by hand. Claude runs it after Joe
says "ship it". It never submits for review: that stays Joe's click.

**Status: slice 1, Godot backend only.** The Swift backend (PlowR, Wockett)
is slice 3; until then those apps ship through Release Flow as PROCESS.md
says. No live run yet: the first real run is a `--rehearse` of a game on its `main`.

## How to run

From a clean worktree of the app at the release PR's merge commit (never
Joe's own folder: the run fetches and pushes a tag):

```bash
~/.claude/toolkit/bin/ship.sh <repo>                         # build, upload, verify, tag
~/.claude/toolkit/bin/ship.sh <repo> --no-upload             # build only; keeps the .ipa
~/.claude/toolkit/bin/ship.sh <repo> --upload-only <folder>  # upload what --no-upload kept
~/.claude/toolkit/bin/ship.sh <repo> --verify-only           # finish a build already uploaded
~/.claude/toolkit/bin/ship.sh <repo> --rehearse              # dry run on any clean commit; keeps nothing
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
| preflight | Checks the repo and App Store Connect before anything is built | the tree has uncommitted or untracked files; HEAD is not on `origin/main`; HEAD is not the release PR's merge commit (`bin/release-build-check.sh`, which looks the PR up with `gh`); the version or build is missing, or differs between the source files; `changelog.d/` (when the repo has one) holds anything but `README.md`; the build number is not higher than the highest build `asc.py builds` lists for the bundle id (`--verify-only`: the build number is not listed exactly once, or there is no upload marker for this app, bundle id, version, build, and commit); `asc.py` cannot list builds; the upload credentials or `altool` are missing (not checked with `--no-upload` or `--rehearse`). `--rehearse` skips the `origin/main`, merge-commit, `changelog.d/`, and App Store Connect checks and runs the rest. Godot: the preset's bundle id or team differs from `app.json`; its `min_ios_version` is below `minIOS`; the shop file cannot be read. `--upload-only`: the kept `.ipa` changed, or was built from another commit, version, build, or bundle id |
| tests | Copies the commit to a scratch folder (`git clone --shared`, nothing written to the repo) and runs `ship.testCommand` there; then resets any tracked file the tests touched and deletes every file they wrote, ignored ones too (`git clean -ffdx`) | the tests fail |
| build | The engine's backend makes an `.xcarchive` from the scratch copy (Godot below) | any backend check |
| export | `xcodebuild -exportArchive`, method `app-store-connect`, destination `export` (nothing leaves the Mac), automatic signing with `ship.teamId`. Distribution signing is cloud-managed: the export signs in with the App Store Connect key when one is configured, taking a separate signing key from `~/.config/asc/signing.json` (or `ASC_SIGNING_CONFIG`; same shape as `config.json`) when that file exists, else the everyday key; a key that is configured but cannot be loaded stops the export; if Apple refuses the key (cloud signing needs an Admin key) it tries again with the Xcode account from Xcode's Accounts settings; reads the `.ipa`'s own `Info.plist` | the export fails; it makes no `.ipa` or more than one; the `.ipa`'s bundle id, version, or build is not the source's |
| upload | Checks the `.ipa`'s sha256 against `ship.json`, writes the upload marker, then `xcrun altool --upload-package <ipa> --api-key … --api-issuer … --p8-file-path … --output-format json` | altool fails |
| verify | Polls `asc.py builds` every 60 s until the build shows `VALID` | the build shows `INVALID` or `FAILED`; or it is not `VALID` after `ship.verifyTimeoutMinutes` (default 60), with the last state seen, the commit, and the `--verify-only` command |
| tag | Pushes a lightweight `v<version>` tag on the shipped commit, updates the local copy, and deletes the upload marker | the push fails |
| report | One line: app, version, build, commit, `.ipa` size, and what was done (`REHEARSAL` for `--rehearse`, which skips upload, verify, and tag) | |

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
`[redacted]`. Whether the App Manager key may upload builds is still open
(the spec's open items); if altool refuses it, Joe makes a key with the role
Apple's message names.

## The Godot backend (`lib/ship-godot.sh`)

In the scratch copy, never in the repo:

1. Runs `ship.godot.prepare` (e.g. the pinned Game Center plugin installer).
2. If `ship.godot.iap` is set and its shop file says `"enabled": true`, runs
   `iap.build` (every failure is fatal) and adds `iap.presetOptions` to the
   preset. With the shop off, the build has no purchase plugin at all.
3. Adds `ship.godot.editorPlugins` to `project.godot`'s enabled list, then
   reads both files back.
4. `godot --headless --import`, then `--export-release <preset>`, which
   writes the Xcode project.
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
   `addons/gut/GutScene` always, plus the app's own).
6. `xcodebuild archive`, Release, generic iOS device, automatic signing with
   `ship.teamId`, `-allowProvisioningUpdates` (the Xcode account signs; the
   API key only uploads).

The version is `application/config/version` in `project.godot`; the build is
the preset's `application/version`, a whole number; the preset's
`application/short_version` must be empty or equal to the version. `GODOT`
names the Godot binary (default `godot`).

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
  "godot": {
    "preset": "iOS",
    "exportName": "ExampleGame",
    "minIOS": "15.0",
    "prepare": [["scripts/fetch_plugin.sh"]],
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
| `engine` | yes | `godot` (`xcode` arrives with slice 3) |
| `teamId` | yes | The 10-character Apple team that signs; must match the Godot preset's `application/app_store_team_id` |
| `bundleId` | yes | The app's bundle id: the preset's, the `.ipa`'s, and the one `asc.py builds` is asked about |
| `testCommand` | yes | The app's fast test suite, as a command list, run from the repo root of the scratch copy |
| `verifyTimeoutMinutes` | no, 60 | How long verify waits for `VALID` (1 to 240) |
| `godot.preset` | no, `scheme` | The export preset's name |
| `godot.exportName` | no, `app` | The name Godot gives the Xcode project, scheme, and `.pck` |
| `godot.minIOS` | no, `15.0` | The lowest `min_ios_version` allowed, and the deployment target a purchase build must have |
| `godot.prepare` | no | Commands run before the export (install pinned plugins) |
| `godot.editorPlugins` | no | Editor plugins enabled for the export only (Game Center's export plugin links GameKit) |
| `godot.requiredInProject` | yes, may be `[]` | Strings the exported `project.pbxproj` must contain |
| `godot.packForbidden` | no | File names that must not be in the `.pck`, added to GUT's own |
| `godot.iap` | no | In-app purchases; leave out for an app with none. `shopFile` (JSON with `"enabled"`), `build` (commands, run only with the shop on), `presetOptions` (`key=value` lines added to the preset), `requiredInProject` (linked when on), `marker` (must be absent when off) |

`lib/app_config.py` accepts the `ship` key; `lib/ship.py config` checks it and
refuses an unknown key, since a typo would otherwise switch a check off.

## What each app keeps

A thin `scripts/archive_ios.sh` that calls `bin/ship.sh` with its own root,
and the `ship` section. The per-app checks and steps the old scripts made are
now `app.json` values, so the apps cannot drift apart again.

## Self-test

`tests/test_ship.sh` (run by `tests/selftest.sh`) runs the whole script on
Linux with fake `godot`, `xcodebuild`, `xcrun`, `gh`, and `asc.py` on `PATH`,
fake credentials, and a temp git repo with a bare origin. Each check above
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
flag beside it; the privacy check runs on a real Godot 4.7 export's manifest
(`tests/fixtures/`) and on copies missing each required reason; the tag, lock, and cleanup cases run for
real against the temp repo; and no run may print a credential value. On macOS it runs `bin/ship.sh`
with `/bin/bash`, so the smallest-config case (empty `requiredInProject`, no
`editorPlugins` or `presetOptions`) proves the bash 3.2 expansions; on CI's
bash 5 a copy of the toolkit whose backend exits 0 mid-build proves the
early-exit check.
