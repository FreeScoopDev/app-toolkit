#!/usr/bin/env python3
"""Tests for bin/asc.py. No network: requests go to a fake that records them.
Run: python3 tests/test_asc.py"""
import base64
import importlib.util
import io
import json
import os
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stderr

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("asc", os.path.join(HERE, "..", "bin", "asc.py"))
asc = importlib.util.module_from_spec(spec)
sys.dont_write_bytecode = True
spec.loader.exec_module(asc)

BASE = asc.BASE


class Fake:
    """Answers requests from a route table and records every one.
    routes: list of (method, url-substring, answer); first match wins."""

    def __init__(self, routes):
        self.routes = routes
        self.calls = []

    def __call__(self, method, url, body):
        self.calls.append((method, url, body))
        for m, part, answer in self.routes:
            if m == method and part in url:
                return answer(body) if callable(answer) else answer
        raise AssertionError(f"unexpected request {method} {url}")

    def writes(self):
        return [c for c in self.calls if c[0] != "GET"]


def run(argv, routes=None, env=None):
    fake = Fake(routes or [])
    out, err = io.StringIO(), io.StringIO()
    with redirect_stderr(err):
        code = asc.main(argv, env=env or {}, send=fake, out=out)
    return code, out.getvalue(), err.getvalue(), fake


def dry(argv):
    """A dry run gets no send function at all: any attempt to send would crash."""
    out, err = io.StringIO(), io.StringIO()
    with redirect_stderr(err):
        code = asc.main(argv + ["--dry-run"], env={}, send=None, out=out)
    return code, out.getvalue(), err.getvalue()


def item(rtype, rid, **attributes):
    return {"type": rtype, "id": rid, "attributes": attributes}


APP = ("GET", "/v1/apps?filter[bundleId]=com.x.app", {"data": [item("apps", "A1", bundleId="com.x.app", name="X")]})


def version(state="PREPARE_FOR_SUBMISSION"):
    return ("GET", "/v1/apps/A1/appStoreVersions",
            {"data": [item("appStoreVersions", "V1", versionString="2.0", platform="IOS", appVersionState=state)]})


def locs(whats_new="Old notes", promo="Old promo", extra=False):
    data = [item("appStoreVersionLocalizations", "L1", locale="en-US", whatsNew=whats_new, promotionalText=promo)]
    if extra:
        data.append(item("appStoreVersionLocalizations", "L2", locale="fr-FR", whatsNew="Vieux", promotionalText=""))
    return ("GET", "/v1/appStoreVersions/V1/appStoreVersionLocalizations", {"data": data})


class TokenTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        cls.key = os.path.join(cls.tmp.name, "AuthKey_TEST.p8")
        cls.pub = os.path.join(cls.tmp.name, "pub.pem")
        ec = subprocess.run(["openssl", "ecparam", "-name", "prime256v1", "-genkey", "-noout"],
                            capture_output=True, check=True).stdout
        subprocess.run(["openssl", "pkcs8", "-topk8", "-nocrypt", "-out", cls.key], input=ec, check=True)
        subprocess.run(["openssl", "ec", "-in", cls.key, "-pubout", "-out", cls.pub], capture_output=True, check=True)

    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    def creds(self):
        return {"key_id": "KEYID12345", "issuer_id": "issuer-uuid", "key_path": self.key}

    @staticmethod
    def unb64(text):
        return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))

    def test_token_claims_and_header(self):
        header, payload, sig = asc.make_token(self.creds(), now=1_700_000_000).split(".")
        self.assertEqual(json.loads(self.unb64(header)), {"alg": "ES256", "kid": "KEYID12345", "typ": "JWT"})
        self.assertEqual(json.loads(self.unb64(payload)),
                         {"iss": "issuer-uuid", "iat": 1_700_000_000, "exp": 1_700_000_600, "aud": "appstoreconnect-v1"})
        self.assertEqual(len(self.unb64(sig)), 64)
        self.assertLessEqual(asc.TOKEN_SECONDS, 20 * 60)

    def verify(self, token):
        signing_input, sig = token.rsplit(".", 1)
        raw = self.unb64(sig)

        def der_int(b):
            b = b.lstrip(b"\x00") or b"\x00"
            if b[0] & 0x80:
                b = b"\x00" + b
            return b"\x02" + bytes([len(b)]) + b
        body = der_int(raw[:32]) + der_int(raw[32:])
        der = b"\x30" + bytes([len(body)]) + body
        sig_file = os.path.join(self.tmp.name, "sig.der")
        with open(sig_file, "wb") as f:
            f.write(der)
        return subprocess.run(["openssl", "dgst", "-sha256", "-verify", self.pub, "-signature", sig_file],
                              input=signing_input.encode(), capture_output=True).returncode == 0

    def test_signature_verifies_and_tampering_fails(self):
        for now in range(1_700_000_000, 1_700_000_020):  # several signatures: r and s lengths vary
            token = asc.make_token(self.creds(), now=now)
            self.assertTrue(self.verify(token))
        header, payload, sig = token.split(".")
        forged = asc.b64url(json.dumps({"iss": "someone-else"}).encode())
        self.assertFalse(self.verify(".".join([header, forged, sig])))

    def test_der_to_raw(self):
        r, s = 1, (1 << 255) + 5  # short r, and s with its top bit set (DER pads it with a zero byte)
        sb = b"\x00" + s.to_bytes(32, "big")
        der = b"\x30" + bytes([3 + 2 + len(sb)]) + b"\x02\x01\x01" + b"\x02" + bytes([len(sb)]) + sb
        self.assertEqual(asc.der_to_raw(der), r.to_bytes(32, "big") + s.to_bytes(32, "big"))
        for junk in (b"", b"\x30\x00", b"\x31" + der[1:], der + b"\x00", der[:-1]):
            with self.assertRaises(asc.Fail):
                asc.der_to_raw(junk)

    def test_live_path_uses_the_token_and_never_prints_credentials(self):
        env = {"ASC_KEY_ID": "KEYID12345", "ASC_ISSUER_ID": "issuer-uuid", "ASC_KEY_PATH": self.key}
        seen, clock = [], [1_700_000_000.0]
        real_send, real_time = asc.http_send, asc.time.time

        def fake_send(method, url, body, token):
            seen.append(token)
            if len(seen) == 1:
                clock[0] += asc.TOKEN_SECONDS - 30  # the next request is too close to expiry: a new token
                return {"data": [item("apps", "A1", bundleId="com.x.app")]}
            raise asc.Fail(asc.describe_http_error(method, url, 401, '{"errors":[{"code":"NOT_AUTHORIZED","detail":"no"}]}'), 1)
        asc.http_send, asc.time.time = fake_send, lambda: clock[0]
        try:
            out, err = io.StringIO(), io.StringIO()
            with redirect_stderr(err):
                code = asc.main(["versions", "com.x.app"], env=env, out=out)
        finally:
            asc.http_send, asc.time.time = real_send, real_time
        self.assertEqual(code, 1)
        self.assertEqual(len(seen), 2)
        self.assertNotEqual(seen[0], seen[1])
        self.assertTrue(all(self.verify(t) for t in seen))
        text = out.getvalue() + err.getvalue()
        self.assertIn("HTTP 401", text)
        for secret in ("KEYID12345", "issuer-uuid", self.key, seen[0], seen[1], seen[0].split(".")[2]):
            self.assertNotIn(secret, text)

    def test_bad_key_is_reported_without_details(self):
        bad = os.path.join(self.tmp.name, "bad.p8")
        with open(bad, "w") as f:
            f.write("not a key")
        with self.assertRaises(asc.Fail) as cm:
            asc.make_token({**self.creds(), "key_path": bad})
        self.assertEqual(cm.exception.code, 2)
        self.assertNotIn("KEYID12345", str(cm.exception))


class CredentialTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.d = self.tmp.name
        self.key = os.path.join(self.d, "k.p8")
        open(self.key, "w").close()

    def fails(self, env, code=2):
        with self.assertRaises(asc.Fail) as cm:
            asc.load_credentials(env)
        self.assertEqual(cm.exception.code, code)
        return str(cm.exception)

    def test_environment(self):
        got = asc.load_credentials({"ASC_KEY_ID": "K", "ASC_ISSUER_ID": "I", "ASC_KEY_PATH": self.key})
        self.assertEqual(got, {"key_id": "K", "issuer_id": "I", "key_path": self.key})

    def test_partial_environment_is_refused(self):
        self.assertIn("ASC_ISSUER_ID", self.fails({"ASC_KEY_ID": "K", "ASC_KEY_PATH": self.key}))

    def test_config_file(self):
        cfg = os.path.join(self.d, "config.json")
        with open(cfg, "w") as f:
            json.dump({"key_id": "K", "issuer_id": "I", "key_path": self.key}, f)
        self.assertEqual(asc.load_credentials({"ASC_CONFIG": cfg})["issuer_id"], "I")
        with open(cfg, "w") as f:
            json.dump({"key_id": "K", "key_path": self.key}, f)
        self.assertIn("issuer_id", self.fails({"ASC_CONFIG": cfg}))

    def test_no_credentials(self):
        self.fails({"ASC_CONFIG": os.path.join(self.d, "missing.json")})

    def test_missing_key_file(self):
        self.fails({"ASC_KEY_ID": "K", "ASC_ISSUER_ID": "I", "ASC_KEY_PATH": os.path.join(self.d, "nope.p8")})

    def test_config_or_key_inside_a_repo_is_refused(self):
        repo = os.path.join(self.d, "repo")
        os.makedirs(os.path.join(repo, ".git"))
        os.makedirs(os.path.join(repo, "sub"))
        inside_key = os.path.join(repo, "sub", "k.p8")
        open(inside_key, "w").close()
        msg = self.fails({"ASC_KEY_ID": "K", "ASC_ISSUER_ID": "I", "ASC_KEY_PATH": inside_key})
        self.assertIn("git repository", msg)
        cfg = os.path.join(repo, "config.json")
        with open(cfg, "w") as f:
            json.dump({"key_id": "K", "issuer_id": "I", "key_path": self.key}, f)
        self.assertIn("git repository", self.fails({"ASC_CONFIG": cfg}))
        # a worktree's .git is a file, not a folder
        wt = os.path.join(self.d, "wt")
        os.makedirs(wt)
        open(os.path.join(wt, ".git"), "w").close()
        open(os.path.join(wt, "k.p8"), "w").close()
        self.fails({"ASC_KEY_ID": "K", "ASC_ISSUER_ID": "I", "ASC_KEY_PATH": os.path.join(wt, "k.p8")})

    def test_live_run_without_credentials_exits_2_and_sends_nothing(self):
        err = io.StringIO()
        with redirect_stderr(err):
            code = asc.main(["apps"], env={"ASC_CONFIG": os.path.join(self.d, "missing.json")}, out=io.StringIO())
        self.assertEqual(code, 2)


