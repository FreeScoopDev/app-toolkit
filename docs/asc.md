# `bin/asc.py`: App Store Connect from the command line

A client for the App Store Connect API, so Claude can do the release steps
Joe does by hand: read builds and versions, paste What's New, attach the
build, set TestFlight's What to Test, start Release Flow, submit, and enter
Game Center items.

**Status: the read-only commands work; no write has run yet.** On 2026-12-09
`apps`, `versions`, `builds`, `whats-new` and `testflight-feedback` ran
against Apple with an App Manager team key. Every write was checked against
Apple's API documentation and the tests check the requests it builds, but the
first live run of each write is still a test. Use `--dry-run` first.

Which writes have run live (update this list after each first live run):

| Write | Run live | Called by `bin/ship.sh --prepare` |
| --- | --- | --- |
| `create-version` | not yet | yes (`--step create-version`) |
| `set-whats-new` | not yet | yes (`--step whats-new`) |
| `attach-build` | not yet | yes (`--step attach-build`) |
| `set-what-to-test` | not yet | yes (`--step what-to-test`) |
| `set-promo-text` | not yet | no |
| `start-build` | not yet | no |
| `submit` | not yet | never: submitting is Joe's click |
| `achievements`, `leaderboards` | not yet | no |

The read `what-to-test` came later than the 2026-12-09 run and has not run
live either.

Each write's first live run is made on a real release, one at a time, with
its output read before the next: `bin/ship.sh <repo> --prepare-only --step
<step>` (`docs/ship.md`).

## One-time setup (Joe)

The key must be a **team key** with the **App Manager** role. Only the
Account Holder or an Admin can create one.

1. Open <https://appstoreconnect.apple.com> → **Users and Access**.
2. Click the **Integrations** tab, then **App Store Connect API** in the
   sidebar, then **Team Keys**.
3. Click **+** (Generate API Key). Name: `asc-cli`. Access: **App Manager**.
   Click **Generate**.
4. In the row that appears, click **Download API Key**. You get
   `AuthKey_<KEY ID>.p8`. Apple lets you download it **once**; if it is lost,
   revoke the key and make a new one.
5. Note the **Key ID** in that row and the **Issuer ID** at the top of the
   page.
6. In Terminal, move the file and write the config. This puts both in
   `~/.config/asc/`, readable only by you. Replace `KEYID` (four
   places) and `ISSUERID` (one) first:

   ```bash
   mkdir -p ~/.config/asc && chmod 700 ~/.config/asc && mv ~/Downloads/AuthKey_KEYID.p8 ~/.config/asc/ && chmod 600 ~/.config/asc/AuthKey_KEYID.p8 && printf '{\n  "key_id": "KEYID",\n  "issuer_id": "ISSUERID",\n  "key_path": "~/.config/asc/AuthKey_KEYID.p8"\n}\n' > ~/.config/asc/config.json && chmod 600 ~/.config/asc/config.json
   ```

7. Check it: `~/.claude/toolkit/bin/asc.py apps` should list the apps. If it
   says HTTP 401, the Key ID, Issuer ID or file is wrong.

The script reads the three values from `~/.config/asc/config.json`, or from
the environment variables `ASC_KEY_ID`, `ASC_ISSUER_ID` and `ASC_KEY_PATH`
(`ASC_CONFIG` names a different config file). It refuses a config or key file
that sits inside a git repository, and never prints any of them. None of
these values belongs in a repo, a spec, a PR or a chat message.

The older reports-only key stays as it is. It cannot do these writes, and
nobody should try it against them.

## Commands

`<app>` is a bundle id, an Apple ID (digits) or the exact app name.

