#!/usr/bin/env python3
"""One page a week: downloads, trial starts and subscribers for each app.

    bin/scorecard.py [--week YYYY-MM-DD] [--dry-run]

Reads Apple's daily sales and subscription reports (GET /v1/salesReports and
nothing else), prints a Markdown page and writes it to
~/Desktop/Apps/marketing-data/scorecard/<Monday's date>.md (SCORECARD_DIR
names another folder). --week takes any date in the week; without it, the last
complete week. --dry-run sends nothing, reads no credentials and prints each
request with {vendor-number} in place of the number.

Credentials, never printed: ~/.config/asc/reports.json (SCORECARD_CONFIG names
another file) with key_id, issuer_id, key_path and vendor_number.
Apps: ~/.config/asc/scorecard-apps.json. docs/scorecard.md explains both.

A number that can't be read is shown as a dash with the reason, never as zero.

Exit codes: 0 done, 1 something is missing or Apple refused, 2 bad arguments
or configuration.
"""
import argparse
import gzip
import http.client
import json
import os
import re
import sys
import tempfile
import time
import urllib.error
import urllib.request
import zlib
from datetime import datetime, timedelta
from zoneinfo import ZoneInfo

sys.dont_write_bytecode = True  # the import below would write into this git checkout
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import asc  # noqa: E402  (bin/asc.py: credentials check, signed token, no redirects)

Fail = asc.Fail

DEFAULT_CONFIG = "~/.config/asc/reports.json"
APPS_FILE = "~/.config/asc/scorecard-apps.json"
DEFAULT_DIR = "~/Desktop/Apps/marketing-data/scorecard"
CACHE_DIR = "~/Library/Caches/scoops-scorecard"
CACHE_DAYS = 120
WEEKS_BEFORE = 4
TOO_FEW = 20
PACIFIC = "America/Los_Angeles"
READY_HOUR = 8  # daily reports are generally ready by 8 a.m. Pacific the next day
DASH = "—"

ROWS = ("downloads", "purchases", "subscriptions")
FIRST_DOWNLOADS = {"1", "1F", "1T", "F1"}  # not 3... (again) or 7... (updates)
PURCHASE = "IA1"  # not IA3 (restored)
TRIAL_START = {"Start Introductory Offer", "Start Introductory Price"}
TRIAL_PAID = {"Paid Subscription from Introductory Offer", "Paid Subscription from Introductory Price"}
CANCEL = {"Cancel"}
FREE_TRIAL = "Free Trial"
PAID_OFFERS = {"pay up front", "pay as you go"}
# Understood and deliberately not on the page. Anything else is listed.
IGNORED_EVENTS = {"Renew", "Subscribe", "Refund", "Billing Retry from Paid Subscription", "Renewal from Billing Retry"}

STANDARD = "Active Standard Price Subscriptions"
OFFER_COLUMNS = [f"{kind} {offer}" for offer in
                 ("Introductory Offer Subscriptions", "Promotional Offer Subscriptions", "Offer Code Subscriptions")
                 for kind in ("Free Trial", "Pay Up Front", "Pay As You Go")]
OFFER_COLUMNS = [("Active " + c if "Introductory" in c else c) for c in OFFER_COLUMNS]

REPORTS = {
    "SALES": {"version": "1_0", "label": "Downloads and purchases report",
              "columns": ["Apple Identifier", "SKU", "Parent Identifier", "Product Type Identifier", "Units",
                          "Begin Date"], "date": "Begin Date", "counts": ["Units"]},
    "SUBSCRIPTION_EVENT": {"version": "1_3", "label": "Subscription event report",
                           "columns": ["Event Date", "Event", "App Apple ID", "Subscription Offer Type", "Quantity"],
                           "date": "Event Date", "counts": ["Quantity"]},
    "SUBSCRIPTION": {"version": "1_3", "label": "Subscription report",
                     "columns": ["App Apple ID", STANDARD] + OFFER_COLUMNS + ["Billing Retry", "Grace Period"],
                     "date": None, "counts": [STANDARD, "Billing Retry", "Grace Period"]},
}

# Apple's answer for a day on which nothing happened. Matched whole: any other
# 404 (not ready yet, too old) leaves the number missing.
NO_DATA = {"There were no sales for the date specified."}