class RequestTests(unittest.TestCase):
    def test_build_url(self):
        self.assertEqual(asc.build_url("/v1/apps", {"filter[bundleId]": "com.x.app", "limit": 200}),
                         BASE + "/v1/apps?filter[bundleId]=com.x.app&limit=200")
        self.assertEqual(asc.build_url("/v1/apps", {"filter[name]": "A & B"}), BASE + "/v1/apps?filter[name]=A%20%26%20B")
        self.assertEqual(asc.build_url("https://elsewhere/next"), "https://elsewhere/next")

    def test_resource(self):
        self.assertEqual(asc.resource("t", {"a": 1}, {"app": ("apps", "9")}, rid="5"),
                         {"data": {"type": "t", "id": "5", "attributes": {"a": 1},
                                   "relationships": {"app": {"data": {"type": "apps", "id": "9"}}}}})
        self.assertEqual(asc.resource("t"), {"data": {"type": "t"}})

    def test_pagination_follows_next_links(self):
        fake = Fake([("GET", "/v1/apps/page2", {"data": [{"id": "2"}]}),
                     ("GET", "/v1/apps", {"data": [{"id": "1"}], "links": {"next": BASE + "/v1/apps/page2"}})])
        got = asc.Api(send=fake).get_all("/v1/apps")
        self.assertEqual([i["id"] for i in got["data"]], ["1", "2"])

    def test_pagination_never_leaves_apples_host(self):
        for nxt in ("https://evil.example/v1/apps", BASE + ".evil.example/x", "http://api.appstoreconnect.apple.com/x"):
            fake = Fake([("GET", "/v1/apps", {"data": [], "links": {"next": nxt}})])
            with self.assertRaises(asc.Fail):
                asc.Api(send=fake).get_all("/v1/apps")
            self.assertEqual(len(fake.calls), 1)

    def sent(self, answer):
        """Runs http_send against a fake opener; returns (result or Fail, the Request it was given)."""
        seen = []

        class Opener:
            def open(self, req, timeout=None):
                seen.append(req)
                if isinstance(answer, Exception):
                    raise answer
                return io.BytesIO(answer)
        real, asc.OPENER = asc.OPENER, Opener()
        try:
            try:
                return asc.http_send("POST", BASE + "/v1/x", {"a": 1}, "TOKEN.abc.def"), seen[0]
            except asc.Fail as e:
                return e, seen[0]
        finally:
            asc.OPENER = real

    def test_http_send_builds_the_request(self):
        got, req = self.sent(b'{"data": {"id": "1"}}')
        self.assertEqual(got, {"data": {"id": "1"}})
        self.assertEqual((req.get_method(), req.full_url, json.loads(req.data)), ("POST", BASE + "/v1/x", {"a": 1}))
        self.assertEqual(req.get_header("Authorization"), "Bearer TOKEN.abc.def")
        self.assertEqual(req.get_header("Content-type"), "application/json")
        self.assertEqual(self.sent(b"")[0], {})

    def test_http_send_failures_are_reported_without_the_token(self):
        import urllib.error
        http = urllib.error.HTTPError(BASE + "/v1/x", 401, "no", {}, io.BytesIO(b'{"errors":[{"code":"NOT_AUTHORIZED","detail":"d"}]}'))
        for answer, expect in ((http, "HTTP 401"), (urllib.error.URLError("dns"), "could not reach"),
                               (TimeoutError("slow"), "connection failed"), (b"<html>", "not JSON")):
            got, _ = self.sent(answer)
            self.assertIsInstance(got, asc.Fail, expect)
            self.assertEqual(got.code, 1)
            self.assertIn(expect, str(got))
            self.assertNotIn("TOKEN", str(got))

    def test_redirects_are_refused(self):
        self.assertTrue(any(isinstance(h, asc.NoRedirect) for h in asc.OPENER.handlers))
        import urllib.request
        req = urllib.request.Request(BASE + "/v1/x")
        self.assertIsNone(asc.NoRedirect().redirect_request(req, None, 302, "Found", {}, "https://elsewhere.example/"))

    def test_http_error_text(self):
        text = asc.describe_http_error("POST", "u", 403, json.dumps(
            {"errors": [{"code": "FORBIDDEN_ERROR", "detail": "no access"}]}))
        self.assertIn("FORBIDDEN_ERROR: no access", text)
        self.assertIn("role", text)


class ReadTests(unittest.TestCase):
    def test_apps(self):
        code, out, _, fake = run(["apps"], [("GET", "/v1/apps", {"data": [item("apps", "A1", bundleId="com.x.app", name="X")]})])
        self.assertEqual(code, 0)
        self.assertIn("com.x.app", out)
        self.assertEqual(fake.calls[0][1], BASE + "/v1/apps?sort=name&limit=200")

    def test_find_app_wants_an_exact_match(self):
        code, _, err, _ = run(["versions", "com.x.app"], [("GET", "/v1/apps", {"data": [
            item("apps", "A1", bundleId="com.x.app.watch"), item("apps", "A2", bundleId="com.x.appclip")]})])
        self.assertEqual(code, 1)
        self.assertIn("found 0", err)

    def test_numeric_app_needs_no_lookup(self):
        code, out, _, fake = run(["versions", "12345"], [("GET", "/v1/apps/12345/appStoreVersions", {"data": [
            item("appStoreVersions", "V", versionString="2.0", platform="IOS", appVersionState="READY_FOR_DISTRIBUTION")]})])
        self.assertEqual(code, 0)
        self.assertEqual(len(fake.calls), 1)
        self.assertIn("READY_FOR_DISTRIBUTION", out)

    def test_builds_show_the_xcode_cloud_commit(self):
        run_item = item("ciBuildRuns", "R1", number=41, sourceCommit={"commitSha": "abc123"})
        run_item["relationships"] = {"builds": {"data": []}}  # what Apple really returns in the list
        other = item("ciBuildRuns", "R9", number=39, sourceCommit={"commitSha": "zzz999"})  # no listed build: not asked
        same_number = item("ciBuildRuns", "R2", number=40, sourceCommit={"commitSha": "wrong1"})  # made another build
        code, out, _, fake = run(["builds", "com.x.app"], [
            APP,
            ("GET", "/v1/builds", {"data": [item("builds", "B1", version="41", processingState="VALID", expired=False),
                                             item("builds", "B0", version="40", processingState="VALID", expired=False)]}),
            ("GET", "/v1/ciProducts?", {"data": [item("ciProducts", "P1")]}),
            ("GET", "/v1/ciProducts/P1/buildRuns", {"data": [run_item, same_number, other]}),
            ("GET", "/v1/ciBuildRuns/R1/builds", {"data": [item("builds", "B1", version="41")]}),
            ("GET", "/v1/ciBuildRuns/R2/builds", {"data": [item("builds", "BX", version="40")]})])
        self.assertEqual(code, 0)
        rows = {line.split()[0]: line for line in out.splitlines()}
        self.assertTrue(rows["41"].rstrip().endswith("abc123"))
        self.assertTrue(rows["40"].rstrip().endswith("-"))
        self.assertNotIn("/v1/ciBuildRuns/R9/builds", " ".join(u for _, u, _ in fake.calls))
        code, out, _ = dry(["builds", "com.x.app"])
        self.assertIn("GET " + BASE + "/v1/ciBuildRuns/{build-run-id}/builds", out)
        self.assertIn("filter[app]=A1&sort=-uploadedDate&limit=10", fake.calls[1][1])

    def test_feedback_leaves_out_email(self):
        fb = item("betaFeedbackScreenshotSubmissions", "F1", createdDate="2026-12-01T00:00:00Z", comment="Button\nbroken",
                  email="tester@example.com", deviceModel="iPhone17,1", osVersion="27.1")
        fb["relationships"] = {"build": {"data": {"type": "builds", "id": "B1"}}}
        code, out, _, _ = run(["testflight-feedback", "com.x.app"], [
            APP,
            ("GET", "betaFeedbackScreenshotSubmissions", {"data": [fb], "included": [item("builds", "B1", version="41")]}),
            ("GET", "betaFeedbackCrashSubmissions", {"data": []})])
        self.assertEqual(code, 0)
        self.assertIn("Button broken", out)
        self.assertIn(" 41 ", out)
        self.assertNotIn("tester@example.com", out)

    def test_whats_new(self):
        code, out, _, _ = run(["whats-new", "com.x.app", "2.0"], [APP, version(), locs()])
        self.assertEqual(code, 0)
        self.assertIn("| Old notes", out)
        self.assertIn("| Old promo", out)


class WriteTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)

    def file(self, text, name="f.txt"):
        path = os.path.join(self.tmp.name, name)
        with open(path, "w", encoding="utf-8") as f:
            f.write(text)
        return path

    def test_every_write_command_has_yes_and_dry_run(self):
        parser = asc.build_parser()
        sub = next(a for a in parser._actions if isinstance(a, asc.argparse._SubParsersAction))
        writes = {n for n, p in sub.choices.items() if p.get_default("write")}
        self.assertEqual(writes, {"create-version", "set-whats-new", "set-promo-text", "attach-build", "start-build",
                                  "submit", "achievements", "leaderboards", "set-what-to-test"})
        for name, p in sub.choices.items():
            flags = {s for a in p._actions for s in a.option_strings}
            self.assertIn("--dry-run", flags, name)
            self.assertEqual("--yes" in flags, name in writes, name)

    def test_create_version(self):
        routes = [APP, ("GET", "/v1/apps/A1/appStoreVersions", {"data": []}),
                  ("POST", "/v1/appStoreVersions", {"data": {"id": "V9"}})]
        code, out, err, fake = run(["create-version", "com.x.app", "2.1"], routes)
        self.assertEqual((code, fake.writes()), (3, []))
        self.assertIn("create IOS version 2.1", out)
        self.assertIn("--yes", err)
        code, _, _, fake = run(["create-version", "com.x.app", "2.1", "--yes"], routes)
        self.assertEqual(code, 0)
        self.assertEqual(fake.writes(), [("POST", BASE + "/v1/appStoreVersions", {"data": {
            "type": "appStoreVersions", "attributes": {"platform": "IOS", "versionString": "2.1"},
            "relationships": {"app": {"data": {"type": "apps", "id": "A1"}}}}})])

    def test_create_version_refuses_an_existing_one(self):
        code, _, err, fake = run(["create-version", "com.x.app", "2.0", "--yes"], [APP, version()])
        self.assertEqual((code, fake.writes()), (1, []))
        self.assertIn("already exists", err)

    def test_set_whats_new(self):
        f = self.file("New notes\n")
        routes = [APP, version(), locs(), ("PATCH", "/v1/appStoreVersionLocalizations/L1", {"data": {"id": "L1"}})]
        code, out, _, fake = run(["set-whats-new", "com.x.app", "2.0", "--file", f], routes)
        self.assertEqual((code, fake.writes()), (3, []))
        self.assertIn("| Old notes", out)
        self.assertIn("| New notes", out)
        code, _, _, fake = run(["set-whats-new", "com.x.app", "2.0", "--file", f, "--yes"], routes)
        self.assertEqual(code, 0)
        self.assertEqual(fake.writes(), [("PATCH", BASE + "/v1/appStoreVersionLocalizations/L1", {"data": {
            "type": "appStoreVersionLocalizations", "id": "L1", "attributes": {"whatsNew": "New notes"}}})])

    def test_set_whats_new_guards(self):
        f = self.file("New notes")
        code, _, err, fake = run(["set-whats-new", "com.x.app", "2.0", "--file", f, "--yes"],
                                 [APP, version("READY_FOR_DISTRIBUTION"), locs()])
        self.assertEqual((code, fake.writes()), (1, []))
        code, _, err, fake = run(["set-whats-new", "com.x.app", "2.0", "--file", f, "--yes"],
                                 [APP, version(), locs(extra=True)])
        self.assertEqual((code, fake.writes()), (2, []))
        self.assertIn("--locale", err)
        code, out, _, fake = run(["set-whats-new", "com.x.app", "2.0", "--file", self.file("Old notes", "same.txt"), "--yes"],
                                 [APP, version(), locs()])
        self.assertEqual((code, fake.writes()), (0, []))
        self.assertIn("Nothing to do", out)
        code, _, err, fake = run(["set-whats-new", "com.x.app", "2.0", "--file", self.file("x" * 4001, "long.txt"), "--yes"])
        self.assertEqual((code, fake.calls), (2, []))
        code, _, _, fake = run(["set-whats-new", "com.x.app", "2.0", "--file", self.file("  \n", "empty.txt"), "--yes"])
        self.assertEqual((code, fake.calls), (2, []))

    def test_set_promo_text_works_on_a_live_version_and_limits_length(self):
        routes = [APP, version("READY_FOR_DISTRIBUTION"), locs(extra=True),
                  ("PATCH", "/v1/appStoreVersionLocalizations/L2", {"data": {"id": "L2"}})]
        code, _, _, fake = run(["set-promo-text", "com.x.app", "2.0", "--file", self.file("Promo"), "--locale", "fr-FR", "--yes"],
                               routes)
        self.assertEqual(code, 0)
        self.assertEqual(fake.writes()[0][2]["data"], {"type": "appStoreVersionLocalizations", "id": "L2",
                                                       "attributes": {"promotionalText": "Promo"}})
        code, _, _, fake = run(["set-promo-text", "com.x.app", "2.0", "--file", self.file("x" * 171, "long.txt"), "--yes"])
        self.assertEqual((code, fake.calls), (2, []))

    def build_routes(self, attached="B0", state="VALID", expired=False):
        return [APP, version(),
                ("GET", "/v1/builds", {"data": [item("builds", "B1", version="41", processingState=state, expired=expired)]}),
                ("GET", "/v1/appStoreVersions/V1/build",
                 {"data": item("builds", attached, version="40" if attached == "B0" else "41") if attached else None}),
                ("PATCH", "/v1/appStoreVersions/V1/relationships/build", {})]

    def test_attach_build(self):
        argv = ["attach-build", "com.x.app", "2.0", "--build", "41"]
        code, out, _, fake = run(argv, self.build_routes())
        self.assertEqual((code, fake.writes()), (3, []))
        self.assertIn("40 -> 41", out)
        code, _, _, fake = run(argv + ["--yes"], self.build_routes())
        self.assertEqual(code, 0)
        self.assertEqual(fake.writes(), [("PATCH", BASE + "/v1/appStoreVersions/V1/relationships/build",
                                          {"data": {"type": "builds", "id": "B1"}})])
        self.assertIn("filter[version]=41&filter[preReleaseVersion.version]=2.0", fake.calls[2][1])

    def test_attach_build_guards(self):
        argv = ["attach-build", "com.x.app", "2.0", "--build", "41", "--yes"]
        for routes in (self.build_routes(state="PROCESSING"), self.build_routes(expired=True)):
            code, _, _, fake = run(argv, routes)
            self.assertEqual((code, fake.writes()), (1, []))
        code, out, _, fake = run(argv, self.build_routes(attached="B1"))
        self.assertEqual((code, fake.writes()), (0, []))
        code, _, _, fake = run(argv, [APP, version("WAITING_FOR_REVIEW")])
        self.assertEqual((code, fake.writes()), (1, []))

    def submit_routes(self, state="PREPARE_FOR_SUBMISSION", attached="41", subs=()):
        return [APP, version(state),
                ("GET", "/v1/appStoreVersions/V1/build", {"data": item("builds", "B1", version=attached) if attached else None}),
                locs(),
                ("GET", "/v1/reviewSubmissions", {"data": list(subs)}),
                ("POST", "/v1/reviewSubmissions", {"data": {"id": "S1"}}),
                ("POST", "/v1/reviewSubmissionItems", {"data": {"id": "I1"}}),
                ("PATCH", "/v1/reviewSubmissions/", {"data": {"id": "S1"}})]

    def test_submit(self):
        argv = ["submit", "com.x.app", "2.0", "--build", "41"]
        code, out, _, fake = run(argv, self.submit_routes())
        self.assertEqual((code, fake.writes()), (3, []))
        self.assertIn("build 41", out)
        self.assertIn("| Old notes", out)
        code, _, _, fake = run(argv + ["--yes"], self.submit_routes())
        self.assertEqual(code, 0)
        self.assertEqual(fake.writes(), [
            ("POST", BASE + "/v1/reviewSubmissions", {"data": {"type": "reviewSubmissions", "attributes": {"platform": "IOS"},
                                                               "relationships": {"app": {"data": {"type": "apps", "id": "A1"}}}}}),
            ("POST", BASE + "/v1/reviewSubmissionItems", {"data": {"type": "reviewSubmissionItems", "relationships": {
                "reviewSubmission": {"data": {"type": "reviewSubmissions", "id": "S1"}},
                "appStoreVersion": {"data": {"type": "appStoreVersions", "id": "V1"}}}}}),
            ("PATCH", BASE + "/v1/reviewSubmissions/S1", {"data": {"type": "reviewSubmissions", "id": "S1",
                                                                   "attributes": {"submitted": True}}})])

    def test_submit_requires_build_and_it_must_match(self):
        err = io.StringIO()
        with redirect_stderr(err), self.assertRaises(SystemExit):
            asc.main(["submit", "com.x.app", "2.0", "--yes"], env={}, send=Fake([]), out=io.StringIO())
        argv = ["submit", "com.x.app", "2.0", "--build", "41", "--yes"]
        code, _, err, fake = run(argv, self.submit_routes(attached="40"))
        self.assertEqual((code, fake.writes()), (1, []))
        self.assertIn("does not match", err)
        code, _, _, fake = run(argv, self.submit_routes(attached=None))
        self.assertEqual((code, fake.writes()), (1, []))
        code, _, _, fake = run(argv, self.submit_routes(state="WAITING_FOR_REVIEW"))
        self.assertEqual((code, fake.writes()), (1, []))

    def test_submit_and_open_submissions(self):
        argv = ["submit", "com.x.app", "2.0", "--build", "41", "--yes"]
        busy = item("reviewSubmissions", "S0", state="WAITING_FOR_REVIEW")
        busy["relationships"] = {"items": {"data": [{"type": "reviewSubmissionItems", "id": "I0"}]}}
        code, _, err, fake = run(argv, self.submit_routes(subs=[busy]))
        self.assertEqual((code, fake.writes()), (1, []))
        self.assertIn("already open", err)
        empty = item("reviewSubmissions", "S0", state="READY_FOR_REVIEW")
        empty["relationships"] = {"items": {"data": []}}
        code, _, _, fake = run(argv, self.submit_routes(subs=[empty]))
        self.assertEqual(code, 0)
        self.assertEqual([(m, u.replace(BASE, "")) for m, u, _ in fake.writes()],
                         [("POST", "/v1/reviewSubmissionItems"), ("PATCH", "/v1/reviewSubmissions/S0")])

    def test_submit_reuses_only_a_provably_empty_draft(self):
        argv = ["submit", "com.x.app", "2.0", "--build", "41", "--yes"]
        full = item("reviewSubmissions", "S0", state="READY_FOR_REVIEW")
        full["relationships"] = {"items": {"data": [{"type": "reviewSubmissionItems", "id": "I0"}]}}
        unknown = item("reviewSubmissions", "S0", state="READY_FOR_REVIEW")
        unknown["relationships"] = {"items": {"links": {"related": "x"}}}
        for sub in (full, unknown):
            code, _, err, fake = run(argv, self.submit_routes(subs=[sub]))
            self.assertEqual((code, fake.writes()), (1, []))
            self.assertIn("already open", err)
        waiting = item("reviewSubmissions", "S0", state="WAITING_FOR_REVIEW")
        waiting["relationships"] = {"items": {"data": []}}
        empty = item("reviewSubmissions", "S1", state="READY_FOR_REVIEW")
        empty["relationships"] = {"items": {"data": []}}
        for subs in ([waiting], [empty, {**empty, "id": "S2"}]):
            code, _, err, fake = run(argv, self.submit_routes(subs=subs))
            self.assertEqual((code, fake.writes()), (1, []))
        code, out, _, fake = run(argv[:-1], self.submit_routes(subs=[empty]))
        self.assertEqual(code, 3)
        self.assertIn("reusing the empty draft submission S1", out)
        code, _, _, fake = run(argv, self.submit_routes())
        self.assertIn("filter[state]=READY_FOR_REVIEW,UNRESOLVED_ISSUES,WAITING_FOR_REVIEW,IN_REVIEW&include=items",
                      [u for m, u, _ in fake.calls if "/v1/reviewSubmissions?" in u][0])

    def test_write_refuses_without_confirm(self):
        fake = Fake([("POST", "/v1/x", {})])
        with self.assertRaises(asc.Fail):
            asc.Api(send=fake).write("POST", "/v1/x", {})
        self.assertEqual(fake.calls, [])

    def start_routes(self, enabled=True):
        flow = item("ciWorkflows", "W1", name="Release Flow", isEnabled=enabled)
        flow["relationships"] = {"repository": {"data": {"type": "scmRepositories", "id": "REPO"}}}
        return [APP, ("GET", "/v1/ciProducts?", {"data": [item("ciProducts", "P1")]}),
                ("GET", "/v1/ciProducts/P1/workflows", {"data": [flow, item("ciWorkflows", "W2", name="CI Tests", isEnabled=True)]}),
                ("GET", "/v1/scmRepositories/REPO/gitReferences", {"data": [
                    item("scmGitReferences", "G0", name="main", kind="TAG"),
                    item("scmGitReferences", "G1", name="main", kind="BRANCH"),
                    item("scmGitReferences", "G2", name="feat/x", kind="BRANCH")]}),
                ("POST", "/v1/ciBuildRuns", {"data": {"id": "RUN", "attributes": {"number": 42}}})]

    def test_start_build(self):
        argv = ["start-build", "com.x.app", "Release Flow"]
        code, out, _, fake = run(argv, self.start_routes())
        self.assertEqual((code, fake.writes()), (3, []))
        code, out, _, fake = run(argv + ["--yes"], self.start_routes())
        self.assertEqual(code, 0)
        self.assertIn("42", out)
        self.assertEqual(fake.writes(), [("POST", BASE + "/v1/ciBuildRuns", {"data": {"type": "ciBuildRuns", "relationships": {
            "workflow": {"data": {"type": "ciWorkflows", "id": "W1"}},
            "sourceBranchOrTag": {"data": {"type": "scmGitReferences", "id": "G1"}}}}})])

    def test_start_build_guards(self):
        for argv, routes in ((["start-build", "com.x.app", "Nope", "--yes"], self.start_routes()),
                             (["start-build", "com.x.app", "Release Flow", "--branch", "gone", "--yes"], self.start_routes()),
                             (["start-build", "com.x.app", "Release Flow", "--yes"], self.start_routes(enabled=False))):
            code, _, _, fake = run(argv, routes)
            self.assertEqual((code, fake.writes()), (1, []))
        argv = ["start-build", "com.x.app", "Release Flow", "--yes"]
        two = self.start_routes()
        two[1] = ("GET", "/v1/ciProducts?", {"data": [item("ciProducts", "P1"), item("ciProducts", "P2")]})
        code, _, _, fake = run(argv, two)
        self.assertEqual((code, fake.writes()), (1, []))
        gone = self.start_routes()
        gone[3] = ("GET", "/v1/scmRepositories/REPO/gitReferences", {"data": [
            item("scmGitReferences", "G1", name="main", kind="BRANCH", isDeleted=True)]})
        code, _, _, fake = run(argv, gone)
        self.assertEqual((code, fake.writes()), (1, []))

    # --- TestFlight What to Test ---
    def wtt_routes(self, loc_list=None, builds=None):
        if builds is None:
            builds = [item("builds", "B1", version="41")]
        if loc_list is None:
            loc_list = [item("betaBuildLocalizations", "T1", locale="en-US", whatsNew="Old steps")]
        return [APP, ("GET", "/v1/builds?", {"data": builds}),
                ("GET", "/v1/builds/B1/betaBuildLocalizations", {"data": loc_list}),
                ("PATCH", "/v1/betaBuildLocalizations/", {"data": {"id": "T1"}}),
                ("POST", "/v1/betaBuildLocalizations", {"data": {"id": "T9"}})]

    def test_what_to_test_reads_each_locale(self):
        locs2 = [item("betaBuildLocalizations", "T2", locale="fr-FR", whatsNew="Testez"),
                 item("betaBuildLocalizations", "T1", locale="en-US", whatsNew="Old steps")]
        code, out, _, fake = run(["what-to-test", "com.x.app", "--build", "41", "--version", "2.0"], self.wtt_routes(locs2))
        self.assertEqual((code, fake.writes()), (0, []))
        self.assertLess(out.index("en-US:"), out.index("fr-FR:"))
        self.assertIn("| Old steps", out)
        self.assertIn("| Testez", out)
        self.assertIn("filter[app]=A1&filter[version]=41&limit=200&filter[preReleaseVersion.version]=2.0", fake.calls[1][1])
        self.assertEqual(fake.calls[2][1], BASE + "/v1/builds/B1/betaBuildLocalizations?limit=200")

    def test_set_what_to_test_patches_the_existing_locale(self):
        argv = ["set-what-to-test", "com.x.app", "--build", "41", "--text", "New steps"]
        code, out, err, fake = run(argv, self.wtt_routes())
        self.assertEqual((code, fake.writes()), (3, []))
        self.assertIn("| Old steps", out)
        self.assertIn("| New steps", out)
        self.assertIn("--yes", err)
        code, out, _, fake = run(argv + ["--yes"], self.wtt_routes())
        self.assertEqual(code, 0)
        self.assertEqual(fake.writes(), [("PATCH", BASE + "/v1/betaBuildLocalizations/T1", {"data": {
            "type": "betaBuildLocalizations", "id": "T1", "attributes": {"whatsNew": "New steps"}}})])
        self.assertIn("updated", out)

    def test_set_what_to_test_posts_a_missing_locale(self):
        argv = ["set-what-to-test", "com.x.app", "--build", "41", "--locale", "fr-FR", "--text", "Testez", "--yes"]
        code, _, _, fake = run(argv, self.wtt_routes())
        self.assertEqual(code, 0)
        self.assertEqual(fake.writes(), [("POST", BASE + "/v1/betaBuildLocalizations", {"data": {
            "type": "betaBuildLocalizations", "attributes": {"locale": "fr-FR", "whatsNew": "Testez"},
            "relationships": {"build": {"data": {"type": "builds", "id": "B1"}}}}})])
        code, _, _, fake = run(argv[:4] + ["--locale", "en-US", "--text", "Steps", "--yes"], self.wtt_routes([]))
        self.assertEqual(code, 0)
        self.assertEqual([(m, b["data"]["attributes"]) for m, _, b in fake.writes()],
                         [("POST", {"locale": "en-US", "whatsNew": "Steps"})])

    def test_set_what_to_test_sends_the_text_byte_for_byte(self):
        text = '- First, "quoted" and \'single\' 🚀\r\n  $HOME and back\\slash\n--yes is text\n\n'
        path = os.path.join(self.tmp.name, "wt.txt")
        with open(path, "w", encoding="utf-8", newline="") as f:
            f.write(text)
        for given in (["--file", path], ["--text=" + text]):
            code, _, _, fake = run(["set-what-to-test", "com.x.app", "--build", "41"] + given + ["--yes"], self.wtt_routes())
            self.assertEqual(code, 0, given)
            self.assertEqual(fake.writes()[0][2]["data"]["attributes"]["whatsNew"], text, given)
        # No local length limit: a long text goes to Apple, which decides.
        code, _, _, fake = run(["set-what-to-test", "com.x.app", "--build", "41", "--text", "x" * 10000, "--yes"],
                               self.wtt_routes())
        self.assertEqual((code, len(fake.writes())), (0, 1))

    def test_set_what_to_test_guards(self):
        base = ["set-what-to-test", "com.x.app", "--build", "41"]
        # Already the same text: no write, says so (ship.sh reads "already matches").
        code, out, _, fake = run(base + ["--text", "Old steps", "--yes"], self.wtt_routes())
        self.assertEqual((code, fake.writes()), (0, []))
        self.assertIn("already matches", out)
        # Text that differs only by a trailing newline is not the same text.
        code, _, _, fake = run(base + ["--text", "Old steps\n", "--yes"], self.wtt_routes())
        self.assertEqual((code, len(fake.writes())), (0, 1))
        # Empty text: refused before any request.
        for empty in ("", "  \n\t"):
            code, _, err, fake = run(base + ["--text=" + empty, "--yes"], self.wtt_routes())
            self.assertEqual((code, fake.calls), (2, []), repr(empty))
            self.assertIn("empty", err)
        code, _, _, fake = run(base + ["--file", self.file("\n\n", "empty.txt"), "--yes"], self.wtt_routes())
        self.assertEqual((code, fake.calls), (2, []))
        # No build with that number; several (then --version is needed).
        code, _, err, fake = run(base + ["--text", "x", "--yes"], self.wtt_routes(builds=[item("builds", "B7", version="410")]))
        self.assertEqual((code, fake.writes()), (1, []))
        self.assertIn("no build 41", err)
        two = [item("builds", "B1", version="41"), item("builds", "B2", version="41")]
        code, _, err, fake = run(base + ["--text", "x", "--yes"], self.wtt_routes(builds=two))
        self.assertEqual((code, fake.writes()), (1, []))
        self.assertIn("--version", err)
        code, _, err, fake = run(base + ["--version", "2.0", "--text", "x", "--yes"], self.wtt_routes(builds=two))
        self.assertEqual((code, fake.writes()), (1, []))
        # Several locales and no --locale; no locale at all and no --locale.
        several = [item("betaBuildLocalizations", "T1", locale="en-US", whatsNew="a"),
                   item("betaBuildLocalizations", "T2", locale="fr-FR", whatsNew="b")]
        code, _, err, fake = run(base + ["--text", "x", "--yes"], self.wtt_routes(several))
        self.assertEqual((code, fake.writes()), (2, []))
        self.assertIn("en-US, fr-FR", err)
        self.assertIn("--locale", err)
        code, _, err, fake = run(base + ["--text", "x", "--yes"], self.wtt_routes([]))
        self.assertEqual((code, fake.writes()), (2, []))
        self.assertIn("no What to Test localization yet; name the locale to add with --locale", err)
        # --locale picks one of several.
        code, _, _, fake = run(base + ["--locale", "fr-FR", "--text", "x", "--yes"], self.wtt_routes(several))
        self.assertEqual((code, [u for _, u, _ in fake.writes()]), (0, [BASE + "/v1/betaBuildLocalizations/T2"]))
        # --text and --file together, or neither, is a usage error.
        for argv in (base + ["--text", "x", "--file", self.file("y")], base):
            with redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                asc.main(argv, env={}, send=Fake([]), out=io.StringIO())

    def test_status_file_says_changed_or_unchanged(self):
        """ship.sh decides "already set" from --status-file, not from the
        output, which echoes the text being set."""
        status = os.path.join(self.tmp.name, "status.txt")

        def run_status(argv, routes):
            if os.path.exists(status):
                os.remove(status)
            code, _, _, _ = run(argv + ["--status-file", status, "--yes"], routes)
            with open(status, encoding="utf-8") as f:
                return code, f.read()
        wn = ["set-whats-new", "com.x.app", "2.0", "--file"]
        patch = ("PATCH", "/v1/appStoreVersionLocalizations/L1", {"data": {"id": "L1"}})
        self.assertEqual(run_status(wn + [self.file("New notes")], [APP, version(), locs(), patch]), (0, "changed\n"))
        # Text that only quotes the phrase is still a change.
        self.assertEqual(run_status(wn + [self.file("Old notes already matches")], [APP, version(), locs(), patch]),
                         (0, "changed\n"))
        self.assertEqual(run_status(wn + [self.file("Old notes", "same.txt")], [APP, version(), locs()]), (0, "unchanged\n"))
        ab = ["attach-build", "com.x.app", "2.0", "--build", "41"]
        self.assertEqual(run_status(ab, self.build_routes()), (0, "changed previous=40\n"))
        self.assertEqual(run_status(ab, self.build_routes(attached=None)), (0, "changed previous=none\n"))
        self.assertEqual(run_status(ab, self.build_routes(attached="B1")), (0, "unchanged\n"))
        wt = ["set-what-to-test", "com.x.app", "--build", "41", "--text"]
        self.assertEqual(run_status(wt + ["New steps"], self.wtt_routes()), (0, "changed\n"))
        self.assertEqual(run_status(wt + ["Old steps"], self.wtt_routes()), (0, "unchanged\n"))
        self.assertEqual(run_status(["set-what-to-test", "com.x.app", "--build", "41", "--locale", "fr-FR", "--text", "T"],
                                    self.wtt_routes()), (0, "changed\n"))
        # A refused write leaves no status.
        os.remove(status)
        code, _, _, _ = run(wn + [self.file("New notes"), "--status-file", status, "--yes"],
                            [APP, version("READY_FOR_DISTRIBUTION"), locs()])
        self.assertEqual((code, os.path.exists(status)), (1, False))

    def test_set_what_to_test_shows_apples_refusal(self):
        def refuse(body):
            raise asc.Fail(asc.describe_http_error("PATCH", BASE + "/v1/betaBuildLocalizations/T1", 409,
                                                   json.dumps({"errors": [{"code": "ENTITY_ERROR.ATTRIBUTE.INVALID",
                                                                           "detail": "whatsNew is too long"}]})), 1)
        routes = self.wtt_routes()
        routes[3] = ("PATCH", "/v1/betaBuildLocalizations/", refuse)
        code, out, err, fake = run(["set-what-to-test", "com.x.app", "--build", "41", "--text", "x", "--yes"], routes)
        self.assertEqual((code, len(fake.writes())), (1, 1))
        self.assertIn("ENTITY_ERROR.ATTRIBUTE.INVALID: whatsNew is too long", err.splitlines()[-1])
        self.assertNotIn("updated", out)

    def test_limit_is_bounded(self):
        for bad in ("0", "201", "x"):
            with redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                asc.main(["builds", "com.x.app", "--limit", bad], env={}, send=Fake([]), out=io.StringIO())


