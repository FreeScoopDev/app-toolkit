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


class GameCenterTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)

    def file(self, data):
        path = os.path.join(self.tmp.name, "gc.json")
        with open(path, "w") as f:
            json.dump(data, f)
        return path

    def routes(self, existing=(), versions=(), current_locs=(), group=False):
        detail = {"type": "gameCenterDetails", "id": "D1",
                  "relationships": {"gameCenterGroup": {"data": {"type": "gameCenterGroups", "id": "G"} if group else None}}}
        return [APP, ("GET", "/v1/apps/A1/gameCenterDetail", {"data": detail}),
                ("GET", "/v1/gameCenterDetails/D1/gameCenterAchievementsV2", {"data": list(existing)}),
                ("GET", "/v1/gameCenterDetails/D1/gameCenterLeaderboardsV2", {"data": list(existing)}),
                ("GET", "/versions", {"data": list(versions) or [item("gameCenterAchievementVersions", "NV", state="PREPARE_FOR_SUBMISSION")]}),
                ("GET", "/localizations", {"data": list(current_locs)}),
                ("POST", "/v2/gameCenterAchievements", {"data": {"id": "NEW"}}),
                ("POST", "/v2/gameCenterLeaderboards", {"data": {"id": "NEWLB"}}),
                ("POST", "/v2/gameCenterAchievementLocalizations", {"data": {"id": "NL"}}),
                ("POST", "/v2/gameCenterLeaderboardLocalizations", {"data": {"id": "NL"}}),
                ("PATCH", "/v2/", {"data": {}})]

    def test_create_achievement(self):
        f = self.file([ACH])
        code, out, _, fake = run(["achievements", "com.x.app", "--file", f], self.routes())
        self.assertEqual((code, fake.writes()), (3, []))
        self.assertIn("com.x.app.first: create", out)
        code, _, _, fake = run(["achievements", "com.x.app", "--file", f, "--yes"], self.routes())
        self.assertEqual(code, 0)
        self.assertEqual(fake.writes(), [
            ("POST", BASE + "/v2/gameCenterAchievements", {
                "data": {"type": "gameCenterAchievements",
                         "attributes": {"referenceName": "First", "points": 10, "showBeforeEarned": True, "repeatable": False,
                                        "vendorIdentifier": "com.x.app.first"},
                         "relationships": {"gameCenterDetail": {"data": {"type": "gameCenterDetails", "id": "D1"}},
                                           "versions": {"data": [{"type": "gameCenterAchievementVersions", "id": "${new-version}"}]}}},
                "included": [{"type": "gameCenterAchievementVersions", "id": "${new-version}"}]}),
            ("POST", BASE + "/v2/gameCenterAchievementLocalizations", {"data": {
                "type": "gameCenterAchievementLocalizations",
                "attributes": {"locale": "en-US", "name": "First", "beforeEarnedDescription": "Do it", "afterEarnedDescription": "Did it"},
                "relationships": {"version": {"data": {"type": "gameCenterAchievementVersions", "id": "NV"}}}}})])
        self.assertIn((("GET", BASE + "/v2/gameCenterAchievements/NEW/versions?limit=200", None)), fake.calls)

    def test_update_achievement_sends_only_what_changed(self):
        have = item("gameCenterAchievements", "E1", vendorIdentifier="com.x.app.first", referenceName="First", points=5,
                    showBeforeEarned=True, repeatable=False)
        cur = item("gameCenterAchievementLocalizations", "EL", locale="en-US", name="First",
                   beforeEarnedDescription="Old", afterEarnedDescription="Did it")
        f = self.file([ACH])
        routes = self.routes(existing=[have], versions=[item("gameCenterAchievementVersions", "EV", state="PREPARE_FOR_SUBMISSION")],
                             current_locs=[cur])
        code, out, _, fake = run(["achievements", "com.x.app", "--file", f], routes)
        self.assertEqual((code, fake.writes()), (3, []))
        self.assertIn("points 5 -> 10", out)
        code, _, _, fake = run(["achievements", "com.x.app", "--file", f, "--yes"], routes)
        self.assertEqual(code, 0)
        self.assertEqual(fake.writes(), [
            ("PATCH", BASE + "/v2/gameCenterAchievements/E1", {"data": {"type": "gameCenterAchievements", "id": "E1",
                                                                         "attributes": {"points": 10}}}),
            ("PATCH", BASE + "/v2/gameCenterAchievementLocalizations/EL", {"data": {
                "type": "gameCenterAchievementLocalizations", "id": "EL", "attributes": {"beforeEarnedDescription": "Do it"}}})])

    def test_unchanged_and_live_items(self):
        same = item("gameCenterAchievements", "E1", vendorIdentifier="com.x.app.first", referenceName="First", points=10,
                    showBeforeEarned=True, repeatable=False)
        cur = item("gameCenterAchievementLocalizations", "EL", locale="en-US", **ACH["localizations"]["en-US"])
        f = self.file([ACH])
        code, out, _, fake = run(["achievements", "com.x.app", "--file", f, "--yes"], self.routes(existing=[same], current_locs=[cur]))
        self.assertEqual((code, fake.writes()), (0, []))
        self.assertIn("Nothing to do", out)
        live = [item("gameCenterAchievementVersions", "LV", state="LIVE")]
        code, out, _, fake = run(["achievements", "com.x.app", "--file", f, "--yes"], self.routes(existing=[same], versions=live))
        self.assertEqual((code, fake.writes()), (1, []))
        self.assertIn("Skipped com.x.app.first", out)

    def test_live_item_with_changed_attributes_gets_no_write(self):
        have = item("gameCenterAchievements", "E1", vendorIdentifier="com.x.app.first", referenceName="First", points=5,
                    showBeforeEarned=True, repeatable=False)
        live = [item("gameCenterAchievementVersions", "LV", state="LIVE")]
        other = {**ACH, "vendorIdentifier": "com.x.app.second"}
        code, out, _, fake = run(["achievements", "com.x.app", "--file", self.file([ACH, other]), "--yes"],
                                 self.routes(existing=[have], versions=live))
        self.assertEqual(code, 1)
        self.assertIn("Skipped com.x.app.first", out)
        self.assertIn("not made: points", out)
        self.assertNotIn("Updated com.x.app.first", out)
        self.assertEqual([(m, u.replace(BASE, "")) for m, u, _ in fake.writes()],
                         [("POST", "/v2/gameCenterAchievements"), ("POST", "/v2/gameCenterAchievementLocalizations")])

    def test_archived_items_are_skipped(self):
        have = item("gameCenterAchievements", "E1", vendorIdentifier="com.x.app.first", referenceName="First", points=5,
                    showBeforeEarned=True, repeatable=False, archived=True)
        code, out, _, fake = run(["achievements", "com.x.app", "--file", self.file([ACH]), "--yes"], self.routes(existing=[have]))
        self.assertEqual((code, fake.writes()), (1, []))
        self.assertIn("archived", out)

    def test_create_stops_when_the_new_item_has_no_single_version(self):
        routes = self.routes()
        routes[4] = ("GET", "/versions", {"data": []})
        code, _, err, fake = run(["achievements", "com.x.app", "--file", self.file([ACH]), "--yes"], routes)
        self.assertEqual(code, 1)
        self.assertEqual(len(fake.writes()), 1)
        self.assertIn("text was not added", err)

    def test_group_apps_are_refused(self):
        code, _, _, fake = run(["achievements", "com.x.app", "--file", self.file([ACH]), "--yes"], self.routes(group=True))
        self.assertEqual((code, fake.writes()), (1, []))

    def test_create_leaderboard(self):
        code, _, _, fake = run(["leaderboards", "com.x.app", "--file", self.file([LB]), "--yes"], self.routes())
        self.assertEqual(code, 0)
        method, url, body = fake.writes()[0]
        self.assertEqual((method, url), ("POST", BASE + "/v2/gameCenterLeaderboards"))
        self.assertEqual(body["data"]["attributes"], {"referenceName": "Best", "defaultFormatter": "INTEGER", "scoreSortType": "DESC",
                                                      "submissionType": "BEST_SCORE", "vendorIdentifier": "com.x.app.best"})
        self.assertEqual(body["included"], [{"type": "gameCenterLeaderboardVersions", "id": "${new-version}"}])
        self.assertEqual(fake.writes()[1][2]["data"]["relationships"],
                         {"version": {"data": {"type": "gameCenterLeaderboardVersions", "id": "NV"}}})

    def test_file_is_checked_strictly_before_any_request(self):
        bad = [
            [],
            [{**ACH, "pionts": 5}],
            [{k: v for k, v in ACH.items() if k != "points"}],
            [{**ACH, "points": "10"}],
            [{**ACH, "showBeforeEarned": 1}],
            [ACH, ACH],
            [{**ACH, "localizations": {}}],
            [{**ACH, "localizations": {"en-US": {"name": "First"}}}],
            [{**ACH, "vendorIdentifier": ""}],
            [{**ACH, "localizations": {"en-US": {**ACH["localizations"]["en-US"], "nmae": "x"}}}],
            [{**ACH, "localizations": {"en-US": {**ACH["localizations"]["en-US"], "name": 5}}}],
        ]
        for data in bad:
            code, _, _, fake = run(["achievements", "com.x.app", "--file", self.file(data), "--yes"])
            self.assertEqual((code, fake.calls), (2, []), data)
        code, _, err, fake = run(["leaderboards", "com.x.app", "--file", self.file([{**LB, "defaultFormatter": "NUMBER"}]), "--yes"])
        self.assertEqual((code, fake.calls), (2, []))
        self.assertIn("INTEGER", err)
        for data in ([{**LB, "scoreRangeStart": 0}], [{**LB, "localizations": {"en-US": {"name": "Best", "formatterSufix": "pts"}}}],
                     [{**LB, "localizations": {"en-US": {"name": "Best", "formatterSuffix": 3}}}]):
            code, _, _, fake = run(["leaderboards", "com.x.app", "--file", self.file(data), "--yes"])
            self.assertEqual((code, fake.calls), (2, []), data)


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
        sub = next(a for a in asc.build_parser()._actions if isinstance(a, asc.argparse._SubParsersAction))
        self.assertEqual(set(cases), set(sub.choices))
        for name, (argv, expect) in cases.items():
            code, out, err = dry(argv)
            self.assertEqual(code, 0, (name, err))
            self.assertIn("GET " + BASE, out, name)
            self.assertNotIn("Bearer", out, name)
            self.assertNotIn("%7B", out, name)
            if expect:
                self.assertIn(expect, out, name)
                self.assertIn("nothing is sent", out, name)


if __name__ == "__main__":
    unittest.main()