class Missing(Exception):
    """One report that can't be used, and why."""


# --- configuration ---------------------------------------------------------

def expand(path, env):
    """~ from the given environment, so tests never touch the real home."""
    home = env.get("HOME") or os.path.expanduser("~")
    return home + path[1:] if path == "~" or path.startswith("~/") else path


def refuse_git_folder(path, what):
    if asc.inside_git_repo(os.path.join(path, "x")):
        raise Fail(f"Refusing {what} {path}: it is inside a git repository.", 2)


def load_config(env):
    """The reports-only credentials. Never asc.py's own config or ASC_* variables."""
    path = expand(env.get("SCORECARD_CONFIG") or DEFAULT_CONFIG, env)
    if not os.path.isfile(path):
        raise Fail(f"No credentials: create {path} (docs/scorecard.md has the steps).", 2)
    creds = asc.load_credentials({"ASC_CONFIG": path})
    with open(path, encoding="utf-8") as f:
        vendor = str(json.load(f).get("vendor_number", "")).strip()
    if not vendor:
        raise Fail(f"{path} is missing: vendor_number.", 2)
    if not re.fullmatch(r"[0-9]{8,9}", vendor):
        raise Fail(f"The vendor_number in {path} must be 8 or 9 digits.", 2)
    creds["vendor_number"] = vendor
    return creds


def load_apps(env):
    path = expand(APPS_FILE, env)
    if not os.path.isfile(path):
        raise Fail(f"No app list: create {path} (docs/scorecard.md has an example).", 2)
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
    except (OSError, ValueError) as e:
        raise Fail(f"Cannot read {path}: {e}", 2)
    if not isinstance(data, list) or not data:
        raise Fail(f"{path} must hold a list of apps.", 2)
    apps = []
    for i, item in enumerate(data, 1):
        if not isinstance(item, dict):
            raise Fail(f"{path}: app {i} must be an object.", 2)
        unknown = set(item) - {"name", "apple_id", "sku", "rows"}
        if unknown:
            raise Fail(f"{path}: app {i} has unknown keys: {', '.join(sorted(unknown))}.", 2)
        app = {k: str(item.get(k) or "").strip() for k in ("name", "apple_id", "sku")}
        empty = [k for k, v in app.items() if not v]
        if empty:
            raise Fail(f"{path}: app {i} is missing: {', '.join(empty)}.", 2)
        if not re.fullmatch(r"[0-9]+", app["apple_id"]):
            raise Fail(f"{path}: app {i}'s apple_id must be digits only.", 2)
        rows = item.get("rows")
        if not isinstance(rows, list) or not rows or any(r not in ROWS for r in rows):
            raise Fail(f"{path}: app {i} needs rows, a list from: {', '.join(ROWS)}.", 2)
        app["rows"] = rows
        apps.append(app)
    return apps


# --- weeks -----------------------------------------------------------------

def monday_of(day):
    return day - timedelta(days=day.weekday())


def pick_week(text, now):
    """The Monday of the week to report. now is a Pacific datetime."""
    if text:
        try:
            monday = monday_of(datetime.strptime(text, "%Y-%m-%d").date())
        except ValueError:
            raise Fail(f"--week takes a date like 2026-12-06, not {text!r}.", 2)
        if monday + timedelta(days=6) >= now.date():
            raise Fail(f"The week of {short(monday)} is not over yet.", 2)
        return monday
    monday = monday_of(now.date()) - timedelta(days=7)
    if now.weekday() == 0 and now.hour < READY_HOUR:  # Sunday's report isn't due yet
        monday -= timedelta(days=7)
    return monday


def week_days(monday):
    return [monday + timedelta(days=i) for i in range(7)]


def short(day):
    return f"{day:%b} {day.day}"


def week_title(monday):
    sunday = monday + timedelta(days=6)
    first = short(monday) + (f", {monday.year}" if monday.year != sunday.year else "")
    return f"{first} to {short(sunday)}, {sunday.year}"


# --- reading a report ------------------------------------------------------

def norm(name):
    return " ".join(name.split()).lower()