ACH = {"vendorIdentifier": "com.x.app.first", "referenceName": "First", "points": 10, "showBeforeEarned": True,
       "repeatable": False, "localizations": {"en-US": {"name": "First", "beforeEarnedDescription": "Do it",
                                                        "afterEarnedDescription": "Did it"}}}
LB = {"vendorIdentifier": "com.x.app.best", "referenceName": "Best", "defaultFormatter": "INTEGER", "scoreSortType": "DESC",
      "submissionType": "BEST_SCORE", "localizations": {"en-US": {"name": "Best"}}}


def read(path):
    with open(path, encoding="utf-8") as f:
        return f.read()


def HASH_OF(path):
    with open(path, "rb") as f:
        return __import__("hashlib").sha256(f.read()).hexdigest()


class GcState:
    """A stateful fake of App Store Connect's Game Center: what it is sent changes what it answers,
    so a second run can be checked for "unchanged". Records every request."""

    def __init__(self, group=False, enabled=True, fail=None):
        self.items = {"achievements": {}, "leaderboards": {}}  # kind -> id -> {"attrs", "versions": [...]}
        self.locs = {}  # version id -> {locale: {"id", "attrs"}}
        self.calls = []
        self.group, self.enabled, self.fail = group, enabled, fail  # fail: (method, url part, nth match)
        self.n = 0

    def add(self, kind, rid, states=("PREPARE_FOR_SUBMISSION",), locs=None, **attributes):
        versions = []
        for i, state in enumerate(states, 1):
            vid = f"{rid}-v{i}"
            versions.append({"id": vid, "state": state, "version": i})
            self.locs[vid] = {loc: {"id": f"{vid}-{loc}", "attrs": {"locale": loc, **text}}
                              for loc, text in (locs or {}).items()}
        self.items[kind][rid] = {"attrs": attributes, "versions": versions}

    def writes(self):
        return [c for c in self.calls if c[0] != "GET"]

    def kind_of(self, url):
        return "achievements" if "Achievement" in url else "leaderboards"

    def __call__(self, method, url, body):
        self.calls.append((method, url, body))
        if self.fail and method == self.fail[0] and self.fail[1] in url:
            self.n += 1
            if self.n == self.fail[2]:
                raise asc.Fail(f"{method} {url} was refused with HTTP 409.\n  ENTITY_ERROR: invented refusal", 1)
        path = url.replace(BASE, "").split("?")[0]
        parts = path.strip("/").split("/")
        if method == "GET" and path == "/v1/apps":
            return APP[2]
        if method == "GET" and path == "/v1/apps/A1/gameCenterDetail":
            if not self.enabled:
                return {"data": None}
            g = {"type": "gameCenterGroups", "id": "G"} if self.group else None
            return {"data": {"type": "gameCenterDetails", "id": "D1", "relationships": {"gameCenterGroup": {"data": g}}}}
        if method == "GET" and parts[:2] == ["v1", "gameCenterDetails"]:
            kind = self.kind_of(url)
            return {"data": [item(GC_TYPE[kind], rid, **v["attrs"]) for rid, v in self.items[kind].items()]}
        if method == "GET" and parts[0] == "v2" and parts[-1] == "versions":
            kind = self.kind_of(url)
            return {"data": [item("v", v["id"], state=v["state"], version=v["version"])
                             for v in self.items[kind][parts[2]]["versions"]]}
        if method == "GET" and parts[0] == "v2" and parts[-1] == "localizations":
            return {"data": [item("l", l["id"], **l["attrs"]) for l in self.locs[parts[2]].values()]}
        if method == "POST" and parts in (["v2", "gameCenterAchievements"], ["v2", "gameCenterLeaderboards"]):
            kind = self.kind_of(url)
            rid = f"N{len(self.calls)}"
            self.add(kind, rid, **body["data"]["attributes"])
            return {"data": {"id": rid}}
        if method == "PATCH" and parts[1] in ("gameCenterAchievements", "gameCenterLeaderboards"):
            self.items[self.kind_of(url)][parts[2]]["attrs"].update(body["data"]["attributes"])
            return {"data": {}}
        if method == "POST" and parts[1].endswith("Localizations"):
            a = dict(body["data"]["attributes"])
            vid = body["data"]["relationships"]["version"]["data"]["id"]
            self.locs[vid][a["locale"]] = {"id": f"{vid}-{a['locale']}", "attrs": a}
            return {"data": {"id": f"{vid}-{a['locale']}"}}
        if method == "PATCH" and parts[1].endswith("Localizations"):
            for locs in self.locs.values():
                for l in locs.values():
                    if l["id"] == parts[2]:
                        l["attrs"].update(body["data"]["attributes"])
            return {"data": {}}
        raise AssertionError(f"unexpected request {method} {url}")


