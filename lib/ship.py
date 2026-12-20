#!/usr/bin/env python3
"""Helpers for bin/ship.sh: config, Godot source files, Xcode projects, checks,
the kept-build manifest, App Store Connect build lists, the archive and export
(Xcode backend), and the upload.

Usage: ship.py <command> [args]   (bin/ship.sh is the only caller)

Commands that answer a question exit 0 for yes and 1 for no; a bad file or
argument exits 2 with a one-line reason on stderr. Commands that print shell
assignments quote every value, so nothing read from a repo can run as a
command when ship.sh evals it.

Credentials are read the way bin/asc.py reads them (its load_credentials), and
only inside this process: they are never printed, never passed to anything
but altool (the upload) and xcodebuild (the archive and the export), and
every value is scrubbed from the tool output this prints.
"""
import datetime
import hashlib
import importlib.util
import json
import os
import plistlib
import re
import shlex
import struct
import shutil
import subprocess
import sys
import zipfile
from pathlib import Path

TOOLKIT = Path(__file__).resolve().parent.parent
ENGINES = ("godot", "xcode")
SHIP_KEYS = {"engine", "teamId", "bundleId", "testCommand", "verifyTimeoutMinutes", "godot", "xcode", "appleId",
             "locale"}
GODOT_KEYS = {"preset", "exportName", "minIOS", "prepare", "afterExport", "editorPlugins", "requiredInProject",
              "packForbidden", "iap"}
IAP_KEYS = {"shopFile", "build", "presetOptions", "requiredInProject", "marker"}
XCODE_KEYS = {"project", "workspace", "scheme", "appTarget", "versionFile", "versionKey", "buildKey", "preflight"}
XCODE_PREFLIGHT_KEYS = {"command", "ifExists", "requiredIfChanged"}
# The only {words} a preflight command may hold; bin/ship.sh replaces them.
XCODE_TOKENS = {"{commit}", "{toolkit}"}
# Files only GUT ships with; game code and project settings may name
# "addons/gut/" itself, so that string alone proves nothing.
PACK_FORBIDDEN_DEFAULT = ["addons/gut/GutScene"]
# Required-reason APIs the Godot engine calls. App Store Connect rejects an
# upload (ITMS-91053) unless the privacy manifest gives each its reason.
GODOT_PRIVACY_REASONS = {
    "NSPrivacyAccessedAPICategoryFileTimestamp": "C617.1",
    "NSPrivacyAccessedAPICategorySystemBootTime": "35F9.1",
    "NSPrivacyAccessedAPICategoryDiskSpace": "E174.1",
}


class Fail(Exception):
    def __init__(self, message, code=2):
        super().__init__(message)
        self.code = code


q = shlex.quote


def shell_array(name, items):
    return f"{name}=(" + " ".join(q(str(i)) for i in items) + ")"


# --- config ----------------------------------------------------------------

def _str(d, key, where, default=None):
    v = d.get(key, default)
    if not isinstance(v, str) or not v.strip():
        raise Fail(f"app.json: {where}{key} must be a non-empty string")
    return v


def _strlist(d, key, where, default=()):
    v = d.get(key, list(default))
    if not isinstance(v, list) or not all(isinstance(s, str) and s for s in v):
        raise Fail(f"app.json: {where}{key} must be a list of non-empty strings")
    return v


def _commands(d, key, where):
    v = d.get(key, [])
    if not isinstance(v, list) or not all(isinstance(c, list) and c and all(isinstance(a, str) and a for a in c)
                                          for c in v):
        raise Fail(f"app.json: {where}{key} must be a list of commands, each a list of strings "
                   '(e.g. [["scripts/fetch_plugin.sh"]])')
    return v


def _unknown(d, allowed, where):
    extra = set(d) - allowed
    if extra:
        raise Fail(f"app.json: unknown keys in {where} (typo?): {', '.join(sorted(extra))}")


def cmd_config(repo):
    path = Path(repo) / ".claude" / "app.json"
    try:
        cfg = json.loads(path.read_text())
    except (OSError, ValueError) as e:
        raise Fail(f"app.json: cannot read {path}: {e}")
    ship = cfg.get("ship")
    if not isinstance(ship, dict):
        raise Fail(f"app.json: no \"ship\" section in {path} (docs/ship.md lists its keys)")
    _unknown(ship, SHIP_KEYS, "ship")
    engine = _str(ship, "engine", "ship.")
    if engine not in ENGINES:
        raise Fail(f"app.json: ship.engine must be one of {', '.join(ENGINES)}")
    team = _str(ship, "teamId", "ship.")
    if not re.fullmatch(r"[A-Z0-9]{10}", team):
        raise Fail("app.json: ship.teamId must be the 10-character Apple team ID")
    bundle = _str(ship, "bundleId", "ship.")
    if not re.fullmatch(r"[A-Za-z0-9.-]+\.[A-Za-z0-9.-]+", bundle):
        raise Fail("app.json: ship.bundleId does not look like a bundle id")
    test = _strlist(ship, "testCommand", "ship.")
    if not test:
        raise Fail("app.json: ship.testCommand must name a command (tests run before every ship)")
    timeout = ship.get("verifyTimeoutMinutes", 60)
    if not isinstance(timeout, int) or isinstance(timeout, bool) or not 1 <= timeout <= 240:
        raise Fail("app.json: ship.verifyTimeoutMinutes must be a whole number from 1 to 240")
    # Optional, for the prepare stage: the app's numeric Apple ID (only for the
    # link to the version page) and the locale its texts are set in (needed
    # when the version has more than one localization).
    apple_id = ship.get("appleId", "")
    if "appleId" in ship and not (isinstance(apple_id, str) and re.fullmatch(r"\d{6,12}", apple_id)):
        raise Fail("app.json: ship.appleId must be the app's numeric Apple ID, as a string of digits")
    locale = ship.get("locale", "")
    if "locale" in ship and not (isinstance(locale, str) and re.fullmatch(r"[a-z]{2,3}(-[A-Za-z0-9]{2,8})*", locale)):
        raise Fail("app.json: ship.locale must be a locale code such as en-US")
    out = [f"SHIP_APP={q(_str(cfg, 'app', ''))}", f"SHIP_ENGINE={q(engine)}", f"SHIP_TEAM_ID={q(team)}",
           f"SHIP_BUNDLE_ID={q(bundle)}", shell_array("SHIP_TEST_CMD", test),
           f"SHIP_VERIFY_TIMEOUT_MINUTES={timeout}", f"SHIP_APPLE_ID={q(apple_id)}", f"SHIP_LOCALE={q(locale)}"]
    # Each engine's section only with its own engine: a leftover one would
    # look configured and be ignored.
    for other in ENGINES:
        if other != engine and other in ship:
            raise Fail(f"app.json: ship.{other} is only for engine {other}, and ship.engine is {engine}")
    if engine == "xcode":
        out += xcode_config(cfg, ship)
    if engine == "godot":
        g = ship.get("godot")
        if not isinstance(g, dict):
            raise Fail("app.json: ship.godot must be an object for engine godot")
        _unknown(g, GODOT_KEYS, "ship.godot")
        preset = _str(g, "preset", "ship.godot.", cfg.get("scheme"))
        name = _str(g, "exportName", "ship.godot.", cfg.get("app"))
        if not re.fullmatch(r"[A-Za-z0-9_-]+", name):
            raise Fail("app.json: ship.godot.exportName must be letters, digits, _ or -")
        min_ios = _str(g, "minIOS", "ship.godot.", "15.0")
        if not re.fullmatch(r"\d+(\.\d+)*", min_ios):
            raise Fail("app.json: ship.godot.minIOS must look like 15.0")
        prepare = _commands(g, "prepare", "ship.godot.")
        after_export = _commands(g, "afterExport", "ship.godot.")
        plugins = _strlist(g, "editorPlugins", "ship.godot.")
        if "requiredInProject" not in g:
            raise Fail("app.json: ship.godot.requiredInProject is required (what the Xcode project must link, "
                       'e.g. ["GameKit.framework"]; [] if nothing)')
        required = _strlist(g, "requiredInProject", "ship.godot.")
        forbidden = PACK_FORBIDDEN_DEFAULT + _strlist(g, "packForbidden", "ship.godot.")
        out += [f"SHIP_GODOT_PRESET={q(preset)}", f"SHIP_EXPORT_NAME={q(name)}", f"SHIP_MIN_IOS={q(min_ios)}",
                f"SHIP_PREPARE_COUNT={len(prepare)}"]
        out += [shell_array(f"SHIP_PREPARE_{i}", c) for i, c in enumerate(prepare)]
        out += [f"SHIP_AFTER_EXPORT_COUNT={len(after_export)}"]
        out += [shell_array(f"SHIP_AFTER_EXPORT_{i}", c) for i, c in enumerate(after_export)]
        out += [shell_array("SHIP_EDITOR_PLUGINS", plugins), shell_array("SHIP_REQUIRED_IN_PROJECT", required),
                shell_array("SHIP_PACK_FORBIDDEN", forbidden)]
        iap = g.get("iap")
        if iap is None:
            out += ["SHIP_IAP=no", "SHIP_IAP_SHOP=''", "SHIP_IAP_BUILD_COUNT=0", "SHIP_IAP_OPTIONS=()",
                    "SHIP_IAP_REQUIRED=()", "SHIP_IAP_MARKER=''"]
        else:
            if not isinstance(iap, dict):
                raise Fail("app.json: ship.godot.iap must be an object")
            _unknown(iap, IAP_KEYS, "ship.godot.iap")
            build = _commands(iap, "build", "ship.godot.iap.")
            options = _strlist(iap, "presetOptions", "ship.godot.iap.")
            if not all(re.fullmatch(r"[A-Za-z0-9_/.-]+=\S.*", o) for o in options):
                raise Fail("app.json: ship.godot.iap.presetOptions must be key=value lines")
            req = _strlist(iap, "requiredInProject", "ship.godot.iap.")
            if not req:
                raise Fail("app.json: ship.godot.iap.requiredInProject must name what a purchase build links")
            out += ["SHIP_IAP=yes", f"SHIP_IAP_SHOP={q(_str(iap, 'shopFile', 'ship.godot.iap.'))}",
                    f"SHIP_IAP_BUILD_COUNT={len(build)}"]
            out += [shell_array(f"SHIP_IAP_BUILD_{i}", c) for i, c in enumerate(build)]
            out += [shell_array("SHIP_IAP_OPTIONS", options), shell_array("SHIP_IAP_REQUIRED", req),
                    f"SHIP_IAP_MARKER={q(_str(iap, 'marker', 'ship.godot.iap.'))}"]
    print("\n".join(out))