def parse_report(kind, raw, day):
    """The rows of one gzipped, tab-separated report as dicts keyed by
    normalized header name. Raises Missing when it can't be trusted."""
    spec = REPORTS[kind]
    try:
        text = gzip.decompress(raw).decode("utf-8-sig")
    except (OSError, EOFError, zlib.error, UnicodeDecodeError):
        raise Missing("the file could not be unpacked")
    lines = [line.rstrip("\r") for line in text.split("\n")]
    lines = [line for line in lines if line.strip()]
    names = [c.strip() for c in lines[0].split("\t")] if lines else []
    header = [norm(c) for c in names]
    absent = [c for c in spec["columns"] if norm(c) not in header]
    if len(absent) == len(spec["columns"]):
        raise Missing("the report has no header")
    if absent:
        raise Missing("the report has no column named " + ", ".join(f'"{c}"' for c in absent))
    # Checked here so that only a report that can be counted is kept.
    counted = spec["counts"] + ([c for c in names if offer_kind(c)] if kind == "SUBSCRIPTION" else [])
    rows = []
    for line in lines[1:]:
        cells = [c.strip() for c in line.split("\t")]
        if len(cells) < len(header):
            raise Missing("a row has fewer columns than the header")
        row = dict(zip(header, cells))
        if spec["date"]:
            check_date(row[norm(spec["date"])], day, spec["date"])
        for column in counted:
            number(row, column)
        rows.append(row)
    return rows


def offer_kind(column):
    """"trial" or "paying" for an offer column (win-back ones included), else None."""
    column = norm(column)
    if "free trial" in column:
        return "trial"
    return "paying" if "pay up front" in column or "pay as you go" in column else None


def check_date(text, day, column):
    for form in ("%m/%d/%Y", "%Y-%m-%d"):
        try:
            found = datetime.strptime(text, form).date()
        except ValueError:
            continue
        if found != day:
            raise Missing(f'a row\'s "{column}" is another day')
        return
    raise Missing(f'"{column}" holds something that is not a date')


def number(row, column):
    text = row[norm(column)]
    if not re.fullmatch(r"-?[0-9]+(\.0+)?", text):
        raise Missing(f'"{column}" holds something that is not a whole number')
    return int(text.split(".")[0])


# --- what each number means ------------------------------------------------

def count_sales(rows, app):
    """Downloads and purchases for one app on one day."""
    out = {"downloads": 0, "purchases": 0}
    for row in rows:
        kind = row[norm("Product Type Identifier")]
        if row[norm("Apple Identifier")] == app["apple_id"]:
            if row[norm("SKU")] != app["sku"]:
                # A wrong SKU would make every purchase count read as zero.
                raise Fail(f"The SKU for {app['name']} in scorecard-apps.json is not the one in Apple's report.", 2)
            if kind in FIRST_DOWNLOADS:
                out["downloads"] += number(row, "Units")
        elif row[norm("SKU")] == app["sku"] and not row[norm("Parent Identifier")]:
            # Same for a wrong Apple ID: every download would be skipped.
            raise Fail(f"The Apple ID for {app['name']} in scorecard-apps.json is not the one in Apple's report.", 2)
        elif kind == PURCHASE and row[norm("Parent Identifier")] == app["sku"]:
            out["purchases"] += number(row, "Units")
    return out


def count_events(rows, app):
    """Trials, conversions and cancels for one app on one day, plus the events not counted."""
    out = {"trials": 0, "paid": 0, "canceled": 0, "other": {}}
    for row in rows:
        if row[norm("App Apple ID")] != app["apple_id"]:
            continue
        event, offer = row[norm("Event")], row[norm("Subscription Offer Type")]
        quantity = number(row, "Quantity")
        if event in CANCEL:
            out["canceled"] += quantity
        elif event in TRIAL_START | TRIAL_PAID:
            if offer == FREE_TRIAL:
                out["trials" if event in TRIAL_START else "paid"] += quantity
            elif norm(offer) not in PAID_OFFERS:
                name = f'{event} with offer type "{offer}"'
                out["other"][name] = out["other"].get(name, 0) + quantity
        elif event not in IGNORED_EVENTS:
            out["other"][event] = out["other"].get(event, 0) + quantity
    return out


