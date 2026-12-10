# `bin/scorecard.py`: the weekly scorecard

One page a week that says how each app is doing: downloads, trials started
and subscribers, from Apple's daily sales and subscription reports. It only
reads. It is run by hand; nothing is scheduled.

**Status: run live once, on 2026-12-10.** All three reports, their columns,
the trial start event and the "no sales" and "not available yet" answers were
as the script expects. Not seen live yet, so still from Apple's documentation:
the trial-to-paid and cancel events, and any count in billing retry or grace
period.

## Setup (once)

1. The key: a team key whose role can read Sales and Trends reports and
   nothing more. Don't use the App Manager key `asc.py` uses; this script
   never reads that one's config.
2. The vendor number: App Store Connect → **Payments and Financial Reports**,
   by the company's name. 8 or 9 digits.
3. Create `~/.config/asc/reports.json`, readable only by you (`chmod 600`):

   ```json
   {
     "key_id": "KEYID",
     "issuer_id": "ISSUERID",
     "key_path": "~/path/to/AuthKey_KEYID.p8",
     "vendor_number": "00000000"
   }
   ```

   `SCORECARD_CONFIG` names another file. A config or key file inside a git
   checkout is refused, and none of the four values is ever printed.
4. Create `~/.config/asc/scorecard-apps.json`, one entry per app, in the order
   they should appear:

   ```json
   [
     {
       "name": "Example App",
       "apple_id": "1234567890",
       "sku": "example-app-sku",
       "rows": ["downloads", "purchases", "subscriptions"]
     }
   ]
   ```

   `rows` picks what to show. The Apple ID and SKU are on the app's **App
   Information** page. A new app needs no code. An ID or SKU that disagrees
   with Apple's report is an error, and an app that is in no report at all
   gets a line saying so, because either would otherwise read as zero.

## Running it

```bash
~/.claude/toolkit/bin/scorecard.py
```

With no date it reports the last complete week, from 8 a.m. Pacific on Monday
(before that, the week before). Sunday's subscription report can come later
than that: if the page says it is not available yet, run it again later in the
day. `--week YYYY-MM-DD` reports the week holding
that date. `--dry-run` prints the requests, sends nothing and needs no
credentials.

The page is printed and written to
`~/Desktop/Apps/marketing-data/scorecard/<Monday's date>.md` (`SCORECARD_DIR`
names another folder, never one inside a git checkout). Running a week again
replaces its file.

Reports are kept in `~/Library/Caches/scoops-scorecard/` for 120 days, so a
day is downloaded once. "Nothing happened that day" answers are not kept: they
are asked for again, so an early one can't turn into a lasting zero. The first
run asks for five weeks of days, one request at a time.

Exit codes: 0 done, 1 something is missing or Apple refused, 2 bad arguments
or configuration.

## What each number means

Weeks run Monday to Sunday by the dates in Apple's reports. "4-week average"
is the four weeks before the one reported.

| Line | What is counted |
| --- | --- |
| Trials started | Introductory offers started whose offer type is Free Trial |
| Trial to paid | Free trials that became a paid subscription |
| Canceled | Apple's `Cancel` event. It is counted when the period ends, not when renewal is turned off |
| Downloads | First downloads. Downloading again and updates are never counted. For a paid app these are paid units, and refunds come off |
| Pack purchases | One-time in-app purchases, less refunds. Restores are not counted |
| On Sunday | Subscriptions on the week's last day: paying (full price, pay up front, pay as you go) and in a free trial |
| Not in those | Subscriptions in billing retry and in grace period. Apple doesn't say whether the two overlap, so they are never added together |

- **—** means the number could not be read. "Missing" says which report, which
  days and why. A missing day leaves the whole week's number out; it is never
  counted as zero.
- **Too early to tell** means this week and last week together come to under
  20, too few to call it up or down.
- **Not counted** lists subscription events the script doesn't know, with
  their counts. If Apple renames an event it shows up there instead of quietly
  reading as zero trials.

## What it can't tell

- Page views and conversion rate. Those are in Apple's Analytics Reports, which
  take an Admin key to request.
- Where a download came from, ratings, or proceeds.
- Anything about one customer. It never asks for the per-customer report.
- Anything older than a year: Apple keeps daily reports that long.