def _relpath(v, key, suffix=None):
    """A path inside the repo: relative, no "..", no odd characters."""
    if (not re.fullmatch(r"[A-Za-z0-9 _.+/-]+", v) or v.startswith("/") or ".." in v.split("/")
            or (suffix and not v.endswith(suffix))):
        raise Fail(f"app.json: ship.xcode.{key} must be a path inside the repo"
                   + (f" ending in {suffix}" if suffix else ""))
    return v


def xcode_config(cfg, ship):
    x = ship.get("xcode")
    if not isinstance(x, dict):
        raise Fail("app.json: ship.xcode must be an object for engine xcode")
    _unknown(x, XCODE_KEYS, "ship.xcode")
    project = _relpath(_str(x, "project", "ship.xcode.", cfg.get("project")), "project", ".xcodeproj")
    workspace = ""
    if "workspace" in x:
        workspace = _relpath(_str(x, "workspace", "ship.xcode."), "workspace", ".xcworkspace")
    scheme = _str(x, "scheme", "ship.xcode.", cfg.get("scheme"))
    target = _str(x, "appTarget", "ship.xcode.", scheme)
    vfile = _relpath(_str(x, "versionFile", "ship.xcode.", cfg.get("versionSource")), "versionFile", ".xcconfig")
    keys = []
    for key, default in (("versionKey", "MARKETING_VERSION"), ("buildKey", "CURRENT_PROJECT_VERSION")):
        v = _str(x, key, "ship.xcode.", default)
        if not re.fullmatch(r"[A-Z_][A-Z0-9_]*", v):
            raise Fail(f"app.json: ship.xcode.{key} must be a build setting name like {default}")
        keys.append(v)
    if keys[0] == keys[1]:
        raise Fail("app.json: ship.xcode.versionKey and buildKey must differ")
    raw = x.get("preflight", [])
    if not isinstance(raw, list):
        raise Fail("app.json: ship.xcode.preflight must be a list")
    out = [f"SHIP_XC_PROJECT={q(project)}", f"SHIP_XC_WORKSPACE={q(workspace)}", f"SHIP_XC_SCHEME={q(scheme)}",
           f"SHIP_XC_APP_TARGET={q(target)}", f"SHIP_XC_VERSION_FILE={q(vfile)}",
           f"SHIP_XC_VERSION_KEY={q(keys[0])}", f"SHIP_XC_BUILD_KEY={q(keys[1])}",
           f"SHIP_XC_PREFLIGHT_COUNT={len(raw)}"]
    for i, item in enumerate(raw):
        where = f"ship.xcode.preflight[{i}]"
        cond = ""
        req = []
        if isinstance(item, dict):
            _unknown(item, XCODE_PREFLIGHT_KEYS, where)
            cmd = item.get("command")
            if "ifExists" in item:
                c = item["ifExists"]
                if not isinstance(c, str) or not c:
                    raise Fail(f"app.json: {where}.ifExists must be a path inside the repo")
                cond = _relpath(c, "preflight[].ifExists")
            if "requiredIfChanged" in item:
                if not cond:
                    raise Fail(f"app.json: {where}.requiredIfChanged needs ifExists (it says when the missing "
                               "file is an error instead of a skip)")
                req = item["requiredIfChanged"]
                if not isinstance(req, list) or not req or not all(isinstance(g, str) and g for g in req):
                    raise Fail(f"app.json: {where}.requiredIfChanged must be a non-empty list of path globs")
                for g in req:
                    if (not re.fullmatch(r"[A-Za-z0-9 _.+/*?\[\]!-]+", g) or g.startswith("/")
                            or ".." in g.split("/")):
                        raise Fail(f"app.json: {where}.requiredIfChanged: {g!r} must be a path glob inside the repo")
        else:
            cmd = item
        if not isinstance(cmd, list) or not cmd or not all(isinstance(a, str) and a for a in cmd):
            raise Fail(f"app.json: {where} must be a command (a list of strings) or "
                       '{"command": [...], "ifExists": "<path>", "requiredIfChanged": ["<glob>", ...]}')
        for a in cmd:
            for tok in re.findall(r"\{[A-Za-z_]+\}", a):
                if tok not in XCODE_TOKENS:
                    raise Fail(f"app.json: {where} uses {tok}; only {', '.join(sorted(XCODE_TOKENS))} are replaced")
        out += [shell_array(f"SHIP_XC_PREFLIGHT_{i}", cmd), f"SHIP_XC_PREFLIGHT_IF_{i}={q(cond)}",
                shell_array(f"SHIP_XC_PREFLIGHT_REQ_{i}", req)]
    return out


# --- requiredIfChanged: files changed since the last release -------------------
# A preflight command with ifExists is skipped when its file is not in the
# commit; requiredIfChanged turns that skip into a failure when files matching
# its globs changed since the previous release (the newest v* tag that is an
# ancestor of HEAD, not counting a tag on HEAD itself). With no such tag every
# matching file counts as changed.

def glob_regex(pattern):
    """A path glob as a regex: * and ? never cross "/", ** crosses any number
    of folders ("a/**/b" matches a/b and a/x/y/b; "a/**" everything under a)."""
    out, i, n = [], 0, len(pattern)
    while i < n:
        if pattern.startswith("**/", i):
            out.append(r"(?:[^/]+/)*")
            i += 3
        elif pattern.startswith("**", i):
            out.append(r".*")
            i += 2
        elif pattern[i] == "*":
            out.append(r"[^/]*")
            i += 1
        elif pattern[i] == "?":
            out.append(r"[^/]")
            i += 1
        elif pattern[i] == "[":
            j = pattern.find("]", i + 1)
            if j < 0:
                raise Fail(f"requiredIfChanged: {pattern!r} has a [ with no ]", 2)
            body = pattern[i + 1:j]
            # app.json allows only letters, digits, and " _.+/!-" in a glob.
            out.append("[" + ("^" + body[1:] if body.startswith("!") else body) + "]")
            i = j + 1
        else:
            out.append(re.escape(pattern[i]))
            i += 1
    return re.compile("".join(out))


def _git(repo, *args):
    r = subprocess.run(["git", "-C", repo, "--no-optional-locks", "-c", "core.quotePath=false", *args],
                       capture_output=True, text=True)
    if r.returncode != 0:
        last = (r.stderr or "").strip().splitlines()[-1:] or ["no message"]
        raise Fail(f"git {' '.join(args[:2])} failed in {repo}: {last[0]}", 1)
    return r.stdout


def cmd_changed_since_release(repo, sha, globs):
    """Prints CHG_BASE (the previous release tag, or empty when there is
    none) and CHG_COUNT (how many files matching globs differ between it and
    sha; with no tag, how many matching files sha holds, all counted as
    changed)."""
    if not globs:
        raise Fail("changed-since-release: no globs given")
    regexes = [glob_regex(g) for g in globs]
    head = _git(repo, "rev-parse", f"{sha}^{{commit}}").strip()
    base = ""
    for tag in _git(repo, "tag", "--merged", head, "--list", "v*", "--sort=-v:refname").split():
        if _git(repo, "rev-parse", f"{tag}^{{commit}}").strip() != head:
            base = tag
            break
    if base:
        files = _git(repo, "diff", "--name-only", "--no-renames", base, head).splitlines()
    else:
        files = _git(repo, "ls-tree", "-r", "--name-only", head).splitlines()
    count = sum(1 for f in files if f and any(r.fullmatch(f) for r in regexes))
    print(f"CHG_BASE={q(base)}")
    print(f"CHG_COUNT={count}")


# --- Xcode projects ----------------------------------------------------------
# The Xcode backend reads the project itself (project.pbxproj, an old-style
# ASCII property list, and the .xcconfig files its configurations are based
# on) rather than asking xcodebuild, so every check runs on Linux in CI and
# before anything is built. A setting is resolved the way Xcode resolves it:
# the target's configuration, the target's .xcconfig, the project's
# configuration, the project's .xcconfig; "$(inherited)" goes one level up.
# Anything it cannot resolve for certain (another $(VARIABLE), a conditional
# setting such as KEY[sdk=iphoneos*]) stops the run: a check that guessed
# would be worse than none.

TEST_PRODUCTS = ("com.apple.product-type.bundle.unit-test", "com.apple.product-type.bundle.ui-testing")
# Products that never carry the app's version: libraries, frameworks (which
# may have their own), plain bundles, command-line tools.
NOT_SHIPPED = re.compile(r"\.(library\.|framework|bundle$|tool$)|bundle\.(unit-test|ui-testing)$")


def parse_openstep(text):
    """A parser for the old-style (OpenStep) property list project.pbxproj is."""
    i, n = 0, len(text)

    def skip():
        nonlocal i
        while i < n:
            if text[i].isspace():
                i += 1
            elif text.startswith("//", i):
                j = text.find("\n", i)
                i = n if j < 0 else j + 1
            elif text.startswith("/*", i):
                j = text.find("*/", i + 2)
                if j < 0:
                    raise Fail("project.pbxproj: a comment never ends", 1)
                i = j + 2
            else:
                return

    def string():
        nonlocal i
        if text[i] == '"':
            i += 1
            buf = []
            while i < n and text[i] != '"':
                if text[i] == "\\" and i + 1 < n:
                    c = text[i + 1]
                    buf.append({"n": "\n", "t": "\t", "r": "\r"}.get(c, c))
                    i += 2
                else:
                    buf.append(text[i])
                    i += 1
            if i >= n:
                raise Fail("project.pbxproj: a quoted string never ends", 1)
            i += 1
            return "".join(buf)
        m = re.compile(r"[A-Za-z0-9_$/:.\-+]+").match(text, i)
        if not m:
            raise Fail(f"project.pbxproj: unexpected {text[i:i + 20]!r}", 1)
        i = m.end()
        return m.group(0)

    def value():
        nonlocal i
        skip()
        if i >= n:
            raise Fail("project.pbxproj ends too early", 1)
        if text[i] == "{":
            i += 1
            d = {}
            while True:
                skip()
                if i < n and text[i] == "}":
                    i += 1
                    return d
                k = string()
                skip()
                if i >= n or text[i] != "=":
                    raise Fail(f"project.pbxproj: no '=' after {k!r}", 1)
                i += 1
                d[k] = value()
                skip()
                if i >= n or text[i] != ";":
                    raise Fail(f"project.pbxproj: no ';' after the value of {k!r}", 1)
                i += 1
        if text[i] == "(":
            i += 1
            a = []
            while True:
                skip()
                if i < n and text[i] == ")":
                    i += 1
                    return a
                a.append(value())
                skip()
                if i < n and text[i] == ",":
                    i += 1
                elif i < n and text[i] != ")":
                    raise Fail("project.pbxproj: no ',' between list items", 1)
        return string()

    root = value()
    skip()
    if i != n or not isinstance(root, dict):
        raise Fail("project.pbxproj: not one property list", 1)
    return root


