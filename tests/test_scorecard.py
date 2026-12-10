#!/usr/bin/env python3
"""Tests for bin/scorecard.py. No network, and every name and number is invented.
Run: python3 tests/test_scorecard.py"""
import gzip
import importlib.util
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
import urllib.error
from contextlib import redirect_stderr
from datetime import date, datetime, timedelta
from unittest import mock
from zoneinfo import ZoneInfo

HERE = os.path.dirname(os.path.abspath(__file__))
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("scorecard", os.path.join(HERE, "..", "bin", "scorecard.py"))
sc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sc)

MONDAY = date(2026, 3, 2)
SUNDAY = date(2026, 3, 8)
PACIFIC = ZoneInfo("America/Los_Angeles")
NOW = datetime(2026, 3, 11, 12, tzinfo=PACIFIC)
PLOW = {"name": "Example Plow", "apple_id": "1111111111", "sku": "plow-sku", "rows": ["downloads", "subscriptions"]}
GAME = {"name": "Example Game", "apple_id": "2222222222", "sku": "game-sku", "rows": ["downloads", "purchases"]}
SECRETS = {"key_id": "KEYIDSECRET", "issuer_id": "issuer-secret-uuid", "vendor_number": "87654321"}
NO_SALES = (404, json.dumps({"errors": [{"status": "404", "code": "NOT_FOUND",
                                         "detail": "There were no sales for the date specified."}]}).encode())
NOT_READY = (404, json.dumps({"errors": [{"status": "404", "code": "NOT_FOUND",
                                          "detail": "Report is not available yet."}]}).encode())


def tsv(header, rows):
    return gzip.compress(("\n".join("\t".join(str(c) for c in r) for r in [header] + rows) + "\n").encode())


def sales(day, *rows):
    """rows: (apple id, sku, parent, product type, units)"""
    head = ["Provider", "SKU", "Units", "Apple Identifier", "Product Type Identifier", "Parent Identifier", "Begin Date"]
    return tsv(head, [["APPLE", s, u, a, t, p, f"{day:%m/%d/%Y}"] for a, s, p, t, u in rows])


def events(day, *rows):
    """rows: (apple id, event, offer type, quantity)"""
    return tsv(["Event Date", "Event", "App Name", "App Apple ID", "Subscription Offer Type", "Quantity"],
               [[day.isoformat(), e, "x", a, o, q] for a, e, o, q in rows])


SUB_HEAD = sc.REPORTS["SUBSCRIPTION"]["columns"] + ["Pay As You Go Win-Back Offers", "Subscribers"]


def subscribers(*rows):
    """rows: dicts of column -> count; everything else is 0 and Subscribers is blank, as Apple leaves it."""
    return tsv(SUB_HEAD, [[r.get(c, "" if c == "Subscribers" else 0) for c in SUB_HEAD] for r in rows])


class Apple:
    """Answers from a table of (kind, day); every other day has no data."""

    def __init__(self, answers=None):
        self.answers = answers or {}
        self.calls = []

    def __call__(self, kind, day):
        self.calls.append((kind, day))
        answer = self.answers.get((kind, day), self.answers.get(kind, NO_SALES))
        if isinstance(answer, Exception):
            raise answer
        return (200, answer) if isinstance(answer, bytes) else answer


