# `bin/asc.py`: App Store Connect from the command line

A client for the App Store Connect API, so Claude can do the release steps
Joe does by hand: read builds and versions, paste What's New, attach the
build, set TestFlight's What to Test, start Release Flow, submit, and enter
Game Center items.

**Status: the read-only commands work, and so do the upload and the four
writes a release uses.** On 2026-12-09 `apps`, `versions`, `builds`,
`whats-new`, and `testflight-feedback` ran against Apple with an App Manager
team key. On 2026-12-18 the first real release through `bin/ship.sh` (a Swift
app) ran every step live, one at a time, each result read before the next,
and each passed: the upload, verify, and tag, then `create-version`,
`set-whats-new`, `attach-build`, and `set-what-to-test`. The writes in the
table below still marked "not yet" were checked against Apple's API
documentation and the tests check the requests they build, but the first
live run of each is still a test. Use `--dry-run` first.

Which writes have run live (update this list after each first live run):

| Write | Run live | Called by `bin/ship.sh --prepare` |
| --- | --- | --- |
| `create-version` | 2026-12-18, as `--prepare-only --step create-version` | yes (`--step create-version`) |
| `set-whats-new` | 2026-12-18, as `--prepare-only --step whats-new` | yes (`--step whats-new`) |
| `attach-build` | 2026-12-18, as `--prepare-only --step attach-build` | yes (`--step attach-build`) |
| `set-what-to-test` | 2026-12-18, as `--prepare-only --step what-to-test` | yes (`--step what-to-test`) |
| the upload (`bin/ship.sh`'s upload stage, `xcrun altool` with this key; not an `asc.py` command) | 2026-12-18, as `bin/ship.sh` with no `--prepare`: uploaded, verified `VALID`, tagged | no: it comes before the prepare stage |
| `set-promo-text` | not yet | no |
| `start-build` | not yet | no |
| `submit` | not yet | never: submitting is Joe's click |
| `achievements`, `leaderboards` | not yet (the plan, which only reads, ran live 2026-12-17) | no |

The read `what-to-test` came later than the 2026-12-09 run and has not run
live by itself (`set-what-to-test` reads the same list before it writes,
and that ran).

The five rows dated 2026-12-18 were each run by themselves, in that order,
so `bin/ship.sh <repo> --prepare` as one run (upload through What to Test
without a stop) is the next first: every step in it has passed, the run as a
whole has not been made. A write still marked "not yet" gets its first live
run the same way those did: by itself, on a real release, its output read
before anything else (`docs/ship.md`).

**A successful upload prints an ERROR line.** altool prints `Failed to
create URL for 'CDUploaderStateInfoResumeFilePath'` during an upload that
then succeeds (seen 2026-12-18). It is harmless: the upload went through
and the build processed. What says an upload worked is altool's exit code
and, after it, the build reading `VALID` in `asc.py builds`, which
`bin/ship.sh` waits for before it tags.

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
| `game-center-validate --file F` | Checks a Game Center definition file; no network |
| `game-center-sheet --file F [--plan P]... --out O` | Renders the file as an HTML review sheet; no network |
| `achievements <app> --file F [--only ID] [--plan-out P] [--yes --approved-sha256 H]` | Plans, then creates or updates Game Center achievements (below) |
| `leaderboards <app> --file F [--only ID] [--plan-out P] [--yes --approved-sha256 H]` | The same for leaderboards |

Rules every command follows:

- `--dry-run` sends nothing and needs no credentials. It prints each request
  it would send; `{app-id}` and the like stand for values an earlier answer
  would supply.
- A write prints what it will change and stops (exit 3). Run it again with
  `--yes` to make the change.
- Exit codes: 0 done, 1 Apple refused or the state is not what the command
  needs, 2 bad arguments or configuration, 3 stopped for `--yes`, 4
  (`game-center-validate`) valid but with fields to confirm.

### Game Center: one file, a review sheet, then the write

Each game keeps its achievements and leaderboards in one definition file in
its own repo. The flow, every time:

1. **Edit the file**, then `asc.py game-center-validate --file F`. No
   network, no credentials. Exit 0 valid, 2 invalid (every problem listed),
   4 valid but some fields are still "to confirm".
2. **Plan**: `asc.py achievements <app> --file F --plan-out A.json` (and
   `leaderboards ... --plan-out L.json`). This reads App Store Connect and
   prints, per item, `CREATE`, `UPDATE` (each field that differs, old ->
   new), `UNCHANGED`, `REFUSED` (with why), `INCOMPLETE`, and `NOT IN FILE`
   for items App Store Connect holds that the file does not (listed only:
   never deleted or archived). It sends nothing and stops with exit 3 when
   there is something to write, 1 when an item is refused or incomplete.
3. **Review sheet**: `asc.py game-center-sheet --file F --plan A.json
   --plan L.json --out sheet.html`. A self-contained page (no network,
   all text escaped): one block per item in App Store Connect's form order,
   every field in full with a Copy button (so the same sheet works for
   entry by hand), the plan's status per item, the image file and Apple's
   image rule, totals against Apple's limits, and the file's sha256. A plan
   made from another version of the file is refused. The banner says how
   many items are ready and names the incomplete ones; complete items can be
   written one at a time with `--only` while the incomplete ones wait.
4. **Joe approves the sheet**, which names the hash.
5. **Write**: `asc.py achievements <app> --file F --yes --approved-sha256
   <hash> [--only <ID>]`. It refuses, before any request, without the hash
   or when the file's bytes no longer match it, and while any item to be
   written has fields to confirm (so a file with incomplete items is written
   with `--only`, one complete item at a time). It refuses the whole run,
   sending nothing, when any item in scope is refused. Otherwise it writes item by item and
   stops at the first failure, saying what was written, what of the failing
   item was written, and what was not attempted. An answer from App Store
   Connect without the expected id is such a failure: the item may have been
   created, so run the plan again before retrying. A second run reports
   everything unchanged. `--status-file` gets `changed` or `unchanged`.

Never sent: a delete, an archive or unarchive, a release, or anything that
submits for review. Images are not uploaded (below).

**Status: the plan has run live (2026-12-17); no write has.** The first live write is done one item at a time:
plan, read it, then `--only <first ID>` with `--yes`, then the plan again
(that item should read `UNCHANGED`), then the next item. Record the first
live run in the table at the top.

First live use, step by step:

1. Run the plan first (no `--yes`). Items already entered by hand in App
   Store Connect should read `UNCHANGED`; any other status for them means
   one of the points below is wrong, so stop and fix the tool first.
2. The first write is one new item, with `--only <ID>`. Then run the plan
   again: it should read `UNCHANGED`, with its version and text in place.

#### Proven by the first live plan (2026-12-17)

A read-only plan for a game whose items had been entered by hand read
`UNCHANGED` for every achievement and leaderboard, a recurring one included:

- The app → `gameCenterDetail` lookup (an app outside a group).
- The v2 list relationships, which do include items made by hand.
- `points` sitting on the item itself.
- The `versions` and `localizations` paths, and the versions' `state` field.
- Values reading back in the form the file uses: booleans, formatter, sort
  type, localization text, and a recurring leaderboard's
  `recurrenceStartDate` (`YYYY-MM-DDTHH:MM:SSZ`), `recurrenceDuration`
  (ISO 8601, `PT24H`), and `recurrenceRule` (`FREQ=DAILY;INTERVAL=1` form).

#### Unproven until the first live write

The test fake mirrors these; none has been checked against Apple:

- Every write: a create carrying an inline version (`${new-version}`; if
  that is wrong, an item could be created with no version, and the write
  then stops and says so), an update, and a localization create with its
  relationship name (`version`).
- An app in a Game Center group (`gameCenterGroup` relationship).
- Whether the lists include archived items, and `archived` on the item.
- A version state this tool does not know (it refuses the item).
- The shape of Apple's error for a duplicate identifier.

#### The file

```json
{
  "format": "asc-game-center/1",
  "achievements": [
    {
      "referenceName": "First Win",
      "vendorIdentifier": "com.example.game.first_win",
      "points": 10,
      "showBeforeEarned": true,
      "repeatable": false,
      "localizations": {
        "en-US": {
          "name": "First Win",
          "afterEarnedDescription": "You won a battle.",
          "beforeEarnedDescription": "Win a battle."
        }
      },
      "image": "art/achievements/first_win.png"
    }
  ],
  "leaderboards": [
    {
      "referenceName": "Best Score",
      "vendorIdentifier": "com.example.game.best",
      "defaultFormatter": "INTEGER",
      "submissionType": "BEST_SCORE",
      "scoreSortType": "DESC",
      "localizations": {
        "en-US": {
          "name": "Best Score",
          "description": "Your best score.",
          "formatterSuffixSingular": " point",
          "formatterSuffix": " points"
        }
      }
    }
  ]
}
```

Keys are Apple's API names, in App Store Connect's form order:

| Achievement | Form label | |
| --- | --- | --- |
| `referenceName` | Reference name | required |
| `vendorIdentifier` | Achievement ID | required; can't be changed later (Apple) |
| `points` | Points | required; 0 to 100 |
| `showBeforeEarned` | Hidden (the opposite: `true` is Hidden: No) | required |
| `repeatable` | Achievable more than once | required |
| `localizations.<locale>` `name`, `afterEarnedDescription`, `beforeEarnedDescription` | Display name, Earned description, Pre-earned description | all required; at least one locale |

| Leaderboard | Form label | |
| --- | --- | --- |
| `referenceName` | Reference name | required |
| `vendorIdentifier` | Leaderboard ID | required; can't be changed later (Apple) |
| `defaultFormatter` | Score format | required; `INTEGER`, `ELAPSED_TIME_SECOND`, ... |
| `submissionType` | Score submission | required; `BEST_SCORE` or `MOST_RECENT_SCORE` |
| `scoreSortType` | Sort order | required; `DESC` (high to low) or `ASC` |
| `scoreRangeStart`, `scoreRangeEnd` | Score range | optional; both or neither, two different whole numbers |
| `recurrenceStartDate`, `recurrenceDuration`, `recurrenceRule` | Start date and time, Duration, Restarts every | recurring leaderboards only, all three; ISO 8601 date-time with zone (`2026-12-17T00:00:00Z`) and duration (`P1D`) |
| `visibility` | Visibility | optional; `SHOW_FOR_ALL` or `HIDE_FOR_ALL` |
| `localizations.<locale>` `name`, `description`, `formatterSuffixSingular`, `formatterSuffix`, `formatterOverride` | Display name, Description, Score format suffix (singular, plural), Score format override | `name` required, the rest optional |

Also per item: `image` (optional; a relative path to the image file, shown
on the sheet), and `toConfirm`, mapping a field the repo does not record
(an attribute name, or `localizations.<locale>.<field>`) to a note on where
its value is to come from. A field in `toConfirm` makes the item
**incomplete**, not invalid: the plan shows what App Store Connect holds for
it, and nothing is written until the value is filled in and the note
removed. An optional field left out is not managed: it is never compared or
sent.

Refused by `game-center-validate` (and by every command that reads the file,
before any request): unknown keys at any level, a key given twice, a missing
required field, a wrong type or value, an ID that is not letters, digits,
dots and underscores or is over 100 characters, the same ID twice anywhere
in the file, points over 100 or below 0, more than 1000 points or 100
achievements in the file, a half-given score range or recurrence, and text
that is not plain: empty, leading or trailing white space (a suffix may
start with a space, as `" points"`), line breaks, control or invisible
characters, HTML, HTML entities, backticks, Markdown emphasis or links. The
older bare-list file (one kind, used with `achievements`/`leaderboards`
only) is still read.

#### Apple's rules, and where they come from

Checked on 2026-12-16 against Apple's App Store Connect API documentation
(`GameCenterAchievementV2CreateRequest`, `...UpdateRequest`,
`GameCenterAchievementLocalizationV2CreateRequest`, the leaderboard
equivalents, `GameCenterVersionState`, `GameCenterLeaderboardFormatter`,
`GameCenterAchievementImageV2CreateRequest`) and App Store Connect Help
(the Achievements and Leaderboards reference pages, and Configure
achievements):

- An Achievement ID or Leaderboard ID is at most 100 characters and can't be
  edited later. Apple calls it "alphanumeric"; the dots and underscores
  allowed here are this toolkit's rule, matching the IDs games use.
- At most 100 points per achievement, 1000 in all, and up to 100
  achievements per app. The plan adds the achievements that are only in App
  Store Connect (not archived) to both totals.
- Once an achievement is available to players its point value can't be
  changed (and it can't be deleted).
- A score range is two 64-bit signed integers that must differ; adding or
  narrowing one deletes the scores outside it, for good.
- **Not documented by Apple, so not checked:** any length limit on reference
  names, display names, descriptions, or suffixes; a minimum point value;
  the format of `recurrenceRule`. If Apple refuses a value, the run stops
  with Apple's own error.

What the write does with an item that exists: it compares the file with the
item and with the text of its one editable version (else its newest
version). Refused, with the reason, and nothing sent for it: an archived
item (never unarchived); one with a version in review; one with a version
whose state is missing or not one of Apple's documented
`GameCenterVersionState` values (fail closed); on a live item, any
change to its attributes (points because Apple forbids it, the rest because
this tool does not change them once live), and new text unless the item has
one editable version beside the live one (Apple's model: new text goes in a
new version, which this tool does not make).

#### Images: by hand

Apple's documentation shows an image upload for achievements and
leaderboards (`GameCenterAchievementImageV2CreateRequest` with `fileName`
and `fileSize`, answered with `uploadOperations`, the same reserve, upload,
and commit pattern as other App Store Connect assets), but `asc.py` has no
tested asset-upload code to reuse, so images stay manual. For each
achievement (required) and leaderboard (optional): App Store Connect →
the app → Game Center → the item → its localization → Image → choose the
file the sheet names → Save. Apple's rule: 1024 x 1024 px, `.png`, `.jpg`,
or `.jpeg`, RGB, at least 72 ppi.

#### Putting items live: by hand

New items go live only when attached to an app version and approved. The
API's v1 "release" resources are deprecated and this tool sends nothing of
the kind: attach new items to the version in App Store Connect (the
version's Game Center section) before Joe submits it.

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
- **Game Center images, putting items live, and any change to a live item
  that Apple's model needs a new item version for.** See "Game Center" above.
- **Apps in a Game Center group.** Refused; the items belong to the group.

Unproven until a first live run, because Apple's documentation leaves them
open: the inline `${new-version}` id used when creating a Game Center item
(the schema requires a version to be created with the item and shows no
example); whether App Store Connect hands a score range back as a number,
as documented, or as text (both compare equal here); whether an App Manager team key may start an Xcode Cloud build
(Apple's role table covers the website, not the API; it may read TestFlight
feedback, which ran on 2026-12-09); and whether promotional text can be changed through the API on a live
version (the website allows it).

Answered by the first live release (2026-12-18), once each: an App Manager
team key may upload a build with altool, and a newly processed build already
had one What to Test localization, so `set-what-to-test` needed no
`--locale` (if a build ever has none, `bin/ship.sh` passes `ship.locale`).

## How "Shipping a version" uses it

PROCESS.md, "Shipping a version", is the release process: after Joe says
"ship it", `bin/ship.sh --prepare` runs `create-version`, `set-whats-new`,
`attach-build`, and `set-what-to-test` from the merged Ship Card
(`docs/ship.md`). `start-build` and `submit` are not part of it: Release
Flow is started by Joe in App Store Connect when it is used at all, and
submitting is always Joe's own click. `bin/ship-status.sh` reads `versions`
and `builds` only.