def parse_xcconfig(path, seen=None):
    """{KEY: value} from an .xcconfig, #include files read in place (later
    lines win; a later $(inherited) is the earlier value). A conditional
    setting is kept under its full name (KEY[sdk=...]), so the caller can
    refuse it."""
    seen = seen or set()
    real = os.path.realpath(path)
    if real in seen:
        raise Fail(f"{os.path.basename(path)} includes itself", 1)
    seen.add(real)
    try:
        lines = Path(path).read_text(encoding="utf-8").splitlines()
    except (OSError, UnicodeDecodeError) as e:
        raise Fail(f"cannot read {os.path.basename(path)} ({e})", 1)
    out = {}
    for line in lines:
        s = line.split("//", 1)[0].strip().rstrip(";").strip()
        if not s:
            continue
        m = re.fullmatch(r'#include(\?)?\s+"([^"]+)"', s)
        if m:
            inc = os.path.join(os.path.dirname(path), m.group(2))
            if os.path.exists(inc) or not m.group(1):
                out.update(parse_xcconfig(inc, seen))
            continue
        m = re.fullmatch(r"([A-Za-z_][A-Za-z0-9_]*(?:\[[^\]]*\])*)\s*=\s*(.*)", s)
        if m:
            key, v = m.group(1), m.group(2).strip()
            # As Xcode does: $(inherited) in a later line of an .xcconfig is
            # the value an earlier line or #include set for the same key.
            # With none earlier it stays, and means the next level up.
            if key in out:
                v = v.replace("$(inherited)", out[key]).replace("${inherited}", out[key])
            out[key] = v
    return out


class XcodeProject:
    def __init__(self, root, project):
        self.root = Path(root)
        self.srcroot = (self.root / project).parent
        pbx = self.root / project / "project.pbxproj"
        try:
            text = pbx.read_text(encoding="utf-8")
        except (OSError, UnicodeDecodeError) as e:
            raise Fail(f"cannot read {project}/project.pbxproj ({e})", 1)
        doc = parse_openstep(text)
        try:
            self.objects = doc["objects"]
            self.project = self.objects[doc["rootObject"]]
            self.project_configs = self._configs(self.project)
            self.targets = {}
            for tid in self.project["targets"]:
                t = self.objects[tid]
                if t.get("isa") == "PBXNativeTarget":
                    self.targets[t["name"]] = t
        except (KeyError, TypeError) as e:
            raise Fail(f"{project}/project.pbxproj is not laid out as Xcode writes it (no {e})", 1)
        self.parents = {}
        for oid, o in self.objects.items():
            if isinstance(o, dict):
                for child in o.get("children", []) if o.get("isa") in ("PBXGroup", "PBXVariantGroup") else []:
                    self.parents[child] = oid
        self._xcconfigs = {}

    def _configs(self, owner):
        lst = self.objects[owner["buildConfigurationList"]]
        return {self.objects[c]["name"]: self.objects[c] for c in lst["buildConfigurations"]}

    def path_of(self, oid):
        """The file or group's path, made from its groups' paths."""
        parts = []
        while oid is not None:
            o = self.objects.get(oid, {})
            tree = o.get("sourceTree", "<group>")
            if o.get("path"):
                parts.append(o["path"])
            if tree == "SOURCE_ROOT":
                break
            if tree not in ("<group>",):
                raise Fail(f"{o.get('path', oid)} is not inside the project folder (sourceTree {tree})", 1)
            oid = self.parents.get(oid)
        return self.srcroot.joinpath(*reversed(parts))

    def xcconfig(self, config):
        if "baseConfigurationReference" in config:
            path = self.path_of(config["baseConfigurationReference"])
        elif "baseConfigurationReferenceAnchor" in config:
            path = self.path_of(config["baseConfigurationReferenceAnchor"]) / config.get(
                "baseConfigurationReferenceRelativePath", "")
        else:
            return {}
        key = str(path)
        if key not in self._xcconfigs:
            self._xcconfigs[key] = parse_xcconfig(path)
        return self._xcconfigs[key]

    def setting(self, target, config_name, key):
        """The value of key for target in that configuration, or None; a
        conditional variant or an unresolvable reference stops the run."""
        tconfig = self._configs(target)[config_name]
        pconfig = self.project_configs.get(config_name, {})
        levels = [("target settings", tconfig.get("buildSettings", {})), ("target .xcconfig", self.xcconfig(tconfig)),
                  ("project settings", pconfig.get("buildSettings", {})), ("project .xcconfig", self.xcconfig(pconfig))]
        for where, settings in levels:
            cond = [k for k in settings if k.startswith(key + "[")]
            if cond:
                raise Fail(f"target {target['name']} ({config_name}) sets {cond[0]} in its {where}: a conditional "
                           f"{key} is not supported here; set it once, unconditionally", 1)
            v = settings.get(key)
            if v is None:
                continue
            v = str(v).strip()
            if v in ("$(inherited)", "${inherited}"):
                continue
            if "$(" in v or "${" in v:
                raise Fail(f"target {target['name']} ({config_name}) sets {key} = {v} in its {where}; "
                           "only a plain value can be checked", 1)
            return v
        return None

    def shipped(self, app_target):
        """The app target first, then every other target that ships in it."""
        if app_target not in self.targets:
            raise Fail(f"the project has no target named {app_target!r} (ship.xcode.appTarget)", 1)
        app = self.targets[app_target]
        if app.get("productType") != "com.apple.product-type.application":
            raise Fail(f"target {app_target} is not an application ({app.get('productType')})", 1)
        rest = [t for n, t in sorted(self.targets.items())
                if n != app_target and not NOT_SHIPPED.search(t.get("productType", ""))]
        return [app] + rest

    def info_plist(self, target, config_name):
        rel = self.setting(target, config_name, "INFOPLIST_FILE")
        if not rel:
            return None, {}
        path = self.srcroot / rel
        try:
            with open(path, "rb") as f:
                return path, plistlib.load(f)
        except (OSError, plistlib.InvalidFileException, ValueError) as e:
            raise Fail(f"cannot read {rel}, target {target['name']}'s Info.plist ({e})", 1)

    def folders(self, target):
        """Where the target's files are: its synchronized folders (with the
        files excluded from it), and its classic resource files."""
        out = []
        for gid in target.get("fileSystemSynchronizedGroups", []):
            g = self.objects[gid]
            excluded = set()
            for eid in g.get("exceptions", []):
                e = self.objects.get(eid, {})
                if e.get("target") == self._id(target):
                    excluded.update(e.get("membershipExceptions", []))
            out.append((self.path_of(gid), excluded))
        for pid in target.get("buildPhases", []):
            phase = self.objects.get(pid, {})
            if phase.get("isa") == "PBXResourcesBuildPhase":
                for bid in phase.get("files", []):
                    ref = self.objects.get(bid, {}).get("fileRef")
                    if ref in self.objects:
                        out.append((self.path_of(ref), set()))
        return out

    def _id(self, target):
        return next(k for k, v in self.objects.items() if v is target)

    def find(self, target, test):
        """Files of the target (by its folders) whose path test() accepts."""
        found = []
        for base, excluded in self.folders(target):
            if base.is_file():
                if test(base):
                    found.append(base)
                continue
            for d, dirs, files in os.walk(base):
                dirs.sort()
                for f in sorted(files) + sorted(dirs):
                    p = Path(d) / f
                    if os.path.relpath(p, base) not in excluded and test(p):
                        found.append(p)
        return found


VERSION_RE = re.compile(r"\d+(\.\d+){0,2}")


def cmd_xcode_source(root, project, vfile, vkey, bkey, app_target):
    """Version and build from the version file, and the same in every
    configuration of every target that ships in the app (the app and each
    extension: App Store Connect refuses an upload whose extensions differ),
    and in any Info.plist that writes them out. Prints SRC_VERSION, SRC_BUILD,
    SRC_BUNDLE_ID and SRC_TEAM_ID (the app target's, Release), SRC_TARGETS."""
    path = Path(root) / vfile
    if not path.is_file():
        raise Fail(f"version missing: no {vfile} (ship.xcode.versionFile)", 1)
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except (OSError, UnicodeDecodeError) as e:
        raise Fail(f"cannot read {vfile} ({e})", 1)
    found = {}
    for line in lines:
        s = line.split("//", 1)[0].strip().rstrip(";").strip()
        m = re.fullmatch(r"([A-Za-z_][A-Za-z0-9_]*(?:\[[^\]]*\])?)\s*=\s*(.*)", s)
        if m and (m.group(1).split("[")[0] in (vkey, bkey)):
            found.setdefault(m.group(1), []).append(m.group(2).strip())
    for key in found:
        if "[" in key:
            raise Fail(f"{vfile} sets {key}: a conditional version or build is not supported here", 1)
    for key, what in ((vkey, "version"), (bkey, "build")):
        vals = found.get(key, [])
        if len(vals) > 1:
            raise Fail(f"{what} mismatch: {vfile} sets {key} {len(vals)} times ({', '.join(vals)})", 1)
        if not vals or not vals[0]:
            raise Fail(f"{what} missing: no {key} in {vfile}", 1)
    version, build = found[vkey][0], found[bkey][0]
    if not VERSION_RE.fullmatch(version):
        raise Fail(f"version {version!r} in {vfile} is not a version like 2.1.0 (one to three whole numbers)", 1)
    if not re.fullmatch(r"\d+", build):
        raise Fail(f"build {build!r} in {vfile} is not a whole number", 1)
    xp = XcodeProject(root, project)
    targets = xp.shipped(app_target)
    for t in targets:
        for config in sorted(xp._configs(t)):
            for key, want, what in ((vkey, version, "version"), (bkey, build, "build")):
                got = xp.setting(t, config, key)
                if got is None:
                    raise Fail(f"{what} missing: target {t['name']} ({config}) has no {key}; is its configuration "
                               f"based on {vfile}?", 1)
                if got != want:
                    raise Fail(f"{what} mismatch: target {t['name']} ({config}) has {key} {got}, "
                               f"{vfile} says {want}", 1)
            plist_path, plist = xp.info_plist(t, config)
            for pkey, key, want, what in (("CFBundleShortVersionString", vkey, version, "version"),
                                          ("CFBundleVersion", bkey, build, "build")):
                if pkey in plist and str(plist[pkey]) not in (f"$({key})", "${" + key + "}", want):
                    raise Fail(f"{what} mismatch: {os.path.relpath(plist_path, root)} (target {t['name']}) "
                               f"has {pkey} {plist[pkey]}, {vfile} says {want}", 1)
    app = targets[0]
    print("\n".join([
        f"SRC_VERSION={q(version)}", f"SRC_BUILD={q(build)}",
        f"SRC_BUNDLE_ID={q(xp.setting(app, 'Release', 'PRODUCT_BUNDLE_IDENTIFIER') or '')}",
        f"SRC_TEAM_ID={q(xp.setting(app, 'Release', 'DEVELOPMENT_TEAM') or '')}",
        f"SRC_TARGETS={q(' '.join(t['name'] for t in targets))}",
    ]))


