#!/usr/bin/env python3
"""App Store Connect API client for the release steps Joe does by hand.

    bin/asc.py <command> [args] [--dry-run] [--yes]

Read-only commands print what App Store Connect holds. Write commands first
print what they will change and stop (exit 3) unless --yes is given. Every
command takes --dry-run, which sends nothing, needs no credentials, and prints
each request it would send, with {placeholders} where a value would come from
an earlier answer.

Credentials (never printed, never read from inside a git repository):
  ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_PATH   environment variables, or
  ~/.config/asc/config.json                 {"key_id": ..., "issuer_id": ..., "key_path": ...}
  (ASC_CONFIG names another config file.)

Python 3 standard library only. The token is signed by the `openssl` command
(ES256), so there is nothing to install. docs/asc.md has the setup steps.

Exit codes: 0 done, 1 App Store Connect refused or the state is not what the
command needs, 2 bad arguments or configuration, 3 a write stopped for --yes,
4 (game-center-validate only) the file is valid but has fields still to confirm.
"""
import argparse
import base64
import hashlib
import html
import json
import os
import re
import shutil
import subprocess
import sys
import time
import unicodedata
import urllib.error
import urllib.parse
import urllib.request

BASE = "https://api.appstoreconnect.apple.com"
TOKEN_SECONDS = 600  # Apple refuses anything over 20 minutes
DEFAULT_CONFIG = "~/.config/asc/config.json"
MAX_PAGES = 20


class Fail(Exception):
    """A problem to report in one line. code is the exit code."""

    def __init__(self, message, code=1):
        super().__init__(message)
        self.code = code


# --- credentials -----------------------------------------------------------

def inside_git_repo(path):
    """True when path, or any folder above it, is a git checkout."""
    d = os.path.dirname(os.path.realpath(path))
    while True:
        if os.path.exists(os.path.join(d, ".git")):
            return True
        parent = os.path.dirname(d)
        if parent == d:
            return False
        d = parent


def load_credentials(env):
    """Returns {"key_id", "issuer_id", "key_path"} from the environment, else
    the config file. Refuses a config or key file kept inside a git repo."""
    names = {"key_id": "ASC_KEY_ID", "issuer_id": "ASC_ISSUER_ID", "key_path": "ASC_KEY_PATH"}
    creds = {k: env.get(v, "").strip() for k, v in names.items()}
    if any(creds.values()) and not all(creds.values()):
        missing = ", ".join(names[k] for k, v in creds.items() if not v)
        raise Fail(f"Credentials: set all three environment variables or none (missing: {missing}).", 2)
    if not all(creds.values()):
        cfg = os.path.expanduser(env.get("ASC_CONFIG") or DEFAULT_CONFIG)
        if not os.path.isfile(cfg):
            raise Fail(f"No credentials: set ASC_KEY_ID, ASC_ISSUER_ID and ASC_KEY_PATH, or create {cfg} "
                       "(docs/asc.md has the steps).", 2)
        if inside_git_repo(cfg):
            raise Fail(f"Refusing {cfg}: it is inside a git repository. Keep credentials outside every repo.", 2)
        try:
            with open(cfg) as f:
                data = json.load(f)
        except (OSError, ValueError) as e:
            raise Fail(f"Cannot read {cfg}: {e}", 2)
        if not isinstance(data, dict):
            raise Fail(f"{cfg} must hold one JSON object.", 2)
        creds = {k: str(data.get(k, "")).strip() for k in names}
        missing = [k for k, v in creds.items() if not v]
        if missing:
            raise Fail(f"{cfg} is missing: {', '.join(missing)}.", 2)
    creds["key_path"] = os.path.expanduser(creds["key_path"])
    if not os.path.isfile(creds["key_path"]):
        raise Fail("The key file named by the credentials does not exist.", 2)
    if inside_git_repo(creds["key_path"]):
        raise Fail("Refusing the key file: it is inside a git repository. Keep it outside every repo.", 2)
    return creds


# --- token -----------------------------------------------------------------