def count_subscribers(rows, app):
    out = {"paying": 0, "trial": 0, "retry": 0, "grace": 0}
    for row in rows:
        if row[norm("App Apple ID")] != app["apple_id"]:
            continue
        out["paying"] += number(row, STANDARD)
        out["retry"] += number(row, "Billing Retry")
        out["grace"] += number(row, "Grace Period")
        for column in row:
            if offer_kind(column):
                out[offer_kind(column)] += number(row, column)
    return out


# --- getting the reports ---------------------------------------------------

def report_url(kind, day, vendor):
    return asc.build_url("/v1/salesReports", {
        "filter[vendorNumber]": vendor, "filter[reportType]": kind, "filter[reportSubType]": "SUMMARY",
        "filter[frequency]": "DAILY", "filter[reportDate]": day.isoformat(),
        "filter[version]": REPORTS[kind]["version"]})


def http_get(url, token):
    """The one place that talks to the network: (status, body). The address
    holds the vendor number, so no error here may repeat it."""
    req = urllib.request.Request(url, method="GET")
    req.add_header("Authorization", "Bearer " + token)
    req.add_header("Accept", "application/a-gzip, application/json")
    try:
        with asc.OPENER.open(req, timeout=60) as resp:
            return resp.status, resp.read()
    except urllib.error.HTTPError as e:
        try:
            return e.code, e.read()
        except (OSError, http.client.HTTPException):
            return e.code, b""
    except (OSError, http.client.HTTPException, ValueError) as e:
        reason = getattr(e, "reason", None) or e
        raise ConnectionError(type(reason).__name__) from None


def apple_error(body):
    """The detail text of Apple's first error, or ''."""
    try:
        err = json.loads(body.decode("utf-8"))["errors"][0]
        return " ".join(str(err.get("detail") or err.get("title") or "").split())
    except (ValueError, KeyError, IndexError, TypeError, AttributeError):
        return ""


class Store:
    """Reports by type and day, from the cache or from Apple, one request at a time."""

    def __init__(self, get, cache, hide):
        self.get = get      # (kind, day) -> (status, body)
        self.cache = cache
        self.hide = hide    # takes the credentials out of a text
        self.seen = {}      # (kind, day) -> rows, or the reason it is missing
        self.stopped = None  # why no more requests are sent

    def rows(self, kind, day):
        """The report's rows. Raises Missing with the reason."""
        key = (kind, day)
        if key not in self.seen:
            try:
                self.seen[key] = self.load(kind, day)
            except Missing as e:
                self.seen[key] = str(e)
        found = self.seen[key]
        if isinstance(found, str):
            raise Missing(found)
        return found

    def mentions(self, app):
        """Whether the app is in any report read so far, under whatever row."""
        return any(app["apple_id"] in (row.get("apple identifier"), row.get("app apple id"))
                   or row.get("parent identifier") == app["sku"]
                   for found in self.seen.values() if not isinstance(found, str) for row in found)

    def load(self, kind, day):
        path = os.path.join(self.cache, f"{kind}-{day.isoformat()}.tsv.gz")
        try:
            with open(path, "rb") as f:
                return parse_report(kind, f.read(), day)
        except (OSError, Missing):
            pass  # not there, or damaged: ask Apple
        if self.stopped:
            raise Missing(self.stopped)
        try:
            status, body = self.get(kind, day)
        except ConnectionError as e:
            self.stopped = f"could not reach App Store Connect ({e})"
            raise Missing(self.stopped)
        if status == 429:
            raise Fail("App Store Connect says too many requests (429). Nothing was written; what was downloaded is "
                       "kept, so run it again in an hour.", 1)
        if status != 200:
            detail = apple_error(body)
            if status == 404 and detail in NO_DATA:
                return []
            reason = f"App Store Connect answered {status}" + (f": {self.hide(detail)[:300]}" if detail else "")
            if status == 401:  # the key is wrong: every other request would fail too
                self.stopped = reason
            raise Missing(reason)
        rows = parse_report(kind, body, day)
        write_file(path, body)
        return rows


def write_file(path, data):
    """Writes the whole file or nothing, readable only by the owner."""
    folder = os.path.dirname(path)
    fd, tmp = tempfile.mkstemp(dir=folder, prefix=".tmp-")
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
        os.replace(tmp, path)
    except BaseException:
        os.unlink(tmp)
        raise