def check_privacy_manifest(path):
    """A privacy manifest that can be read, with a reason for every
    required-reason API it lists (what an app's own manifest must hold; what
    it collects is the app's to declare)."""
    try:
        with open(path, "rb") as f:
            doc = plistlib.load(f)
    except (OSError, plistlib.InvalidFileException, ValueError) as e:
        raise Fail(f"privacy manifest unreadable ({e})", 1)
    if not isinstance(doc, dict):
        raise Fail("privacy manifest is not a dictionary", 1)
    for entry in doc.get("NSPrivacyAccessedAPITypes", []):
        if not isinstance(entry, dict) or not entry.get("NSPrivacyAccessedAPITypeReasons"):
            api = entry.get("NSPrivacyAccessedAPIType", "?") if isinstance(entry, dict) else "?"
            raise Fail(f"privacy manifest lists {api} with no reason", 1)


def cmd_xcode_check(root, project, app_target, bundle, team):
    """The checks on the project that are not version or build: every shipped
    target's team and bundle id, ITSAppUsesNonExemptEncryption NO, the app's
    privacy manifest, and its 1024 App Store icon without alpha."""
    xp = XcodeProject(root, project)
    targets = xp.shipped(app_target)
    app = targets[0]
    for t in targets:
        got = xp.setting(t, "Release", "DEVELOPMENT_TEAM")
        if got != team:
            raise Fail(f"target {t['name']} (Release) has team {got or 'none'}, app.json ship.teamId differs", 1)
        if t is not app:
            bid = xp.setting(t, "Release", "PRODUCT_BUNDLE_IDENTIFIER") or ""
            if not bid.startswith(bundle + "."):
                raise Fail(f"target {t['name']} (Release) has bundle id {bid or 'none'}, which is not under "
                           f"{bundle}; App Store Connect refuses it", 1)
    # Export compliance: the generated Info.plist's build setting (when Xcode
    # generates one) and the Info.plist file's own key; each present must be
    # NO, and at least one must be there.
    seen = []
    if (xp.setting(app, "Release", "GENERATE_INFOPLIST_FILE") or "").upper() == "YES":
        v = xp.setting(app, "Release", "INFOPLIST_KEY_ITSAppUsesNonExemptEncryption")
        if v is not None:
            seen.append(("the build setting INFOPLIST_KEY_ITSAppUsesNonExemptEncryption", v.upper() == "NO"))
    plist_path, plist = xp.info_plist(app, "Release")
    if "ITSAppUsesNonExemptEncryption" in plist:
        seen.append((os.path.relpath(plist_path, root), plist["ITSAppUsesNonExemptEncryption"] is False))
    if not seen:
        raise Fail(f"ITSAppUsesNonExemptEncryption is not set for target {app_target} (Release): set the build "
                   "setting INFOPLIST_KEY_ITSAppUsesNonExemptEncryption = NO, or the Info.plist key to NO", 1)
    for where, is_no in seen:
        if not is_no:
            raise Fail(f"ITSAppUsesNonExemptEncryption isn't NO in {where} (target {app_target})", 1)
    # The privacy manifest: exactly one in the app target.
    manifests = xp.find(app, lambda p: p.name == "PrivacyInfo.xcprivacy" and p.is_file())
    if len(manifests) != 1:
        raise Fail(f"target {app_target} has {len(manifests)} privacy manifests (PrivacyInfo.xcprivacy); "
                   "App Store Connect needs one", 1)
    check_privacy_manifest(manifests[0])
    # The App Store icon: the 1024 image with no appearance (the dark and
    # tinted ones may be transparent) must have no alpha channel.
    name = xp.setting(app, "Release", "ASSETCATALOG_COMPILER_APPICON_NAME") or "AppIcon"
    sets = xp.find(app, lambda p: p.name == f"{name}.appiconset" and p.parent.suffix == ".xcassets")
    composer = xp.find(app, lambda p: p.name == f"{name}.icon")
    if len(sets) > 1:
        raise Fail(f"target {app_target} has {len(sets)} {name}.appiconset folders", 1)
    if not sets:
        if composer:
            print(f"icon: {name}.icon (Icon Composer) is not checked here")
            return
        raise Fail(f"target {app_target} has no {name}.appiconset (ASSETCATALOG_COMPILER_APPICON_NAME)", 1)
    try:
        images = json.loads((sets[0] / "Contents.json").read_text(encoding="utf-8")).get("images", [])
    except (OSError, ValueError, AttributeError) as e:
        raise Fail(f"cannot read {name}.appiconset/Contents.json ({e})", 1)
    big = [i for i in images if isinstance(i, dict) and i.get("size") == "1024x1024" and not i.get("appearances")
           and i.get("filename")]
    if not big:
        raise Fail(f"{name}.appiconset has no 1024x1024 image", 1)
    for image in big:
        if cmd_png_alpha(str(sets[0] / image["filename"])) != 0:
            raise Fail(f"the 1024 icon {image['filename']} has an alpha channel; App Store Connect refuses it", 1)
    print(f"icon: {name}.appiconset, {len(big)} 1024 image(s) without alpha")


def cmd_xcode_ipa(ipa, version, build):
    """The exported .ipa: every app and extension inside the app carries the
    app's version and build, the app's Info.plist says
    ITSAppUsesNonExemptEncryption NO, the app holds its privacy manifest, and
    no test bundle came along. Prints IPA_EMBEDDED (the bundles checked)."""
    try:
        with zipfile.ZipFile(ipa) as z:
            names = z.namelist()
            apps = [n for n in names if re.fullmatch(r"Payload/[^/]+\.app/Info\.plist", n)]
            if len(apps) != 1:
                raise Fail(f"the .ipa holds {len(apps)} app Info.plist files; expected one", 1)
            top = apps[0][:-len("Info.plist")]
            tests = sorted({n.split(".xctest/")[0] + ".xctest" for n in names if ".xctest/" in n})
            if tests:
                raise Fail(f"the .ipa holds a test bundle ({tests[0]})", 1)
            main = plistlib.loads(z.read(apps[0]))
            if main.get("ITSAppUsesNonExemptEncryption") is not False:
                raise Fail("the .ipa's Info.plist does not say ITSAppUsesNonExemptEncryption NO", 1)
            if top + "PrivacyInfo.xcprivacy" not in names:
                raise Fail("the .ipa's app has no PrivacyInfo.xcprivacy", 1)
            embedded = []
            for n in sorted(names):
                if not n.startswith(top) or n == apps[0]:
                    continue
                inner = n[len(top):]
                if "Frameworks/" in inner or not re.fullmatch(r"(?:[^/]+/)*[^/]+\.(?:appex|app)/Info\.plist", inner):
                    continue
                doc = plistlib.loads(z.read(n))
                where = inner[:-len("/Info.plist")]
                got = (str(doc.get("CFBundleShortVersionString", "")), str(doc.get("CFBundleVersion", "")))
                if got != (version, build):
                    raise Fail(f"{where} in the .ipa is {got[0] or '?'} ({got[1] or '?'}), the app is "
                               f"{version} ({build}); App Store Connect refuses the mismatch", 1)
                embedded.append(where)
    except (OSError, zipfile.BadZipFile, plistlib.InvalidFileException, ValueError, KeyError) as e:
        raise Fail(f"cannot read the .ipa ({e})", 1)
    print(f"IPA_EMBEDDED={q(' '.join(embedded))}")


def _derived_data(dd_root, keep):
    """The DerivedData folders in dd_root whose info.plist names a
    WorkspacePath (made real) that keep(path) accepts."""
    try:
        entries = sorted(os.listdir(dd_root))
    except OSError:
        return
    for name in entries:
        info = os.path.join(dd_root, name, "info.plist")
        try:
            with open(info, "rb") as f:
                ws = plistlib.load(f).get("WorkspacePath", "")
        except (OSError, plistlib.InvalidFileException, ValueError, AttributeError):
            continue
        if isinstance(ws, str) and ws and keep(os.path.realpath(ws)):
            print(os.path.join(dd_root, name))


def cmd_derived_data_under(dd_root, prefix):
    """The DerivedData folders Xcode made for a project inside prefix: the
    test run's build of the scratch copy, which bin/ship.sh deletes with the
    copy."""
    base = os.path.realpath(prefix) + os.sep
    _derived_data(dd_root, lambda ws: (ws + os.sep).startswith(base))


def cmd_derived_data_stale(dd_root, ship_home):
    """The DerivedData folders Xcode made for a project inside a scratch
    folder (ship_home/run-*/) of an earlier ship: bin/ship.sh holds the
    lock when it asks, so each was left by a run that was killed before its
    cleanup. Only those: nothing else in DerivedData is ever named."""
    base = os.path.realpath(ship_home) + os.sep
    _derived_data(dd_root, lambda ws: ws.startswith(base) and re.match(r"run-[^/]+/", ws[len(base):]) is not None)


# --- Godot source files ----------------------------------------------------

def sections(text):
    """[(name, [lines])] for an INI-like Godot file; lines exclude the header."""
    result, name, lines = [], None, []
    for line in text.splitlines():
        m = re.fullmatch(r"\[([^\]]+)\]\s*", line)
        if m:
            result.append((name, lines))
            name, lines = m.group(1), []
        else:
            lines.append(line)
    result.append((name, lines))
    return result


def value(lines, key):
    for line in lines:
        m = re.fullmatch(re.escape(key) + r'\s*=\s*"(.*)"\s*', line)
        if m:
            return m.group(1)
    return None


def find_preset(presets_text, preset):
    """The index N of [preset.N] whose name is preset."""
    found = []
    for name, lines in sections(presets_text):
        m = re.fullmatch(r"preset\.(\d+)", name or "")
        if m and value(lines, "name") == preset:
            found.append(m.group(1))
    if len(found) != 1:
        raise Fail(f"export_presets.cfg has {len(found)} presets named {preset!r}; expected exactly one", 1)
    return found[0]


