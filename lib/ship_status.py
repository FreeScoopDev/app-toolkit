#!/usr/bin/env python3
"""bin/ship-status.sh: where each app's releases stand, and what looks wrong.

Usage: ship_status.py [--offline] [<repo>...]   (bin/ship-status.sh calls it)

For each app it prints one block: the live version, any version in review or
being prepared, the newest build and its state, the newest v<version> tag and
its commit, the repo's build number, and FLAG lines for what does not add up
(docs/ship.md, "ship-status"). It reads App Store Connect only through
asc.py's read commands `versions` and `builds` (READS below; anything else
is refused before it runs), reads git without changing it (no fetch, no
checkout), and reads the ship cache (~/Library/Caches/app-toolkit/ship, or
SHIP_HOME). It never writes anything.

--offline: no App Store Connect call and no network at all; tags are the
local ones. Only the git and ship-cache checks run, and the output says so.

One app's failure (no app.json, asc.py refused, a git error) prints an ERROR
line in that app's block; the other apps still print.

Repos: the arguments; else SHIP_STATUS_REPOS (paths separated by ":"); else
the file SHIP_STATUS_CONFIG (default ~/.config/app-toolkit/ship-status),
one repo path per line, "#" comments, "~" expanded, and optionally a tab and
the App Store Connect app (bundle id, Apple ID, or exact name) for an app
whose app.json has no ship section. The list lives outside the toolkit
because the toolkit is public.

A tag whose commit is not in the local clone (pushed from elsewhere, not
fetched yet) is not a FLAG: a FETCH line says to fetch first, and the checks
that need that commit are skipped. Nothing here fetches.

Exit 0: nothing flagged. 1: at least one FLAG or ERROR. 2: usage, or no repos.
3: nothing flagged, but at least one app's checks were skipped until a fetch.

For the self-test: SHIP_STATUS_ASC names the asc.py to run (default the
toolkit's bin/asc.py).
"""
import importlib.util
import json
import os
import re
import subprocess
import sys
from pathlib import Path

TOOLKIT = Path(__file__).resolve().parent.parent
# The only asc.py commands this may run. Both only read.
READS = ("versions", "builds")
LIVE_STATES = {"READY_FOR_DISTRIBUTION", "READY_FOR_SALE"}
TAG_RE = re.compile(r"v(\d+(?:\.\d+)*)")
ASC_TIMEOUT = 300
GIT_TIMEOUT = 30