class Base(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = tmp.name
        self.conf = os.path.join(self.home, ".config", "asc")
        os.makedirs(self.conf)
        self.key = os.path.join(self.home, "AuthKey_SECRETNAME.p8")
        with open(self.key, "w") as f:
            f.write("not a key")
        self.write("reports.json", {**SECRETS, "key_path": self.key})
        self.write("scorecard-apps.json", [PLOW, GAME])
        self.env = {"HOME": self.home}
        self.cache = os.path.join(self.home, "Library/Caches/scoops-scorecard")
        self.pages = os.path.join(self.home, "Desktop/Apps/marketing-data/scorecard")

    def write(self, name, data):
        with open(os.path.join(self.conf, name), "w") as f:
            json.dump(data, f)

    def run_card(self, apple=None, argv=("--week", "2026-03-04"), now=NOW):
        out, err = io.StringIO(), io.StringIO()
        apple = apple or Apple()
        with redirect_stderr(err):
            code = sc.main(list(argv), env=self.env, get=apple, out=out, now=now)
        for secret in list(SECRETS.values()) + [self.key]:
            self.assertNotIn(secret, out.getvalue() + err.getvalue())
        return code, out.getvalue(), err.getvalue()

    def row(self, page, label, app="Example Plow"):
        section = page.split(f"## {app}\n")[1].split("\n## ")[0]
        return [line.split()[-3:] for line in section.splitlines() if line.startswith(f"    {label} ")][0]


class CountTests(Base):
    def test_downloads_and_purchases(self):
        p, g = PLOW["apple_id"], GAME["apple_id"]
        day = sales(MONDAY,
                    (p, "plow-sku", " ", "1F", 5), (p, "plow-sku", " ", "1", 2), (p, "plow-sku", " ", "1T", 1),
                    (p, "plow-sku", " ", "F1", 1),
                    (p, "plow-sku", " ", "1F", -3),                                 # refund
                    (p, "plow-sku", " ", "3F", 40), (p, "plow-sku", " ", "7F", 50),  # again, update
                    (g, "game-sku", " ", "1F", 7),
                    ("333", "pack", "game-sku", "IA1", 4), ("333", "pack", "game-sku", "IA1", -1),
                    ("333", "pack", "game-sku", "IA3", 60),                          # restored
                    ("444", "other", "other-sku", "IA1", 70), ("999", "other-sku", " ", "1F", 80))
        code, page, _ = self.run_card(Apple({("SALES", MONDAY): day, ("SALES", SUNDAY): sales(
            SUNDAY, (p, "plow-sku", " ", "1F", 10))}))
        self.assertEqual(code, 0)
        self.assertEqual(self.row(page, "Downloads"), ["16", "0", "0.0"])
        self.assertEqual(self.row(page, "Downloads", "Example Game"), ["7", "0", "0.0"])
        self.assertEqual(self.row(page, "Pack purchases", "Example Game"), ["3", "0", "0.0"])

    def test_events(self):
        p = PLOW["apple_id"]
        day = events(MONDAY,
                     (p, "Start Introductory Offer", "Free Trial", 2), (p, "Start Introductory Price", "Free Trial", 1),
                     (p, "Start Introductory Offer", "Pay Up Front", 30),            # an offer, not a trial
                     (p, "Paid Subscription from Introductory Offer", "Free Trial", 4),
                     (p, "Paid Subscription from Introductory Price", "Free Trial", 1),
                     (p, "Paid Subscription from Introductory Offer", "Pay As You Go", 30),
                     (p, "Cancel", " ", 6), (p, "Renew", " ", 30),
                     (p, "Begin Trial", "Free Trial", 8), (p, "Start Introductory Offer", "Trial", 9),
                     (GAME["apple_id"], "Start Introductory Offer", "Free Trial", 30),
                     (GAME["apple_id"], "Mystery", " ", 30))
        code, page, _ = self.run_card(Apple({("SUBSCRIPTION_EVENT", MONDAY): day}))
        self.assertEqual(code, 0)
        self.assertEqual(self.row(page, "Trials started")[0], "3")
        self.assertEqual(self.row(page, "Trial to paid")[0], "5")
        self.assertEqual(self.row(page, "Canceled")[0], "6")
        self.assertIn('- Example Plow: Begin Trial (8), Start Introductory Offer with offer type "Trial" (9)\n', page)
        self.assertNotIn("Renew", page)
        self.assertNotIn("Mystery", page)

    def test_unknown_event_in_an_earlier_week_is_listed(self):
        day = MONDAY - timedelta(days=9)
        page = self.run_card(Apple({("SUBSCRIPTION_EVENT", day): events(day, (PLOW["apple_id"], "Begin", " ", 8))}))[1]
        self.assertIn("- Example Plow, the 4 weeks before: Begin (8)", page)

    def test_subscribers_on_sunday_only(self):
        a = {"App Apple ID": PLOW["apple_id"]}
        rows = subscribers(
            {**a, sc.STANDARD: 4, "Active Pay Up Front Introductory Offer Subscriptions": 1,
             "Pay As You Go Offer Code Subscriptions": 1, "Pay As You Go Win-Back Offers": 1,
             "Active Free Trial Introductory Offer Subscriptions": 2, "Free Trial Offer Code Subscriptions": 1},
            {**a, "Billing Retry": 5, "Grace Period": 6},
            {"App Apple ID": GAME["apple_id"], sc.STANDARD: 90, "Billing Retry": 90})
        apple = Apple({("SUBSCRIPTION", SUNDAY): rows})
        page = self.run_card(apple)[1]
        self.assertIn("On Sunday: 7 paying, 3 in trial.\n", page)
        self.assertIn("Not in those: 5 in billing retry, 6 in grace period.\n", page)
        self.assertEqual([c for c in apple.calls if c[0] == "SUBSCRIPTION"], [("SUBSCRIPTION", SUNDAY)])

    def test_last_week_average_and_direction(self):
        # This week 12, then 8, 4, 2, 1 in the four weeks before.
        answers = {}
        for back, n in enumerate([12, 8, 4, 2, 1]):
            day = MONDAY - timedelta(days=7 * back)
            answers["SALES", day] = sales(day, (PLOW["apple_id"], "plow-sku", " ", "1F", n),
                                          (GAME["apple_id"], "game-sku", " ", "1F", n - 1))
        page = self.run_card(Apple(answers))[1]
        self.assertEqual(self.row(page, "Downloads"), ["12", "8", "3.8"])
        self.assertIn("Trials started, Trial to paid, Canceled: too early to tell. Downloads: up.", page)
        self.assertEqual(self.row(page, "Downloads", "Example Game"), ["11", "7", "2.8"])
        self.assertIn("Downloads, Pack purchases: too early to tell.", page)  # 11 + 7 is under 20
        self.assertNotIn("%", page)
        self.assertEqual([sc.direction(*n) for n in ((10, 10), (9, 11), (10, 9))],
                         ["same as last week", "down", "too early to tell"])


class MissingTests(Base):
    def test_no_data_is_zero(self):
        code, page, _ = self.run_card()
        self.assertEqual(code, 0)
        self.assertEqual(self.row(page, "Trials started"), ["0", "0", "0.0"])
        self.assertIn("Missing: nothing.", page)
        self.assertIn("Not counted: nothing.", page)

    def check_missing(self, answer, reason, kind="SALES", label="Downloads"):
        code, page, _ = self.run_card(Apple({(kind, SUNDAY): answer}))
        self.assertEqual(code, 1)
        self.assertEqual(self.row(page, label), ["—", "0", "0.0"])
        self.assertIn(f"{sc.REPORTS[kind]['label']}, Mar 8: {reason}", page)
        self.assertFalse(any(f"{kind}-2026-03-08" in f for f in os.listdir(self.cache)), "a bad report was kept")

    def test_not_ready_and_refused(self):
        self.check_missing(NOT_READY, "App Store Connect answered 404: Report is not available yet.")
        self.check_missing((403, b"<html>"), "App Store Connect answered 403")
        self.check_missing(NOT_READY, "App Store Connect answered 404", "SUBSCRIPTION_EVENT", "Trials started")
        # Only a 404 with Apple's exact words is a zero.
        self.check_missing((400, NO_SALES[1]), "App Store Connect answered 400")
        self.check_missing((404, NO_SALES[1].replace(b"specified.", b"specified, yet.")), "App Store Connect answered 404")

    def test_unreadable(self):
        good = sales(SUNDAY, (PLOW["apple_id"], "plow-sku", " ", "1F", 5))
        self.check_missing(b"plain text", "the file could not be unpacked")
        self.check_missing(good[:-12], "the file could not be unpacked")
        self.check_missing(gzip.compress(b""), "the report has no header")
        self.check_missing(gzip.compress(b"a\tb\n1\t2\n"), "the report has no header")
        text = gzip.decompress(good)
        self.check_missing(gzip.compress(text.replace(b"\tUnits", b"\tAmount")), 'the report has no column named "Units"')
        self.check_missing(gzip.compress(text.replace(b"\t5\t", b"\tfive\t")), '"Units" holds something that is not')
        self.check_missing(gzip.compress(text.replace(b"\t5\t", b"\t\t")), '"Units" holds something that is not')
        self.check_missing(gzip.compress(text + b"APPLE\tx\n"), "a row has fewer columns")
        self.check_missing(sales(MONDAY, (PLOW["apple_id"], "plow-sku", " ", "1F", 5)), 'a row\'s "Begin Date" is another day')

    def test_missing_column_in_each_subscription_report(self):
        for kind, good, column in (("SUBSCRIPTION_EVENT", events(SUNDAY), "Quantity"),
                                   ("SUBSCRIPTION", subscribers(), "Grace Period")):
            text = gzip.decompress(good).replace(column.encode(), b"Other")
            code, page, _ = self.run_card(Apple({(kind, SUNDAY): gzip.compress(text)}))
            self.assertEqual(code, 1)
            self.assertIn(f'Mar 8: the report has no column named "{column}"', page)

    def test_tolerated_layouts(self):
        text = gzip.decompress(sales(SUNDAY, (PLOW["apple_id"], "plow-sku", " ", "1F", "5.00")))
        raw = gzip.compress(b"\xef\xbb\xbf" + text.replace(b"\n", b"\r\n"))
        self.assertEqual(self.row(self.run_card(Apple({("SALES", SUNDAY): raw}))[1], "Downloads")[0], "5")

    def test_a_missing_day_in_an_earlier_week(self):
        day = MONDAY - timedelta(days=14)
        code, page, _ = self.run_card(Apple({("SALES", day): NOT_READY, ("SALES", day + timedelta(days=1)): NOT_READY}))
        self.assertEqual(code, 1)
        self.assertEqual(self.row(page, "Downloads"), ["0", "0", "—"])
        self.assertIn("Feb 16 to Feb 17: ", page)
        code, page, _ = self.run_card(Apple({("SALES", MONDAY - timedelta(days=1)): NOT_READY}))
        self.assertEqual(self.row(page, "Downloads"), ["0", "—", "—"])
        self.assertNotIn("Downloads: ", page)  # no direction without both weeks

    def test_missing_subscribers(self):
        code, page, _ = self.run_card(Apple({"SUBSCRIPTION": NOT_READY}))
        self.assertEqual(code, 1)
        self.assertIn("On Sunday: — paying, — in trial.", page)

    def test_429_stops_the_run(self):
        apple = Apple({("SALES", MONDAY): (429, b"")})
        code, out, err = self.run_card(apple)
        self.assertEqual((code, out), (1, ""))
        self.assertIn("429", err)
        self.assertFalse(os.path.exists(self.pages))
        self.assertEqual(apple.calls[-1], ("SALES", MONDAY))

    def test_wrong_key_or_no_network_sends_one_request(self):
        for answer, reason in (((401, b""), "answered 401"), (ConnectionError("gaierror"), "could not reach")):
            apple = Apple({k: answer for k in sc.REPORTS})
            code, page, _ = self.run_card(apple)
            self.assertEqual((code, len(apple.calls)), (1, 1))
            self.assertIn(reason, page)

    def test_wrong_sku_is_an_error(self):
        row = sales(MONDAY, (GAME["apple_id"], "renamed-sku", " ", "1F", 5))
        code, _, err = self.run_card(Apple({("SALES", MONDAY): row}))
        self.assertEqual(code, 2)
        self.assertIn("The SKU for Example Game", err)

    def test_wrong_apple_id_is_not_a_zero(self):
        self.write("scorecard-apps.json", [{**PLOW, "apple_id": "1111111112"}])
        code, _, err = self.run_card(Apple({("SALES", MONDAY): sales(MONDAY, (PLOW["apple_id"], "plow-sku", " ", "7F", 5))}))
        self.assertEqual(code, 2)
        self.assertIn("The Apple ID for Example Plow", err)
        shutil.rmtree(self.cache)
        # With no sales row to compare, the page says the app is nowhere.
        day = events(MONDAY, (PLOW["apple_id"], "Cancel", " ", 1))
        self.assertIn("Check its Apple ID", self.run_card(Apple({("SUBSCRIPTION_EVENT", MONDAY): day}))[1])
        self.write("scorecard-apps.json", [PLOW])
        self.assertNotIn("Check its Apple ID", self.run_card(Apple({("SUBSCRIPTION_EVENT", MONDAY): day}))[1])

    def test_the_apple_id_note_is_not_shown_wrongly(self):
        self.assertNotIn("Check its Apple ID", self.run_card(Apple({k: (401, b"") for k in sc.REPORTS}))[1])
        # A week of nothing but purchases, one of them with the app's own SKU as its product ID.
        self.write("scorecard-apps.json", [GAME])
        day = sales(MONDAY, ("333", "pack", "game-sku", "IA1", 4), ("334", "game-sku", "game-sku", "IA1", 1))
        code, page, _ = self.run_card(Apple({("SALES", MONDAY): day}))
        self.assertEqual((code, self.row(page, "Pack purchases", "Example Game")[0]), (0, "5"))
        self.assertNotIn("Check its Apple ID", page)

    def test_cached_days_still_count_after_a_refusal(self):
        day = sales(MONDAY, (PLOW["apple_id"], "plow-sku", " ", "1F", 5))
        self.run_card(Apple({("SALES", MONDAY): day}))
        self.write("scorecard-apps.json", [{**PLOW, "rows": ["downloads"]}])
        code, page, _ = self.run_card(Apple({("SALES", MONDAY - timedelta(days=28)): (401, b"")}))
        self.assertEqual(code, 1)
        self.assertNotIn("Mar 2 to", page.split("Missing:")[1])  # Mar 2 was read from the cache


class WeekTests(Base):
    def pick(self, text=None, at=NOW):
        return sc.pick_week(text, at)

    def test_boundaries(self):
        self.assertEqual(self.pick("2026-03-02"), MONDAY)
        self.assertEqual(self.pick("2026-03-08"), MONDAY)
        self.assertEqual(self.pick("2026-03-01"), date(2026, 2, 23))                # across a month
        self.assertEqual(self.pick("2026-01-01"), date(2025, 12, 29))               # across a year
        self.assertEqual(sc.week_title(date(2025, 12, 29)), "Dec 29, 2025 to Jan 4, 2026")
        self.assertEqual(sc.week_title(date(2026, 2, 23)), "Feb 23 to Mar 1, 2026")

    def test_default_week(self):
        at = lambda d, h: datetime(2026, 3, d, h, tzinfo=PACIFIC)
        self.assertEqual(self.pick(at=at(9, 7)), date(2026, 2, 23))  # Monday, too early
        self.assertEqual(self.pick(at=at(9, 8)), MONDAY)
        self.assertEqual(self.pick(at=at(15, 23)), MONDAY)           # the next Sunday

    def test_the_clock_is_read_in_pacific_time(self):
        class Clock(datetime):
            @classmethod
            def now(cls, tz=None):  # Monday in UTC and New York, still Sunday in California
                return datetime(2026, 3, 9, 6, 30, tzinfo=ZoneInfo("UTC")).astimezone(tz)
        with mock.patch.object(sc, "datetime", Clock):
            self.assertEqual(self.run_card(now=None)[0], 2)  # the week of Mar 2 is not over
            self.assertIn("Feb 23 to Mar 1", self.run_card(argv=[], now=None)[1])

    def test_refused(self):
        for argv, text in ((["--week", "2026-03-11"], "not over yet"), (["--week", "March 4"], "takes a date")):
            apple = Apple()
            code, _, err = self.run_card(apple, argv)
            self.assertEqual((code, apple.calls), (2, []))
            self.assertIn(text, err)
        sunday_night = datetime(2026, 3, 8, 23, tzinfo=PACIFIC)
        self.assertEqual(self.run_card(now=sunday_night)[0], 2)

    def test_the_days_asked_for(self):
        apple = Apple()
        self.run_card(apple)
        days = sorted(d for k, d in apple.calls if k == "SALES")
        self.assertEqual(days, [MONDAY + timedelta(days=i) for i in range(-28, 7)])  # no day twice


class FileTests(Base):
    def test_page_file_is_replaced(self):
        self.run_card()
        path = os.path.join(self.pages, "2026-03-02.md")
        with open(path) as f:
            first = f.read()
        self.assertTrue(first.startswith("# Scorecard: Mar 2 to Mar 8, 2026\n\n## Example Plow\n\n"))
        self.assertLess(first.index("Trials started"), first.index("Downloads"))
        self.run_card(Apple({("SALES", MONDAY): sales(MONDAY, (PLOW["apple_id"], "plow-sku", " ", "1F", 5))}))
        with open(path) as f:
            self.assertEqual(self.row(f.read(), "Downloads")[0], "5")
        self.assertEqual(os.listdir(self.pages), ["2026-03-02.md"])

    def test_cache(self):
        day = sales(MONDAY, (PLOW["apple_id"], "plow-sku", " ", "1F", 5))
        self.run_card(Apple({("SALES", MONDAY): day, ("SALES", SUNDAY): NOT_READY}))
        self.assertEqual(os.listdir(self.cache), ["SALES-2026-03-02.tsv.gz"])
        again = Apple()
        self.assertEqual(self.row(self.run_card(again)[1], "Downloads")[0], "5")
        self.assertNotIn(("SALES", MONDAY), again.calls)
        self.assertIn(("SALES", SUNDAY), again.calls)
        # A damaged file is fetched again; a file over 120 days old goes, and nothing else does.
        path = os.path.join(self.cache, "SALES-2026-03-02.tsv.gz")
        with open(path, "wb") as f:
            f.write(b"junk")
        self.assertEqual(self.row(self.run_card(Apple({("SALES", MONDAY): day}))[1], "Downloads")[0], "5")
        for name, days in (("SALES-2025-01-01.tsv.gz", 121), ("SALES-2025-01-02.tsv.gz", 119), ("mine.txt", 999)):
            with open(os.path.join(self.cache, name), "w"):
                pass
            os.utime(os.path.join(self.cache, name), (0, time.time() - days * 86400))
        self.run_card()
        self.assertEqual(sorted(os.listdir(self.cache)),
                         ["SALES-2025-01-02.tsv.gz", "SALES-2026-03-02.tsv.gz", "mine.txt"])

    def test_refuses_a_git_checkout(self):
        repo = os.path.join(self.home, "repo")
        os.makedirs(os.path.join(repo, ".git"))
        for where in (repo, os.path.join(repo, "new", "folder")):
            self.env["SCORECARD_DIR"] = where
            apple = Apple()
            code, _, err = self.run_card(apple)
            self.assertEqual((code, apple.calls), (2, []))
            self.assertIn("inside a git repository", err)
        self.assertEqual(os.listdir(repo), [".git"])
        with self.assertRaises(sc.Fail):
            sc.open_cache(os.path.join(repo, "cache"), time.time())
        self.assertEqual(os.listdir(repo), [".git"])

    def test_only_the_owner_can_read_the_files(self):
        self.run_card(Apple({("SALES", MONDAY): sales(MONDAY)}))
        for path in (self.cache, os.path.join(self.cache, "SALES-2026-03-02.tsv.gz"),
                     os.path.join(self.pages, "2026-03-02.md")):
            self.assertEqual(os.stat(path).st_mode & 0o077, 0, path)

    def test_a_folder_that_cannot_be_made(self):
        self.env["SCORECARD_DIR"] = self.key  # a file
        code, _, err = self.run_card()
        self.assertEqual(code, 1)
        self.assertIn("Could not read or write a file: ", err)  # run_card checks the key path is hidden

    def test_no_bytecode_beside_the_script(self):
        copy = os.path.join(self.home, "bin")
        os.mkdir(copy)
        for name in ("asc.py", "scorecard.py"):
            shutil.copy(os.path.join(HERE, "..", "bin", name), copy)
        env = {k: v for k, v in os.environ.items() if not k.startswith("PYTHON")}
        run = subprocess.run([sys.executable, os.path.join(copy, "scorecard.py"), "--dry-run"],
                             env={**env, "HOME": self.home}, capture_output=True)
        self.assertEqual(run.returncode, 0)
        self.assertEqual(sorted(os.listdir(copy)), ["asc.py", "scorecard.py"])


class ConfigTests(Base):
    def refused(self, text):
        apple = Apple()
        code, _, err = self.run_card(apple)
        self.assertEqual((code, apple.calls), (2, []))
        self.assertIn(text, err)

    def test_credentials(self):
        good = {**SECRETS, "key_path": self.key}
        for change, text in (({"vendor_number": ""}, "vendor_number"), ({"vendor_number": "8765432187654321"}, "8 or 9"),
                             ({"vendor_number": "8765432"}, "8 or 9"),
                             ({"key_id": ""}, "key_id"), ({"key_path": "/nowhere.p8"}, "key file")):
            self.write("reports.json", {**good, **change})
            self.refused(text)
        os.mkdir(os.path.join(self.home, ".git"))
        self.write("reports.json", good)
        self.refused("inside a git repository")

    def test_never_uses_the_app_manager_key(self):
        os.remove(os.path.join(self.conf, "reports.json"))
        self.write("config.json", {"key_id": "A", "issuer_id": "B", "key_path": self.key})
        self.env.update(ASC_KEY_ID="A", ASC_ISSUER_ID="B", ASC_KEY_PATH=self.key,
                        ASC_CONFIG=os.path.join(self.conf, "config.json"))
        self.refused("No credentials: create")
        self.write("elsewhere.json", {**SECRETS, "key_path": self.key})
        self.env["SCORECARD_CONFIG"] = os.path.join(self.conf, "elsewhere.json")
        self.assertEqual(self.run_card()[0], 0)
        creds = sc.load_config(self.env)
        self.assertEqual((creds["key_id"], creds["vendor_number"]), ("KEYIDSECRET", "87654321"))

    def test_apps(self):
        for data, text in (([], "list of apps"), ([{**PLOW, "sku": ""}], "missing: sku"),
                           ([{**PLOW, "apple_id": None}], "missing: apple_id"),
                           ([{**PLOW, "apple_id": "id1111111111"}], "digits only"),
                           ([{**PLOW, "rows": ["download"]}], "needs rows"), ([{**PLOW, "id": 1}], "unknown keys")):
            self.write("scorecard-apps.json", data)
            self.refused(text)
        self.write("scorecard-apps.json", [{**GAME, "rows": ["downloads"]}])
        apple = Apple()
        self.run_card(apple)
        self.assertEqual({k for k, _ in apple.calls}, {"SALES"})


class RequestTests(Base):
    def test_dry_run(self):
        for name in ("reports.json", None):
            if name:
                os.remove(os.path.join(self.conf, name))
            out = io.StringIO()
            self.assertEqual(sc.main(["--dry-run", "--week", "2026-03-04"], env=self.env, get=None, out=out, now=NOW), 0)
            lines = out.getvalue().splitlines()
            self.assertEqual(len(lines), 35 + 35 + 1)
            self.assertEqual(lines[0], "GET https://api.appstoreconnect.apple.com/v1/salesReports?filter[vendorNumber]="
                             "{vendor-number}&filter[reportType]=SALES&filter[reportSubType]=SUMMARY&filter[frequency]="
                             "DAILY&filter[reportDate]=2026-02-02&filter[version]=1_0")
            # The per-customer report is never asked for.
            self.assertEqual([l.split("filter[reportType]=")[1] for l in (lines[35], lines[70])], [
                "SUBSCRIPTION_EVENT&filter[reportSubType]=SUMMARY&filter[frequency]=DAILY&filter[reportDate]=2026-02-02"
                "&filter[version]=1_3",
                "SUBSCRIPTION&filter[reportSubType]=SUMMARY&filter[frequency]=DAILY&filter[reportDate]=2026-03-08"
                "&filter[version]=1_3"])
            self.assertEqual({l.split("filter[reportType]=")[1].split("&")[0] for l in lines},
                             {"SALES", "SUBSCRIPTION_EVENT", "SUBSCRIPTION"})
        self.assertFalse(os.path.exists(self.cache))
        self.write("scorecard-apps.json", [GAME])
        out = io.StringIO()
        sc.main(["--dry-run", "--week", "2026-03-04"], env=self.env, get=None, out=out, now=NOW)
        self.assertEqual(len(out.getvalue().splitlines()), 35)

    def test_http_get(self):
        seen = []

        def opener(result):
            def open_(req, timeout):
                seen.append(req)
                if isinstance(result, Exception):
                    raise result
                return result
            return mock.patch.object(sc.asc, "OPENER", mock.Mock(open=open_))
        url = sc.report_url("SALES", MONDAY, SECRETS["vendor_number"])
        resp = mock.MagicMock(status=200)
        resp.__enter__.return_value = resp
        resp.read.return_value = b"gz"
        with opener(resp):
            self.assertEqual(sc.http_get(url, "TOKEN"), (200, b"gz"))
        self.assertEqual((seen[0].get_method(), seen[0].get_header("Authorization"), seen[0].data),
                         ("GET", "Bearer TOKEN", None))
        with opener(urllib.error.HTTPError(url, 404, "x", {}, io.BytesIO(NO_SALES[1]))):
            self.assertEqual(sc.http_get(url, "TOKEN"), NO_SALES)
        for error in (urllib.error.URLError(OSError(url + "TOKEN")), TimeoutError(url),
                      sc.http.client.InvalidURL(url), sc.http.client.IncompleteRead(b"")):
            with opener(error), self.assertRaises(ConnectionError) as caught:
                sc.http_get(url, "TOKEN")
            self.assertNotIn(SECRETS["vendor_number"], str(caught.exception))
            self.assertNotIn("TOKEN", str(caught.exception))

    def test_apples_words_cannot_carry_a_secret(self):
        detail = " ".join(SECRETS.values()) + " " + self.key
        body = json.dumps({"errors": [{"detail": detail}]}).encode()
        page = self.run_card(Apple({"SALES": (400, body)}))[1]  # run_card looks for every secret
        self.assertIn("answered 400: (hidden) (hidden) (hidden) (hidden)", page)

    def test_a_secret_is_hidden_before_the_text_is_cut(self):
        body = json.dumps({"errors": [{"detail": "x" * 295 + SECRETS["vendor_number"] + "y" * 400}]}).encode()
        page = self.run_card(Apple({"SALES": (400, body)}))[1]
        self.assertIn("x" * 295 + "(hidd\n", page)

    def test_a_secret_inside_another_is_hidden_whole(self):
        self.write("reports.json", {**SECRETS, "key_id": "KEY", "issuer_id": "KEYLONGER", "key_path": self.key})
        body = json.dumps({"errors": [{"detail": "KEYLONGER"}]}).encode()
        self.assertIn("answered 400: (hidden)\n", self.run_card(Apple({"SALES": (400, body)}))[1])

    def test_a_secret_is_hidden_in_an_error(self):
        with mock.patch.object(sc, "load_apps", mock.Mock(side_effect=sc.Fail(" ".join(SECRETS.values())))):
            self.assertEqual(self.run_card()[2], "(hidden) (hidden) (hidden)\n")

    def test_signs_with_the_named_key(self):
        ec = subprocess.run(["openssl", "ecparam", "-name", "prime256v1", "-genkey", "-noout"],
                            capture_output=True, check=True).stdout
        subprocess.run(["openssl", "pkcs8", "-topk8", "-nocrypt", "-out", self.key], input=ec, check=True)
        sent = []

        def fake(url, token):
            sent.append((url, token))
            return NO_SALES
        with mock.patch.object(sc, "http_get", fake):
            code, _, _ = self.run_card_live()
        self.assertEqual((code, len(sent)), (0, 71))
        self.assertEqual({t.count(".") for _, t in sent}, {2})
        self.assertTrue(all("filter[vendorNumber]=87654321&" in u for u, _ in sent))

    def test_token_is_renewed_before_it_expires(self):
        clock, made = [1_700_000_000.0], []

        def fake(url, token):
            clock[0] += 60  # a slow answer
            return NO_SALES

        def make(creds):
            made.append(clock[0])
            return "t"
        with mock.patch.object(sc, "http_get", fake), mock.patch.object(sc.asc, "make_token", make), \
                mock.patch.object(sc.time, "time", lambda: clock[0]):
            self.assertEqual(self.run_card_live()[0], 0)
        self.assertEqual(len(made), 8)  # 71 minutes, one token per 10 requests
        self.assertTrue(all(b - a <= sc.asc.TOKEN_SECONDS for a, b in zip(made, made[1:])))

    def run_card_live(self):
        out, err = io.StringIO(), io.StringIO()
        with redirect_stderr(err):
            return sc.main(["--week", "2026-03-04"], env=self.env, out=out, now=NOW), out.getvalue(), err.getvalue()


if __name__ == "__main__":
    unittest.main()