def cmd_godot_source(root, preset):
    root = Path(root)
    try:
        project = (root / "project.godot").read_text()
        presets = (root / "export_presets.cfg").read_text()
    except OSError as e:
        raise Fail(f"cannot read the Godot project: {e}", 1)
    version = None
    for name, lines in sections(project):
        if name == "application":
            version = value(lines, "config/version")
    idx = find_preset(presets, preset)
    opts = dict(sections(presets)).get(f"preset.{idx}.options", [])
    build = value(opts, "application/version")
    short = value(opts, "application/short_version")
    if not version:
        raise Fail("version missing: no application/config/version in project.godot", 1)
    if not build:
        raise Fail(f"build missing: no application/version in preset {preset!r}", 1)
    if not re.fullmatch(r"\d+", build):
        raise Fail(f"build {build!r} in preset {preset!r} is not a whole number", 1)
    if short not in (None, "", version):
        raise Fail(f"version mismatch: project.godot says {version}, preset {preset!r} short_version says {short}", 1)
    print("\n".join([
        f"SRC_VERSION={q(version)}", f"SRC_BUILD={q(build)}",
        f"SRC_MIN_IOS={q(value(opts, 'application/min_ios_version') or '')}",
        f"SRC_BUNDLE_ID={q(value(opts, 'application/bundle_identifier') or '')}",
        f"SRC_TEAM_ID={q(value(opts, 'application/app_store_team_id') or '')}",
    ]))


def cmd_godot_patch(root, preset, plugins, options):
    """Enables editor plugins in project.godot and adds key=value options to the
    preset, in the scratch build copy only; then reads both back."""
    root = Path(root)
    if plugins:
        path = root / "project.godot"
        text = path.read_text()
        lines = text.splitlines()
        start = next((i for i, l in enumerate(lines) if l.strip() == "[editor_plugins]"), None)
        if start is None:
            lines += ["", "[editor_plugins]", "", "enabled=PackedStringArray()"]
            at = len(lines) - 1
        else:
            end = next((i for i in range(start + 1, len(lines)) if lines[i].startswith("[")), len(lines))
            at = next((i for i in range(start + 1, end) if lines[i].startswith("enabled=")), None)
            if at is None:
                lines.insert(start + 1, "enabled=PackedStringArray()")
                at = start + 1
        have = re.findall(r'"([^"]*)"', lines[at])
        for p in plugins:
            if p not in have:
                have.append(p)
        lines[at] = "enabled=PackedStringArray(" + ", ".join(f'"{p}"' for p in have) + ")"
        path.write_text("\n".join(lines) + "\n")
        again = sections(path.read_text())
        line = next((l for n, ls in again if n == "editor_plugins" for l in ls if l.startswith("enabled=")), "")
        missing = [p for p in plugins if f'"{p}"' not in line]
        if missing:
            raise Fail(f"could not enable editor plugin(s) {', '.join(missing)} in project.godot", 1)
    if options:
        path = root / "export_presets.cfg"
        text = path.read_text()
        idx = find_preset(text, preset)
        lines = text.splitlines()
        header = f"[preset.{idx}.options]"
        try:
            start = lines.index(header)
        except ValueError:
            raise Fail(f"export_presets.cfg has no {header} section", 1)
        end = next((i for i in range(start + 1, len(lines)) if lines[i].startswith("[")), len(lines))
        keys = {o.split("=", 1)[0] for o in options}
        body = [l for l in lines[start + 1:end] if l.split("=", 1)[0] not in keys]
        lines[start + 1:end] = options + body
        path.write_text("\n".join(lines) + "\n")
        opts = dict(sections(path.read_text())).get(f"preset.{idx}.options", [])
        missing = [o for o in options if o not in opts]
        if missing:
            raise Fail(f"could not set {', '.join(missing)} in preset {preset!r}", 1)


# --- checks on the exported project ------------------------------------------

def version_tuple(text):
    if not re.fullmatch(r"\d+(\.\d+)*", text or ""):
        raise Fail(f"{text!r} is not a version number like 15.0", 1)
    parts = [int(p) for p in text.split(".")]
    while len(parts) > 1 and parts[-1] == 0:
        parts.pop()
    return tuple(parts)


def cmd_at_least(have, need):
    return 0 if version_tuple(have) >= version_tuple(need) else 1


def cmd_build_gt(new, old):
    return 0 if version_tuple(new) > version_tuple(old) else 1


def cmd_privacy(path, app):
    try:
        with open(path, "rb") as f:
            doc = plistlib.load(f)
    except (OSError, plistlib.InvalidFileException, ValueError) as e:
        raise Fail(f"privacy manifest missing or unreadable ({e})", 1)
    if doc.get("NSPrivacyTracking") is not False:
        raise Fail("privacy manifest: tracking is on or undeclared", 1)
    if doc.get("NSPrivacyCollectedDataTypes"):
        raise Fail(f"privacy manifest declares collected data; {app} collects none", 1)
    have = {}
    for entry in doc.get("NSPrivacyAccessedAPITypes", []):
        have.setdefault(entry.get("NSPrivacyAccessedAPIType"), set()).update(
            entry.get("NSPrivacyAccessedAPITypeReasons", []))
    missing = [f"{api} ({code})" for api, code in GODOT_PRIVACY_REASONS.items() if code not in have.get(api, set())]
    if missing:
        raise Fail("privacy manifest is missing a required reason: " + ", ".join(missing), 1)


def cmd_shop_on(path):
    """0 when the shop file says "enabled": true, 1 when it does not."""
    try:
        with open(path) as f:
            doc = json.load(f)
    except (OSError, ValueError) as e:
        raise Fail(f"cannot read the shop file {path} ({e})", 2)
    return 0 if isinstance(doc, dict) and doc.get("enabled") is True else 1


def cmd_plist_false(path, key):
    try:
        with open(path, "rb") as f:
            doc = plistlib.load(f)
    except (OSError, plistlib.InvalidFileException, ValueError) as e:
        raise Fail(f"cannot read {os.path.basename(path)} ({e})", 1)
    return 0 if doc.get(key) is False else 1


def cmd_png_alpha(path):
    """0 when the PNG has no alpha channel, 1 when it has one (colour type 4 or
    6, or a tRNS chunk: what App Store Connect rejects in a 1024 icon)."""
    try:
        data = Path(path).read_bytes()
    except OSError as e:
        raise Fail(f"cannot read the icon ({e})", 1)
    if data[:8] != b"\x89PNG\r\n\x1a\n" or data[12:16] != b"IHDR":
        raise Fail("the 1024 icon is not a PNG", 1)
    width, height = struct.unpack(">II", data[16:24])
    if (width, height) != (1024, 1024):
        raise Fail(f"the 1024 icon is {width}x{height}", 1)
    if data[25] in (4, 6):
        return 1
    i = 8
    while i + 8 <= len(data):
        length, kind = struct.unpack(">I4s", data[i:i + 8])
        if kind == b"tRNS":
            return 1
        if kind == b"IEND":
            break
        i += 12 + length
    return 0


ALT_ICONS_KEY = "ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES"


def _alt_names(v):
    """A build setting's list of names: Xcode writes one string with the names
    separated by spaces, or a list."""
    if isinstance(v, str):
        return v.split()
    if isinstance(v, list) and all(isinstance(s, str) for s in v):
        return [w for s in v for w in s.split()]
    raise Fail(f"{ALT_ICONS_KEY} is not a string or a list of strings", 1)


def cmd_godot_alt_icons(xcode_dir, name):
    """The alternate app icons an exported (and afterExport-edited) Godot
    project asks for: every configuration that sets
    ASSETCATALOG_COMPILER_APPICON_NAME lists the same alternate names, and
    each has an .appiconset with a 1024x1024 image that exists and has no
    alpha. Prints SHIP_ALT_ICONS as a shell array (empty when the project
    sets no alternate icons)."""
    pbx = Path(xcode_dir) / f"{name}.xcodeproj" / "project.pbxproj"
    try:
        text = pbx.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError) as e:
        raise Fail(f"cannot read {name}.xcodeproj/project.pbxproj ({e})", 1)
    if ALT_ICONS_KEY not in text:
        print(shell_array("SHIP_ALT_ICONS", []))
        return 0
    objects = parse_openstep(text).get("objects")
    if not isinstance(objects, dict):
        raise Fail("project.pbxproj has no objects", 1)
    configs = [(o.get("name", "?"), o.get("buildSettings") or {}) for o in objects.values()
               if isinstance(o, dict) and o.get("isa") == "XCBuildConfiguration"]
    names = []
    for _, s in configs:
        if ALT_ICONS_KEY in s:
            for n in _alt_names(s[ALT_ICONS_KEY]):
                if n not in names:
                    names.append(n)
    if not names:
        raise Fail(f"{ALT_ICONS_KEY} is set but names no icon", 1)
    for n in names:
        if not re.fullmatch(r"[A-Za-z0-9_-]+", n):
            raise Fail(f"{ALT_ICONS_KEY} names {n!r}, not an icon set name", 1)
    with_icon = [(c, s) for c, s in configs if "ASSETCATALOG_COMPILER_APPICON_NAME" in s]
    if not with_icon:
        raise Fail(f"{ALT_ICONS_KEY} is set but no configuration sets ASSETCATALOG_COMPILER_APPICON_NAME", 1)
    for c, s in with_icon:
        got = _alt_names(s.get(ALT_ICONS_KEY, ""))
        if sorted(set(got)) != sorted(names):
            raise Fail(f"configuration {c} lists alternate icons {' '.join(got) or '(none)'}, "
                       f"another lists {' '.join(names)}; every configuration must list the same", 1)
    assets = Path(xcode_dir) / name / "Images.xcassets"
    for n in names:
        iconset = assets / f"{n}.appiconset"
        try:
            images = json.loads((iconset / "Contents.json").read_text(encoding="utf-8")).get("images", [])
        except (OSError, ValueError, AttributeError) as e:
            raise Fail(f"the alternate icon {n} has no readable {n}.appiconset/Contents.json ({e})", 1)
        # As for the primary icon: the image with no appearance must have no
        # alpha; the dark and tinted ones may be transparent.
        big = [i for i in images if isinstance(i, dict) and i.get("size") == "1024x1024" and not i.get("appearances")
               and i.get("filename")]
        if not big:
            raise Fail(f"the alternate icon {n} has no 1024x1024 image with no appearance in {n}.appiconset", 1)
        for image in big:
            path = iconset / image["filename"]
            if not path.is_file():
                raise Fail(f"the alternate icon {n}'s image {image['filename']} is missing", 1)
            try:
                alpha = cmd_png_alpha(str(path))
            except Fail as e:
                raise Fail(f"the alternate icon {n}: {e}", 1)
            if alpha != 0:
                raise Fail(f"the alternate icon {n}'s image {image['filename']} has an alpha channel; "
                           "App Store Connect refuses it", 1)
    print(shell_array("SHIP_ALT_ICONS", names))
    return 0