GC_TYPE = {"achievements": "gameCenterAchievements", "leaderboards": "gameCenterLeaderboards"}
ACH2 = {**ACH, "vendorIdentifier": "com.x.app.second", "referenceName": "Second", "points": 20}
ACH3 = {**ACH, "vendorIdentifier": "com.x.app.third", "referenceName": "Third", "points": 30}


def gc_file(tmp, achievements=None, leaderboards=None, name="gc.json", raw=None):
    path = os.path.join(tmp, name)
    doc = {"format": "asc-game-center/1"}
    if achievements is not None:
        doc["achievements"] = achievements
    if leaderboards is not None:
        doc["leaderboards"] = leaderboards
    with open(path, "w") as f:
        f.write(raw if raw is not None else json.dumps(doc))
    return path


def gc_run(argv, state, env=None):
    out, err = io.StringIO(), io.StringIO()
    with redirect_stderr(err):
        code = asc.main(argv, env=env or {}, send=state, out=out)
    return code, out.getvalue(), err.getvalue()


def ach_attrs(a):
    return {k: a[k] for k in ("vendorIdentifier", "referenceName", "points", "showBeforeEarned", "repeatable")}


class GameCenterValidateTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)

    def refused(self, path, expect=None):
        """game-center-validate and a write both refuse (exit 2) before any request."""
        code, out, err, fake = run(["game-center-validate", "--file", path])
        self.assertEqual((code, fake.calls), (2, []), out + err)
        if expect:
            self.assertIn(expect, err)
        state = GcState()
        code, _, err2 = gc_run(["achievements", "com.x.app", "--file", path, "--yes", "--approved-sha256", HASH_OF(path)], state)
        self.assertEqual(code, 2, err2)
        self.assertEqual(state.calls, [])
        return err

    def test_every_refusal_before_any_request(self):
        loc = ACH["localizations"]["en-US"]
        long_id = "a" * 101
        cases = [
            ([ACH, ACH], None, "appears twice"),
            ([{**ACH, "vendorIdentifier": "com.x app"}], None, "letters, digits, dots and underscores"),
            ([{**ACH, "vendorIdentifier": "com.x-app"}], None, "letters, digits"),
            ([{**ACH, "vendorIdentifier": long_id}], None, "101 characters; Apple allows 100"),
            ([{**ACH, "points": 101}], None, "Apple allows at most 100 points"),
            ([{**ACH, "points": -1}], None, "no negative"),
            ([{**ACH, "points": 10.0}], None, "whole number"),
            ([{**ACH, "points": True}], None, "whole number"),
            ([{**ACH, "vendorIdentifier": f"a.{i}", "points": 100} for i in range(11)], None, "1100 points in all; Apple allows 1000"),
            ([{**ACH, "vendorIdentifier": f"a.{i}", "points": 0} for i in range(101)], None, "101 in the file; Apple allows 100"),
            ([{k: v for k, v in ACH.items() if k != "points"}], None, "points (Points) is required"),
            ([{k: v for k, v in ACH.items() if k != "localizations"}], None, "localizations must map"),
            ([{**ACH, "localizations": {}}], None, "localizations must map"),
            ([{**ACH, "pionts": 5}], None, "unknown key(s) pionts"),
            ([{**ACH, "showBeforeEarned": 1}], None, "true or false"),
            ([{**ACH, "localizations": {"en-US": {**loc, "nmae": "x"}}}], None, "unknown key(s) nmae"),
            ([{**ACH, "localizations": {"en-US": {"name": "First"}}}], None, "afterEarnedDescription (Earned description) is required"),
            ([{**ACH, "localizations": {"english": loc}}], None, "is not a locale"),
            ([{**ACH, "localizations": {"en-US": {**loc, "name": " First"}}}], None, "white space"),
            ([{**ACH, "localizations": {"en-US": {**loc, "name": "First "}}}], None, "white space"),
            ([{**ACH, "localizations": {"en-US": {**loc, "name": ""}}}], None, "is empty"),
            ([{**ACH, "localizations": {"en-US": {**loc, "name": 5}}}], None, "must be text"),
            ([{**ACH, "localizations": {"en-US": {**loc, "name": "<b>First</b>"}}}], None, "HTML"),
            ([{**ACH, "localizations": {"en-US": {**loc, "name": "Rock &amp; Roll"}}}], None, "HTML entity"),
            ([{**ACH, "localizations": {"en-US": {**loc, "name": "**First**"}}}], None, "Markdown emphasis"),
            ([{**ACH, "localizations": {"en-US": {**loc, "name": "`First`"}}}], None, "backtick"),
            ([{**ACH, "localizations": {"en-US": {**loc, "name": "[First](x)"}}}], None, "Markdown link"),
            ([{**ACH, "localizations": {"en-US": {**loc, "afterEarnedDescription": "Did\nit"}}}], None, "U+000A"),
            ([{**ACH, "localizations": {"en-US": {**loc, "afterEarnedDescription": "Did​it"}}}], None, "U+200B"),
            ([{**ACH, "referenceName": "Tab\there"}], None, "U+0009"),
            ([{**ACH, "image": "/abs/first.png"}], None, "relative path"),
            ([{**ACH, "image": "../first.png"}], None, "relative path"),
            ([{**ACH, "image": "first.gif"}], None, "relative path"),
            ([{**ACH, "toConfirm": {"pionts": "ask"}}], None, "not a field"),
            ([{**ACH, "toConfirm": {"points": "ask"}}], None, "also listed in toConfirm"),
            ([{**ACH, "toConfirm": {"vendorIdentifier": "ask"}}], None, "not a field"),
            ([{**ACH, "toConfirm": {"repeatable": ""}}], None, "toConfirm must map"),
            (None, [{**LB, "defaultFormatter": "NUMBER"}], "INTEGER"),
            (None, [{**LB, "scoreSortType": "desc"}], "ASC, DESC"),
            (None, [{**LB, "scoreRangeStart": 0}], "needs both"),
            (None, [{**LB, "scoreRangeStart": 5, "scoreRangeEnd": 5}], "must differ"),
            (None, [{**LB, "scoreRangeStart": "0", "scoreRangeEnd": 10}], "64-bit"),
            (None, [{**LB, "scoreRangeStart": 0, "scoreRangeEnd": 2 ** 63}], "outside the 64-bit"),
            (None, [{**LB, "recurrenceDuration": "P1D"}], "together"),
            (None, [{**LB, "recurrenceStartDate": "2026-12-17", "recurrenceDuration": "P1D", "recurrenceRule": "x"}], "ISO 8601 date"),
            (None, [{**LB, "recurrenceStartDate": "2026-12-17T00:00:00Z", "recurrenceDuration": "1 day", "recurrenceRule": "x"}], "ISO 8601 duration"),
            (None, [{**LB, "localizations": {"en-US": {"name": "Best", "formatterSuffix": "pts "}}}], "ends with white space"),
            (None, [{**LB, "localizations": {"en-US": {"name": "Best", "formatterSufix": "pts"}}}], "formatterSufix"),
            (None, [{**LB, "localizations": {"en-US": {"name": "Best", "formatterOverride": "NUMBER"}}}], "one of INTEGER"),
            ([ACH], [{**LB, "vendorIdentifier": ACH["vendorIdentifier"]}], "appears twice"),
            ([], None, "non-empty list"),
        ]
        for achievements, leaderboards, expect in cases:
            with self.subTest(expect=expect):
                err = self.refused(gc_file(self.tmp.name, achievements, leaderboards), expect)
                self.assertIn("nothing was read from or sent", err)

    def test_file_level_refusals(self):
        for raw, expect in (('{"format": "asc-game-center/1", "achievements": [], "achievements": []}', "appears twice"),
                            ('{"format": "asc-game-center/2", "achievements": []}', "needs \"format\""),
                            ('{"format": "asc-game-center/1", "achievments": []}', "unknown: achievments"),
                            ('{"format": "asc-game-center/1"}', "no achievements or leaderboards"),
                            ("not json", "Cannot read"),
                            ('[{"vendorIdentifier": "x"}]', "bare list")):
            with self.subTest(raw=raw):
                code, _, err, fake = run(["game-center-validate", "--file", gc_file(self.tmp.name, raw=raw)])
                self.assertEqual((code, fake.calls), (2, []))
                self.assertIn(expect, err)

    def test_valid_file_passes_at_apples_limits(self):
        edge = [{**ACH, "vendorIdentifier": "a." + "b" * 98, "points": 100}] + \
               [{**ACH, "vendorIdentifier": f"a.{i}", "points": 100} for i in range(9)]
        lb = {**LB, "scoreRangeStart": 0, "scoreRangeEnd": 2 ** 63 - 1, "recurrenceStartDate": "2026-12-17T00:00:00Z",
              "recurrenceDuration": "P1D", "recurrenceRule": "FREQ=DAILY;INTERVAL=1", "visibility": "SHOW_FOR_ALL",
              "localizations": {"en-US": {"name": "Best", "description": "Rock & roll, \"quoted\" and 'single'.",
                                          "formatterSuffixSingular": " point", "formatterSuffix": " points"}}}
        path = gc_file(self.tmp.name, edge, [lb])
        code, out, err, fake = run(["game-center-validate", "--file", path])
        self.assertEqual((code, fake.calls), (0, []), err)
        self.assertIn("1000 points (Apple allows 1000)", out)
        self.assertIn("sha256 " + HASH_OF(path), out)

    def test_incomplete_is_not_invalid(self):
        lb = {**LB, "toConfirm": {"recurrenceStartDate": "the date in App Store Connect",
                                  "recurrenceDuration": "1 day", "recurrenceRule": "every day"}}
        path = gc_file(self.tmp.name, [ACH], [lb])
        code, out, err, _ = run(["game-center-validate", "--file", path])
        self.assertEqual(code, 4, err)
        self.assertIn("INCOMPLETE  com.x.app.best: to confirm recurrenceStartDate (the date in App Store Connect)", out)
        self.assertIn("OK          com.x.app.first", out)

    def test_old_bare_list_still_works_for_one_kind(self):
        path = gc_file(self.tmp.name, raw=json.dumps([ACH]))
        state = GcState()
        code, out, _ = gc_run(["achievements", "com.x.app", "--file", path], state)
        self.assertEqual((code, state.writes()), (3, []))
        self.assertIn("CREATE     com.x.app.first", out)


class GameCenterPlanTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.states = []

    def state(self, **kw):
        s = GcState(**kw)
        self.states.append(s)
        return s

    def tearDown(self):
        # Never a delete, never a submission or release, never an archive, in any test here.
        for s in self.states:
            for method, url, body in s.calls:
                self.assertIn(method, ("GET", "POST", "PATCH"))
                for word in ("reviewSubmission", "Release", "release", "gameCenterAppVersions"):
                    self.assertNotIn(word, url)
                self.assertNotIn("archived", json.dumps(body or {}))

    def write(self, path, state, *extra):
        return gc_run(["achievements", "com.x.app", "--file", path, "--yes", "--approved-sha256", HASH_OF(path), *extra], state)

    def test_each_plan_status(self):
        s = self.state()
        s.add("achievements", "E1", locs={"en-US": ACH["localizations"]["en-US"]}, **ach_attrs(ACH))   # unchanged
        s.add("achievements", "E2", locs={"en-US": {**ACH["localizations"]["en-US"], "name": "Old"}},
              **{**ach_attrs(ACH2), "points": 5})                                                        # update
        s.add("achievements", "E3", states=("LIVE",), locs={"en-US": ACH["localizations"]["en-US"]},
              **{**ach_attrs(ACH3), "points": 5})                                                        # refused
        s.add("achievements", "E4", vendorIdentifier="com.x.app.gone", referenceName="Gone", points=10)  # not in file
        fourth = {**ACH, "vendorIdentifier": "com.x.app.fourth"}
        fifth = {k: v for k, v in {**ACH, "vendorIdentifier": "com.x.app.fifth"}.items() if k != "repeatable"}
        fifth["toConfirm"] = {"repeatable": "check the form"}
        path = gc_file(self.tmp.name, [ACH, ACH2, ACH3, fourth, fifth])
        plan = os.path.join(self.tmp.name, "plan.json")
        code, out, _ = gc_run(["achievements", "com.x.app", "--file", path, "--plan-out", plan], s)
        self.assertEqual((code, s.writes()), (1, []))
        self.assertIn("UNCHANGED  com.x.app.first", out)
        self.assertIn("UPDATE     com.x.app.second", out)
        self.assertIn("points: 5 -> 20", out)
        self.assertIn('en-US name: "Old" -> "First"', out)
        self.assertIn("REFUSED    com.x.app.third: Apple does not allow changing the points", out)
        self.assertIn("CREATE     com.x.app.fourth", out)
        self.assertIn("INCOMPLETE com.x.app.fifth", out)
        self.assertIn("NOT IN FILE com.x.app.gone (Gone)", out)
        self.assertIn("nothing will be sent", out)
        with open(plan) as f:
            p = json.load(f)
        self.assertEqual(p["file_sha256"], HASH_OF(path))
        self.assertEqual([i["status"] for i in p["items"]], ["unchanged", "update", "refused", "create", "incomplete"])
        self.assertEqual(p["notInFile"][0]["id"], "com.x.app.gone")
        # Even with --yes and the right hash, a plan with a refused item sends nothing.
        code, _, err = self.write(path, s)
        self.assertEqual(code, 2)  # the incomplete item is refused before any request
        self.assertIn("still have fields to confirm", err)
        path2 = gc_file(self.tmp.name, [ACH, ACH2, ACH3, fourth], name="b.json")
        code, out, _ = self.write(path2, s)
        self.assertEqual((code, s.writes()), (1, []))

    def test_live_text_change_needs_a_draft_version(self):
        s = self.state()
        s.add("achievements", "E1", states=("LIVE",), locs={"en-US": {**ACH["localizations"]["en-US"], "name": "Old"}},
              **ach_attrs(ACH))
        path = gc_file(self.tmp.name, [ACH])
        code, out, _ = self.write(path, s)
        self.assertEqual((code, s.writes()), (1, []))
        self.assertIn("new text needs a new version", out)
        # With a draft version next to the live one, the text goes to the draft; points stay refused.
        s2 = self.state()
        s2.add("achievements", "E1", states=("LIVE", "PREPARE_FOR_SUBMISSION"),
               locs={"en-US": {**ACH["localizations"]["en-US"], "name": "Old"}}, **ach_attrs(ACH))
        code, _, _ = self.write(path, s2)
        self.assertEqual(code, 0)
        self.assertEqual([(m, u.replace(BASE, "")) for m, u, _ in s2.writes()],
                         [("PATCH", "/v2/gameCenterAchievementLocalizations/E1-v2-en-US")])
        s3 = self.state()
        s3.add("achievements", "E1", states=("LIVE", "PREPARE_FOR_SUBMISSION"),
               locs={"en-US": ACH["localizations"]["en-US"]}, **{**ach_attrs(ACH), "points": 5})
        code, out, _ = self.write(path, s3)
        self.assertEqual((code, s3.writes()), (1, []))
        self.assertIn("Apple does not allow changing the points", out)

    def test_unknown_or_missing_version_state_is_refused(self):
        loc = ACH["localizations"]["en-US"]
        for states, named in ((("READY_FOR_SALE", "PREPARE_FOR_SUBMISSION"), "READY_FOR_SALE"),
                              ((None, "PREPARE_FOR_SUBMISSION"), "no state")):
            with self.subTest(states=states):
                s = self.state()
                s.add("achievements", "E1", states=states, locs={"en-US": {**loc, "name": "Old"}},
                      **{**ach_attrs(ACH), "points": 5})
                code, out, _ = self.write(gc_file(self.tmp.name, [ACH]), s)
                self.assertEqual((code, s.writes()), (1, []))
                self.assertIn(f"REFUSED    com.x.app.first: a version of it is in a state this tool does not know "
                              f"({named})", out)
        # An unknown state refuses the item even when nothing differs.
        s = self.state()
        s.add("achievements", "E1", states=("SOMETHING_NEW",), locs={"en-US": loc}, **ach_attrs(ACH))
        code, out, _ = self.write(gc_file(self.tmp.name, [ACH]), s)
        self.assertEqual((code, s.writes()), (1, []))
        self.assertIn("(SOMETHING_NEW)", out)

    def test_live_item_attributes_and_text_are_never_changed(self):
        loc = ACH["localizations"]["en-US"]
        path = gc_file(self.tmp.name, [ACH])
        s = self.state()
        s.add("achievements", "E1", states=("LIVE",), locs={"en-US": loc}, **{**ach_attrs(ACH), "referenceName": "Old"})
        code, out, _ = self.write(path, s)
        self.assertEqual((code, s.writes()), (1, []))
        self.assertIn("REFUSED    com.x.app.first: it is live, and this tool does not change referenceName", out)
        s = self.state()
        s.add("achievements", "E1", states=("LIVE",), locs={"en-US": {**loc, "afterEarnedDescription": "Old"}},
              **ach_attrs(ACH))
        code, out, _ = self.write(path, s)
        self.assertEqual((code, s.writes()), (1, []))
        self.assertIn("REFUSED    com.x.app.first: its text is live", out)
        # A leaderboard too: a live one with a changed sort order is refused.
        s = self.state()
        s.add("leaderboards", "L1", states=("LIVE",), locs={"en-US": {"name": "Best"}},
              **{**{k: v for k, v in LB.items() if k != "localizations"}, "scoreSortType": "ASC"})
        lpath = gc_file(self.tmp.name, None, [LB], name="lb.json")
        code, out, _ = gc_run(["leaderboards", "com.x.app", "--file", lpath, "--yes", "--approved-sha256", HASH_OF(lpath)], s)
        self.assertEqual((code, s.writes()), (1, []))
        self.assertIn("this tool does not change scoreSortType", out)

    def test_malformed_answer_on_the_write_path_is_reported(self):
        for broken in ("create", "version"):
            with self.subTest(broken=broken):
                s = self.state()
                real = s.__call__

                def send(method, url, body, real=real, broken=broken):
                    answer = real(method, url, body)
                    if broken == "create" and method == "POST" and url.endswith("/v2/gameCenterAchievements"):
                        return {"data": {}}
                    if broken == "version" and method == "GET" and url.split("?")[0].endswith("/versions"):
                        return {"data": [{"type": "v", "attributes": {"state": "PREPARE_FOR_SUBMISSION"}}]}
                    return answer
                status = os.path.join(self.tmp.name, "status")
                path = gc_file(self.tmp.name, [ACH, ACH2])
                code, out, err = gc_run(["achievements", "com.x.app", "--file", path, "--yes", "--approved-sha256",
                                         HASH_OF(path), "--status-file", status], send)
                self.states.append(s)
                self.assertEqual(code, 1, err)
                self.assertIn("Stopped at com.x.app.first: App Store Connect's answer to", err)
                self.assertIn("The item may have been created: run the plan again before retrying.", err)
                self.assertIn("Written before it: nothing", err)
                self.assertIn("com.x.app.first: created the item, then stopped", err)
                self.assertIn("Not attempted: com.x.app.second", err)
                self.assertEqual(len(s.writes()), 1)
                self.assertFalse(os.path.exists(status))

    def test_in_review_archived_group_and_disabled_are_refused(self):
        s = self.state()
        s.add("achievements", "E1", states=("WAITING_FOR_REVIEW",), locs={"en-US": ACH["localizations"]["en-US"]},
              **{**ach_attrs(ACH), "referenceName": "Other"})
        path = gc_file(self.tmp.name, [ACH])
        code, out, _ = self.write(path, s)
        self.assertEqual((code, s.writes()), (1, []))
        self.assertIn("in review", out)
        s = self.state()
        s.add("achievements", "E1", **{**ach_attrs(ACH), "archived": True})
        code, out, _ = self.write(path, s)
        self.assertEqual((code, s.writes()), (1, []))
        self.assertIn("never unarchives", out)
        for kw, expect in (({"group": True}, "Game Center group"), ({"enabled": False}, "not enabled")):
            s = self.state(**kw)
            code, _, err = self.write(path, s)
            self.assertEqual((code, s.writes()), (1, []))
            self.assertIn(expect, err)

    def test_create_then_second_run_is_unchanged(self):
        s = self.state()
        path = gc_file(self.tmp.name, [ACH, ACH2])
        status = os.path.join(self.tmp.name, "status")
        code, out, _ = gc_run(["achievements", "com.x.app", "--file", path], s)
        self.assertEqual((code, s.writes()), (3, []))
        code, out, err = self.write(path, s, "--status-file", status)
        self.assertEqual(code, 0, err)
        self.assertEqual(read(status), "changed\n")
        first = s.writes()
        self.assertEqual([(m, u.replace(BASE, "")) for m, u, _ in first],
                         [("POST", "/v2/gameCenterAchievements"), ("POST", "/v2/gameCenterAchievementLocalizations")] * 2)
        self.assertEqual(first[0][2]["data"]["attributes"], ach_attrs(ACH))
        self.assertEqual(first[0][2]["included"], [{"type": "gameCenterAchievementVersions", "id": "${new-version}"}])
        code, out, _ = self.write(path, s, "--status-file", status)
        self.assertEqual(code, 0)
        self.assertEqual(s.writes(), first)
        self.assertIn("already match", out)
        self.assertEqual(read(status), "unchanged\n")

    def test_update_sends_only_what_changed(self):
        s = self.state()
        s.add("achievements", "E1", locs={"en-US": {**ACH["localizations"]["en-US"], "beforeEarnedDescription": "Old"}},
              **{**ach_attrs(ACH), "points": 5})
        path = gc_file(self.tmp.name, [ACH])
        code, _, _ = self.write(path, s)
        self.assertEqual(code, 0)
        self.assertEqual(s.writes(), [
            ("PATCH", BASE + "/v2/gameCenterAchievements/E1",
             {"data": {"type": "gameCenterAchievements", "id": "E1", "attributes": {"points": 10}}}),
            ("PATCH", BASE + "/v2/gameCenterAchievementLocalizations/E1-v1-en-US",
             {"data": {"type": "gameCenterAchievementLocalizations", "id": "E1-v1-en-US",
                       "attributes": {"beforeEarnedDescription": "Do it"}}})])
        n = len(s.writes())
        self.assertEqual(self.write(path, s)[0], 0)
        self.assertEqual(len(s.writes()), n)

    def test_stops_at_the_first_failure_and_says_what_was_written(self):
        s = self.state(fail=("POST", "/v2/gameCenterAchievementLocalizations", 2))
        path = gc_file(self.tmp.name, [ACH, ACH2, ACH3])
        code, out, err = self.write(path, s)
        self.assertEqual(code, 1)
        self.assertIn("Stopped at com.x.app.second", err)
        self.assertIn("invented refusal", err)
        self.assertIn("Written before it: com.x.app.first (created)", err)
        self.assertIn("com.x.app.second: created the item, then stopped", err)
        self.assertIn("Not attempted: com.x.app.third", err)
        self.assertEqual([u.replace(BASE, "") for _, u, _ in s.writes()],
                         ["/v2/gameCenterAchievements", "/v2/gameCenterAchievementLocalizations",
                          "/v2/gameCenterAchievements", "/v2/gameCenterAchievementLocalizations"])
        # The next run sees the half-made item: its text is missing, and the rest are planned.
        s.fail = None
        code, out, _ = gc_run(["achievements", "com.x.app", "--file", path], s)
        self.assertIn("UNCHANGED  com.x.app.first", out)
        self.assertIn("UPDATE     com.x.app.second", out)
        self.assertIn("CREATE     com.x.app.third", out)

    def test_create_stops_when_the_new_item_has_no_single_version(self):
        s = self.state()
        real_add = s.add
        s.add = lambda kind, rid, **kw: real_add(kind, rid, states=(), **kw)
        code, _, err = self.write(gc_file(self.tmp.name, [ACH]), s)
        self.assertEqual(code, 1)
        self.assertEqual(len(s.writes()), 1)
        self.assertIn("its text was not added", err)

    def test_only_writes_one_item(self):
        s = self.state()
        path = gc_file(self.tmp.name, [ACH, ACH2, ACH3])
        code, out, _ = self.write(path, s, "--only", "com.x.app.second")
        self.assertEqual(code, 0)
        self.assertEqual({w[2]["data"]["attributes"].get("vendorIdentifier") for w in s.writes()} - {None},
                         {"com.x.app.second"})
        self.assertEqual(len(s.writes()), 2)
        code, _, err = self.write(path, GcState(), "--only", "com.x.app.nope")
        self.assertEqual(code, 2)
        self.assertIn("no achievement with that vendorIdentifier", err)

    def test_write_needs_the_approved_hash_of_this_exact_file(self):
        path = gc_file(self.tmp.name, [ACH])
        good = HASH_OF(path)
        for extra, expect in (([], "needs --approved-sha256"), (["--approved-sha256", "0" * 64], "has changed since")):
            s = self.state()
            code, _, err = gc_run(["achievements", "com.x.app", "--file", path, "--yes", *extra], s)
            self.assertEqual((code, s.calls), (2, []))
            self.assertIn(expect, err)
        with open(path, "a") as f:
            f.write(" ")  # one byte more than was approved
        s = self.state()
        code, _, err = gc_run(["achievements", "com.x.app", "--file", path, "--yes", "--approved-sha256", good], s)
        self.assertEqual((code, s.calls), (2, []))
        self.assertIn("has changed since it was approved", err)
        s = self.state()
        code, _, _ = gc_run(["achievements", "com.x.app", "--file", path, "--yes", "--approved-sha256", HASH_OF(path).upper()], s)
        self.assertEqual(code, 0)

    def test_points_limit_counts_items_only_in_app_store_connect(self):
        s = self.state()
        for i in range(9):
            s.add("achievements", f"O{i}", vendorIdentifier=f"com.x.app.other{i}", referenceName="O", points=100)
        code, out, _ = self.write(gc_file(self.tmp.name, [{**ACH, "points": 100}, {**ACH2, "points": 1}]), s)
        self.assertEqual((code, s.writes()), (1, []))
        self.assertIn("1001 points with those only in App Store Connect; Apple allows 1000", out)
        archived = self.state()
        for i in range(9):
            archived.add("achievements", f"O{i}", vendorIdentifier=f"com.x.app.other{i}", referenceName="O", points=100,
                         archived=i == 0)
        code, _, _ = self.write(gc_file(self.tmp.name, [{**ACH, "points": 100}, {**ACH2, "points": 1}], name="b.json"), archived)
        self.assertEqual(code, 0)

    def test_leaderboard_create_and_score_range_read_back_as_text(self):
        lb = {**LB, "scoreRangeStart": 0, "scoreRangeEnd": 500}
        path = gc_file(self.tmp.name, None, [lb])
        s = self.state()
        code, _, err = gc_run(["leaderboards", "com.x.app", "--file", path, "--yes", "--approved-sha256", HASH_OF(path)], s)
        self.assertEqual(code, 0, err)
        method, url, body = s.writes()[0]
        self.assertEqual((method, url), ("POST", BASE + "/v2/gameCenterLeaderboards"))
        self.assertEqual(body["data"]["attributes"], {"referenceName": "Best", "defaultFormatter": "INTEGER",
                                                      "submissionType": "BEST_SCORE", "scoreSortType": "DESC",
                                                      "scoreRangeStart": 0, "scoreRangeEnd": 500,
                                                      "vendorIdentifier": "com.x.app.best"})
        self.assertEqual(s.writes()[1][2]["data"]["relationships"],
                         {"version": {"data": {"type": "gameCenterLeaderboardVersions", "id": s.writes()[1][2]["data"]["relationships"]["version"]["data"]["id"]}}})
        rid = next(iter(s.items["leaderboards"]))
        s.items["leaderboards"][rid]["attrs"].update(scoreRangeStart="0", scoreRangeEnd="500")
        code, out, _ = gc_run(["leaderboards", "com.x.app", "--file", path], s)
        self.assertEqual(code, 0)
        self.assertIn("UNCHANGED  com.x.app.best", out)

    def test_incomplete_existing_item_shows_what_app_store_connect_holds(self):
        s = self.state()
        s.add("leaderboards", "L1", states=("LIVE",), locs={"en-US": {"name": "Best"}},
              vendorIdentifier="com.x.app.best", referenceName="Best", defaultFormatter="INTEGER",
              submissionType="BEST_SCORE", scoreSortType="DESC", recurrenceStartDate="2026-12-01T00:00:00Z",
              recurrenceDuration="P1D", recurrenceRule="FREQ=DAILY")
        lb = {**LB, "toConfirm": {"recurrenceStartDate": "ASC", "recurrenceDuration": "1 day", "recurrenceRule": "daily"}}
        code, out, _ = gc_run(["leaderboards", "com.x.app", "--file", gc_file(self.tmp.name, None, [lb])], s)
        self.assertEqual((code, s.writes()), (1, []))
        self.assertIn('recurrenceStartDate: "2026-12-01T00:00:00Z" -> (to confirm)', out)

    def test_credentials_never_in_output(self):
        tmp = self.tmp.name
        key = os.path.join(tmp, "AuthKey_TEST.p8")
        ec = subprocess.run(["openssl", "ecparam", "-name", "prime256v1", "-genkey", "-noout"], capture_output=True, check=True).stdout
        subprocess.run(["openssl", "pkcs8", "-topk8", "-nocrypt", "-out", key], input=ec, check=True)
        env = {"ASC_KEY_ID": "KEYID12345", "ASC_ISSUER_ID": "issuer-uuid", "ASC_KEY_PATH": key}
        s = self.state(fail=("POST", "/v2/gameCenterAchievementLocalizations", 1))
        tokens = []

        def fake_send(method, url, body, token):
            tokens.append(token)
            return s(method, url, body)
        real = asc.http_send
        asc.http_send = fake_send
        try:
            path = gc_file(tmp, [ACH])
            texts = []
            for argv in (["achievements", "com.x.app", "--file", path],
                         ["achievements", "com.x.app", "--file", path, "--yes", "--approved-sha256", HASH_OF(path)]):
                out, err = io.StringIO(), io.StringIO()
                with redirect_stderr(err):
                    asc.main(argv, env=env, out=out)
                texts.append(out.getvalue() + err.getvalue())
        finally:
            asc.http_send = real
        self.assertTrue(tokens)
        self.assertIn("invented refusal", texts[1])
        for text in texts:
            for secret in ("KEYID12345", "issuer-uuid", key, tokens[0], tokens[0].split(".")[2]):
                self.assertNotIn(secret, text)


class GameCenterSheetTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)

    def sheet(self, path, *extra):
        out_path = os.path.join(self.tmp.name, "sheet.html")
        code, out, err, fake = run(["game-center-sheet", "--file", path, "--out", out_path, *extra])
        self.assertEqual(fake.calls, [])
        page = ""
        if code == 0:
            with open(out_path, encoding="utf-8") as f:
                page = f.read()
        return code, page, out, err

    def test_sheet_escapes_text_and_loads_nothing(self):
        odd = os.path.join(self.tmp.name, 'dir<b>&"x')
        os.mkdir(odd)
        ach = {**ACH, "referenceName": "Rock & \"Roll\" 'n' <3", "image": "art/first.png",
               "localizations": {"en-US": {**ACH["localizations"]["en-US"], "name": "Tom & Jerry's \"best\""}}}
        lb = {**LB, "toConfirm": {"scoreRangeStart": "<img src=x onerror=alert(1)>", "scoreRangeEnd": "ask Joe"}}
        path = gc_file(odd, [ach], [lb])
        code, page, out, err = self.sheet(path)
        self.assertEqual(code, 0, err)
        self.assertIn(HASH_OF(path), page)
        self.assertIn("sha256 " + HASH_OF(path), out)
        for raw in ("<img", "<b>&", "<3", "Tom & Jerry's \"best\"", 'Rock & "Roll"'):
            self.assertNotIn(raw, page)
        self.assertIn("Tom &amp; Jerry&#x27;s &quot;best&quot;", page)
        self.assertIn("&lt;img src=x onerror=alert(1)&gt;", page)
        self.assertIn("dir&lt;b&gt;&amp;&quot;x", page)
        self.assertIn('data-copy="com.x.app.first"', page)   # full identifier, with a Copy button
        self.assertIn("Upload by hand", page)
        self.assertIn("1024 x 1024 px", page)
        self.assertIn("10 points (Apple allows 1000)", page)
        self.assertIn("1 of 2 item(s) are ready to approve.", page)
        self.assertIn("Not ready (fields to confirm): com.x.app.best.", page)
        self.assertIn("one at a time with <code>--only</code>", page)
        self.assertIn("TO CONFIRM", page)
        for external in ("src=", "href=", "http://", "https://", "@import", "url("):
            self.assertNotIn(external, page.replace("&lt;img src=x", ""))
        self.assertIn("default-src 'none'", page)
        # Achievement fields in App Store Connect's form order.
        order = [page.index(label) for label in ("Reference name", "Achievement ID", "Points", "Hidden",
                                                 "Achievable more than once", "Display name", "Earned description",
                                                 "Pre-earned description", "Image (required)")]
        self.assertEqual(order, sorted(order))

    def test_sheet_shows_the_plan_and_refuses_a_stale_one(self):
        s = GcState()
        s.add("achievements", "E4", vendorIdentifier="com.x.app.gone", referenceName="Gone", points=10)
        path = gc_file(self.tmp.name, [ACH])
        plan = os.path.join(self.tmp.name, "plan.json")
        gc_run(["achievements", "com.x.app", "--file", path, "--plan-out", plan], s)
        code, page, _, err = self.sheet(path, "--plan", plan)
        self.assertEqual(code, 0, err)
        self.assertIn("st-create", page)
        self.assertIn("In App Store Connect but not in the file", page)
        self.assertIn("com.x.app.gone", page)
        with open(path, "a") as f:
            f.write("\n")
        code, _, _, err = self.sheet(path, "--plan", plan)
        self.assertEqual(code, 2)
        self.assertIn("another version of the file", err)

    def test_sheet_banner_names_the_incomplete_items(self):
        todo = {**ACH3, "toConfirm": {"repeatable": "check the form"}}
        del todo["repeatable"]
        code, page, _, err = self.sheet(gc_file(self.tmp.name, [ACH, ACH2, todo], [LB]))
        self.assertEqual(code, 0, err)
        self.assertIn("3 of 4 item(s) are ready to approve.", page)
        self.assertIn("Not ready (fields to confirm): com.x.app.third.", page)
        self.assertIn("Complete items can be written one at a time with <code>--only</code> while the "
                      "incomplete ones wait.", page)
        self.assertNotIn("All 4", page)
        code, page, _, err = self.sheet(gc_file(self.tmp.name, [ACH, ACH2], [LB], name="all.json"))
        self.assertEqual(code, 0, err)
        self.assertIn("All 3 item(s) are complete and ready to approve.", page)
        self.assertNotIn("Not ready", page)
        self.assertNotIn("--only", page)

    def test_sheet_shows_hidden_as_the_opposite_of_show_before_earned(self):
        for shown, hidden in ((True, "No"), (False, "Yes")):
            with self.subTest(showBeforeEarned=shown):
                code, page, _, err = self.sheet(gc_file(self.tmp.name, [{**ACH, "showBeforeEarned": shown,
                                                                         "repeatable": not shown}]))
                self.assertEqual(code, 0, err)
                self.assertIn(f'<th>Hidden <span class="api">showBeforeEarned</span></th><td class="v">{hidden}</td>'
                              f'<td><button type="button" data-copy="{hidden}">', page)

    def test_sheet_refuses_an_invalid_file(self):
        code, _, _, err = self.sheet(gc_file(self.tmp.name, [{**ACH, "points": 500}]))
        self.assertEqual(code, 2)
        self.assertIn("Apple allows at most 100 points", err)