| Command | What it does |
| --- | --- |
| `apps` | Lists the apps the key can see |
| `versions <app>` | Versions and their states |
| `builds <app> [--limit N]` | Build number, processing state, upload date, and the commit Xcode Cloud built it from |
| `testflight-feedback <app> [--limit N]` | Recent screenshot and crash feedback (testers' email addresses are not printed) |
| `whats-new <app> <version> [--locale L]` | Current What's New and promotional text |
| `what-to-test <app> --build N [--version V]` | A build's TestFlight What to Test, for each locale |
| `create-version <app> <version> [--release-type T]` | Creates the version |
| `set-whats-new <app> <version> --file F [--locale L]` | Sets What's New from a text file |
| `set-promo-text <app> <version> --file F [--locale L]` | Sets promotional text from a text file |
| `attach-build <app> <version> --build N` | Attaches build N (must be processed, not expired) |
| `set-what-to-test <app> --build N [--version V] [--locale L] (--text T \| --file F)` | Sets build N's TestFlight What to Test, exactly as given (below) |
| `start-build <app> <workflow> [--branch main]` | Starts an Xcode Cloud build on the named workflow |
| `submit <app> <version> --build N` | Adds the version for review and submits it; refuses unless build N is the one attached |
| `achievements <app> --file F` | Creates or updates Game Center achievements from JSON |
| `leaderboards <app> --file F` | Creates or updates Game Center leaderboards from JSON |

Rules every command follows:

- `--dry-run` sends nothing and needs no credentials. It prints each request
  it would send; `{app-id}` and the like stand for values an earlier answer
  would supply.
- A write prints what it will change and stops (exit 3). Run it again with
  `--yes` to make the change.
- Exit codes: 0 done, 1 Apple refused or the state is not what the command
  needs, 2 bad arguments or configuration, 3 stopped for `--yes`.

### Game Center files

Items are matched on `vendorIdentifier` (the full ID, which can never be
changed). One that is missing is created; one that exists gets only its
changed attributes and text.

```json
[
  {
    "vendorIdentifier": "com.example.game.first_win",
    "referenceName": "First Win",
    "points": 10,
    "showBeforeEarned": true,
    "repeatable": false,
    "localizations": {
      "en-US": {
        "name": "First Win",
        "beforeEarnedDescription": "Win a battle.",
        "afterEarnedDescription": "You won a battle."
      }
    }
  }
]
```

A leaderboard has `vendorIdentifier`, `referenceName`, `defaultFormatter`
(`INTEGER`, `ELAPSED_TIME_SECOND`, ...), `scoreSortType` (`ASC` or `DESC`),
`submissionType` (`BEST_SCORE` or `MOST_RECENT_SCORE`), optionally
`scoreRangeStart`, `scoreRangeEnd`, `recurrenceStartDate`,
`recurrenceDuration`, `recurrenceRule` and `visibility`, and `localizations`
with `name` and optionally `description`, `formatterOverride`,
`formatterSuffix` and `formatterSuffixSingular`. An unknown key is refused,
so a typo cannot become a half-made item.

### TestFlight What to Test

`set-what-to-test` sets the "What to Test" text testers see for one build.
Apple's resource is `BetaBuildLocalization` (type `betaBuildLocalizations`,
attributes `locale` and `whatsNew`, which is the What to Test text). The
command reads `GET /v1/builds/{id}/betaBuildLocalizations`, then either
changes the locale's text with `PATCH /v1/betaBuildLocalizations/{id}`
(attribute `whatsNew`) or, when the build has no localization for that
locale, adds one with `POST /v1/betaBuildLocalizations` (attributes `locale`
and `whatsNew`, relationship `build`). These shapes were checked against
Apple's API documentation pages on 2026-12-16.

- The build is found by number (`--build`), narrowed by `--version` when
  given. No build with that number, or more than one (then `--version` is
  needed), is refused before any write.
- The locale: `--locale`, or the build's only localization. With several
  and no `--locale`, or none yet and no `--locale`, it is refused (exit 2).
- The text comes from `--text` or `--file` and is sent byte for byte: no
  trimming, newlines and `\r\n` kept, quotes and emoji as written. A text
  that starts with a dash goes in a file or as `--text=-...`. Empty text
  (or only white space) is refused.
- Text that already matches exactly is "already matches", with no write.
- **No length limit is checked here, on purpose.** Neither Apple's API
  documentation nor App Store Connect Help states one for this field (Help's
  4000 is for the App Store's What's New), and this script does not invent
  limits. If Apple refuses the text, the command fails (exit 1) with
  Apple's own error, scrubbed of credentials like every other error, and
  nothing else was changed: it is one request.

## What it does not do, and why

- **Xcode Cloud hours left.** Apple's API has no usage endpoint. The Usage
  page in App Store Connect is still the only place to see it.
- **Game Center images.** An achievement needs an image before it can go
  live; uploading one is a separate multi-step upload that is not built.
- **Putting Game Center items live.** Apple deprecated the v1 "release"
  endpoints and its documentation does not say what replaces them for the v2
  items this script creates. Joe submits new items in App Store Connect.
- **Any change to a Game Center item that is already live.** New text needs
  a new version of the item, a flow the documentation does not show end to
  end, so the command sends nothing for that item, says "Skipped" with what
  it did not change, and exits 1.
- **Apps in a Game Center group.** Refused; the items belong to the group.

Unproven until a first live run, because Apple's documentation leaves them
open: the inline `${new-version}` id used when creating a Game Center item
(the schema requires a version to be created with the item and shows no
example); whether an App Manager team key may start an Xcode Cloud build and
read TestFlight feedback (Apple's role table covers the website, not the
API); whether promotional text can be changed through the API on a live
version (the website allows it); and whether a newly processed build already
has a What to Test localization (if it has none, `set-what-to-test` needs
`--locale`, which `bin/ship.sh` passes from `ship.locale`).

## How "Shipping a version" would change

Not yet: `PROCESS.md` is unchanged until each command below has worked once
on a real release.

**Step 3 (the build).** Today Joe opens the Usage page, clicks Start Build,
waits for Slack and reads Claude the build number and commit. With the
script:

1. Joe still glances at Xcode Cloud → Usage (no API for it), or Claude just
   starts the build and reports a refusal.
2. Claude runs `asc.py start-build <app> "Release Flow" --yes` right after
   the release PR merges.
3. Claude runs `asc.py builds <app>` until the build shows `VALID`, reads the
   build number and commit from it, and runs `bin/release-build-check.sh`
   with that commit. Joe no longer relays either value.

**Step 5 (submit).** Today Joe creates the version, adds the build, pastes
What's New and submits. With the script, after Joe says QA passed and the
help rows are decided:

1. Claude runs `create-version`, `set-whats-new` (from the Ship Card's What's
   New), `attach-build --build N`, and `set-what-to-test --build N` (from the
   Ship Card's What to Test), each shown first without `--yes`.
2. Joe says "submit build N". Submitting is his decision to ship, the same as
   merging the release PR.
3. Claude runs `asc.py submit <app> <version> --build N --yes`. It refuses if
   the attached build is not N.

Step 4 (QA on a device) does not change.