def b64url(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def der_to_raw(der):
    """An ECDSA P-256 signature as openssl writes it (DER: SEQUENCE of two
    INTEGERs) to the 64 bytes r||s that a JWT carries."""
    def fail():
        raise Fail("openssl returned a signature this script cannot read.", 1)

    def read_len(i):
        if i >= len(der):
            fail()
        n = der[i]
        i += 1
        if n & 0x80:
            count = n & 0x7F
            if count == 0 or count > 2 or i + count > len(der):
                fail()
            n = int.from_bytes(der[i:i + count], "big")
            i += count
        return n, i

    if len(der) < 8 or der[0] != 0x30:
        fail()
    total, i = read_len(1)
    if i + total != len(der):
        fail()
    out = b""
    for _ in range(2):
        if i >= len(der) or der[i] != 0x02:
            fail()
        n, i = read_len(i + 1)
        if n == 0 or i + n > len(der):
            fail()
        value = int.from_bytes(der[i:i + n], "big")
        i += n
        if value >= 1 << 256:
            fail()
        out += value.to_bytes(32, "big")
    if i != len(der):
        fail()
    return out


def find_openssl():
    return shutil.which("openssl") or ("/usr/bin/openssl" if os.path.exists("/usr/bin/openssl") else None)


def make_token(creds, now=None):
    """A signed ES256 token for a team key, good for TOKEN_SECONDS."""
    openssl = find_openssl()
    if not openssl:
        raise Fail("The openssl command is needed to sign the token and was not found.", 2)
    now = int(time.time() if now is None else now)
    header = {"alg": "ES256", "kid": creds["key_id"], "typ": "JWT"}
    payload = {"iss": creds["issuer_id"], "iat": now, "exp": now + TOKEN_SECONDS, "aud": "appstoreconnect-v1"}
    signing_input = ".".join(b64url(json.dumps(part, separators=(",", ":")).encode()) for part in (header, payload))
    run = subprocess.run([openssl, "dgst", "-sha256", "-sign", creds["key_path"]],
                         input=signing_input.encode("ascii"), capture_output=True)
    if run.returncode != 0:
        # openssl's own message can name the key path, nothing more secret than that; keep it out anyway.
        raise Fail("openssl could not sign with the key file (is it the .p8 Apple gave you?).", 2)
    return signing_input + "." + b64url(der_to_raw(run.stdout))


# --- requests --------------------------------------------------------------

def build_url(path, params=None):
    """path plus a query string. Brackets and commas stay readable, as in Apple's docs."""
    if path.startswith("https://"):
        return path
    url = BASE + path
    if params:
        url += "?" + urllib.parse.urlencode(params, safe="[],.-{}", quote_via=urllib.parse.quote)
    return url


def resource(rtype, attributes=None, relationships=None, rid=None):
    """A JSON:API request body: {"data": {"type", "id"?, "attributes"?, "relationships"?}}.
    relationships maps a name to (type, id)."""
    data = {"type": rtype}
    if rid is not None:
        data["id"] = rid
    if attributes:
        data["attributes"] = attributes
    if relationships:
        data["relationships"] = {name: {"data": {"type": t, "id": i}} for name, (t, i) in relationships.items()}
    return {"data": data}


class NoRedirect(urllib.request.HTTPRedirectHandler):
    """Refuses every redirect. urllib would carry the Authorization header to
    whatever host a redirect names, and would turn a redirected POST into a GET
    whose answer looks like success."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


OPENER = urllib.request.build_opener(NoRedirect)


def http_send(method, url, body, token):
    """The one place that talks to the network. Returns the parsed JSON answer ({} when empty)."""
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method)
    req.add_header("Authorization", "Bearer " + token)
    req.add_header("Accept", "application/json")
    if data is not None:
        req.add_header("Content-Type", "application/json")
    try:
        with OPENER.open(req, timeout=60) as resp:
            text = resp.read().decode("utf-8")
    except urllib.error.HTTPError as e:
        raise Fail(describe_http_error(method, url, e.code, e.read().decode("utf-8", "replace")), 1)
    except urllib.error.URLError as e:
        raise Fail(f"{method} {url}: could not reach App Store Connect ({e.reason}).", 1)
    except OSError as e:  # a timeout or dropped connection while reading
        raise Fail(f"{method} {url}: the connection failed ({type(e).__name__}). A write may or may not "
                   "have been made; check before running it again.", 1)
    try:
        return json.loads(text) if text.strip() else {}
    except ValueError:
        raise Fail(f"{method} {url}: the answer was not JSON.", 1)


def describe_http_error(method, url, status, text):
    lines = [f"{method} {url} was refused with HTTP {status}."]
    try:
        for err in json.loads(text).get("errors", []):
            lines.append("  {}: {}".format(err.get("code") or err.get("title") or "error",
                                          err.get("detail") or err.get("title") or ""))
    except (ValueError, AttributeError):
        pass
    if status in (401, 403):
        lines.append("  401 means the key, issuer or key file is wrong or revoked; 403 means the key's role "
                     "does not allow this (docs/asc.md says which role each command needs).")
    return "\n".join(lines)


class Api:
    """Sends requests, or in dry-run prints them and sends nothing.

    send is a function (method, url, body) -> parsed JSON; the tests pass a
    fake. In dry-run there is no send at all, so nothing can reach the network.
    """

    def __init__(self, send=None, dry_run=False, out=None):
        self.send = send
        self.dry_run = dry_run
        self.out = out or sys.stdout
        self.confirmed = False  # set by confirm(); write() refuses without it

    def say(self, text=""):
        print(text, file=self.out)

    def show(self, method, url, body, note=None):
        self.say(f"{method} {url}" + (f"   # {note}" if note else ""))
        if body is not None:
            for line in json.dumps(body, indent=2, ensure_ascii=False).splitlines():
                self.say("    " + line)

    def get(self, path, params=None, note=None):
        """One GET. In dry-run prints it and returns None."""
        url = build_url(path, params)
        if self.dry_run:
            self.show("GET", url, None, note)
            return None
        return self.send("GET", url, None)

    def get_all(self, path, params=None, note=None, limit=None):
        """Every item across pages (up to limit). In dry-run prints the first request and returns None."""
        doc = self.get(path, params, note)
        if doc is None:
            return None
        items, included = list(doc.get("data", [])), list(doc.get("included", []))
        pages = 1
        while (doc.get("links") or {}).get("next") and (limit is None or len(items) < limit):
            if pages >= MAX_PAGES:
                raise Fail(f"More than {MAX_PAGES} pages from {path}; narrow the request.", 1)
            nxt = doc["links"]["next"]
            if not str(nxt).startswith(BASE + "/"):
                raise Fail("App Store Connect's answer pointed its next page at another host; stopping.", 1)
            doc = self.send("GET", nxt, None)
            items += doc.get("data", [])
            included += doc.get("included", [])
            pages += 1
        return {"data": items[:limit] if limit else items, "included": included}

    def write(self, method, path, body, note=None):
        """A POST, PATCH or DELETE. Callers reach this only after confirm()."""
        url = build_url(path)
        if self.dry_run:
            self.show(method, url, body, note)
            return None
        if not self.confirmed:
            raise Fail(f"Bug: {method} {path} was about to be sent without --yes. Nothing was sent.", 1)
        return self.send(method, url, body)


# --- lookups ---------------------------------------------------------------

EDITABLE_STATES = ("PREPARE_FOR_SUBMISSION", "DEVELOPER_REJECTED", "REJECTED", "METADATA_REJECTED", "INVALID_BINARY")
WHATS_NEW_MAX = 4000
PROMO_MAX = 170


def attrs(item):
    return item.get("attributes") or {}


def table(api, header, rows):
    rows = [[("" if c is None else str(c)) for c in r] for r in rows]
    widths = [max(len(str(h)), *(len(r[i]) for r in rows)) if rows else len(str(h)) for i, h in enumerate(header)]
    api.say("  ".join(str(h).ljust(w) for h, w in zip(header, widths)).rstrip())
    for r in rows:
        api.say("  ".join(c.ljust(w) for c, w in zip(r, widths)).rstrip())
    if not rows:
        api.say("(none)")


def find_app(api, app):
    """An app's id from its Apple ID (digits), bundle id (has a dot) or exact name."""
    if app.isdigit():
        return app
    key = "filter[bundleId]" if "." in app else "filter[name]"
    doc = api.get_all("/v1/apps", {key: app, "limit": 200}, note="find the app")
    if doc is None:
        return "{app-id}"
    field = "bundleId" if "." in app else "name"
    exact = [a for a in doc["data"] if attrs(a).get(field) == app]  # the filters match prefixes too
    if len(exact) != 1:
        raise Fail(f"Expected one app matching {app!r}, found {len(exact)}. Use the bundle id or the Apple ID.", 1)
    return exact[0]["id"]


def find_version(api, app_id, version, platform):
    doc = api.get_all(f"/v1/apps/{app_id}/appStoreVersions",
                      {"filter[versionString]": version, "filter[platform]": platform, "limit": 200},
                      note="find the version")
    if doc is None:
        return {"id": "{version-id}", "attributes": {}}
    exact = [v for v in doc["data"] if attrs(v).get("versionString") == version]
    if len(exact) != 1:
        raise Fail(f"Expected one {platform} version {version}, found {len(exact)}.", 1)
    return exact[0]


def version_localizations(api, version_id):
    doc = api.get_all(f"/v1/appStoreVersions/{version_id}/appStoreVersionLocalizations", {"limit": 200},
                      note="read the version's localizations")
    return None if doc is None else doc["data"]


def pick_localization(locs, locale):
    if locs is None:
        return {"id": "{localization-id}", "attributes": {"locale": locale or "{locale}"}}
    have = ", ".join(sorted(attrs(l).get("locale", "?") for l in locs)) or "none"
    if locale:
        match = [l for l in locs if attrs(l).get("locale") == locale]
        if len(match) != 1:
            raise Fail(f"The version has no {locale} localization (it has: {have}).", 1)
        return match[0]
    if len(locs) != 1:
        raise Fail(f"The version has several localizations ({have}); name one with --locale.", 2)
    return locs[0]


def attached_build(api, version_id):
    """The build attached to a version, or None. In dry-run a placeholder."""
    doc = api.get(f"/v1/appStoreVersions/{version_id}/build", note="read the attached build")
    if doc is None:
        return {"id": "{build-id}", "attributes": {"version": "{build-number}"}}
    return doc.get("data") or None


def confirm(api, args, lines):
    """Prints what a write will change. Stops (exit 3) unless --yes; a dry run goes on, since it sends nothing."""
    api.say("Will change:" if not api.dry_run else "Dry run, nothing is sent. Would change:")
    for line in lines:
        api.say("  " + line)
    if api.dry_run:
        return
    if not args.yes:
        raise Fail("Nothing was sent. Run again with --yes to make this change.", 3)
    api.confirmed = True


def report_status(api, args, status):
    """Writes the outcome of a write to --status-file, when given: "unchanged",
    or "changed" (attach-build adds " previous=<build>|none"). Callers such as
    ship.sh decide from this file, which no text being set can forge."""
    path = getattr(args, "status_file", None)
    if path and not api.dry_run:
        try:
            with open(path, "w", encoding="utf-8") as f:
                f.write(status + "\n")
        except OSError as e:
            raise Fail(f"Cannot write the status file {path}: {e}", 1)


def read_text(path, limit, what):
    try:
        with open(path, encoding="utf-8") as f:
            text = f.read().strip()
    except (OSError, UnicodeDecodeError) as e:
        raise Fail(f"Cannot read {path}: {e}", 2)
    if not text:
        raise Fail(f"{path} is empty.", 2)
    if len(text) > limit:
        raise Fail(f"{what} is {len(text)} characters; App Store Connect allows {limit}.", 2)
    return text


def indent(text):
    return ["    | " + line for line in (text or "(empty)").splitlines()]


# --- read-only commands ----------------------------------------------------

def cmd_apps(api, args):
    doc = api.get_all("/v1/apps", {"sort": "name", "limit": 200})
    if doc is None:
        return
    table(api, ["APPLE ID", "BUNDLE ID", "NAME"],
          [[a["id"], attrs(a).get("bundleId"), attrs(a).get("name")] for a in doc["data"]])


def cmd_versions(api, args):
    app_id = find_app(api, args.app)
    doc = api.get_all(f"/v1/apps/{app_id}/appStoreVersions", {"limit": 200})
    if doc is None:
        return
    rows = sorted(doc["data"], key=lambda v: attrs(v).get("createdDate") or "", reverse=True)
    table(api, ["VERSION", "PLATFORM", "STATE", "RELEASE", "CREATED"],
          [[attrs(v).get("versionString"), attrs(v).get("platform"), attrs(v).get("appVersionState"),
            attrs(v).get("releaseType"), attrs(v).get("createdDate")] for v in rows])


def cmd_builds(api, args):
    app_id = find_app(api, args.app)
    doc = api.get_all("/v1/builds", {"filter[app]": app_id, "sort": "-uploadedDate", "limit": args.limit},
                      limit=args.limit)
    # The Build resource has no commit. Xcode Cloud's build run does, and lists the builds it made.
    products = api.get_all("/v1/ciProducts", {"filter[app]": app_id, "limit": 200},
                           note="the app's Xcode Cloud product, for commits")
    commits = {}
    if products is None:
        api.get("/v1/ciProducts/{ci-product-id}/buildRuns", {"sort": "-number", "limit": 200},
                note="Xcode Cloud runs, newest first")
        api.get("/v1/ciBuildRuns/{build-run-id}/builds", {"limit": 200},
                note="for each run numbered like a listed build: the builds it made")
        return
    # A run's number is the build number it stamps, so only runs numbered like a listed build are
    # asked for their builds. (Live, 2026-12-09: include=builds on the run list comes back empty.)
    wanted = {str(attrs(b).get("version")) for b in doc["data"]}
    for product in products["data"]:
        runs = api.get_all(f"/v1/ciProducts/{product['id']}/buildRuns", {"sort": "-number", "limit": 200}, limit=200)
        for run in runs["data"]:
            if str(attrs(run).get("number")) not in wanted:
                continue
            sha = (attrs(run).get("sourceCommit") or {}).get("commitSha")
            for b in api.get_all(f"/v1/ciBuildRuns/{run['id']}/builds", {"limit": 200})["data"]:
                commits[b["id"]] = sha
    table(api, ["BUILD", "STATE", "EXPIRED", "UPLOADED", "COMMIT"],
          [[attrs(b).get("version"), attrs(b).get("processingState"), attrs(b).get("expired"),
            attrs(b).get("uploadedDate"), commits.get(b["id"]) or "-"] for b in doc["data"]])
    api.say("COMMIT comes from the Xcode Cloud run that made the build; '-' means Xcode Cloud lists no such run "
            "(it keeps only recent ones, or the build was a manual archive).")


def cmd_testflight_feedback(api, args):
    app_id = find_app(api, args.app)
    rows = []
    for kind, path in (("screenshot", "betaFeedbackScreenshotSubmissions"), ("crash", "betaFeedbackCrashSubmissions")):
        doc = api.get_all(f"/v1/apps/{app_id}/{path}", {"sort": "-createdDate", "include": "build", "limit": args.limit},
                          limit=args.limit)
        if doc is None:
            continue
        numbers = {i["id"]: attrs(i).get("version") for i in doc["included"] if i.get("type") == "builds"}
        for f in doc["data"]:
            build = (((f.get("relationships") or {}).get("build") or {}).get("data") or {}).get("id")
            a = attrs(f)
            rows.append([a.get("createdDate"), kind, numbers.get(build) or "-", a.get("deviceModel"),
                         a.get("osVersion"), " ".join((a.get("comment") or "").split())])
    if api.dry_run:
        return
    rows.sort(key=lambda r: r[0] or "", reverse=True)
    # Testers' email addresses are in the answer and deliberately not printed.
    table(api, ["DATE", "KIND", "BUILD", "DEVICE", "OS", "COMMENT"], rows[:args.limit])


def cmd_whats_new(api, args):
    app_id = find_app(api, args.app)
    version = find_version(api, app_id, args.version, args.platform)
    locs = version_localizations(api, version["id"])
    if locs is None:
        return
    api.say(f"{args.version} ({args.platform}) is {attrs(version).get('appVersionState')}")
    for loc in sorted(locs, key=lambda l: attrs(l).get("locale") or ""):
        if args.locale and attrs(loc).get("locale") != args.locale:
            continue
        api.say(f"{attrs(loc).get('locale')}: What's New")
        for line in indent(attrs(loc).get("whatsNew")):
            api.say(line)
        api.say(f"{attrs(loc).get('locale')}: promotional text")
        for line in indent(attrs(loc).get("promotionalText")):
            api.say(line)


# --- version writes --------------------------------------------------------

def cmd_create_version(api, args):
    app_id = find_app(api, args.app)
    doc = api.get_all(f"/v1/apps/{app_id}/appStoreVersions",
                      {"filter[versionString]": args.version, "filter[platform]": args.platform, "limit": 200},
                      note="check it does not exist yet")
    if doc is not None and any(attrs(v).get("versionString") == args.version for v in doc["data"]):
        raise Fail(f"{args.platform} version {args.version} already exists.", 1)
    attributes = {"platform": args.platform, "versionString": args.version}
    if args.release_type:
        attributes["releaseType"] = args.release_type
    confirm(api, args, [f"create {args.platform} version {args.version} for app {app_id}"
                        + (f", release type {args.release_type}" if args.release_type else "")])
    done = api.write("POST", "/v1/appStoreVersions",
                     resource("appStoreVersions", attributes, {"app": ("apps", app_id)}))
    if done is not None:
        api.say(f"Created version {args.version} (id {done['data']['id']}).")


def set_text(api, args, field, label, limit, any_state):
    text = read_text(args.file, limit, label)
    app_id = find_app(api, args.app)
    version = find_version(api, app_id, args.version, args.platform)
    state = attrs(version).get("appVersionState")
    if not api.dry_run and not any_state and state not in EDITABLE_STATES:
        raise Fail(f"Version {args.version} is {state}; {label} can only be changed before review.", 1)
    loc = pick_localization(version_localizations(api, version["id"]), args.locale)
    current = attrs(loc).get(field)
    if not api.dry_run and (current or "").strip() == text:
        api.say(f"{label} for {attrs(loc).get('locale')} already matches {args.file}. Nothing to do.")
        report_status(api, args, "unchanged")
        return
    confirm(api, args, [f"{label} of {args.version} ({attrs(loc).get('locale')}), from:"] + indent(current)
            + ["to:"] + indent(text))
    done = api.write("PATCH", f"/v1/appStoreVersionLocalizations/{loc['id']}",
                     resource("appStoreVersionLocalizations", {field: text}, rid=loc["id"]))
    if done is not None:
        api.say(f"{label} updated.")
    report_status(api, args, "changed")


def cmd_set_whats_new(api, args):
    set_text(api, args, "whatsNew", "What's New", WHATS_NEW_MAX, any_state=False)


def cmd_set_promo_text(api, args):
    set_text(api, args, "promotionalText", "Promotional text", PROMO_MAX, any_state=True)


def cmd_attach_build(api, args):
    app_id = find_app(api, args.app)
    version = find_version(api, app_id, args.version, args.platform)
    state = attrs(version).get("appVersionState")
    if not api.dry_run and state not in EDITABLE_STATES:
        raise Fail(f"Version {args.version} is {state}; its build can only be changed before review.", 1)
    doc = api.get_all("/v1/builds", {"filter[app]": app_id, "filter[version]": args.build,
                                     "filter[preReleaseVersion.version]": args.version,
                                     "filter[preReleaseVersion.platform]": args.platform, "limit": 200},
                      note="find the build")
    if doc is None:
        build = {"id": "{build-id}", "attributes": {}}
    else:
        exact = [b for b in doc["data"] if attrs(b).get("version") == args.build]
        if len(exact) != 1:
            raise Fail(f"Expected one build {args.build} of {args.version}, found {len(exact)}.", 1)
        build = exact[0]
        if attrs(build).get("processingState") != "VALID" or attrs(build).get("expired"):
            raise Fail(f"Build {args.build} cannot be attached: processing state "
                       f"{attrs(build).get('processingState')}, expired {attrs(build).get('expired')}.", 1)
    current = attached_build(api, version["id"])
    if not api.dry_run and current and current["id"] == build["id"]:
        api.say(f"Build {args.build} is already attached to {args.version}. Nothing to do.")
        report_status(api, args, "unchanged")
        return
    was = attrs(current).get("version") if current else "none"
    confirm(api, args, [f"build attached to {args.version}: {was} -> {args.build}"])
    api.write("PATCH", f"/v1/appStoreVersions/{version['id']}/relationships/build",
              {"data": {"type": "builds", "id": build["id"]}})
    if not api.dry_run:
        api.say(f"Build {args.build} attached to {args.version}.")
    report_status(api, args, f"changed previous={was}")


# --- TestFlight What to Test -----------------------------------------------
# Apple's resource is betaBuildLocalizations: attributes locale and whatsNew
# (the What to Test text), read with GET /v1/builds/{id}/betaBuildLocalizations,
# made with POST /v1/betaBuildLocalizations (locale, whatsNew, relationship
# build), changed with PATCH /v1/betaBuildLocalizations/{id} (whatsNew).
# Apple's documentation states no length limit for whatsNew, so none is
# checked here: if Apple refuses the text, its own error is the message and
# nothing else was changed (docs/asc.md).

def find_build(api, app_id, number, version):
    """The one build numbered `number` (of `version`, when given). Refuses none or several."""
    params = {"filter[app]": app_id, "filter[version]": number, "limit": 200}
    if version:
        params["filter[preReleaseVersion.version]"] = version
    doc = api.get_all("/v1/builds", params, note="find the build")
    if doc is None:
        return {"id": "{build-id}", "attributes": {"version": number}}
    exact = [b for b in doc["data"] if attrs(b).get("version") == number]
    of = f" of {version}" if version else ""
    if not exact:
        raise Fail(f"App Store Connect lists no build {number}{of}.", 1)
    if len(exact) > 1:
        raise Fail(f"App Store Connect lists {len(exact)} builds numbered {number}{of}; "
                   + ("name the version with --version." if not version else "this command cannot tell them apart."), 1)
    return exact[0]


def beta_localizations(api, build_id):
    doc = api.get_all(f"/v1/builds/{build_id}/betaBuildLocalizations", {"limit": 200},
                      note="read the build's What to Test localizations")
    return None if doc is None else doc["data"]


def read_given_text(args):
    """--text or --file, exactly as given: no strip, no newline added or removed."""
    if args.text is not None:
        text = args.text
    else:
        try:
            with open(args.file, encoding="utf-8", newline="") as f:
                text = f.read()
        except (OSError, UnicodeDecodeError) as e:
            raise Fail(f"Cannot read {args.file}: {e}", 2)
    if not text.strip():
        raise Fail("The What to Test text is empty.", 2)
    return text


def cmd_what_to_test(api, args):
    app_id = find_app(api, args.app)
    build = find_build(api, app_id, args.build, args.version)
    locs = beta_localizations(api, build["id"])
    if locs is None:
        return
    api.say(f"Build {args.build}" + (f" of {args.version}" if args.version else "") + ": What to Test")
    if not locs:
        api.say("(no localizations yet)")
    for loc in sorted(locs, key=lambda l: attrs(l).get("locale") or ""):
        api.say(f"{attrs(loc).get('locale')}:")
        for line in indent(attrs(loc).get("whatsNew")):
            api.say(line)


def cmd_set_what_to_test(api, args):
    text = read_given_text(args)
    app_id = find_app(api, args.app)
    build = find_build(api, app_id, args.build, args.version)
    locs = beta_localizations(api, build["id"])
    body_attrs = {"whatsNew": text}
    if locs is None:  # dry run: whether the locale exists is unknown, so show both requests
        locale = args.locale or "{locale}"
        confirm(api, args, [f"What to Test of build {args.build} ({locale}) to:"] + indent(text))
        api.write("PATCH", "/v1/betaBuildLocalizations/{beta-build-localization-id}",
                  resource("betaBuildLocalizations", body_attrs, rid="{beta-build-localization-id}"),
                  note=f"if the build already has a localization for {locale}")
        api.write("POST", "/v1/betaBuildLocalizations",
                  resource("betaBuildLocalizations", {"locale": locale, **body_attrs}, {"build": ("builds", build["id"])}),
                  note="if it has none")
        return
    have = ", ".join(sorted(attrs(l).get("locale", "?") for l in locs)) or "none"
    if args.locale:
        match = [l for l in locs if attrs(l).get("locale") == args.locale]
        if len(match) > 1:
            raise Fail(f"Build {args.build} has {len(match)} {args.locale} localizations; change it in App Store Connect.", 1)
        loc, locale = (match[0] if match else None), args.locale
    elif len(locs) == 1:
        loc, locale = locs[0], attrs(locs[0]).get("locale")
    elif not locs:
        raise Fail(f"Build {args.build} has no What to Test localization yet; name the locale to add with --locale.", 2)
    else:
        raise Fail(f"Build {args.build} has several localizations ({have}); name one with --locale.", 2)
    current = attrs(loc).get("whatsNew") if loc else None
    if loc and current == text:
        api.say(f"What to Test for {locale} already matches. Nothing to do.")
        report_status(api, args, "unchanged")
        return
    if loc:
        confirm(api, args, [f"What to Test of build {args.build} ({locale}), from:"] + indent(current) + ["to:"] + indent(text))
        api.write("PATCH", f"/v1/betaBuildLocalizations/{loc['id']}",
                  resource("betaBuildLocalizations", body_attrs, rid=loc["id"]))
        api.say(f"What to Test for {locale} updated.")
        report_status(api, args, "changed")
    else:
        confirm(api, args, [f"What to Test of build {args.build}: add {locale} (it has: {have}), text:"] + indent(text))
        api.write("POST", "/v1/betaBuildLocalizations",
                  resource("betaBuildLocalizations", {"locale": locale, **body_attrs}, {"build": ("builds", build["id"])}))
        api.say(f"What to Test for {locale} added.")
        report_status(api, args, "changed")


def cmd_submit(api, args):
    app_id = find_app(api, args.app)
    version = find_version(api, app_id, args.version, args.platform)
    state = attrs(version).get("appVersionState")
    build = attached_build(api, version["id"])
    locs = version_localizations(api, version["id"])
    open_subs = api.get_all("/v1/reviewSubmissions",
                            {"filter[app]": app_id, "filter[platform]": args.platform,
                             "filter[state]": "READY_FOR_REVIEW,UNRESOLVED_ISSUES,WAITING_FOR_REVIEW,IN_REVIEW",
                             "include": "items", "limit": 200}, note="look for a submission already open")
    reuse = None
    if not api.dry_run:
        if state not in ("PREPARE_FOR_SUBMISSION", "DEVELOPER_REJECTED"):
            raise Fail(f"Version {args.version} is {state}; only a version being prepared can be submitted.", 1)
        if not build:
            raise Fail(f"Version {args.version} has no build attached. Run attach-build first.", 1)
        if attrs(build).get("version") != args.build:
            raise Fail(f"--build {args.build} does not match the attached build "
                       f"({attrs(build).get('version')}). Nothing was sent.", 1)
        for loc in locs:
            if not (attrs(loc).get("whatsNew") or "").strip():
                api.say(f"Note: {attrs(loc).get('locale')} has no What's New (fine for a first version only).")
        for sub in open_subs["data"]:
            items = ((sub.get("relationships") or {}).get("items") or {}).get("data")
            if attrs(sub).get("state") == "READY_FOR_REVIEW" and items == [] and reuse is None:
                reuse = sub["id"]  # an empty draft, e.g. left by a run that stopped early
            else:
                count = "an unknown number of" if items is None else len(items)
                raise Fail(f"A review submission is already open for this app ({attrs(sub).get('state')}, "
                           f"{count} item(s)). Finish or cancel it in App Store Connect first.", 1)
    lines = [f"submit {args.platform} version {args.version}, build {args.build}, for App Review"]
    if reuse:
        lines.append(f"(reusing the empty draft submission {reuse})")
    for loc in locs or []:
        lines += [f"What's New ({attrs(loc).get('locale')}):"] + indent(attrs(loc).get("whatsNew"))
    confirm(api, args, lines)
    if reuse:
        sub_id = reuse
    else:
        made = api.write("POST", "/v1/reviewSubmissions",
                         resource("reviewSubmissions", {"platform": args.platform}, {"app": ("apps", app_id)}))
        sub_id = "{review-submission-id}" if made is None else made["data"]["id"]
    api.write("POST", "/v1/reviewSubmissionItems",
              resource("reviewSubmissionItems", None, {"reviewSubmission": ("reviewSubmissions", sub_id),
                                                       "appStoreVersion": ("appStoreVersions", version["id"])}))
    api.write("PATCH", f"/v1/reviewSubmissions/{sub_id}",
              resource("reviewSubmissions", {"submitted": True}, rid=sub_id))
    if not api.dry_run:
        api.say(f"Submitted {args.version} build {args.build} for review.")


# --- Xcode Cloud -----------------------------------------------------------

def cmd_start_build(api, args):
    app_id = find_app(api, args.app)
    products = api.get_all("/v1/ciProducts", {"filter[app]": app_id, "limit": 200}, note="the app's Xcode Cloud product")
    if products is None:
        api.get("/v1/ciProducts/{ci-product-id}/workflows", {"include": "repository", "limit": 200},
                note="find the workflow by name")
        api.get("/v1/scmRepositories/{repository-id}/gitReferences", {"limit": 200}, note="find the branch")
        workflow_id, ref_id = "{workflow-id}", "{git-reference-id}"
    else:
        if len(products["data"]) != 1:
            raise Fail(f"Expected one Xcode Cloud product for the app, found {len(products['data'])}.", 1)
        flows = api.get_all(f"/v1/ciProducts/{products['data'][0]['id']}/workflows",
                            {"include": "repository", "limit": 200})
        match = [w for w in flows["data"] if attrs(w).get("name") == args.workflow]
        if len(match) != 1:
            names = ", ".join(sorted(attrs(w).get("name", "?") for w in flows["data"])) or "none"
            raise Fail(f"Expected one workflow named {args.workflow!r}, found {len(match)} (workflows: {names}).", 1)
        workflow = match[0]
        if not attrs(workflow).get("isEnabled"):
            raise Fail(f"Workflow {args.workflow!r} is disabled.", 1)
        repo = (((workflow.get("relationships") or {}).get("repository") or {}).get("data") or {}).get("id")
        if not repo:
            raise Fail(f"Workflow {args.workflow!r} names no repository.", 1)
        refs = api.get_all(f"/v1/scmRepositories/{repo}/gitReferences", {"limit": 200})
        branch = [r for r in refs["data"] if attrs(r).get("kind") == "BRANCH"
                  and attrs(r).get("name") == args.branch and not attrs(r).get("isDeleted")]
        if len(branch) != 1:
            raise Fail(f"Expected one branch named {args.branch!r} in the workflow's repository, found {len(branch)}.", 1)
        workflow_id, ref_id = workflow["id"], branch[0]["id"]
    confirm(api, args, [f"start an Xcode Cloud build: workflow {args.workflow!r}, branch {args.branch!r}",
                        "this uses Xcode Cloud compute hours (the API cannot show how many are left)"])
    made = api.write("POST", "/v1/ciBuildRuns",
                     resource("ciBuildRuns", None, {"workflow": ("ciWorkflows", workflow_id),
                                                    "sourceBranchOrTag": ("scmGitReferences", ref_id)}))
    if made is not None:
        api.say(f"Started build run {attrs(made['data']).get('number', '?')} (id {made['data']['id']}).")


# --- Game Center -----------------------------------------------------------
# One definition file per game holds its achievements and leaderboards
# (docs/asc.md, "Game Center"). `game-center-validate` checks it with no
# network, `game-center-sheet` renders it for Joe to approve, and
# `achievements` / `leaderboards` compare it with App Store Connect (a plan)
# and, with --yes and the approved file's hash, create or update the items.
#
# Apple's API shapes (App Store Connect API documentation, checked 2026-12-16):
# GameCenterAchievementV2CreateRequest / UpdateRequest, GameCenterAchievementLocalizationV2*,
# GameCenterLeaderboardV2*, GameCenterLeaderboardLocalizationV2*, GameCenterVersionState,
# GameCenterLeaderboardFormatter. Limits (App Store Connect Help, "Achievements" and
# "Leaderboards" reference pages, and "Configure achievements"): an ID is at most 100
# characters and can't be edited later; at most 100 points per achievement and 1000 in
# all; up to 100 achievements per app; a score range is two different 64-bit signed
# integers; an achievement's point value can't change once it is available to players.
# Apple documents no length limit for names or descriptions, so none is checked here.

GC_FORMAT = "asc-game-center/1"
GC_PLAN_FORMAT = "asc-game-center-plan/1"
GC_ID_MAX = 100
GC_POINTS_MAX = 100
GC_POINTS_TOTAL = 1000
GC_ACHIEVEMENTS_MAX = 100
GC_SCORE_MIN, GC_SCORE_MAX = -(2 ** 63), 2 ** 63 - 1
GC_ID_RE = re.compile(r"[A-Za-z0-9._]+")  # this toolkit's rule: Apple says only "alphanumeric", 100 characters
GC_LOCALE_RE = re.compile(r"[a-z]{2,3}(-[A-Za-z0-9]{2,8})*")
GC_DATE_TIME_RE = re.compile(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(:\d{2}(\.\d+)?)?(Z|[+-]\d{2}:\d{2})")
GC_DURATION_RE = re.compile(r"P(?=\d|T\d)(\d+Y)?(\d+M)?(\d+W)?(\d+D)?(T(?=\d)(\d+H)?(\d+M)?(\d+S)?)?")
GC_IMAGE_RE = re.compile(r"[^/].*\.(png|jpg|jpeg)", re.IGNORECASE)
GC_RELEASED = ("ACCEPTED", "PENDING_RELEASE", "LIVE", "REPLACED_WITH_NEW_VERSION")
GC_IN_REVIEW = ("READY_FOR_REVIEW", "WAITING_FOR_REVIEW", "IN_REVIEW")
GC_DRAFT = ("PREPARE_FOR_SUBMISSION", "REJECTED", "DEVELOPER_REJECTED")
GC_IMAGE_RULE = "1024 x 1024 px, .png, .jpg or .jpeg, RGB, at least 72 ppi"
# Text App Store Connect would show as typed: markup, entities, control characters.
GC_NOT_PLAIN = (
    (re.compile(r"<[A-Za-z/!?]"), "HTML"),
    (re.compile(r"&(?:[A-Za-z][A-Za-z0-9]*|#[0-9]+|#[xX][0-9A-Fa-f]+);"), "an HTML entity"),
    (re.compile(r"`"), "a backtick"),
    (re.compile(r"\*\*|__"), "Markdown emphasis"),
    (re.compile(r"\[[^\]]*\]\("), "a Markdown link"),
)

FORMATTERS = ("INTEGER", "DECIMAL_POINT_1_PLACE", "DECIMAL_POINT_2_PLACE", "DECIMAL_POINT_3_PLACE",
              "ELAPSED_TIME_CENTISECOND", "ELAPSED_TIME_MINUTE", "ELAPSED_TIME_SECOND", "MONEY_POUND_DECIMAL",
              "MONEY_POUND", "MONEY_DOLLAR_DECIMAL", "MONEY_DOLLAR", "MONEY_EURO_DECIMAL", "MONEY_EURO",
              "MONEY_FRANC_DECIMAL", "MONEY_FRANC", "MONEY_KRONER_DECIMAL", "MONEY_KRONER", "MONEY_YEN")
GC_LABELS = {  # how App Store Connect's form names an enum value, for the sheet
    "ASC": "Low to high", "DESC": "High to low", "BEST_SCORE": "Best score", "MOST_RECENT_SCORE": "Most recent score",
    "SHOW_FOR_ALL": "Show for all", "HIDE_FOR_ALL": "Hide for all", "INTEGER": "Integer",
}

# (key, label as App Store Connect's form shows it, kind, required). In the form's order.
GC = {
    "achievements": {
        "noun": "achievement", "list": "gameCenterAchievementsV2", "type": "gameCenterAchievements",
        "path": "/v2/gameCenterAchievements", "vtype": "gameCenterAchievementVersions",
        "vpath": "/v2/gameCenterAchievementVersions", "ltype": "gameCenterAchievementLocalizations",
        "lpath": "/v2/gameCenterAchievementLocalizations",
        "attrs": (("referenceName", "Reference name", "text", True),
                  ("vendorIdentifier", "Achievement ID", "id", True),
                  ("points", "Points", "points", True),
                  ("showBeforeEarned", "Hidden", "hidden", True),
                  ("repeatable", "Achievable more than once", "bool", True)),
        "locs": (("name", "Display name", "text", True),
                 ("afterEarnedDescription", "Earned description", "text", True),
                 ("beforeEarnedDescription", "Pre-earned description", "text", True)),
        "image_required": True,
    },
    "leaderboards": {
        "noun": "leaderboard", "list": "gameCenterLeaderboardsV2", "type": "gameCenterLeaderboards",
        "path": "/v2/gameCenterLeaderboards", "vtype": "gameCenterLeaderboardVersions",
        "vpath": "/v2/gameCenterLeaderboardVersions", "ltype": "gameCenterLeaderboardLocalizations",
        "lpath": "/v2/gameCenterLeaderboardLocalizations",
        "attrs": (("referenceName", "Reference name", "text", True),
                  ("vendorIdentifier", "Leaderboard ID", "id", True),
                  ("defaultFormatter", "Score format", FORMATTERS, True),
                  ("submissionType", "Score submission", ("BEST_SCORE", "MOST_RECENT_SCORE"), True),
                  ("scoreSortType", "Sort order", ("ASC", "DESC"), True),
                  ("scoreRangeStart", "Score range start", "score", False),
                  ("scoreRangeEnd", "Score range end", "score", False),
                  ("recurrenceStartDate", "Start date and time (UTC)", "datetime", False),
                  ("recurrenceDuration", "Duration", "duration", False),
                  ("recurrenceRule", "Restarts every", "text", False),
                  ("visibility", "Visibility", ("SHOW_FOR_ALL", "HIDE_FOR_ALL"), False)),
        "locs": (("name", "Display name", "text", True),
                 ("description", "Description", "text", False),
                 ("formatterSuffixSingular", "Score format suffix (singular)", "suffix", False),
                 ("formatterSuffix", "Score format suffix (plural)", "suffix", False),
                 ("formatterOverride", "Score format override", FORMATTERS, False)),
        "image_required": False,
    },
}
GC_EXTRA_KEYS = ("localizations", "image", "toConfirm")
NEW_VERSION = "${new-version}"  # a local id: it ties the inline version in "included" to the relationship


def gc_plain_text(value, kind):
    """Why value is not plain text for App Store Connect, or None."""
    if not isinstance(value, str):
        return "must be text"
    if not value.strip():
        return "is empty"
    if value != value.rstrip() or (kind != "suffix" and value != value.lstrip()):
        return "starts or ends with white space" if kind != "suffix" else "ends with white space"
    for ch in value:
        if unicodedata.category(ch) in ("Cc", "Cf", "Zl", "Zp"):
            return f"contains a control or invisible character (U+{ord(ch):04X})"
    for pattern, what in GC_NOT_PLAIN:
        if pattern.search(value):
            return f"contains {what}; App Store Connect shows text exactly as typed"
    return None


def gc_check_value(kind, value):
    """Why value is wrong for a field of this kind, or None."""
    if isinstance(kind, tuple):
        return None if isinstance(value, str) and value in kind else "must be one of " + ", ".join(kind)
    if kind in ("text", "suffix"):
        return gc_plain_text(value, kind)
    if kind == "id":
        if not isinstance(value, str) or not GC_ID_RE.fullmatch(value):
            return "must be letters, digits, dots and underscores only"
        if len(value) > GC_ID_MAX:
            return f"is {len(value)} characters; Apple allows {GC_ID_MAX}"
        return None
    if kind == "points":
        if type(value) is not int:
            return "must be a whole number"
        if not 0 <= value <= GC_POINTS_MAX:
            return f"is {value}; Apple allows at most {GC_POINTS_MAX} points per achievement (and no negative)"
        return None
    if kind in ("bool", "hidden"):
        return None if type(value) is bool else "must be true or false"
    if kind == "score":
        if type(value) is not int:
            return "must be a whole number (Apple: a 64-bit signed integer)"
        return None if GC_SCORE_MIN <= value <= GC_SCORE_MAX else "is outside the 64-bit signed range"
    if kind == "datetime":
        return None if isinstance(value, str) and GC_DATE_TIME_RE.fullmatch(value) else \
            "must be an ISO 8601 date and time with its zone, e.g. 2026-12-17T00:00:00Z"
    if kind == "duration":
        return None if isinstance(value, str) and GC_DURATION_RE.fullmatch(value) else \
            "must be an ISO 8601 duration, e.g. P1D"
    raise AssertionError(kind)


def gc_no_duplicate_keys(pairs):
    seen = {}
    for key, value in pairs:
        if key in seen:
            raise ValueError(f"the key {key!r} appears twice in one object")
        seen[key] = value
    return seen


def read_gc_file(path):
    """(bytes, sha256 hex, parsed JSON) of a definition file. Bad JSON or a key given twice is refused."""
    try:
        with open(path, "rb") as f:
            raw = f.read()
        doc = json.loads(raw.decode("utf-8"), object_pairs_hook=gc_no_duplicate_keys)
    except (OSError, ValueError, UnicodeDecodeError) as e:
        raise Fail(f"Cannot read {path}: {e}", 2)
    return raw, hashlib.sha256(raw).hexdigest(), doc


def gc_sections(path, doc, kind=None):
    """{kind: items} from a definition file: the one-file format ({"format", "achievements",
    "leaderboards"}) or, for one kind, the older bare list."""
    if isinstance(doc, list):
        if kind is None:
            raise Fail(f"{path} is a bare list; the one-file format is an object with \"format\": "
                       f"\"{GC_FORMAT}\" (docs/asc.md).", 2)
        return {kind: doc}
    if not isinstance(doc, dict):
        raise Fail(f"{path} must hold a JSON object (or, for one kind, a list).", 2)
    unknown = sorted(set(doc) - {"format", "achievements", "leaderboards"})
    if doc.get("format") != GC_FORMAT or unknown:
        raise Fail(f"{path}: needs \"format\": \"{GC_FORMAT}\" and only the keys achievements and leaderboards"
                   + (f" (unknown: {', '.join(unknown)})" if unknown else "") + ".", 2)
    out = {k: doc[k] for k in GC if k in doc}
    if not out:
        raise Fail(f"{path} holds no achievements or leaderboards.", 2)
    if kind is not None and kind not in out:
        raise Fail(f"{path} has no {kind} section.", 2)
    return out  # every section, so the whole file is checked even when one kind is written


def gc_check_section(kind, items, problems, ids):
    """Checks one kind's items. Appends to problems; returns {vendorIdentifier: [field to confirm, ...]}."""
    spec = GC[kind]
    incomplete = {}
    if not isinstance(items, list) or not items:
        problems.append(f"{kind}: must be a non-empty list.")
        return incomplete
    attr_keys = [a[0] for a in spec["attrs"]]
    loc_keys = [l[0] for l in spec["locs"]]
    for n, item in enumerate(items, 1):
        where = f"{kind} item {n}"
        if not isinstance(item, dict):
            problems.append(f"{where}: must be an object.")
            continue
        vid = item.get("vendorIdentifier")
        if isinstance(vid, str):
            where += f" ({vid})"
        confirm_notes = item.get("toConfirm", {})
        if not isinstance(confirm_notes, dict) or not all(isinstance(v, str) and v.strip() for v in confirm_notes.values()):
            problems.append(f"{where}: toConfirm must map each field to a note saying where its value is to come from.")
            confirm_notes = {}
        unknown = sorted(set(item) - set(attr_keys) - set(GC_EXTRA_KEYS))
        if unknown:
            problems.append(f"{where}: unknown key(s) {', '.join(unknown)}.")
        locs = item.get("localizations")
        valid_confirm = set(attr_keys) - {"vendorIdentifier"}
        if isinstance(locs, dict):
            valid_confirm |= {f"localizations.{loc}.{k}" for loc in locs for k in loc_keys}
        for key in confirm_notes:
            if key not in valid_confirm:
                problems.append(f"{where}: toConfirm names {key}, which is not a field of this {spec['noun']}.")
        todo = []
        for key, label, fkind, required in spec["attrs"]:
            if key in item:
                if key in confirm_notes:
                    problems.append(f"{where}: {key} has a value and is also listed in toConfirm.")
                why = gc_check_value(fkind, item[key])
                if why:
                    problems.append(f"{where}: {key} ({label}) {why}.")
            elif key in confirm_notes:
                todo.append(key)
            elif required:
                problems.append(f"{where}: {key} ({label}) is required.")
        if isinstance(vid, str):
            if vid in ids:
                problems.append(f"{where}: vendorIdentifier {vid} appears twice in the file.")
            ids.add(vid)
        if kind == "leaderboards":
            def given(k):
                return k in item or k in confirm_notes
            if given("scoreRangeStart") != given("scoreRangeEnd"):
                problems.append(f"{where}: a score range needs both scoreRangeStart and scoreRangeEnd (Apple).")
            elif "scoreRangeStart" in item and item.get("scoreRangeStart") == item.get("scoreRangeEnd"):
                problems.append(f"{where}: scoreRangeStart and scoreRangeEnd must differ (Apple).")
            recurring = [given(k) for k in ("recurrenceStartDate", "recurrenceDuration", "recurrenceRule")]
            if any(recurring) and not all(recurring):
                problems.append(f"{where}: a recurring leaderboard needs recurrenceStartDate, recurrenceDuration "
                                "and recurrenceRule together (Apple: start, duration and restart interval).")
        if not isinstance(locs, dict) or not locs:
            problems.append(f"{where}: localizations must map at least one locale to its text (Apple).")
        else:
            for locale, text in locs.items():
                if not GC_LOCALE_RE.fullmatch(locale):
                    problems.append(f"{where}: {locale!r} is not a locale such as en-US.")
                if not isinstance(text, dict):
                    problems.append(f"{where} {locale}: must be an object.")
                    continue
                bad = sorted(set(text) - set(loc_keys))
                if bad:
                    problems.append(f"{where} {locale}: unknown key(s) {', '.join(bad)}.")
                for key, label, fkind, required in spec["locs"]:
                    path = f"localizations.{locale}.{key}"
                    if key in text:
                        if path in confirm_notes:
                            problems.append(f"{where}: {path} has a value and is also listed in toConfirm.")
                        why = gc_check_value(fkind, text[key])
                        if why:
                            problems.append(f"{where} {locale}: {key} ({label}) {why}.")
                    elif path in confirm_notes:
                        todo.append(path)
                    elif required:
                        problems.append(f"{where} {locale}: {key} ({label}) is required.")
        if "image" in item and not (isinstance(item["image"], str) and GC_IMAGE_RE.fullmatch(item["image"])
                                    and ".." not in item["image"].split("/")):
            problems.append(f"{where}: image must be a relative path to a .png, .jpg or .jpeg file.")
        if todo and isinstance(vid, str):
            incomplete[vid] = todo
    if kind == "achievements":
        good = [i for i in items if isinstance(i, dict)]
        if len(good) > GC_ACHIEVEMENTS_MAX:
            problems.append(f"achievements: {len(good)} in the file; Apple allows {GC_ACHIEVEMENTS_MAX} per app.")
        total = sum(i["points"] for i in good if type(i.get("points")) is int)
        if total > GC_POINTS_TOTAL:
            problems.append(f"achievements: {total} points in all; Apple allows {GC_POINTS_TOTAL}.")
    return incomplete


def gc_check_file(path, kind=None):
    """(bytes, sha256, {kind: items}, {vid: [fields to confirm]}). Refuses (exit 2) anything invalid,
    listing every problem; an item with fields still to confirm is incomplete, not invalid."""
    raw, digest, doc = read_gc_file(path)
    sections = gc_sections(path, doc, kind)
    problems, incomplete, ids = [], {}, set()
    for k, items in sections.items():
        incomplete.update(gc_check_section(k, items, problems, ids))
    if problems:
        raise Fail(f"{path} is not valid; nothing was read from or sent to App Store Connect:\n"
                   + "\n".join("  " + p for p in problems), 2)
    if kind is not None:
        sections = {kind: sections[kind]}
        incomplete = {i["vendorIdentifier"]: incomplete[i["vendorIdentifier"]]
                      for i in sections[kind] if i["vendorIdentifier"] in incomplete}
    return raw, digest, sections, incomplete


def gc_points_total(items):
    return sum(i.get("points", 0) for i in items)


def cmd_game_center_validate(api, args):
    _, digest, sections, incomplete = gc_check_file(args.file)
    for kind, items in sections.items():
        for item in items:
            vid = item["vendorIdentifier"]
            if vid in incomplete:
                notes = item["toConfirm"]
                api.say(f"INCOMPLETE  {vid}: to confirm " + "; ".join(f"{k} ({notes[k]})" for k in incomplete[vid]))
            else:
                api.say(f"OK          {vid}")
    if "achievements" in sections:
        a = sections["achievements"]
        api.say(f"Achievements: {len(a)} (Apple allows {GC_ACHIEVEMENTS_MAX}), "
                f"{gc_points_total(a)} points (Apple allows {GC_POINTS_TOTAL}).")
    if "leaderboards" in sections:
        api.say(f"Leaderboards: {len(sections['leaderboards'])}.")
    api.say(f"sha256 {digest}")
    if incomplete:
        api.say(f"{len(incomplete)} item(s) have fields to confirm and cannot be written until they are filled in; "
                "complete items can be written one at a time with --only.")
        return 4
    return 0


# --- Game Center: comparing with App Store Connect --------------------------

def gc_norm(kind, value):
    """A value as compared: App Store Connect may hand a score range back as text."""
    if kind == "score" and isinstance(value, str) and re.fullmatch(r"-?\d+", value.strip()):
        return int(value)
    return value


def gc_attributes(item, spec):
    """The attributes a write sends: those in the file, in Apple's names. vendorIdentifier only on create."""
    return {k: item[k] for k, _, _, _ in spec["attrs"] if k in item and k != "vendorIdentifier"}


def gc_create_body(item, spec, detail_id):
    body = resource(spec["type"], {**gc_attributes(item, spec), "vendorIdentifier": item["vendorIdentifier"]},
                    {"gameCenterDetail": ("gameCenterDetails", detail_id)})
    body["data"]["relationships"]["versions"] = {"data": [{"type": spec["vtype"], "id": NEW_VERSION}]}
    body["included"] = [{"type": spec["vtype"], "id": NEW_VERSION}]
    return body


def gc_loc_body(spec, version_id, locale, text):
    return resource(spec["ltype"], {"locale": locale, **text}, {"version": (spec["vtype"], version_id)})


def gc_answer_id(answer, what):
    """The id in an App Store Connect answer ({"data": {"id": ...}} or a resource), or Fail."""
    data = answer.get("data", answer) if isinstance(answer, dict) else None
    rid = data.get("id") if isinstance(data, dict) else None
    if not isinstance(rid, str) or not rid:
        raise Fail(f"App Store Connect's answer to {what} was not in the expected form (no id). The item may "
                   "have been created: run the plan again before retrying.", 1)
    return rid


def gc_plan_item(api, spec, item, have, incomplete):
    """One item's plan entry: {"id", "status", "changes", "reason", "actions"}.
    status: create, update, unchanged, refused or incomplete. actions are the writes an
    update needs: ("PATCH" | "POST", path, body)."""
    vid = item["vendorIdentifier"]
    kinds = {k: fk for k, _, fk, _ in spec["attrs"]}
    entry = {"id": vid, "status": None, "changes": [], "reason": "", "actions": []}
    if have is None:
        entry["changes"] = [{"field": k, "old": None, "new": item[k]} for k, _, _, _ in spec["attrs"] if k in item]
        for locale, text in item["localizations"].items():
            entry["changes"] += [{"field": f"{locale} {k}", "old": None, "new": text[k]}
                                 for k, _, _, _ in spec["locs"] if k in text]
        entry["status"] = "incomplete" if incomplete else "create"
        if incomplete:
            entry["reason"] = "fields to confirm: " + ", ".join(incomplete)
        return entry
    a = attrs(have)
    if a.get("archived"):
        entry.update(status="refused", reason="archived in App Store Connect; this tool never unarchives")
        return entry
    for k in incomplete:
        if "." not in k:
            entry["changes"].append({"field": k, "old": a.get(k), "new": None, "note": "to confirm"})
    attr_diff = {k: v for k, v in gc_attributes(item, spec).items() if gc_norm(kinds[k], a.get(k)) != v}
    entry["changes"] += [{"field": k, "old": a.get(k), "new": v} for k, v in attr_diff.items()]
    versions = api.get_all(f"{spec['path']}/{have['id']}/versions", {"limit": 200})["data"]
    states = [attrs(v).get("state") for v in versions]
    # Fail closed: a state outside the known lists (or none) could hide a live or in-review version.
    unknown = sorted({"no state" if st is None else str(st) for st in states
                      if st not in GC_DRAFT + GC_IN_REVIEW + GC_RELEASED})
    if unknown:
        entry.update(status="refused", reason=f"a version of it is in a state this tool does not know "
                     f"({', '.join(unknown)}), so it cannot tell whether the item is live or in review. "
                     "Check it in App Store Connect")
        return entry
    drafts = [v for v in versions if attrs(v).get("state") in GC_DRAFT]
    released = [v for v in versions if attrs(v).get("state") in GC_RELEASED]
    # Text is compared with the one editable version, else with the newest version of any state.
    compare = drafts[0] if len(drafts) == 1 else max(versions, key=lambda v: attrs(v).get("version") or 0, default=None)
    loc_actions, text_changes = [], []
    if compare is not None:
        current = {attrs(l).get("locale"): l for l in
                   api.get_all(f"{spec['vpath']}/{compare['id']}/localizations", {"limit": 200})["data"]}
        for locale, text in item["localizations"].items():
            for k, _, _, _ in spec["locs"]:
                if f"localizations.{locale}.{k}" in incomplete and locale in current:
                    entry["changes"].append({"field": f"{locale} {k}", "old": attrs(current[locale]).get(k),
                                             "new": None, "note": "to confirm"})
            if locale not in current:
                text_changes += [{"field": f"{locale} {k}", "old": None, "new": v} for k, v in text.items()]
                loc_actions.append(("POST", spec["lpath"], gc_loc_body(spec, compare["id"], locale, text)))
                continue
            diff = {k: v for k, v in text.items() if attrs(current[locale]).get(k) != v}
            if diff:
                lid = current[locale]["id"]
                text_changes += [{"field": f"{locale} {k}", "old": attrs(current[locale]).get(k), "new": v}
                                 for k, v in diff.items()]
                loc_actions.append(("PATCH", f"{spec['lpath']}/{lid}", resource(spec["ltype"], diff, rid=lid)))
    entry["changes"] += text_changes
    if incomplete:
        entry.update(status="incomplete", reason="fields to confirm: " + ", ".join(incomplete))
        return entry
    if not attr_diff and not text_changes and compare is not None:
        entry["status"] = "unchanged"
        return entry
    why = []
    if any(s in GC_IN_REVIEW for s in states):
        why.append("a version is in review")
    elif compare is None:
        why.append("it has no version whose text can be read or changed")
    elif released:
        if "points" in attr_diff:
            why.append("Apple does not allow changing the points once it is available to players")
        other = sorted(set(attr_diff) - {"points"})
        if other:
            why.append(f"it is live, and this tool does not change {', '.join(other)} of a live {spec['noun']}")
        if text_changes and len(drafts) != 1:
            why.append("its text is live: new text needs a new version of the item, which this tool does not make")
    elif len(drafts) != 1:
        why.append(f"it has {len(drafts)} editable versions where one was expected")
    if why:
        entry.update(status="refused", reason="; ".join(why) + ". Change it in App Store Connect, or fix the file")
        return entry
    if attr_diff:
        entry["actions"].append(("PATCH", f"{spec['path']}/{have['id']}", resource(spec["type"], attr_diff, rid=have["id"])))
    entry["actions"] += loc_actions
    entry["status"] = "update"
    return entry


def gc_show(value):
    return "(empty)" if value is None else json.dumps(value, ensure_ascii=False)


def gc_write_plan(api, args, kind, digest, entries, extra):
    path = getattr(args, "plan_out", None)
    if not path:
        return
    plan = {"format": GC_PLAN_FORMAT, "kind": kind, "file_sha256": digest,
            "items": [{k: e[k] for k in ("id", "status", "changes", "reason")} for e in entries],
            "notInFile": extra}
    try:
        with open(path, "w", encoding="utf-8") as f:
            json.dump(plan, f, indent=2, ensure_ascii=False)
            f.write("\n")
    except OSError as e:
        raise Fail(f"Cannot write the plan file {path}: {e}", 1)


def cmd_game_center(api, args, kind):
    spec = GC[kind]
    _, digest, sections, incomplete = gc_check_file(args.file, kind)
    items = sections[kind]
    if args.only:
        items = [i for i in items if i["vendorIdentifier"] == args.only]
        if not items:
            raise Fail(f"--only {args.only}: no {spec['noun']} with that vendorIdentifier in {args.file}.", 2)
    writing = not api.dry_run and args.yes
    if writing:
        # Checked before any request: what is written must be byte for byte what Joe approved.
        if not args.approved_sha256:
            raise Fail(f"Nothing was sent: a write needs --approved-sha256 with the hash on the approved review "
                       f"sheet (this file's is {digest}).", 2)
        if args.approved_sha256.strip().lower() != digest:
            raise Fail(f"Nothing was sent: {args.file} has changed since it was approved (approved "
                       f"{args.approved_sha256.strip()}, now {digest}). Render the sheet again and get it approved.", 2)
        todo = [i["vendorIdentifier"] for i in items if i["vendorIdentifier"] in incomplete]
        if todo:
            raise Fail(f"Nothing was sent: {', '.join(todo)} still have fields to confirm.", 2)
    app_id = find_app(api, args.app)
    detail = api.get(f"/v1/apps/{app_id}/gameCenterDetail", {"include": "gameCenterGroup"},
                     note="the app's Game Center detail")
    if detail is None:
        api.get(f"/v1/gameCenterDetails/{{game-center-detail-id}}/{spec['list']}", {"limit": 200},
                note=f"which {kind} exist already (matched on vendorIdentifier)")
        confirm(api, args, [f"create or update {len(items)} {kind}; a dry run cannot tell which exist, so each "
                            "is shown as a create. One that exists gets a PATCH of its changed attributes "
                            "and text instead; one that is live or in review is refused."])
        for item in items:
            api.write("POST", spec["path"], gc_create_body(item, spec, "{game-center-detail-id}"))
            api.get(f"{spec['path']}/{{new-item-id}}/versions", {"limit": 200}, note="the version made with it")
            for locale, text in item["localizations"].items():
                api.write("POST", spec["lpath"], gc_loc_body(spec, "{version-id}", locale, text))
        return
    if not detail.get("data"):
        raise Fail("Game Center is not enabled for this app.", 1)
    if ((detail["data"].get("relationships") or {}).get("gameCenterGroup") or {}).get("data"):
        raise Fail(f"This app is in a Game Center group; its {kind} belong to the group, which this command "
                   "does not handle.", 1)
    detail_id = detail["data"]["id"]
    listed = api.get_all(f"/v1/gameCenterDetails/{detail_id}/{spec['list']}", {"limit": 200})["data"]
    existing = {attrs(e).get("vendorIdentifier"): e for e in listed}
    entries = [gc_plan_item(api, spec, item, existing.get(item["vendorIdentifier"]),
                            incomplete.get(item["vendorIdentifier"], [])) for item in items]
    in_file = {i["vendorIdentifier"] for i in sections[kind]}
    extra = [{"id": vid, "referenceName": attrs(e).get("referenceName"), "archived": bool(attrs(e).get("archived")),
              "points": attrs(e).get("points")} for vid, e in existing.items() if vid not in in_file]
    # Apple's limits count every achievement of the app, so those only in App Store Connect count too.
    if kind == "achievements":
        others = [e for e in extra if not e["archived"]]
        count = len(sections[kind]) + len(others)
        total = gc_points_total(sections[kind]) + sum(e["points"] or 0 for e in others)
        over = []
        if count > GC_ACHIEVEMENTS_MAX:
            over.append(f"{count} achievements with those only in App Store Connect; Apple allows {GC_ACHIEVEMENTS_MAX}")
        if total > GC_POINTS_TOTAL:
            over.append(f"{total} points with those only in App Store Connect; Apple allows {GC_POINTS_TOTAL}")
        for e in entries:
            if over and e["status"] in ("create", "update"):
                e.update(status="refused", reason="; ".join(over), actions=[])
    api.say(f"Plan for {len(entries)} {kind} in {args.file} (sha256 {digest}):")
    for e in entries:
        api.say(f"  {e['status'].upper():<10} {e['id']}" + (f": {e['reason']}" if e["reason"] else ""))
        for c in e["changes"]:
            if e["status"] in ("update", "refused", "incomplete"):
                api.say(f"      {c['field']}: {gc_show(c['old'])} -> "
                        + ("(to confirm)" if c.get("note") else gc_show(c["new"])))
    for e in extra:
        api.say(f"  NOT IN FILE {e['id']} ({e['referenceName']}" + (", archived" if e["archived"] else "")
                + "): in App Store Connect only; never deleted or archived by this tool")
    gc_write_plan(api, args, kind, digest, entries, extra)
    refused = [e for e in entries if e["status"] in ("refused", "incomplete")]
    work = [e for e in entries if e["status"] in ("create", "update")]
    if refused:
        api.say(f"{len(refused)} {spec['noun']}(s) cannot be written as the file stands, so nothing will be sent"
                + (" (use --only for one that can)." if work else "."))
        return 1
    if not work:
        api.say(f"All {len(entries)} {kind} already match {args.file}. Nothing to do.")
        report_status(api, args, "unchanged")
        return 0
    confirm(api, args, [f"{e['status']} {e['id']}" for e in work])
    done, item_by_id = [], {i["vendorIdentifier"]: i for i in items}
    for n, e in enumerate(work):
        vid, steps = e["id"], []
        try:
            if e["status"] == "create":
                item = item_by_id[vid]
                made = api.write("POST", spec["path"], gc_create_body(item, spec, detail_id))
                steps.append("created the item")
                new_id = gc_answer_id(made, "the create")
                versions = (api.get_all(f"{spec['path']}/{new_id}/versions", {"limit": 200}) or {}).get("data") or []
                if len(versions) != 1:
                    raise Fail(f"it has {len(versions)} versions where one was expected, so its text was not added.", 1)
                version_id = gc_answer_id(versions[0], "the versions read")
                for locale, text in item["localizations"].items():
                    api.write("POST", spec["lpath"], gc_loc_body(spec, version_id, locale, text))
                    steps.append(f"added its {locale} text")
            else:
                for method, path, body in e["actions"]:
                    api.write(method, path, body)
                    steps.append(f"{method} {path}")
        except Fail as failure:
            lines = [f"Stopped at {vid}: {failure}",
                     "Written before it: " + (", ".join(done) or "nothing"),
                     f"{vid}: " + ("; ".join(steps) if steps else "nothing written") + ", then stopped",
                     "Not attempted: " + (", ".join(x["id"] for x in work[n + 1:]) or "nothing"),
                     "Run the plan again (without --yes) to see what App Store Connect holds now."]
            raise Fail("\n".join(lines), 1)
        done.append(f"{vid} ({'created' if e['status'] == 'create' else 'updated'})")
        api.say(("Created " if e["status"] == "create" else "Updated ") + vid + ".")
    report_status(api, args, "changed")
    api.say("Images, and putting new items live, are not done here: add each image and attach the new items "
            "to an app version in App Store Connect (docs/asc.md).")
    return 0


def cmd_achievements(api, args):
    return cmd_game_center(api, args, "achievements")


def cmd_leaderboards(api, args):
    return cmd_game_center(api, args, "leaderboards")


# --- Game Center: review sheet ---------------------------------------------

def gc_display(kind, value):
    if isinstance(kind, tuple):
        label = GC_LABELS.get(value) or value.replace("_", " ").capitalize()
        return f"{label} ({value})" if label != value else value
    if kind == "hidden":
        return "No" if value else "Yes"
    if kind == "bool":
        return "Yes" if value else "No"
    return str(value)


def gc_load_plans(paths, digest):
    plans = {}
    for path in paths or []:
        _, _, plan = read_gc_file(path)
        if not isinstance(plan, dict) or plan.get("format") != GC_PLAN_FORMAT or plan.get("kind") not in GC:
            raise Fail(f"{path} is not a plan written by --plan-out.", 2)
        if plan.get("file_sha256") != digest:
            raise Fail(f"{path} was made from another version of the file (sha256 {plan.get('file_sha256')}); "
                       "run the plan again.", 2)
        plans[plan["kind"]] = plan
    return plans


def gc_sheet_html(path, digest, sections, incomplete, plans):
    e = lambda v: html.escape(str(v), quote=True)  # noqa: E731
    rows_out = []

    def field(label, value, api_name=None, todo=None):
        if todo is not None:
            return (f'<tr class="todo"><th>{e(label)}</th><td><strong>TO CONFIRM</strong>: {e(todo)}</td>'
                    f'<td></td></tr>')
        shown = e(value)
        api = f' <span class="api">{e(api_name)}</span>' if api_name else ""
        return (f'<tr><th>{e(label)}{api}</th><td class="v">{shown}</td>'
                f'<td><button type="button" data-copy="{e(value)}">Copy</button></td></tr>')

    blocks, summary = [], []
    for kind, items in sections.items():
        spec = GC[kind]
        plan = plans.get(kind)
        status = {p["id"]: p for p in (plan or {}).get("items", [])}
        blocks.append(f'<h2>{e(kind.capitalize())} ({len(items)})</h2>')
        for n, item in enumerate(items, 1):
            vid = item["vendorIdentifier"]
            notes = item.get("toConfirm", {})
            p = status.get(vid)
            badge = (f'<span class="st st-{e(p["status"])}">{e(p["status"].upper())}</span>' if p
                     else '<span class="st">no plan</span>')
            rows = [field(label, gc_display(fk, item[k]), k) if k in item else
                    field(label, None, k, notes[k]) if k in notes else
                    f'<tr class="unset"><th>{e(label)} <span class="api">{e(k)}</span></th><td>(leave empty)</td><td></td></tr>'
                    for k, label, fk, _ in spec["attrs"]]
            for locale, text in item["localizations"].items():
                rows.append(f'<tr class="sub"><th colspan="3">Localization: {e(locale)}</th></tr>')
                rows.append(field("Language", locale, "locale"))
                for k, label, fk, _ in spec["locs"]:
                    ck = f"localizations.{locale}.{k}"
                    if k in text:
                        rows.append(field(label, gc_display(fk, text[k]) if isinstance(fk, tuple) else text[k], k))
                    elif ck in notes:
                        rows.append(field(label, None, k, notes[ck]))
                    else:
                        rows.append(f'<tr class="unset"><th>{e(label)} <span class="api">{e(k)}</span></th>'
                                    f'<td>(leave empty)</td><td></td></tr>')
                img = item.get("image")
                need = "required" if spec["image_required"] else "optional"
                rows.append(f'<tr><th>Image ({need})</th><td>'
                            + (f'<code>{e(img)}</code>, ' if img else "no file named, ")
                            + f'{e(GC_IMAGE_RULE)}. <strong>Upload by hand</strong> in App Store Connect.</td>'
                            + (f'<td><button type="button" data-copy="{e(img)}">Copy</button></td></tr>' if img else '<td></td></tr>'))
            changes = ""
            if p and (p.get("reason") or (p["status"] != "unchanged" and p.get("changes"))):
                lis = "".join(f'<li>{e(c["field"])}: {e(gc_show(c.get("old")))} &rarr; '
                              + ("(to confirm)" if c.get("note") else e(gc_show(c.get("new")))) + "</li>"
                              for c in (p.get("changes") or []))
                changes = (f'<div class="plan">{e(p.get("reason") or "")}' + (f"<ul>{lis}</ul>" if lis else "") + "</div>")
            blocks.append(f'<section class="item"><h3>{n}. {e(item.get("referenceName", vid))} {badge}</h3>'
                          f'<p class="id">{e(vid)}</p>{changes}<table>{"".join(rows)}</table></section>')
        if plan and plan.get("notInFile"):
            lis = "".join(f'<li><code>{e(x["id"])}</code> ({e(x.get("referenceName"))}'
                          + (", archived" if x.get("archived") else "") + ")</li>" for x in plan["notInFile"])
            blocks.append(f'<section class="item"><h3>In App Store Connect but not in the file</h3>'
                          f'<p>Listed only; never deleted or archived.</p><ul>{lis}</ul></section>')
        if kind == "achievements":
            summary.append(f"{len(items)} achievements (Apple allows {GC_ACHIEVEMENTS_MAX}), "
                           f"{gc_points_total(items)} points (Apple allows {GC_POINTS_TOTAL})")
        else:
            summary.append(f"{len(items)} leaderboards")
        if plan:
            counts = {}
            for p in plan["items"]:
                counts[p["status"]] = counts.get(p["status"], 0) + 1
            summary.append(f"{kind} plan: " + ", ".join(f"{v} {k}" for k, v in sorted(counts.items())))
        else:
            summary.append(f"{kind}: no plan supplied (status against App Store Connect not shown)")
    total = sum(len(items) for items in sections.values())
    if incomplete:
        ready = (f'<p class="todo"><strong>{e(total - len(incomplete))} of {e(total)} item(s) are ready to '
                 f'approve.</strong> Not ready (fields to confirm): {e(", ".join(incomplete))}. Complete items '
                 "can be written one at a time with <code>--only</code> while the incomplete ones wait.</p>")
    else:
        ready = f"<p><strong>All {e(total)} item(s) are complete and ready to approve.</strong></p>"
    script = ("document.addEventListener('click',function(ev){var b=ev.target.closest('button[data-copy]');"
              "if(!b)return;var t=b.getAttribute('data-copy');function done(){b.textContent='Copied';"
              "setTimeout(function(){b.textContent='Copy'},1200)}function old(){var a=document.createElement('textarea');"
              "a.value=t;document.body.appendChild(a);a.select();document.execCommand('copy');a.remove();done()}"
              "if(navigator.clipboard){navigator.clipboard.writeText(t).then(done,old)}else{old()}});")
    style = ("body{font:15px -apple-system,system-ui,sans-serif;margin:2em auto;max-width:60em;padding:0 1em;color:#222}"
             "table{border-collapse:collapse;width:100%}th,td{border-top:1px solid #ddd;padding:.35em .5em;"
             "text-align:left;vertical-align:top}th{width:16em;font-weight:600}td.v{white-space:pre-wrap;"
             "word-break:break-word}.api{color:#888;font-weight:normal;font-size:.8em}.id{font-family:ui-monospace,"
             "monospace;word-break:break-all}.item{border:1px solid #ccc;border-radius:6px;padding:.5em 1em;"
             "margin:1em 0}.todo{background:#fff3cd}.unset td{color:#888}.sub th{background:#f4f4f4}"
             ".st{font-size:.75em;padding:.1em .5em;border-radius:4px;background:#eee;vertical-align:middle}"
             ".st-create{background:#d1e7dd}.st-update{background:#cfe2ff}.st-refused,.st-incomplete{background:#f8d7da}"
             ".plan{background:#f8f9fa;padding:.4em .8em;margin:.4em 0}code{word-break:break-all}"
             ".hash{font-family:ui-monospace,monospace;word-break:break-all}")
    return ("<!DOCTYPE html>\n<html lang=\"en\"><head><meta charset=\"utf-8\">"
            "<meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; style-src 'unsafe-inline'; "
            "script-src 'unsafe-inline'\">"
            f"<title>Game Center review: {e(os.path.basename(path))}</title><style>{style}</style></head><body>"
            f"<h1>Game Center review sheet</h1><p>File <code>{e(path)}</code></p>"
            f"<p>To approve exactly this file, approve this hash (the write refuses any other):<br>"
            f"<span class=\"hash\">{e(digest)}</span> <button type=\"button\" data-copy=\"{e(digest)}\">Copy</button></p>"
            f"{ready}<ul>" + "".join(f"<li>{e(s)}</li>" for s in summary) + "</ul>"
            "<p>Fields are in App Store Connect's form order. Images are not uploaded by the toolkit: add each "
            "by hand. Nothing in App Store Connect is deleted, archived, or submitted by the toolkit.</p>"
            + "".join(blocks) + f"<script>{script}</script></body></html>\n")


def cmd_game_center_sheet(api, args):
    _, digest, sections, incomplete = gc_check_file(args.file)
    plans = gc_load_plans(args.plan, digest)
    page = gc_sheet_html(args.file, digest, sections, incomplete, plans)
    try:
        with open(args.out, "w", encoding="utf-8") as f:
            f.write(page)
    except OSError as e:
        raise Fail(f"Cannot write {args.out}: {e}", 1)
    api.say(f"Wrote {args.out}")
    api.say(f"sha256 {digest}" + (f" ({len(incomplete)} item(s) still have fields to confirm)" if incomplete else ""))
    return 0


# --- command line ----------------------------------------------------------

def limit_arg(text):
    try:
        n = int(text)
    except ValueError:
        n = 0
    if not 1 <= n <= 200:
        raise argparse.ArgumentTypeError("must be a number from 1 to 200")
    return n


STATUS_HELP = "after a successful run, write 'changed' or 'unchanged' to this file"


def build_parser():
    p = argparse.ArgumentParser(prog="asc.py", description="App Store Connect from the command line. "
                                "Writes print what they will change and need --yes; --dry-run sends nothing.")
    sub = p.add_subparsers(dest="command", required=True, metavar="command")

    def add(name, func, text, write=False, app=True, version=False):
        c = sub.add_parser(name, help=text, description=text)
        c.set_defaults(func=func, write=write)
        c.add_argument("--dry-run", action="store_true", help="print the requests and send nothing (no credentials needed)")
        if write:
            c.add_argument("--yes", action="store_true", help="make the change (without it the command only shows it)")
        if app:
            c.add_argument("app", help="bundle id, Apple ID or exact name")
        if version:
            c.add_argument("version", help="version string, e.g. 2.0.1")
            c.add_argument("--platform", default="IOS", choices=("IOS", "MAC_OS", "TV_OS", "VISION_OS"))
        return c

    add("apps", cmd_apps, "List the apps the key can see.", app=False)
    add("versions", cmd_versions, "List an app's App Store versions and their states.")
    c = add("builds", cmd_builds, "List an app's builds: number, processing state, and the commit Xcode Cloud built.")
    c.add_argument("--limit", type=limit_arg, default=10)
    c = add("testflight-feedback", cmd_testflight_feedback, "Show recent TestFlight screenshot and crash feedback.")
    c.add_argument("--limit", type=limit_arg, default=20)
    c = add("whats-new", cmd_whats_new, "Show a version's What's New and promotional text.", version=True)
    c.add_argument("--locale")
    c = add("create-version", cmd_create_version, "Create a new App Store version.", write=True, version=True)
    c.add_argument("--release-type", choices=("MANUAL", "AFTER_APPROVAL", "SCHEDULED"))
    for name, func, text in (("set-whats-new", cmd_set_whats_new, "Set a version's What's New from a file."),
                             ("set-promo-text", cmd_set_promo_text, "Set a version's promotional text from a file.")):
        c = add(name, func, text, write=True, version=True)
        c.add_argument("--file", required=True, help="UTF-8 text file")
        c.add_argument("--locale", help="needed when the version has more than one localization")
        c.add_argument("--status-file", help=STATUS_HELP)
    c = add("attach-build", cmd_attach_build, "Attach a processed build to a version.", write=True, version=True)
    c.add_argument("--build", required=True, help="build number")
    c.add_argument("--status-file", help=STATUS_HELP + " (changed adds previous=<build>|none)")
    c = add("what-to-test", cmd_what_to_test, "Show a build's TestFlight What to Test, per locale.")
    c.add_argument("--build", required=True, help="build number")
    c.add_argument("--version", help="version string; needed when two builds share the number")
    c = add("set-what-to-test", cmd_set_what_to_test,
            "Set a build's TestFlight What to Test, exactly as given (no local length limit).", write=True)
    c.add_argument("--build", required=True, help="build number")
    c.add_argument("--version", help="version string; needed when two builds share the number")
    c.add_argument("--locale", help="needed when the build has several localizations, or none yet")
    c.add_argument("--status-file", help=STATUS_HELP)
    given = c.add_mutually_exclusive_group(required=True)
    given.add_argument("--text", help="the text (use --text=... when it starts with a dash)")
    given.add_argument("--file", help="UTF-8 text file, sent byte for byte")
    c = add("start-build", cmd_start_build, "Start an Xcode Cloud build on a named workflow.", write=True)
    c.add_argument("workflow", help="workflow name, e.g. 'Release Flow'")
    c.add_argument("--branch", default="main")
    c = add("submit", cmd_submit, "Add a version for review and submit it. --build must match the attached build.",
            write=True, version=True)
    c.add_argument("--build", required=True, help="the build number you expect to be attached")
    for name, func in (("achievements", cmd_achievements), ("leaderboards", cmd_leaderboards)):
        c = add(name, func, f"Compare Game Center {name} in a definition file with App Store Connect (the plan); "
                "with --yes and --approved-sha256, create or update them (docs/asc.md).", write=True)
        c.add_argument("--file", required=True, help="the game's definition file (docs/asc.md has the format)")
        c.add_argument("--only", metavar="ID", help="only the item with this vendorIdentifier")
        c.add_argument("--approved-sha256", metavar="HASH",
                       help="the hash printed on the approved review sheet; --yes refuses without it or on a mismatch")
        c.add_argument("--plan-out", metavar="FILE", help="also write the plan as JSON, for game-center-sheet --plan")
        c.add_argument("--status-file", help=STATUS_HELP)
    c = add("game-center-validate", cmd_game_center_validate,
            "Check a Game Center definition file, with no network. Exit 4: valid, but fields are still to confirm.",
            app=False)
    c.set_defaults(local=True)
    c.add_argument("--file", required=True)
    c = add("game-center-sheet", cmd_game_center_sheet,
            "Render a Game Center definition file as a self-contained HTML review sheet, with no network.", app=False)
    c.set_defaults(local=True)
    c.add_argument("--file", required=True)
    c.add_argument("--plan", action="append", metavar="FILE", help="a plan from --plan-out (one per kind; repeatable)")
    c.add_argument("--out", required=True, help="the HTML file to write")
    return p


def main(argv=None, env=None, send=None, out=None):
    """send is for the tests; without it requests go to App Store Connect with a token from the credentials."""
    args = build_parser().parse_args(argv)
    env = os.environ if env is None else env
    out = out or sys.stdout
    try:
        if getattr(args, "local", False):
            api = Api(send=None, dry_run=False, out=out)  # reads only local files: no credentials, no network
        elif args.dry_run:
            api = Api(send=None, dry_run=True, out=out)
        else:
            if send is None:
                creds = load_credentials(env)
                token = {"value": make_token(creds), "made": time.time()}

                def send(method, url, body):
                    if time.time() - token["made"] > TOKEN_SECONDS - 60:
                        token.update(value=make_token(creds), made=time.time())
                    return http_send(method, url, body, token["value"])
            api = Api(send=send, dry_run=False, out=out)
        return args.func(api, args) or 0
    except Fail as e:
        print(str(e), file=sys.stderr)
        return e.code


if __name__ == "__main__":
    sys.exit(main())