def open_cache(path, now):
    """Makes the cache folder and removes reports downloaded over CACHE_DAYS ago."""
    refuse_git_folder(path, "the cache folder")
    os.makedirs(path, mode=0o700, exist_ok=True)
    for name in os.listdir(path):
        full = os.path.join(path, name)
        if re.fullmatch(r"[A-Z_]+-\d{4}-\d\d-\d\d\.tsv\.gz", name) and \
                os.path.getmtime(full) < now - CACHE_DAYS * 86400:
            os.unlink(full)


# --- the page --------------------------------------------------------------

def week_total(store, kind, monday, count, problems):
    """Adds up count(rows) over the week's 7 days, or None when any day is
    missing (every missing day goes into problems)."""
    days, whole = [], True
    for day in week_days(monday):
        try:
            days.append(count(store.rows(kind, day)))
        except Missing as e:
            problems.setdefault((kind, str(e)), set()).add(day)
            whole = False
    if not whole:
        return None
    total = {}
    for one in days:
        for k, v in one.items():
            if isinstance(v, dict):
                bag = total.setdefault(k, {})
                for name, n in v.items():
                    bag[name] = bag.get(name, 0) + n
            else:
                total[k] = total.get(k, 0) + v
    return total


def needed_kinds(apps):
    """Report types in the order --dry-run prints them; the subscriber one is for Sunday only."""
    rows = {r for app in apps for r in app["rows"]}
    kinds = ["SALES"] if rows & {"downloads", "purchases"} else []
    return kinds + (["SUBSCRIPTION_EVENT", "SUBSCRIPTION"] if "subscriptions" in rows else [])


def direction(now, before):
    if now + before < TOO_FEW:
        return "too early to tell"
    return "up" if now > before else "down" if now < before else "same as last week"


def table_lines(rows):
    """rows: (label, [this week, the 4 before, newest first]); None is missing."""
    lines = ["    " + " " * 18 + f"{'This week':>12}{'Last week':>12}{'4-week average':>17}"]
    for label, values in rows:
        before = values[1:]
        average = DASH if None in before else f"{sum(before) / len(before):.1f}"
        cells = [DASH if v is None else str(v) for v in values[:2]]
        lines.append(f"    {label:<18}{cells[0]:>12}{cells[1]:>12}{average:>17}")
    return lines


def trend_line(rows):
    groups = {}
    for label, values in rows:
        if None not in values[:2]:
            groups.setdefault(direction(values[0], values[1]), []).append(label)
    return " ".join(f"{', '.join(labels)}: {word}." for word, labels in groups.items())


def day_ranges(days):
    """{Dec 1, Dec 2, Dec 5} -> 'Dec 1 to Dec 2, Dec 5'."""
    runs = []
    for day in sorted(days):
        if runs and day - runs[-1][1] == timedelta(days=1):
            runs[-1][1] = day
        else:
            runs.append([day, day])
    return ", ".join(short(a) if a == b else f"{short(a)} to {short(b)}" for a, b in runs)


def names_and_counts(bag):
    return ", ".join(f"{name} ({n})" for name, n in sorted(bag.items()))