def cmd_archive_alt_icons(archive, names):
    """The archived app's Info.plist lists every alternate icon under
    CFBundleIcons / CFBundleAlternateIcons (actool writes it there from
    ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES)."""
    apps = sorted((Path(archive) / "Products" / "Applications").glob("*.app"))
    if len(apps) != 1:
        raise Fail(f"expected one .app in the archive, found {len(apps)}", 1)
    try:
        with open(apps[0] / "Info.plist", "rb") as f:
            doc = plistlib.load(f)
    except (OSError, plistlib.InvalidFileException, ValueError) as e:
        raise Fail(f"cannot read the archived app's Info.plist ({e})", 1)
    icons = doc.get("CFBundleIcons") if isinstance(doc, dict) else None
    alternates = icons.get("CFBundleAlternateIcons") if isinstance(icons, dict) else None
    if not isinstance(alternates, dict):
        alternates = {}
    for n in names:
        if n not in alternates:
            raise Fail(f"the archive does not include the alternate icon {n}", 1)
    print(f"alternate icons in the archive: {' '.join(names)}")
    return 0


def cmd_ipa_info(ipa):
    """The bundle id, version and build the .ipa itself carries."""
    try:
        with zipfile.ZipFile(ipa) as z:
            names = [n for n in z.namelist() if re.fullmatch(r"Payload/[^/]+\.app/Info\.plist", n)]
            if len(names) != 1:
                raise Fail(f"the .ipa holds {len(names)} app Info.plist files; expected one", 1)
            doc = plistlib.loads(z.read(names[0]))
    except (OSError, zipfile.BadZipFile, plistlib.InvalidFileException, ValueError) as e:
        raise Fail(f"cannot read the .ipa ({e})", 1)
    print("\n".join([f"IPA_BUNDLE_ID={q(str(doc.get('CFBundleIdentifier', '')))}",
                     f"IPA_VERSION={q(str(doc.get('CFBundleShortVersionString', '')))}",
                     f"IPA_BUILD={q(str(doc.get('CFBundleVersion', '')))}"]))


# --- the kept build's manifest -----------------------------------------------

MANIFEST = "ship.json"
MANIFEST_KEYS = ("app", "bundleId", "commit", "version", "build", "ipa", "sha256", "size")


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def cmd_manifest_write(folder, pairs):
    data = dict(p.split("=", 1) for p in pairs)
    ipa = Path(folder) / data["ipa"]
    data["sha256"] = sha256(ipa)
    data["size"] = str(ipa.stat().st_size)
    missing = [k for k in MANIFEST_KEYS if not data.get(k)]
    if missing:
        raise Fail(f"manifest is missing {', '.join(missing)}", 1)
    (Path(folder) / MANIFEST).write_text(json.dumps({k: data[k] for k in MANIFEST_KEYS}, indent=2) + "\n")


def cmd_manifest_read(folder):
    """Prints the manifest as KEPT_* assignments after checking the .ipa's
    sha256 still matches what was recorded when it was built."""
    path = Path(folder) / MANIFEST
    try:
        data = json.loads(path.read_text())
    except (OSError, ValueError) as e:
        raise Fail(f"no readable {MANIFEST} in {folder} ({e}); is it a folder a --no-upload run kept?", 1)
    if not isinstance(data, dict) or any(not isinstance(data.get(k), str) or not data.get(k) for k in MANIFEST_KEYS):
        raise Fail(f"{MANIFEST} in {folder} is incomplete", 1)
    if "/" in data["ipa"] or data["ipa"].startswith("."):
        raise Fail(f"{MANIFEST} names an odd .ipa path", 1)
    ipa = Path(folder) / data["ipa"]
    if not ipa.is_file():
        raise Fail(f"the kept .ipa {ipa} is gone", 1)
    got = sha256(ipa)
    if got != data["sha256"]:
        raise Fail(f"the kept .ipa changed since it was built (sha256 {got[:12]}, recorded {data['sha256'][:12]})", 1)
    print("\n".join(f"KEPT_{k.upper()}={q(data[k])}" for k in MANIFEST_KEYS))


# --- the upload marker ---------------------------------------------------------
# Written just before an upload starts, so --verify-only can tell which commit
# went up: without it, --verify-only would tag any commit whose version and
# build App Store Connect happens to list. One per app; no credentials.

MARKER_KEYS = ("app", "bundleId", "version", "build", "commit", "sha256")


def cmd_marker_write(path, pairs):
    data = dict(p.split("=", 1) for p in pairs)
    missing = [k for k in MARKER_KEYS if not data.get(k)]
    extra = sorted(set(data) - set(MARKER_KEYS))
    if missing or extra:
        raise Fail(f"upload marker: missing {', '.join(missing) or 'nothing'}, unknown {', '.join(extra) or 'nothing'}", 1)
    tmp = Path(path).with_name(Path(path).name + ".tmp")
    tmp.write_text(json.dumps({k: data[k] for k in MARKER_KEYS}, indent=2) + "\n")
    os.replace(tmp, path)


def cmd_marker_read(path):
    try:
        data = json.loads(Path(path).read_text())
    except FileNotFoundError:
        raise Fail(f"no upload marker {path}: no upload of this app was started since its last tag, "
                   "so there is nothing for --verify-only to finish", 1)
    except (OSError, ValueError) as e:
        raise Fail(f"the upload marker {path} cannot be read ({e})", 1)
    if not isinstance(data, dict) or any(not isinstance(data.get(k), str) or not data.get(k) for k in MARKER_KEYS):
        raise Fail(f"the upload marker {path} is incomplete", 1)
    print("\n".join(f"MARKER_{k.upper()}={q(data[k])}" for k in MARKER_KEYS))


# --- App Store Connect builds (asc.py builds output) --------------------------

def asc_rows(text):
    """(build, state) from asc.py builds' table: header BUILD STATE ..."""
    lines = text.splitlines()
    if not lines or not lines[0].split()[:2] == ["BUILD", "STATE"]:
        raise Fail("asc.py builds printed something other than its table", 1)
    rows = []
    for line in lines[1:]:
        parts = line.split()
        if len(parts) >= 2 and re.fullmatch(r"\d+(\.\d+)*", parts[0]):
            rows.append((parts[0], parts[1]))
    return rows


def cmd_asc_highest():
    rows = asc_rows(sys.stdin.read())
    if rows:
        print(max((b for b, _ in rows), key=version_tuple))


def cmd_asc_state(build):
    states = [s for b, s in asc_rows(sys.stdin.read()) if version_tuple(b) == version_tuple(build)]
    print(states[0] if states else "NOT_LISTED")


def cmd_asc_listed(build):
    """0 when the table lists exactly this build number once (--verify-only)."""
    n = sum(1 for b, _ in asc_rows(sys.stdin.read()) if b == build)
    if n == 0:
        raise Fail(f"App Store Connect does not list build {build}; --verify-only is for a build "
                   "that was already uploaded", 1)
    if n > 1:
        raise Fail(f"App Store Connect lists build {build} {n} times; --verify-only needs it listed once", 1)


def cmd_kept_stale(home, app, highest):
    """The kept --no-upload folders of this app whose build is at or below
    App Store Connect's highest: they can never be uploaded. A folder with no
    readable ship.json is left alone."""
    top = version_tuple(highest)
    for d in sorted(Path(home).iterdir()):
        if not d.is_dir() or d.name.startswith("run-"):
            continue
        try:
            data = json.loads((d / MANIFEST).read_text())
        except (OSError, ValueError):
            continue
        if not isinstance(data, dict):
            continue
        build = data.get("build")
        if data.get("app") != app or not isinstance(build, str) or not re.fullmatch(r"\d+(\.\d+)*", build):
            continue
        if version_tuple(build) <= top:
            print(d)


def cmd_asc_version_state(version, platform):
    """The state asc.py versions lists for this exact version and platform,
    or NONE when it lists none. Two rows for one version is an error."""
    lines = sys.stdin.read().splitlines()
    if not lines or lines[0].split()[:3] != ["VERSION", "PLATFORM", "STATE"]:
        raise Fail("asc.py versions printed something other than its table", 1)
    states = [p[2] for p in (l.split() for l in lines[1:]) if len(p) >= 3 and p[0] == version and p[1] == platform]
    if len(states) > 1:
        raise Fail(f"App Store Connect lists {platform} version {version} {len(states)} times", 1)
    print(states[0] if states else "NONE")


# --- the Ship Card (the release PR's description) ------------------------------
# The prepare stage sets only text Joe approved: the two sections of the
# merged release PR's Ship Card, taken exactly as written. docs/ship.md
# describes the format; anything that does not fit it stops the stage before
# any write, with one line saying why. Nothing is ever trimmed or reworded,
# beyond dropping the blank lines around a section and reading Windows line
# endings (which GitHub keeps for text typed in the browser) as plain ones.

CARD_SECTIONS = (("whats-new", "What's New (App Store)"), ("what-to-test", "What to Test (TestFlight)"))
WHATS_NEW_MAX = 4000  # App Store Connect Help, "App information": What's New is "Limited to 4000 characters"
HEADING = re.compile(r"^ {0,3}(#{1,6})(?:[ \t]+(.*?))?[ \t]*$")
FENCE = re.compile(r"^ {0,3}(```|~~~)")
RULE = re.compile(r"^ {0,3}(=+|-{3,}|\*{3,}|_{3,})[ \t]*$")
PLACEHOLDER = re.compile(r"\b(?:TBD|TODO|FIXME|XXX)\b|lorem ipsum", re.I)
# Markdown and HTML GitHub renders but App Store Connect would show as typed,
# or hide from Joe: what he approved would not be what testers and customers
# see. Checked line by line, first match wins; each names what it found. Plain
# store text passes: "-", "•" and numbered lists, "&" alone, a lone "*" or
# "_" (5 * 3, snake_case, a footnote star), "<3", "a < b", emoji, URLs.
MARKUP = (
    (re.compile(r"<!--"), "an HTML comment (<!--, hidden on GitHub, sent as typed)"),
    (re.compile(r"<[A-Za-z/!]"), "HTML (< followed by a letter, / or !)"),
    (re.compile(r"&(?:[A-Za-z][A-Za-z0-9]*|#[0-9]+|#[xX][0-9A-Fa-f]+);"), "an HTML entity (&name; or &#123;)"),
    (re.compile(r"^[ \t]*(?:[-*+]|[0-9]+[.)])[ \t]+\[[ xX]\]"), "a task-list box ([ ] or [x])"),
    (re.compile(r"^[ \t]*>"), "a block quote (a line starting with >)"),
    (re.compile(r"^[ \t]*\|"), "a table row (a line starting with |)"),
    (re.compile(r"^[ \t]*\|?[ \t]*:?-+:?[ \t]*(?:\|[ \t]*:?-+:?[ \t]*)+\|?[ \t]*$"), "a table separator (---|---)"),
    (re.compile(r"\*\*"), "bold Markdown (**)"),
    (re.compile(r"__"), "Markdown emphasis (__)"),
    (re.compile(r"~~"), "strikethrough Markdown (~~)"),
    (re.compile(r"`"), "code Markdown (`)"),
    (re.compile(r"\]\("), "a Markdown link (](...)"),
    (re.compile(r"\\[!-/:-@\[-`{-~]"), "a Markdown backslash escape (\\ before punctuation)"),
)
# *text* and _text_ (CommonMark: an opening mark followed by a non-space, a
# closing one after a non-space; "_" never inside a word). It may run over
# several lines of one paragraph, so it is matched on the whole section.
_PARA = r"(?:[^{m}\n]|\n(?![ \t]*\n))"
EMPHASIS = (
    (re.compile(r"\*(?=[^\s*])" + _PARA.format(m=r"*") + r"*?(?<=[^\s*])\*"), "Markdown emphasis (*text*)"),
    (re.compile(r"(?<!\w)_(?=[^\s_])" + _PARA.format(m="_") + r"*?(?<=[^\s_])_(?!\w)"), "Markdown emphasis (_text_)"),
)