def ship_module():
    """The toolkit's own lib/ship.py: the Godot preset reader, version order,
    and the credential scrubber are reused, not copied."""
    spec = importlib.util.spec_from_file_location("ship", TOOLKIT / "lib" / "ship.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


SHIP = ship_module()


class AppError(Exception):
    pass


def vt(text):
    """Version order; None for anything that is not a version number."""
    try:
        return SHIP.version_tuple(text)
    except SHIP.Fail:
        return None


# --- outside tools -------------------------------------------------------------

def secrets():
    """The App Store Connect key's values, for scrubbing; None when the key
    cannot be loaded (then asc.py's messages are withheld)."""
    try:
        return SHIP.secrets_of(SHIP.credentials())
    except Exception:
        return None


def asc(command, app):
    """One asc.py read. Anything but a read command is refused here, before
    any process starts."""
    if command not in READS:
        raise AppError(f"refused to run asc.py {command}: ship-status only reads")
    args = [command, app] + (["--limit", "50"] if command == "builds" else [])
    exe = os.environ.get("SHIP_STATUS_ASC") or str(TOOLKIT / "bin" / "asc.py")
    try:
        r = subprocess.run([sys.executable, exe] + args, capture_output=True, text=True, timeout=ASC_TIMEOUT)
    except subprocess.TimeoutExpired:
        raise AppError(f"asc.py {command} gave no answer in {ASC_TIMEOUT} s")
    except OSError as e:
        raise AppError(f"cannot run asc.py ({e.strerror})")
    if r.returncode != 0:
        last = (r.stderr.strip().splitlines() or r.stdout.strip().splitlines() or [""])[-1]
        s = secrets()
        if s is None:
            last = "(its message is withheld: the App Store Connect key could not be loaded to scrub it)"
        else:
            last = SHIP.scrub(last, s)
        raise AppError(f"asc.py {command} failed (exit {r.returncode}): {last}")
    return r.stdout


def git(repo, *args, check=True):
    try:
        r = subprocess.run(["git", "-C", str(repo), "--no-optional-locks"] + list(args),
                           capture_output=True, text=True, timeout=GIT_TIMEOUT)
    except subprocess.TimeoutExpired:
        if check:
            raise AppError(f"git {args[0]} gave no answer in {GIT_TIMEOUT} s")
        return None
    if r.returncode != 0:
        if check:
            raise AppError(f"git {args[0]} failed: {(r.stderr.strip().splitlines() or [''])[-1]}")
        return None
    return r.stdout


# --- App Store Connect tables (asc.py's output) ------------------------------------

def parse_versions(text):
    """[(version, state)] for iOS, newest first (asc.py sorts by created date)."""
    lines = text.splitlines()
    if not lines or lines[0].split()[:3] != ["VERSION", "PLATFORM", "STATE"]:
        raise AppError("asc.py versions printed something other than its table")
    rows = []
    for line in lines[1:]:
        p = line.split()
        if len(p) >= 3 and p[1] == "IOS":
            rows.append((p[0], p[2]))
    return rows


def parse_builds(text):
    """[(build, state, uploaded, commit)], newest upload first."""
    lines = text.splitlines()
    if not lines or lines[0].split()[:2] != ["BUILD", "STATE"]:
        raise AppError("asc.py builds printed something other than its table")
    rows = []
    for line in lines[1:]:
        p = line.split()
        if len(p) >= 2 and vt(p[0]) is not None:
            rows.append((p[0], p[1], p[3] if len(p) > 3 else "-", p[4] if len(p) > 4 else "-"))
    return rows


# --- the repo ------------------------------------------------------------------------

def read_config(repo):
    path = repo / ".claude" / "app.json"
    try:
        cfg = json.loads(path.read_text())
    except (OSError, ValueError) as e:
        raise AppError(f"cannot read {path} ({e.__class__.__name__})")
    if not isinstance(cfg, dict) or not isinstance(cfg.get("app"), str) or not cfg["app"]:
        raise AppError(f"{path} has no \"app\"")
    ship = cfg.get("ship")
    return cfg, ship if isinstance(ship, dict) else None


def build_source(cfg, ship):
    """(path, reader) for the file that holds the build number, or None when
    the build number does not live in the repo (no ship section: Xcode Cloud
    numbers the builds)."""
    if not ship:
        return None
    if ship.get("engine") == "xcode":
        x = ship.get("xcode") or {}
        vfile = x.get("versionFile") or cfg.get("versionSource")
        key = x.get("buildKey") or "CURRENT_PROJECT_VERSION"
        if not isinstance(vfile, str) or not vfile:
            raise AppError("app.json names no ship.xcode.versionFile")

        def read(text):
            found = []
            for line in text.splitlines():
                s = line.split("//", 1)[0].strip().rstrip(";").strip()
                m = re.fullmatch(r"([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)", s)
                if m and m.group(1) == key:
                    found.append(m.group(2).strip())
            return found[0] if len(found) == 1 and re.fullmatch(r"\d+", found[0]) else None
        return vfile, read
    if ship.get("engine") == "godot":
        preset = (ship.get("godot") or {}).get("preset") or cfg.get("scheme")

        def read(text):
            try:
                idx = SHIP.find_preset(text, preset)
            except SHIP.Fail:
                return None
            build = SHIP.value(dict(SHIP.sections(text)).get(f"preset.{idx}.options", []), "application/version")
            return build if build and re.fullmatch(r"\d+", build) else None
        return "export_presets.cfg", read
    raise AppError("app.json ship.engine is neither xcode nor godot")


def has_commit(repo, sha):
    """True when the commit is in the local clone (read only)."""
    return git(repo, "cat-file", "-e", f"{sha}^{{commit}}", check=False) is not None


def build_at(repo, source, ref):
    """The build number the file holds at ref, or None."""
    if source is None:
        return None
    path, read = source
    text = git(repo, "show", f"{ref}:{path}", check=False)
    return read(text) if text is not None else None


def version_tags(repo, offline):
    """({tag: commit}, where, ignored): v<version> tags only. Online they are
    origin's (git ls-remote, nothing written); offline, or when origin cannot
    be reached, the local ones."""
    raw, where = None, "local tags"
    if not offline:
        raw = git(repo, "ls-remote", "--tags", "origin", check=False)
        if raw is not None:
            where = "origin's tags"
        else:
            where = "local tags (origin could not be read)"
    if raw is None:
        raw = git(repo, "for-each-ref", "--format=%(objectname) %(*objectname) refs/tags/%(refname:lstrip=2)",
                  "refs/tags")
        lines = []
        for line in raw.splitlines():
            p = line.split()
            if len(p) == 3:          # an annotated tag: the commit it peels to
                lines.append(f"{p[1]}\t{p[2]}")
            elif len(p) == 2:
                lines.append(f"{p[0]}\t{p[1]}")
        raw = "\n".join(lines)
    tags, peeled, ignored = {}, {}, 0
    for line in raw.splitlines():
        sha, _, ref = line.partition("\t")
        if not ref.startswith("refs/tags/"):
            continue
        name = ref[len("refs/tags/"):]
        if name.endswith("^{}"):
            peeled[name[:-3]] = sha
            continue
        if TAG_RE.fullmatch(name):
            tags[name] = sha
        elif name.startswith("v"):
            ignored += 1
    tags.update({k: v for k, v in peeled.items() if k in tags})
    return tags, where, ignored


# --- the ship cache ------------------------------------------------------------------

def ship_home():
    return Path(os.environ.get("SHIP_HOME") or Path.home() / "Library" / "Caches" / "app-toolkit" / "ship")


def cache_checks(app, repo):
    """FLAG lines for an unfinished ship (the upload marker) and kept
    --no-upload folders of this app. Reads only."""
    flags, home = [], ship_home()
    marker = home / f"upload-{app}.json"
    if marker.is_file():
        try:
            m = json.loads(marker.read_text())
            what = f"{m.get('version', '?')} ({m.get('build', '?')}) at commit {str(m.get('commit', '?'))[:12]}"
        except (OSError, ValueError):
            what = "(unreadable)"
        flags.append(f"unfinished ship: the upload marker {marker} is left for {what}: the upload was never "
                     f"tagged. From a clean worktree at that commit: bin/ship.sh {repo} --verify-only")
    if home.is_dir():
        for d in sorted(home.iterdir()):
            if not d.is_dir() or d.name.startswith("run-"):
                continue
            try:
                data = json.loads((d / "ship.json").read_text())
            except (OSError, ValueError):
                continue
            if isinstance(data, dict) and data.get("app") == app:
                flags.append(f"kept --no-upload build {d} ({data.get('version', '?')} ({data.get('build', '?')})): "
                             "upload it with --upload-only, or delete the folder")
    return flags


# --- one app ---------------------------------------------------------------------------

def app_block(entry, offline):
    """Prints one app's block; returns (FLAG and ERROR lines, FETCH lines)."""
    repo_arg, asc_app = entry
    repo = Path(repo_arg).expanduser()
    out, flags, errors, fetch = [], [], [], []
    try:
        cfg, ship = read_config(repo)
    except AppError as e:
        print(f"== {repo} ==")
        print(f"  ERROR: {e}")
        return 1, 0
    app = cfg["app"]
    print(f"== {app} ({repo}) ==")
    try:
        git(repo, "rev-parse", "--git-dir")
    except AppError as e:
        print(f"  ERROR: not a git repository ({e})")
        cached = cache_checks(app, repo)
        for f in cached:
            print(f"  FLAG: {f}")
        return 1 + len(cached), 0
    asc_app = asc_app or (ship or {}).get("bundleId") or app
    engine = (ship or {}).get("engine")
    out.append("  release path: " + (f"ship.sh ({engine})" if ship else
                                      "Xcode Cloud Release Flow (no ship section in app.json)"))

    # App Store Connect.
    versions = builds = None
    if offline:
        out.append("  App Store Connect: not read (--offline)")
    else:
        try:
            versions = parse_versions(asc("versions", asc_app))
            builds = parse_builds(asc("builds", asc_app))
        except AppError as e:
            errors.append(str(e))
    live, inflight = None, []
    if versions is not None:
        for v, state in versions:
            if state in LIVE_STATES:
                live = (v, state)
                break
            inflight.append((v, state))
        out.append(f"  live: {live[0]} ({live[1]})" if live else "  live: none")
        out.append("  in review or being prepared: " + (", ".join(f"{v} ({s})" for v, s in inflight) or "none"))
    highest = None
    if builds is not None:
        if builds:
            b = builds[0]
            out.append(f"  newest build: {b[0]} {b[1]} (uploaded {b[2]}"
                       + (f", commit {b[3][:12]})" if b[3] != "-" else ")"))
            highest = max((r[0] for r in builds), key=vt)
            out.append(f"  highest build: {highest}")
        else:
            out.append("  newest build: none")

    # Tags.
    source = None
    try:
        source = build_source(cfg, ship)
        tags, where, ignored = version_tags(repo, offline)
    except AppError as e:
        errors.append(str(e))
        tags, where, ignored = {}, "tags", 0
    newest = max(tags, key=lambda t: vt(t[1:])) if tags else None
    if newest:
        sha = tags[newest]
        out.append(f"  newest tag: {newest} on {sha[:12]} ({where})"
                   + (f"; {ignored} other v* tag(s) not shaped v<version> ignored" if ignored else ""))
    else:
        out.append(f"  newest tag: none ({where})")

    # Two tags for one version (v3.4 and v3.4.0 are the same number): one of
    # them is a mistake, and every check below would accept either.
    same = {}
    for t in tags:
        same.setdefault(vt(t[1:]), []).append(t)
    for group in sorted((sorted(g) for g in same.values() if len(g) > 1), key=lambda g: vt(g[0][1:])):
        commits = {tags[t] for t in group}
        names = " and ".join(group) if len(group) == 2 else f"{', '.join(group[:-1])}, and {group[-1]}"
        flags.append(f"tags {names} name the same version ({where}), "
                     + ("on the same commit" if len(commits) == 1 else
                        "on different commits" if len(commits) == len(group) else "not all on one commit")
                     + ": one version, one tag; delete the one that was not meant")

    # Tags come from origin, but a tag's build number is read from the local
    # clone: a tag pushed from elsewhere and not fetched yet would raise false
    # FLAGs. Such tags skip every check that needs their commit.
    missing = sorted((t for t in tags if not has_commit(repo, tags[t])), key=lambda t: vt(t[1:]))
    if missing:
        fetch.append(f"{', '.join(missing)} {'is' if len(missing) == 1 else 'are'} on "
                     f"{'a commit' if len(missing) == 1 else 'commits'} this clone does not have: fetch first "
                     f"(git -C {repo} fetch origin --tags) and run ship-status again. Skipped until then: "
                     "\"build newer than any tag\" and the repo build number checks")

    def tag_build(tag):
        """The build a tag shipped: the repo's build number at its commit,
        and the build App Store Connect ties to its commit (Xcode Cloud
        builds), whichever is higher; None when neither is known."""
        sha = tags[tag]
        known = [b for b in [build_at(repo, source, sha)] if b]
        known += [r[0] for r in (builds or [])
                  if len(r[3]) >= 7 and (sha.startswith(r[3]) or r[3].startswith(sha))]
        return max(known, key=vt) if known else None

    if versions is not None:
        # Compared as version numbers, not text: App Store Connect drops a
        # trailing .0 (it lists 3.4 for the version tagged v3.4.0).
        listed = {vt(v) for v, _ in versions} - {None}
        tagged_versions = {vt(t[1:]) for t in tags}
        if live and vt(live[0]) not in tagged_versions:
            flags.append(f"live version {live[0]} has no tag v{live[0]} ({where})")
        for t in sorted(tags, key=lambda t: vt(t[1:])):
            if vt(t[1:]) not in listed:
                flags.append(f"tag {t} names a version App Store Connect does not list (normal only between "
                             "an upload and --prepare's create-version; otherwise a wrong tag)")
    if builds and not missing:
        if not tags:
            flags.append(f"build {highest} is newer than any tag: the repo has no v<version> tag at all")
        else:
            shipped = [b for b in (tag_build(t) for t in tags) if b]
            top = max(shipped, key=vt) if shipped else None
            if top is None:
                flags.append(f"build {highest}: no tag can be tied to a build (no build number in the repo at "
                             "any tag's commit, and no build listed with a tag's commit)")
            elif vt(highest) > vt(top):
                flags.append(f"build {highest} is newer than any tag (the newest tagged build is {top}): "
                             "an upload was never tagged")

    # The repo's build number.
    if source is None:
        out.append("  repo build number: not kept in the repo (Xcode Cloud numbers the builds)")
    elif missing:
        out.append("  repo build number: not checked (this clone is behind origin's tags; see FETCH)")
    else:
        ref = "origin/main" if git(repo, "rev-parse", "--verify", "--quiet", "origin/main^{commit}",
                                   check=False) else "HEAD"
        sha = (git(repo, "rev-parse", ref, check=False) or "").strip()
        rb = build_at(repo, source, ref)
        if rb is None:
            errors.append(f"cannot read the build number from {source[0]} at {ref}")
        else:
            out.append(f"  repo build number: {rb} ({ref} {sha[:12]}, as last fetched)")
            if highest is not None:
                tagged = newest and build_at(repo, source, tags[newest]) == rb
                if vt(rb) < vt(highest):
                    flags.append(f"the repo's build number {rb} is below App Store Connect's highest {highest}: "
                                 f"the next release PR's bump must take it above {highest} "
                                 "(after an Xcode Cloud fallback build, bump_build.sh <that build + 1>)")
                elif vt(rb) == vt(highest) and not tagged:
                    flags.append(f"the repo's build number {rb} is not above App Store Connect's highest "
                                 f"{highest}, and no tag shipped it: the next release PR must bump it")
                elif vt(rb) == vt(highest):
                    out.append(f"  note: build {rb} is the one {newest} shipped; the next release PR bumps it")
            elif offline:
                out.append("  repo build number against App Store Connect: not checked (--offline)")

    flags += cache_checks(app, repo)
    for line in out:
        print(line)
    for e in errors:
        print(f"  ERROR: {e}")
    for f in flags:
        print(f"  FLAG: {f}")
    for f in fetch:
        print(f"  FETCH: {f}")
    if live:
        print(f"  CHECK: the Notion Releases row for {app} {live[0]} should be Published "
              "(a script cannot read Notion)")
    elif offline:
        print("  CHECK: live version not read (--offline); the Notion Releases rows are not checked here either")
    return len(flags) + len(errors), len(fetch)


# --- main ------------------------------------------------------------------------------

def repo_list(args):
    if args:
        return [(a, None) for a in args], "arguments"
    env = os.environ.get("SHIP_STATUS_REPOS", "")
    if env.strip():
        return [(p, None) for p in env.split(":") if p.strip()], "SHIP_STATUS_REPOS"
    path = Path(os.environ.get("SHIP_STATUS_CONFIG") or Path.home() / ".config" / "app-toolkit" / "ship-status")
    entries = []
    try:
        for line in path.read_text().splitlines():
            line = line.rstrip("\n")
            if not line.strip() or line.lstrip().startswith("#"):
                continue
            repo, _, app = line.partition("\t")
            entries.append((repo.strip(), app.strip() or None))
    except OSError:
        return [], str(path)
    return entries, str(path)


def main(argv):
    offline = False
    rest = []
    for a in argv:
        if a == "--offline":
            offline = True
        elif a in ("-h", "--help"):
            print(__doc__.split("\n\n")[1])
            return 0
        elif a.startswith("-"):
            print(f"ship-status: unknown option {a}", file=sys.stderr)
            return 2
        else:
            rest.append(a)
    entries, source = repo_list(rest)
    if not entries:
        print(f"ship-status: no repos: pass repo paths, set SHIP_STATUS_REPOS, or list them in {source} "
              "(docs/ship.md, \"ship-status\")", file=sys.stderr)
        return 2
    if offline:
        print("ship-status: OFFLINE: git and ship-cache checks only; App Store Connect not read; tags are the "
              "local ones")
    else:
        print("ship-status: App Store Connect read with asc.py versions and builds (read only); tags from origin")
    problems = stale = 0
    for entry in entries:
        print()
        try:
            p, f = app_block(entry, offline)
            problems += p
            stale += f
        except Exception as e:  # one app's surprise must not stop the others
            print(f"  ERROR: {e.__class__.__name__}: {e}")
            problems += 1
    print()
    note = f"; {stale} app(s) need a fetch before every check can run (FETCH)" if stale else ""
    print((f"ship-status: {problems} flag(s) or error(s)" if problems else "ship-status: nothing flagged") + note)
    return 1 if problems else (3 if stale else 0)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