class DryRunTests(unittest.TestCase):
    def test_every_command_dry_runs_without_credentials_or_network(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        text = os.path.join(tmp.name, "t.txt")
        with open(text, "w") as f:
            f.write("Notes")
        gc = os.path.join(tmp.name, "a.json")
        with open(gc, "w") as f:
            json.dump([ACH], f)
        lb = os.path.join(tmp.name, "l.json")
        with open(lb, "w") as f:
            json.dump([LB], f)
        cases = {
            "apps": (["apps"], None),
            "versions": (["versions", "com.x.app"], None),
            "builds": (["builds", "com.x.app"], None),
            "testflight-feedback": (["testflight-feedback", "com.x.app"], None),
            "whats-new": (["whats-new", "com.x.app", "2.0"], None),
            "create-version": (["create-version", "com.x.app", "2.0"], "POST " + BASE + "/v1/appStoreVersions"),
            "set-whats-new": (["set-whats-new", "com.x.app", "2.0", "--file", text],
                              "PATCH " + BASE + "/v1/appStoreVersionLocalizations/{localization-id}"),
            "set-promo-text": (["set-promo-text", "com.x.app", "2.0", "--file", text],
                               "PATCH " + BASE + "/v1/appStoreVersionLocalizations/{localization-id}"),
            "attach-build": (["attach-build", "com.x.app", "2.0", "--build", "41"],
                             "PATCH " + BASE + "/v1/appStoreVersions/{version-id}/relationships/build"),
            "what-to-test": (["what-to-test", "com.x.app", "--build", "41"], None),
            "set-what-to-test": (["set-what-to-test", "com.x.app", "--build", "41", "--file", text],
                                 "POST " + BASE + "/v1/betaBuildLocalizations"),
            "start-build": (["start-build", "com.x.app", "Release Flow"], "POST " + BASE + "/v1/ciBuildRuns"),
            "submit": (["submit", "com.x.app", "2.0", "--build", "41"],
                       "PATCH " + BASE + "/v1/reviewSubmissions/{review-submission-id}"),
            "achievements": (["achievements", "com.x.app", "--file", gc],
                             "GET " + BASE + "/v2/gameCenterAchievements/{new-item-id}/versions"),
            "leaderboards": (["leaderboards", "com.x.app", "--file", lb], "POST " + BASE + "/v2/gameCenterLeaderboards"),
        }
        sheet, one = os.path.join(tmp.name, "s.html"), os.path.join(tmp.name, "one.json")
        with open(one, "w") as f:
            json.dump({"format": "asc-game-center/1", "achievements": [ACH], "leaderboards": [LB]}, f)
        cases["game-center-validate"] = (["game-center-validate", "--file", one], None)
        cases["game-center-sheet"] = (["game-center-sheet", "--file", one, "--out", sheet], None)
        local = {"game-center-validate", "game-center-sheet"}  # local files only: never a request
        sub = next(a for a in asc.build_parser()._actions if isinstance(a, asc.argparse._SubParsersAction))
        self.assertEqual(set(cases), set(sub.choices))
        for name, (argv, expect) in cases.items():
            code, out, err = dry(argv)
            self.assertEqual(code, 0, (name, err))
            if name in local:
                self.assertNotIn(BASE, out, name)
                continue
            self.assertIn("GET " + BASE, out, name)
            self.assertNotIn("Bearer", out, name)
            self.assertNotIn("%7B", out, name)
            if expect:
                self.assertIn(expect, out, name)
                self.assertIn("nothing is sent", out, name)


if __name__ == "__main__":
    unittest.main()