def build_page(apps, monday, store):
    """(the Markdown page, whether every number is there)."""
    weeks = [monday - timedelta(days=7 * i) for i in range(WEEKS_BEFORE + 1)]
    sunday = monday + timedelta(days=6)
    problems, not_counted = {}, []
    lines = [f"# Scorecard: {week_title(monday)}"]

    for app in apps:
        rows, notes = [], []

        def add(kind, count, labels):
            totals = [week_total(store, kind, w, count, problems) for w in weeks]
            for key, label in labels:
                rows.append((label, [None if t is None else t[key] for t in totals]))
            return totals

        if "subscriptions" in app["rows"]:
            totals = add("SUBSCRIPTION_EVENT", lambda r: count_events(r, app),
                         [("trials", "Trials started"), ("paid", "Trial to paid"), ("canceled", "Canceled")])
            this_week = (totals[0] or {}).get("other", {})
            earlier = {}
            for t in totals[1:]:
                for name, n in (t or {}).get("other", {}).items():
                    earlier[name] = earlier.get(name, 0) + n
            if this_week:
                not_counted.append(f"{app['name']}: {names_and_counts(this_week)}")
            if earlier:
                not_counted.append(f"{app['name']}, the {WEEKS_BEFORE} weeks before: {names_and_counts(earlier)}")
        sales = [(k, label) for k, label in (("downloads", "Downloads"), ("purchases", "Pack purchases"))
                 if k in app["rows"]]
        if sales:
            add("SALES", lambda r: count_sales(r, app), sales)
        if "subscriptions" in app["rows"]:
            try:
                s = count_subscribers(store.rows("SUBSCRIPTION", sunday), app)
                notes.append(f"On Sunday: {s['paying']} paying, {s['trial']} in trial.")
                notes.append(f"Not in those: {s['retry']} in billing retry, {s['grace']} in grace period.")
            except Missing as e:
                problems.setdefault(("SUBSCRIPTION", str(e)), set()).add(sunday)
                notes.append(f"On Sunday: {DASH} paying, {DASH} in trial.")
        notes.append(trend_line(rows))
        if not problems and not store.mentions(app):
            notes.append(f"Apple's reports for these {len(weeks)} weeks hold nothing at all for this app. Check its Apple "
                         "ID in scorecard-apps.json.")

        lines += ["", f"## {app['name']}", ""] + table_lines(rows)
        for note in filter(None, notes):
            lines += ["", note]

    for title, items in (
            ("Missing", [f"{REPORTS[kind]['label']}, {day_ranges(days)}: {reason}"
                         for (kind, reason), days in problems.items()]),
            ("Not counted", not_counted)):
        lines += ["", f"{title}: nothing."] if not items else ["", f"{title}:", ""] + [f"- {i}" for i in items]
    return "\n".join(lines) + "\n", not problems


# --- command line ----------------------------------------------------------

def dry_run(env, monday, out):
    """Every request a run with an empty cache would send."""
    try:
        kinds = needed_kinds(load_apps(env))
    except Fail:
        kinds = list(REPORTS)
    for kind in kinds:
        if kind == "SUBSCRIPTION":
            days = [monday + timedelta(days=6)]
        else:
            first = monday - timedelta(days=7 * WEEKS_BEFORE)
            days = [first + timedelta(days=i) for i in range(7 * (WEEKS_BEFORE + 1))]
        for day in days:
            print("GET " + report_url(kind, day, "{vendor-number}"), file=out)
    return 0


def main(argv=None, env=None, get=None, out=None, now=None):
    """get and now are for the tests; without them requests go to Apple."""
    parser = argparse.ArgumentParser(prog="scorecard.py", description="One page a week of downloads and trials.")
    parser.add_argument("--week", metavar="YYYY-MM-DD", help="any date in the week to report")
    parser.add_argument("--dry-run", action="store_true", help="print the requests and send nothing")
    args = parser.parse_args(argv)
    env = os.environ if env is None else env
    out = out or sys.stdout
    now = now or datetime.now(ZoneInfo(PACIFIC))
    secrets = []

    def hide(text):
        for s in secrets:
            text = text.replace(s, "(hidden)")
        return text

    try:
        monday = pick_week(args.week, now)
        if args.dry_run:
            return dry_run(env, monday, out)
        creds = load_config(env)
        secrets = sorted(filter(None, creds.values()), key=len, reverse=True)
        apps = load_apps(env)
        folder = expand(env.get("SCORECARD_DIR") or DEFAULT_DIR, env)
        refuse_git_folder(folder, "the output folder")
        cache = expand(CACHE_DIR, env)
        open_cache(cache, time.time())
        if get is None:
            token = {}

            def get(kind, day):
                if not token or time.time() - token["made"] > asc.TOKEN_SECONDS - 60:
                    token.update(value=asc.make_token(creds), made=time.time())
                return http_get(report_url(kind, day, creds["vendor_number"]), token["value"])
        page, complete = build_page(apps, monday, Store(get, cache, hide))
        page = hide(page)
        os.makedirs(folder, exist_ok=True)
        path = os.path.join(folder, f"{monday.isoformat()}.md")
        write_file(path, page.encode("utf-8"))
        print(page, file=out)
        print(f"Written to {path}", file=out)
        return 0 if complete else 1
    except Fail as e:
        print(hide(str(e)), file=sys.stderr)
        return e.code
    except OSError as e:
        print(hide(f"Could not read or write a file: {e}"), file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