def markup_in(part, first_line):
    """(line number, what) of the first markup in a section's lines, or None.
    first_line is the description's line number of part[0]."""
    hits = []
    for n, line in enumerate(part):
        for i, (pattern, what) in enumerate(MARKUP):
            if pattern.search(line):
                hits.append((first_line + n, i, what))
                break
    text = "\n".join(part)
    for i, (pattern, what) in enumerate(EMPHASIS):
        m = pattern.search(text)
        if m:
            hits.append((first_line + text.count("\n", 0, m.start()), len(MARKUP) + i, what))
    return min(hits)[::2] if hits else None


def card_sections(body):
    """{key: text} for the Ship Card sections, checked strictly."""
    lines = body.replace("\r\n", "\n").split("\n")
    heads, in_fence = [], False  # (line index, level, text)
    for i, line in enumerate(lines):
        if FENCE.match(line):
            in_fence = not in_fence
            continue
        m = None if in_fence else HEADING.match(line)
        if m:
            text = re.sub(r"[ \t]+#+$", "", m.group(2) or "").strip()
            heads.append((i, len(m.group(1)), text))
    found = {}
    for key, title in CARD_SECTIONS:
        at = [h for h in heads if h[2] == title]
        if not at:
            raise Fail(f"the Ship Card has no \"{title}\" heading", 1)
        if len(at) > 1:
            raise Fail(f"the Ship Card has {len(at)} \"{title}\" headings; it needs exactly one", 1)
        start, level, _ = at[0]
        after = [h for h in heads if h[0] > start]
        # A deeper heading inside a section is refused (the text would stop
        # short of what Joe read), unless it is the other card section.
        titles = [t for _, t in CARD_SECTIONS]
        if after and after[0][1] > level and after[0][2] not in titles:
            raise Fail(f"\"{title}\" has a sub-heading in it (\"{after[0][2]}\"); the section must be plain text", 1)
        end = after[0][0] if after else len(lines)
        part = lines[start + 1:end]
        for line in part:
            if FENCE.match(line):
                raise Fail(f"\"{title}\" has a code block in it; the section must be plain text", 1)
            if RULE.match(line):
                raise Fail(f"\"{title}\" has a horizontal rule or underline heading in it; the section must be plain text", 1)
        text = "\n".join(part).strip()
        if not text:
            raise Fail(f"the Ship Card's \"{title}\" section is empty", 1)
        m = PLACEHOLDER.search(text)
        if m:
            raise Fail(f"the Ship Card's \"{title}\" still has a placeholder ({m.group(0)})", 1)
        hit = markup_in(part, start + 2)
        if hit:
            raise Fail(f"the Ship Card's \"{title}\" has {hit[1]} on line {hit[0]} of the description; "
                       "write it as the plain text Apple will show", 1)
        found[key] = text
    if len(found["whats-new"]) > WHATS_NEW_MAX:
        raise Fail(f"the Ship Card's What's New is {len(found['whats-new'])} characters; App Store Connect "
                   f"allows {WHATS_NEW_MAX}", 1)
    return found


def cmd_card(pr_json, sha, outdir):
    """Reads `gh pr view --json number,body,mergeCommit` output, checks the PR
    is the one merged as sha, and writes whats-new.txt and what-to-test.txt
    (UTF-8, exactly the section text, no newline added) into outdir."""
    try:
        pr = json.loads(Path(pr_json).read_text(encoding="utf-8"))
    except (OSError, ValueError) as e:
        raise Fail(f"cannot read the release PR from gh ({e})", 1)
    if not isinstance(pr, dict) or not isinstance(pr.get("body"), str):
        raise Fail("gh gave no description for the release PR", 1)
    oid = (pr.get("mergeCommit") or {}).get("oid")
    if oid != sha:
        raise Fail(f"release PR #{pr.get('number')} was merged as {str(oid)[:7]}, not HEAD {sha[:7]}", 1)
    for key, text in card_sections(pr["body"]).items():
        (Path(outdir) / f"{key}.txt").write_bytes(text.encode("utf-8"))
    print(f"CARD_PR={q(str(pr.get('number')))}")


# The card must be the text Joe merged. GitHub keeps a pull request's
# description edits: on the GraphQL PullRequest object (the Comment
# interface), lastEditedAt ("the moment the editor made the last edit") and
# userContentEdits (each with editedAt). ship.sh reads them, after the body,
# with EDITS_QUERY; an edit at or after mergedAt stops preflight unless Joe
# accepted it (--accept-card-edit). History that cannot be read stops it too.
EDITS_QUERY = ("query($owner: String!, $name: String!, $number: Int!) { repository(owner: $owner, name: $name) "
               "{ pullRequest(number: $number) { number mergedAt lastEditedAt "
               "userContentEdits(first: 100) { totalCount nodes { editedAt } } } } }")


def _when(text):
    return datetime.datetime.fromisoformat(text.replace("Z", "+00:00"))


def cmd_card_edits(edits_json, accept):
    """Reads gh api graphql's answer to EDITS_QUERY. Prints CARD_EDITED_AT and
    CARD_MERGED_AT (empty edit time when the card was not edited after the
    merge); stops when it was, unless accept is "yes"."""
    try:
        doc = json.loads(Path(edits_json).read_text(encoding="utf-8"))
        if doc.get("errors"):
            raise ValueError(doc["errors"][0].get("message", "GraphQL errors"))
        pr = doc["data"]["repository"]["pullRequest"]
        merged = pr["mergedAt"]
        edits = pr["userContentEdits"]
        nodes, total = edits["nodes"], edits["totalCount"]
        if not isinstance(nodes, list) or not isinstance(total, int) or total > len(nodes):
            raise ValueError(f"{total} edits listed, {len(nodes) if isinstance(nodes, list) else 'none'} read")
        times = [t for t in [pr["lastEditedAt"]] + [n["editedAt"] for n in nodes] if t is not None]
        merged_at = _when(merged)
        latest = max(times, key=_when) if times else None
        after = latest is not None and _when(latest) >= merged_at
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as e:
        raise Fail(f"cannot read the release PR's edit history from GitHub ({e}); not using a card that may have "
                   "been edited after the merge", 1)
    if after and accept != "yes":
        raise Fail(f"the Ship Card was edited after the merge (last edit {latest}, merged {merged}); check the "
                   "description is still what Joe approved, then run again with --accept-card-edit", 1)
    print(f"CARD_EDITED_AT={q(latest if after else '')}")
    print(f"CARD_MERGED_AT={q(merged)}")


# --- upload ------------------------------------------------------------------

def asc_module():
    """The toolkit's own bin/asc.py, loaded as a module (never SHIP_ASC's)."""
    spec = importlib.util.spec_from_file_location("asc", TOOLKIT / "bin" / "asc.py")
    asc = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(asc)
    return asc


def cmd_editable(state):
    """yes when asc.py's EDITABLE_STATES (the one list) holds state, else no."""
    print("yes" if state in asc_module().EDITABLE_STATES else "no")


def credentials():
    asc = asc_module()
    try:
        return asc.load_credentials(os.environ)
    except asc.Fail as e:
        raise Fail(str(e), 1)


def signing_config_path():
    """The signing key's config file, or None when there is none."""
    path = os.path.expanduser(os.environ.get("ASC_SIGNING_CONFIG") or "~/.config/asc/signing.json")
    return path if os.path.exists(path) else None


def signing_credentials():
    """The key the export signs in with. Cloud-managed distribution signing
    needs an Admin key, so a second key may be kept for it alone in
    ASC_SIGNING_CONFIG (default ~/.config/asc/signing.json, same shape as
    config.json). Without that file the everyday key is used."""
    path = signing_config_path()
    if path is None:
        return credentials()
    asc = asc_module()
    try:
        return asc.load_credentials({"ASC_CONFIG": path})
    except asc.Fail as e:
        raise Fail(str(e), 1)


def secrets_of(creds):
    values = [creds["key_id"], creds["issuer_id"], creds["key_path"], os.path.basename(creds["key_path"])]
    try:
        for line in Path(creds["key_path"]).read_text().splitlines():
            if line.strip() and "-----" not in line:
                values.append(line.strip())
    except (OSError, UnicodeDecodeError):
        pass
    return sorted({v for v in values if len(v) >= 4}, key=len, reverse=True)


def scrub(text, secrets):
    for s in secrets:
        text = text.replace(s, "[redacted]")
    return text


def cmd_scrub_file(path):
    """A file's text with the everyday key's values replaced by [redacted]
    (asc.py's error output, shown in full on a failed prepare write). If the
    key cannot be loaded to scrub with, the text is withheld."""
    try:
        text = Path(path).read_text(encoding="utf-8", errors="replace")
    except OSError as e:
        raise Fail(f"cannot read {path} ({e})", 1)
    try:
        secrets = secrets_of(credentials())
    except Fail:
        print("(output withheld: the App Store Connect key could not be loaded to scrub it)")
        return
    sys.stdout.write(scrub(text, secrets))


def cmd_creds_check():
    credentials()
    r = subprocess.run(["xcrun", "--find", "altool"], capture_output=True, text=True)
    if r.returncode != 0:
        raise Fail("xcrun cannot find altool (Xcode's command-line tools)", 1)


def cmd_upload(ipa):
    creds = credentials()
    secrets = secrets_of(creds)
    argv = ["xcrun", "altool", "--upload-package", ipa,
            "--api-key", creds["key_id"], "--api-issuer", creds["issuer_id"],
            "--p8-file-path", creds["key_path"], "--output-format", "json"]
    try:
        r = subprocess.run(argv, capture_output=True, text=True)
    except OSError as e:
        raise Fail(scrub(f"could not run xcrun altool: {e}", secrets), 1)
    for line in scrub((r.stdout or "") + (r.stderr or ""), secrets).splitlines():
        if line.strip():
            print("    " + line)
    return 0 if r.returncode == 0 else 1


def cmd_export(archive, options, out):
    """xcodebuild -exportArchive, signed in with the App Store Connect key when
    one is configured (so the export does not depend on the Xcode account's
    sign-in on this Mac), else with the Xcode account. Output is scrubbed."""
    argv = ["xcodebuild", "-exportArchive", "-archivePath", archive,
            "-exportOptionsPlist", options, "-exportPath", out, "-allowProvisioningUpdates"]
    return _signed_xcodebuild(argv, "export", out)


def cmd_archive(kind, container, scheme, archive, derived):
    """xcodebuild archive of a native Xcode project (the Xcode backend), for
    any iOS device, Release, with the archive and DerivedData where ship.sh
    says (its scratch folder: nothing in the repo, nothing in Xcode's own
    Archives folder). Signs in as the export does: the App Store Connect key
    when one is configured, else (or when Apple refuses the key) the Xcode
    account. The key's values stay in this process; the output is scrubbed."""
    if kind not in ("project", "workspace"):
        raise Fail("archive: the first argument must be project or workspace")
    argv = ["xcodebuild", "archive", f"-{kind}", container, "-scheme", scheme, "-configuration", "Release",
            "-destination", "generic/platform=iOS", "-archivePath", archive, "-derivedDataPath", derived,
            "-allowProvisioningUpdates"]
    return _signed_xcodebuild(argv, "archive", archive)


# What xcodebuild prints when signing in or signing failed, as opposed to a
# build failure (a compile error, a failing script phase): only these send an
# archive that failed with the App Store Connect key on to the Xcode account.
# From xcodebuild's own wording: cloud-managed signing refused for the key
# ("Cloud signing permission error"), no certificate or profile it may use,
# no account in Xcode, a target with no team, and the key itself refused
# (an authentication failure, HTTP 401 or 403). Matched case-insensitively,
# only on lines that say "error" (so a source line Swift quotes under a
# compile error cannot pass for one).
SIGNING_FAILURE_PATTERNS = (
    r"cloud signing permission",
    r"no signing certificate",
    r"no profiles? for",
    r"requires a provisioning profile",
    r"provisioning profile .*(?:doesn't|does not|isn't|is not|has expired)",
    r"no accounts:",
    r"no account for team",
    r"signing for .* requires a development team",
    r"failed to authenticate",
    r"authentication (?:failed|failure|error|credentials|key)",
    r"\bunauthori[sz]ed\b",
    r"\bforbidden\b",
    r"(?:status|code|http)[ :=]*40[13]\b",
)
SIGNING_FAILURE = re.compile("|".join(SIGNING_FAILURE_PATTERNS), re.I)
# How many of a failed run's "error:" lines are repeated at the end of its
# output (where ship.sh's last lines of the log will show them).
ERROR_LINES_SHOWN = 20


def _signed_xcodebuild(base, label, out):
    """Runs base (an xcodebuild command with -allowProvisioningUpdates)
    signed in with the App Store Connect key, then, if that fails, again
    with the Xcode account after deleting out. The archive is tried again
    only when the key attempt failed at signing (SIGNING_FAILURE_PATTERNS):
    a compile error fails once, with its error lines. The export (cheap, and
    its failures are almost always sign-in) is tried again on any failure.
    label names the step in the printed lines ("export", "archive")."""
    secrets = []
    try:
        creds = signing_credentials()
    except Fail as e:
        # Only "no key configured at all" falls back to the Xcode account. A
        # key that is configured but cannot be loaded (a broken signing.json,
        # a missing key file) stops the step with that reason.
        if signing_config_path() is not None or not str(e).startswith("No credentials"):
            raise Fail(f"the {label}'s App Store Connect key could not be loaded: {e}", 1)
        creds = None
        print(f"    {label}: no App Store Connect key configured; using the Xcode account")
    argv = list(base)
    if creds:
        secrets = secrets_of(creds)
        argv = base + ["-authenticationKeyPath", creds["key_path"],
                       "-authenticationKeyID", creds["key_id"],
                       "-authenticationKeyIssuerID", creds["issuer_id"]]
        print(f"    {label}: signing in with the App Store Connect key")
    code, key_run = _run_xcodebuild(argv, secrets)
    if code == 0:
        return 0
    if not creds:
        _show_errors(label, key_run)
        return code
    if label == "archive" and not _signing_failed(key_run["text"]):
        print(f"    {label}: failed with the App Store Connect key, and not at signing; "
              "not trying the Xcode account")
        _show_errors(label, key_run)
        return code
    # A key without cloud-signing access (anything below Admin) is refused
    # here; the Xcode account may still be able to sign.
    print(f"    {label}: the key could not sign; trying the Xcode account")
    shutil.rmtree(out, ignore_errors=True)
    code, account_run = _run_xcodebuild(base, secrets)
    if code != 0:
        _show_errors(label, account_run)
        # Last, so it is in the lines ship.sh shows on failure.
        print(f"    {label}: both sign-ins failed; the key attempt said: " + key_run["last"])
    return code


def _signing_failed(text):
    return any(SIGNING_FAILURE.search(line) for line in text.splitlines() if "error" in line.lower())


def _show_errors(label, run):
    """Repeats a failed run's "error:" lines (from its whole output, which
    ship.sh shows only the end of) at the end."""
    errors = list(dict.fromkeys(run["errors"]))
    if not errors:
        return
    print(f"    {label}: the error lines in xcodebuild's output ({len(errors)}):")
    for line in errors[:ERROR_LINES_SHOWN]:
        print("    | " + line)
    if len(errors) > ERROR_LINES_SHOWN:
        print(f"    | ... and {len(errors) - ERROR_LINES_SHOWN} more in the log")


def _run_xcodebuild(argv, secrets):
    """Runs xcodebuild, prints its scrubbed output, and returns (exit code,
    {"text": the scrubbed output, "errors": its "error:" lines, "last": its
    last "error:" line, else its last line})."""
    try:
        r = subprocess.run(argv, capture_output=True, text=True)
    except OSError as e:
        raise Fail(scrub(f"could not run xcodebuild: {e}", secrets), 1)
    text = scrub((r.stdout or "") + (r.stderr or ""), secrets)
    errors, last_line = [], ""
    for line in text.splitlines():
        if line.strip():
            print("    " + line)
            last_line = line.strip()
            if "error:" in line:
                errors.append(line.strip())
    return (0 if r.returncode == 0 else 1), {"text": text, "errors": errors,
                                              "last": errors[-1] if errors else last_line}


def main(argv):
    if not argv:
        raise Fail("usage: ship.py <command> [args]")
    cmd, args = argv[0], argv[1:]
    table = {
        "config": (1, lambda: cmd_config(*args)),
        "godot-source": (2, lambda: cmd_godot_source(*args)),
        "at-least": (2, lambda: cmd_at_least(*args)),
        "build-gt": (2, lambda: cmd_build_gt(*args)),
        "privacy": (2, lambda: cmd_privacy(*args)),
        "plist-false": (2, lambda: cmd_plist_false(*args)),
        "shop-on": (1, lambda: cmd_shop_on(*args)),
        "png-alpha": (1, lambda: cmd_png_alpha(*args)),
        "godot-alt-icons": (2, lambda: cmd_godot_alt_icons(*args)),
        "ipa-info": (1, lambda: cmd_ipa_info(*args)),
        "manifest-read": (1, lambda: cmd_manifest_read(*args)),
        "marker-read": (1, lambda: cmd_marker_read(*args)),
        "asc-highest": (0, cmd_asc_highest),
        "asc-state": (1, lambda: cmd_asc_state(*args)),
        "asc-listed": (1, lambda: cmd_asc_listed(*args)),
        "asc-version-state": (2, lambda: cmd_asc_version_state(*args)),
        "card": (3, lambda: cmd_card(*args)),
        "card-edits": (2, lambda: cmd_card_edits(*args)),
        "edits-query": (0, lambda: print(EDITS_QUERY)),
        "editable": (1, lambda: cmd_editable(*args)),
        "scrub-file": (1, lambda: cmd_scrub_file(*args)),
        "kept-stale": (3, lambda: cmd_kept_stale(*args)),
        "creds-check": (0, cmd_creds_check),
        "upload": (1, lambda: cmd_upload(*args)),
        "export": (3, lambda: cmd_export(*args)),
        "archive": (5, lambda: cmd_archive(*args)),
        "xcode-source": (6, lambda: cmd_xcode_source(*args)),
        "xcode-check": (5, lambda: cmd_xcode_check(*args)),
        "xcode-ipa": (3, lambda: cmd_xcode_ipa(*args)),
        "derived-data-under": (2, lambda: cmd_derived_data_under(*args)),
        "derived-data-stale": (2, lambda: cmd_derived_data_stale(*args)),
        "sha256": (1, lambda: print(sha256(args[0]))),
    }
    if cmd == "godot-patch":
        # godot-patch <root> <preset> [--plugin P]... [--option K=V]...
        if len(args) < 2:
            raise Fail("usage: ship.py godot-patch <root> <preset> [--plugin P]... [--option K=V]...")
        plugins, options, rest = [], [], args[2:]
        while rest:
            flag, val, rest = rest[0], rest[1] if len(rest) > 1 else None, rest[2:]
            if flag == "--plugin" and val:
                plugins.append(val)
            elif flag == "--option" and val:
                options.append(val)
            else:
                raise Fail(f"godot-patch: bad argument {flag}")
        return cmd_godot_patch(args[0], args[1], plugins, options) or 0
    if cmd == "archive-alt-icons":
        if len(args) < 2:
            raise Fail("usage: ship.py archive-alt-icons <archive> <icon name>...")
        return cmd_archive_alt_icons(args[0], args[1:]) or 0
    if cmd == "manifest-write":
        return cmd_manifest_write(args[0], args[1:]) or 0
    if cmd == "changed-since-release":
        if len(args) < 3:
            raise Fail("usage: ship.py changed-since-release <repo> <sha> <glob>...")
        return cmd_changed_since_release(args[0], args[1], args[2:]) or 0
    if cmd == "marker-write":
        if not args:
            raise Fail("usage: ship.py marker-write <path> key=value...")
        return cmd_marker_write(args[0], args[1:]) or 0
    if cmd not in table:
        raise Fail(f"unknown command {cmd}")
    n, fn = table[cmd]
    if len(args) != n:
        raise Fail(f"{cmd} takes {n} argument(s)")
    return fn() or 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except Fail as e:
        print(str(e), file=sys.stderr)
        sys.exit(e.code)
