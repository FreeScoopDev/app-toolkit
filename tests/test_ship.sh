#!/usr/bin/env bash
#
# bin/ship.sh on Linux, with every outside tool faked: godot, xcodebuild,
# xcrun (altool), gh and asc.py. Run by tests/selftest.sh; runs alone too.
# Each guard has a case that breaks it and must stop the run before the
# upload, and the happy paths must upload exactly the file that was built.
# No real Godot, Xcode, App Store Connect or credentials are ever touched:
# HOME and the ASC_* variables point into a temp folder.
#
# On macOS bin/ship.sh runs under /bin/bash (3.2, the one Joe's Mac runs it
# with), whatever bash is first on PATH; CI's Linux bash 5 does not have 3.2's
# empty-array abort, so the DONE-flag case below covers that path on any bash.
set -euo pipefail
K="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SHIP_BASH=bash
if [ "$(uname)" = Darwin ] && [ -x /bin/bash ]; then SHIP_BASH=/bin/bash; fi
T="$(mktemp -d)"
cleanup_t() { [ -n "${LIVE_PID:-}" ] && kill "$LIVE_PID" 2>/dev/null; rm -rf -- "${T:?}"; }
trap cleanup_t EXIT
export GIT_AUTHOR_NAME=selftest GIT_AUTHOR_EMAIL=selftest@example.com
export GIT_COMMITTER_NAME=selftest GIT_COMMITTER_EMAIL=selftest@example.com
FAILS=0
ok()  { echo "ok    $1"; }
bad() { echo "FAIL  $1"; FAILS=$((FAILS + 1)); }

FB="$T/fakebin"; mkdir -p "$FB" "$T/fakehome"
export FAKE_LOG="$T/calls.log" FAKE_UPLOADS="$T/uploads.log" FAKE_ASC_BUILDS="$T/asc-builds.txt"
: >"$FAKE_LOG"; : >"$FAKE_UPLOADS"; : >"$FAKE_ASC_BUILDS"

# Fake credentials, outside any git repo. None of these may ever be printed.
mkdir -p "$T/keys"
export ASC_KEY_ID="FAKEKEYID9876" ASC_ISSUER_ID="fake-issuer-5a1e-4c0d-9f3b-77aa"
export ASC_KEY_PATH="$T/keys/AuthKey_FAKEKEYID9876.p8" ASC_CONFIG="$T/keys/no-config.json"
printf -- '-----BEGIN PRIVATE KEY-----\nFAKEKEYBODYzXq81pL0wQ\n-----END PRIVATE KEY-----\n' >"$ASC_KEY_PATH"

# --- fakes -------------------------------------------------------------------------
# godot: --import does nothing; --export-release writes the Xcode project a
# real export would, from the copy's project.godot and export_presets.cfg.
# GameKit is linked only when the gamecenter editor plugin is enabled, and the
# purchase plugin only when the preset enables it, as with the real engine.
# FAKE_GODOT_BREAK names one thing to get wrong.
cat >"$FB/godot" <<'EOF'
#!/usr/bin/env python3
import os, plistlib, re, struct, sys, zlib
open(os.environ["FAKE_LOG"], "a").write("godot " + " ".join(sys.argv[1:]) + "\n")
args = sys.argv[1:]
brk = os.environ.get("FAKE_GODOT_BREAK", "")
if "--import" in args:
    sys.exit(0)
if "--export-release" not in args:
    sys.exit("fake godot: unexpected " + " ".join(args))
# What the export was given: every file in the build copy, .git aside.
seen = sorted(os.path.relpath(os.path.join(d, f)) for d, ds, fs in os.walk(".") if ".git" not in d.split(os.sep) for f in fs)
open(os.environ["FAKE_LOG"], "a").write("godot-input " + " ".join(seen) + "\n")
if brk == "export-fail":
    sys.exit("ERROR: export failed")
target = args[args.index("--export-release") + 2]
out, name = os.path.dirname(target), os.path.basename(target)[:-4]
project = open("project.godot").read()
presets = open("export_presets.cfg").read()
version = re.search(r'^config/version="(.*)"$', project, re.M).group(1)
build = re.search(r'^application/version="(.*)"$', presets, re.M).group(1)
min_ios = re.search(r'^application/min_ios_version="(.*)"$', presets, re.M).group(1)
gc = "res://addons/gamecenter/plugin.cfg" in project
iap = re.search(r"^plugins/IOSInAppPurchase=true$", presets, re.M) is not None
os.makedirs(f"{out}/{'Other' if brk == 'no-xcodeproj' else name}.xcodeproj")
os.makedirs(f"{out}/{name}/Images.xcassets/AppIcon.appiconset")
pbx = [f"MARKETING_VERSION = {'9.9.9' if brk == 'marketing' else version};",
       f"CURRENT_PROJECT_VERSION = {'999' if brk == 'build' else build};"]
if gc and brk != "gamekit":
    pbx += ["GameKit.framework", "libgamecenter.ios.xcframework"]
if (iap or brk == "iap-in-project") and brk != "storekit":
    pbx += ["StoreKit.framework", "ios-in-app-purchase.xcframework"]
if brk == "deploy-low":
    pbx += ["IPHONEOS_DEPLOYMENT_TARGET = 14.0;", f"IPHONEOS_DEPLOYMENT_TARGET = {min_ios};"]
elif brk != "deploy-missing":
    pbx += [f"IPHONEOS_DEPLOYMENT_TARGET = {min_ios};"] * 2
open(f"{out}/{'Other' if brk == 'no-xcodeproj' else name}.xcodeproj/project.pbxproj", "w").write("\n".join(pbx) + "\n")
info = {"CFBundleIdentifier": "x", "ITSAppUsesNonExemptEncryption": brk == "encryption"}
if brk != "encryption-missing":
    plistlib.dump(info, open(f"{out}/{name}/{name}-Info.plist", "wb"))
reasons = {"NSPrivacyAccessedAPICategoryFileTimestamp": ["C617.1"],
           "NSPrivacyAccessedAPICategorySystemBootTime": ["35F9.1"],
           "NSPrivacyAccessedAPICategoryDiskSpace": ["E174.1"]}
if brk == "privacy-reason":
    del reasons["NSPrivacyAccessedAPICategoryDiskSpace"]
priv = {"NSPrivacyTracking": brk == "privacy-tracking",
        "NSPrivacyCollectedDataTypes": [{"NSPrivacyCollectedDataType": "x"}] if brk == "privacy-collected" else [],
        "NSPrivacyAccessedAPITypes": [{"NSPrivacyAccessedAPIType": k, "NSPrivacyAccessedAPITypeReasons": v}
                                      for k, v in reasons.items()]}
if brk != "privacy-missing":
    plistlib.dump(priv, open(f"{out}/PrivacyInfo.xcprivacy", "wb"))
def png(color_type):
    ch = {2: 3, 6: 4}[color_type]
    raw = b"".join(b"\0" + b"\x80" * (1024 * ch) for _ in range(1024))
    def chunk(k, d):
        return struct.pack(">I", len(d)) + k + d + struct.pack(">I", zlib.crc32(k + d) & 0xffffffff)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 1024, 1024, 8, color_type, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))
if brk != "icon-missing":
    open(f"{out}/{name}/Images.xcassets/AppIcon.appiconset/Icon-1024.png", "wb").write(
        png(6 if brk == "icon-alpha" else 2))
pck = b"GDPC" + b"\0" * 64 + b"res://game/main.gd\0res://art/map.png\0"
if brk == "pack-gut":
    pck += b"res://addons/gut/GutScene.tscn\0"
if brk == "pack-test":
    pck += b"res://tests/unit/canvas.gd\0"
if brk != "pck-missing":
    open(f"{out}/{name}.pck", "wb").write(pck)
EOF

# xcodebuild: archive records the exported project's version and build;
# -exportArchive writes an .ipa whose Info.plist carries them.
cat >"$FB/xcodebuild" <<'EOF'
#!/usr/bin/env python3
import json, os, plistlib, re, sys, zipfile
a = sys.argv[1:]
open(os.environ["FAKE_LOG"], "a").write("xcodebuild " + " ".join(a) + "\n")
def opt(name):
    return a[a.index(name) + 1]
brk = os.environ.get("FAKE_XCB_BREAK", "")
if a and a[0] == "archive":
    if brk == "archive-fail":
        # A compile error: its error line, then the source line Swift quotes
        # (which reads like a signing failure but is not an error line), then
        # more output than ship.sh's last lines of the log show.
        print("/src/XShip/App.swift:3:5: error: cannot find 'Widgte' in scope")
        print('    Text("No Accounts: unauthorized, Forbidden (401)")')
        for k in range(60):
            print(f"CompileSwift normal arm64 /src/XShip/File{k}.swift")
        print("Command line invocation:\n    /usr/bin/xcodebuild " + " ".join(a))
        sys.exit("** ARCHIVE FAILED **")
    if brk == "archive-key-denied" and "-authenticationKeyPath" in a:
        sys.exit("error: No signing certificate for the key")
    if brk == "archive-all-denied":
        sys.exit("error: No Accounts: Add a new account in Accounts settings." if "-authenticationKeyPath" not in a
                 else "error: Signing for \"XShip\" requires a development team.")
    pbx = open(os.path.join(opt("-project"), "project.pbxproj")).read()
    os.makedirs(opt("-archivePath"))
    xcconfig = os.path.join(os.path.dirname(opt("-project")), "Versions.xcconfig")
    if os.path.exists(xcconfig):
        # A native project: what it was given, and its version from the xcconfig.
        root = os.path.dirname(opt("-project"))
        seen = sorted(os.path.relpath(os.path.join(d, f), root) for d, ds, fs in os.walk(root) if ".git" not in d.split(os.sep) for f in fs)
        open(os.environ["FAKE_LOG"], "a").write("xcode-input " + " ".join(seen) + "\n")
        pbx = open(xcconfig).read().replace("\n", ";\n")
    json.dump({"version": re.search(r"MARKETING_VERSION = (.*?);", pbx).group(1),
               "build": re.search(r"CURRENT_PROJECT_VERSION = (.*?);", pbx).group(1),
               "name": os.path.basename(opt("-scheme")), "native": os.path.exists(xcconfig)},
              open(os.path.join(opt("-archivePath"), "fake.json"), "w"))
    # Alternate app icons: actool lists them in the app's Info.plist, which is
    # written only when the project sets them (alt-icon-drop leaves one out).
    alt = re.search(r'ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES = "?([^";]*)"?;', pbx)
    if alt:
        names = alt.group(1).split()
        if brk == "alt-icon-drop":
            names = names[:-1]
        app = os.path.join(opt("-archivePath"), "Products", "Applications", os.path.basename(opt("-scheme")) + ".app")
        os.makedirs(app)
        plistlib.dump({"CFBundleIcons": {"CFBundlePrimaryIcon": {"CFBundleIconName": "AppIcon"},
                                         "CFBundleAlternateIcons": {n: {"CFBundleIconName": n} for n in names}}},
                      open(os.path.join(app, "Info.plist"), "wb"), fmt=plistlib.FMT_BINARY)
elif "-exportArchive" in a:
    # The real xcodebuild prints its whole command line, key arguments included.
    print("Command line invocation:\n    /usr/bin/xcodebuild " + " ".join(a))
    if brk == "export-fail":
        sys.exit("** EXPORT FAILED **")
    if brk == "export-noisy-fail":
        print("error: exportArchive: The data couldn't be read because it isn't in the correct format.")
        for k in range(60):
            print(f"IDEDistribution step {k}")
        sys.exit("** EXPORT FAILED **")
    if brk == "export-key-denied" and "-authenticationKeyPath" in a:
        sys.exit("error: exportArchive Cloud signing permission error")
    if brk == "export-none":
        os.makedirs(opt("-exportPath")); sys.exit(0)
    info = json.load(open(os.path.join(opt("-archivePath"), "fake.json")))
    out = opt("-exportPath"); os.makedirs(out)
    plist = {"CFBundleIdentifier": "com.example.other" if brk == "ipa-bundle" else os.environ["FAKE_BUNDLE"],
             "CFBundleShortVersionString": info["version"],
             "CFBundleVersion": "1" if brk == "ipa-build" else info["build"]}
    app = f"Payload/{info['name']}.app"
    if info.get("native"):
        plist["ITSAppUsesNonExemptEncryption"] = brk == "ipa-encryption"
    with zipfile.ZipFile(os.path.join(out, info["name"] + ".ipa"), "w") as z:
        z.writestr(f"{app}/Info.plist", plistlib.dumps(plist))
        z.writestr(f"{app}/{info['name']}", os.urandom(4096))
        if info.get("native"):
            ext = {"CFBundleIdentifier": plist["CFBundleIdentifier"] + ".Widgets",
                   "CFBundleShortVersionString": "9.9" if brk == "appex-version" else info["version"],
                   "CFBundleVersion": "1" if brk == "appex-build" else info["build"]}
            z.writestr(f"{app}/PlugIns/Widgets.appex/Info.plist", plistlib.dumps(ext))
            # A framework may carry its own version: never checked.
            z.writestr(f"{app}/Frameworks/Lib.framework/Info.plist", plistlib.dumps({"CFBundleShortVersionString": "0.1", "CFBundleVersion": "3"}))
            if brk != "ipa-privacy":
                z.writestr(f"{app}/PrivacyInfo.xcprivacy", plistlib.dumps({"NSPrivacyTracking": False}))
            if brk == "ipa-xctest":
                z.writestr(f"{app}/PlugIns/AppTests.xctest/Info.plist", plistlib.dumps({}))
else:
    sys.exit("fake xcodebuild: unexpected " + " ".join(a))
EOF

# xcrun: --find altool; altool --upload-package records the sha256 of what it
# was given and echoes its whole command line (credentials included), so the
# test proves ship.sh scrubs them. A successful upload lists the build in the
# fake App Store Connect with state FAKE_PROCESSED_STATE.
cat >"$FB/xcrun" <<'EOF'
#!/usr/bin/env python3
import hashlib, os, sys, zipfile, plistlib, re
a = sys.argv[1:]
if a[:2] == ["--find", "altool"]:
    print("/fake/altool"); sys.exit(0)
if a[:2] != ["altool", "--upload-package"]:
    sys.exit("fake xcrun: unexpected " + " ".join(a))
ipa = a[2]
digest = hashlib.sha256(open(ipa, "rb").read()).hexdigest()
open(os.environ["FAKE_UPLOADS"], "a").write(digest + "\n")
print('{"tool-version": "fake", "command": "' + " ".join(a) + '"}')
print("key file: " + open(a[a.index("--p8-file-path") + 1]).read(), file=sys.stderr)
code = int(os.environ.get("FAKE_ALTOOL_EXIT", "0"))
if code == 0:
    with zipfile.ZipFile(ipa) as z:
        n = [x for x in z.namelist() if x.endswith(".app/Info.plist")][0]
        build = plistlib.loads(z.read(n))["CFBundleVersion"]
    open(os.environ["FAKE_ASC_BUILDS"], "a").write(f"{build} {os.environ.get('FAKE_PROCESSED_STATE', 'VALID')}\n")
sys.exit(code)
EOF

# asc.py: builds prints the table the real one prints, from FAKE_ASC_BUILDS;
# versions, create-version, set-whats-new, attach-build and set-what-to-test
# (keyed by build number) keep their state in
# FAKE_ASC_STATE and print the lines the real ones print, the text being set
# included ("    | " lines), and write --status-file as the real ones do. A
# write without --yes exits 3, as the real one does;
# FAKE_ASC_FAIL_WRITE=<command> makes that write fail the way App Store
# Connect refuses one, with several lines of errors (one naming the key id,
# which ship.sh must scrub). Every call is logged, with the config file
# asc.py would read its key from.
cat >"$FB/asc.py" <<'EOF'
import os, sys
a = sys.argv[1:]
open(os.environ["FAKE_LOG"], "a").write("asc " + " ".join(a) + "\n")
open(os.environ["FAKE_ASC_ENV"], "a").write(a[0] + " " + os.environ.get("ASC_CONFIG", "-") + "\n")
if os.environ.get("FAKE_ASC_FAIL"):
    sys.exit("HTTP 401 from App Store Connect")
assert a[1] == os.environ["FAKE_BUNDLE"], a
st = os.environ["FAKE_ASC_STATE"]
def opt(name):
    return a[a.index(name) + 1]
def status(text):
    if "--status-file" in a:
        open(opt("--status-file"), "w").write(text + "\n")
def echo(data):
    print("to:")
    for line in data.decode("utf-8").split("\n"):
        print("    | " + line)
if a[0] == "builds":
    print("BUILD  STATE       EXPIRED  UPLOADED                   COMMIT")
    for line in reversed(open(os.environ["FAKE_ASC_BUILDS"]).read().split("\n")):
        if line.strip():
            b, s = line.split()
            print(f"{b:<5}  {s:<10}  False    2026-12-16T10:00:00-08:00  -")
    print("COMMIT comes from the Xcode Cloud run that made the build; '-' means Xcode Cloud lists no such run.")
    sys.exit(0)
if a[0] == "versions":
    print("VERSION  PLATFORM  STATE                   RELEASE  CREATED")
    for line in open(os.path.join(st, "versions")).read().split("\n"):
        if line.strip():
            v, s = line.split()
            print(f"{v:<7}  IOS       {s:<22}  MANUAL   2026-12-16T10:00:00-08:00")
    sys.exit(0)
if a[0] not in ("create-version", "set-whats-new", "attach-build", "set-what-to-test", "submit"):
    sys.exit("fake asc.py: unexpected " + " ".join(a))
version = opt("--version") if a[0] == "set-what-to-test" else a[2]
print("Will change:")
print("  " + a[0] + " " + version)
if "--yes" not in a:
    print("Nothing was sent. Run again with --yes to make this change.", file=sys.stderr)
    sys.exit(3)
if os.environ.get("FAKE_ASC_FAIL_WRITE") == a[0]:
    print(f"PATCH https://api.appstoreconnect.apple.com/v1/x was refused with HTTP 409.\n"
          f"  (sent with key {os.environ['ASC_KEY_ID']})\n\n  ENTITY_ERROR: fake refusal of {a[0]}", file=sys.stderr)
    sys.exit(1)
if a[0] == "create-version":
    open(os.path.join(st, "versions"), "a").write(f"{version} PREPARE_FOR_SUBMISSION\n")
    print(f"Created version {version} (id fake-id).")
elif a[0] == "set-whats-new":
    data = open(opt("--file"), "rb").read()
    path = os.path.join(st, "whats-new-" + version)
    if os.path.exists(path) and open(path, "rb").read() == data.strip():
        print(f"What's New for en-US already matches {opt('--file')}. Nothing to do.")
        status("unchanged")
    else:
        echo(data)
        open(path, "wb").write(data)
        print("What's New updated.")
        status("changed")
elif a[0] == "set-what-to-test":
    data = open(opt("--file"), "rb").read()
    path = os.path.join(st, "what-to-test-" + opt("--build"))
    if os.path.exists(path) and open(path, "rb").read() == data:
        print("What to Test for en-US already matches. Nothing to do.")
        status("unchanged")
    else:
        echo(data)
        open(path, "wb").write(data)
        print("What to Test for en-US updated.")
        status("changed")
elif a[0] == "attach-build":
    path = os.path.join(st, "attached-" + version)
    was = open(path).read() if os.path.exists(path) else "none"
    if was == opt("--build"):
        print(f"Build {opt('--build')} is already attached to {version}. Nothing to do.")
        status("unchanged")
    else:
        open(path, "w").write(opt("--build"))
        print(f"Build {opt('--build')} attached to {version}.")
        status(f"changed previous={was}")
EOF

# gh: the release PR lookup in release-build-check.sh, from FAKE_GH_PRS.
# gh pr view: the release PR's number, description and merge commit, from
# FAKE_GH_VIEW (FAKE_GH_VIEW_FAIL makes it fail). gh api graphql: the
# description's edit history, from FAKE_GH_EDITS (FAKE_GH_EDITS_FAIL makes
# it fail).
cat >"$FB/gh" <<'EOF'
#!/usr/bin/env bash
if [ "$1 $2" = "api graphql" ]; then
  echo "gh $*" >>"$FAKE_LOG"
  [ -z "${FAKE_GH_EDITS_FAIL:-}" ] || { echo "HTTP 502: Bad Gateway (https://api.github.com/graphql)" >&2; exit 1; }
  cat "$FAKE_GH_EDITS"; exit 0
fi
if [ "$1 $2" = "pr view" ]; then
  echo "gh $*" >>"$FAKE_LOG"
  [ -z "${FAKE_GH_VIEW_FAIL:-}" ] || { echo "GraphQL: Could not resolve to a PullRequest" >&2; exit 1; }
  cat "$FAKE_GH_VIEW"; exit 0
fi
q=""; while [ $# -gt 0 ]; do [ "$1" = "--jq" ] && q="$2"; shift; done
jq -r "$q" "$FAKE_GH_PRS"
EOF
chmod +x "$FB"/*
export FAKE_BUNDLE="com.example.shiptest" FAKE_GH_PRS="$T/prs.json" FAKE_GH_VIEW="$T/pr-view.json" FAKE_GH_EDITS="$T/pr-edits.json"
export FAKE_ASC_STATE="$T/asc-state" FAKE_ASC_ENV="$T/asc-env.log"
mkdir -p "$FAKE_ASC_STATE"; : >"$FAKE_ASC_STATE/versions"; : >"$FAKE_ASC_ENV"

# --- the fixture app ------------------------------------------------------------------------
git init -q --bare "$T/origin.git"
git -C "$T/origin.git" symbolic-ref HEAD refs/heads/main
git clone -q "$T/origin.git" "$T/app" 2>/dev/null
A="$T/app"
git -C "$A" checkout -q -b main
mkdir -p "$A/.claude" "$A/scripts" "$A/data" "$A/changelog.d"
cat >"$A/.claude/app.json" <<'EOF'
{
  "app": "ShipTest",
  "project": "project.godot",
  "scheme": "iOS",
  "unitTestTarget": "tests",
  "lintExcluded": ["addons"],
  "ship": {
    "engine": "godot",
    "teamId": "ABCDE12345",
    "bundleId": "com.example.shiptest",
    "testCommand": ["scripts/test.sh", "fast"],
    "godot": {
      "prepare": [["scripts/prepare.sh"]],
      "editorPlugins": ["res://addons/gamecenter/plugin.cfg"],
      "requiredInProject": ["GameKit.framework", "libgamecenter.ios.xcframework"],
      "packForbidden": ["tests/unit/canvas.gd"],
      "iap": {
        "shopFile": "data/shop.json",
        "build": [["scripts/build_iap.sh"]],
        "presetOptions": ["plugins/IOSInAppPurchase=true"],
        "requiredInProject": ["StoreKit.framework", "ios-in-app-purchase"],
        "marker": "ios-in-app-purchase"
      }
    }
  }
}
EOF
cat >"$A/project.godot" <<'EOF'
config_version=5

[application]

config/name="Ship Test"
config/version="1.2.0"

[editor_plugins]

enabled=PackedStringArray("res://addons/gut/plugin.cfg")
EOF
cat >"$A/export_presets.cfg" <<'EOF'
[preset.0]

name="iOS"
platform="iOS"
exclude_filter="tests/*, addons/gut/*"

[preset.0.options]

entitlements/game_center=true
application/app_store_team_id="ABCDE12345"
application/bundle_identifier="com.example.shiptest"
application/short_version=""
application/version="7"
application/min_ios_version="15.0"
EOF
echo '{"enabled": false}' >"$A/data/shop.json"
echo "# changelog.d" >"$A/changelog.d/README.md"
echo ".godot/" >"$A/.gitignore"
cat >"$A/scripts/test.sh" <<'EOF'
#!/usr/bin/env bash
echo "tests $* in $(pwd)" >>"$FAKE_LOG"
echo "tracked file touched by an import" >>project.godot
echo "written by the tests" >untracked-from-tests.txt
mkdir -p .godot && echo cache >.godot/imported-by-tests
exit "${FAKE_TEST_EXIT:-0}"
EOF
cat >"$A/scripts/prepare.sh" <<'EOF'
#!/usr/bin/env bash
echo "prepare in $(pwd)" >>"$FAKE_LOG"
exit "${FAKE_PREPARE_EXIT:-0}"
EOF
cat >"$A/scripts/build_iap.sh" <<'EOF'
#!/usr/bin/env bash
echo "build_iap" >>"$FAKE_LOG"
exit "${FAKE_IAP_EXIT:-0}"
EOF
chmod +x "$A"/scripts/*.sh
N_PR=1
# release <subject>: commit everything as a release PR's merge commit, push
# it to origin main, and make the fake gh name it as the newest release PR.
release() {
  git -C "$A" add -A
  git -C "$A" commit -qm "$1 (#$N_PR)"
  git -C "$A" push -q origin main 2>/dev/null
  printf '[{"headRefName":"chore/release-x","title":"Release x","mergeCommit":{"oid":"%s"},"mergedAt":"2026-12-%02dT00:00:00Z","number":%d}]\n' \
    "$(git -C "$A" rev-parse HEAD)" "$N_PR" "$N_PR" >"$FAKE_GH_PRS"
  N_PR=$((N_PR + 1))
}
release "Release 1.2.0"
REL=$(git -C "$A" rev-parse HEAD)
echo "6 VALID" >"$FAKE_ASC_BUILDS"

ALL_OUT="$T/all-output.txt"; : >"$ALL_OUT"
# ship <args...>: runs bin/ship.sh with the fakes; sets CODE and OUT.
ship() {
  CODE=0
  OUT=$(env HOME="$T/fakehome" PATH="$FB:$PATH" SHIP_ASC="$FB/asc.py" GODOT="$FB/godot" \
    SHIP_HOME="$T/shiphome" SHIP_LOCK_DIR="$T/lock" SHIP_VERIFY_INTERVAL=0.1 SHIP_VERIFY_TIMEOUT_SECONDS=1 \
    SHIP_DERIVED_DATA="$T/dd" "$SHIP_BASH" "${SHIP_SCRIPT:-$K/bin/ship.sh}" "$@" 2>&1) || CODE=$?
  printf '%s\n' "$OUT" >>"$ALL_OUT"
}
uploads() { grep -c . "$FAKE_UPLOADS" || true; }
calls() { grep -c "^$1 " "$FAKE_LOG" || true; }
# fails_before_upload <label> <stage> <reason pattern> [ship args]: exit 1,
# the one FAILED line names the stage and reason, nothing was uploaded, and
# no scratch build is left.
fails_before_upload() {
  local label=$1 stg=$2 pat=$3; shift 3
  local before; before=$(uploads)
  ship "$A" "$@"
  local last; last=$(tail -n 1 <<<"$OUT")
  if [[ $CODE -eq 1 && "$last" == "ship: FAILED at $stg: "* ]] && grep -q -- "$pat" <<<"$last" \
     && [[ $(uploads) -eq $before ]] && [[ -z "$(ls -d "$T/shiphome"/run-* 2>/dev/null)" ]] && [[ ! -e "$T/lock/ship.lock" ]]; then
    ok "ship: $label"
  else
    bad "ship: $label (exit $CODE, uploads $before -> $(uploads)): $(tail -n 5 <<<"$OUT")"
  fi
}
# change_release <file> <sed expr> <subject>: edit a file and commit the
# change as a new release merge commit.
change_release() { sed -i.bak "$2" "$A/$1" && rm -f "$A/$1.bak"; release "$3"; }

# --- app.json and usage -----------------------------------------------------------------------
code=0; out=$("$SHIP_BASH" "$K/bin/ship.sh" 2>&1) || code=$?
[[ $code -eq 2 ]] && grep -q usage <<<"$out" && ok "ship: usage error exits 2" || bad "ship: no args (exit $code): $out"
mkdir -p "$T/noship/.claude"; git init -q "$T/noship"; echo '{"app": "X"}' >"$T/noship/.claude/app.json"
ship "$T/noship"
[[ $CODE -eq 2 ]] && grep -q 'no "ship" section' <<<"$OUT" && ok "ship: refuses an app.json with no ship section" || bad "ship: no ship section (exit $CODE): $OUT"
cp -r "$A" "$T/xcodeapp"; sed -i.bak 's/"engine": "godot"/"engine": "xcode"/' "$T/xcodeapp/.claude/app.json"
ship "$T/xcodeapp"
[[ $CODE -eq 2 ]] && grep -q "ship.godot is only for engine godot, and ship.engine is xcode" <<<"$OUT" && ok "ship: another engine's section is refused" || bad "ship: xcode engine with a godot section (exit $CODE): $OUT"
sed -i.bak 's/"teamId": "ABCDE12345"/"teamId": "short"/' "$T/xcodeapp/.claude/app.json"
ship "$T/xcodeapp"
[[ $CODE -eq 2 ]] && grep -q 'teamId must be' <<<"$OUT" && ok "ship: a malformed team id is refused" || bad "ship: bad team id (exit $CODE): $OUT"
sed -i.bak 's/"teamId": "short"/"teamId": "ABCDE12345", "tesCommand": []/' "$T/xcodeapp/.claude/app.json"
ship "$T/xcodeapp"
[[ $CODE -eq 2 ]] && grep -q 'unknown keys in ship (typo?): tesCommand' <<<"$OUT" && ok "ship: a misspelt ship key is refused" || bad "ship: misspelt key (exit $CODE): $OUT"
rm -rf "$T/xcodeapp" "$T/noship"
python3 "$K/lib/app_config.py" "$A" >/dev/null && ok "app_config.py accepts the ship section" || bad "app_config.py rejects the ship section"

# godot-patch on the layouts project.godot can have: no [editor_plugins]
# section, a section with no enabled line, and a plugin already listed.
P="$T/patch"; mkdir -p "$P"
printf '[application]\n\nconfig/version="1"\n' >"$P/project.godot"
printf '[preset.0]\n\nname="iOS"\n\n[preset.0.options]\n\nplugins/IOSInAppPurchase=false\n' >"$P/export_presets.cfg"
python3 "$K/lib/ship.py" godot-patch "$P" iOS --plugin res://a.cfg --option plugins/IOSInAppPurchase=true
grep -qx 'enabled=PackedStringArray("res://a.cfg")' "$P/project.godot" && grep -qx 'plugins/IOSInAppPurchase=true' "$P/export_presets.cfg" \
  && ! grep -q 'IOSInAppPurchase=false' "$P/export_presets.cfg" && ok "godot-patch adds a missing [editor_plugins] section and replaces a preset option" \
  || bad "godot-patch, no section: $(cat "$P/project.godot" "$P/export_presets.cfg")"
printf '[editor_plugins]\n\n[rendering]\n\nx=1\n' >"$P/project.godot"
python3 "$K/lib/ship.py" godot-patch "$P" iOS --plugin res://a.cfg --plugin res://a.cfg
[[ $(grep -c '^enabled=PackedStringArray("res://a.cfg")$' "$P/project.godot") -eq 1 ]] && grep -B3 '^\[rendering\]' "$P/project.godot" | grep -q '^enabled=' \
  && ok "godot-patch adds the enabled line inside its section, once" || bad "godot-patch, no enabled line: $(cat "$P/project.godot")"
code=0; python3 "$K/lib/ship.py" godot-patch "$P" Android --option a=b 2>/dev/null || code=$?
[[ $code -eq 1 ]] && ok "godot-patch refuses a preset that is not there" || bad "godot-patch with a missing preset exit $code"

# The privacy check on a real Godot 4.7 export's manifest (tests/fixtures,
# moved here from Via Belli with its check_privacy.sh), and on copies each
# missing one required reason.
FIX="$K/tests/fixtures/godot-4.7-PrivacyInfo.xcprivacy"
python3 "$K/lib/ship.py" privacy "$FIX" ShipTest && ok "privacy: a real Godot 4.7 export's manifest passes" || bad "privacy: the real manifest fails"
for c in C617.1 35F9.1 E174.1; do
  grep -q "<string>$c</string>" "$FIX" || bad "privacy fixture: no $c"
  sed "s#<string>$c</string>##" "$FIX" >"$T/priv.xml"
  code=0; out=$(python3 "$K/lib/ship.py" privacy "$T/priv.xml" ShipTest 2>&1) || code=$?
  [[ $code -eq 1 ]] && grep -q "($c)" <<<"$out" && ok "privacy: the real manifest without $c fails, naming it" || bad "privacy without $c (exit $code): $out"
done
rm -f "$T/priv.xml"

# --- preflight: each check fails the run before the upload ----------------------------------------
echo stray >"$A/stray.txt"
fails_before_upload "a dirty tree stops the run" preflight "uncommitted or untracked"
rm "$A/stray.txt"
echo local >"$A/local.txt"; git -C "$A" add -A; git -C "$A" commit -qm "not pushed"
fails_before_upload "HEAD not on origin/main stops the run" preflight "is not on origin/main"
git -C "$A" reset -q --hard "$REL"
echo later >"$A/later.txt"; git -C "$A" add -A; git -C "$A" commit -qm "after the cut"; git -C "$A" push -q origin main 2>/dev/null
fails_before_upload "HEAD that is not the release merge commit stops the run" preflight "not the release PR's merge commit"
git -C "$A" rm -q later.txt; release "Release 1.2.0 again"
change_release project.godot 's/^config\/version=.*/config\/version=""/' "drop version"
fails_before_upload "a missing version stops the run" preflight "version missing"
change_release project.godot 's/^config\/version=""/config\/version="1.2.0"/' "restore version"
change_release export_presets.cfg 's/^application\/short_version=""/application\/short_version="1.1.0"/' "short version"
fails_before_upload "a version that differs between source files stops the run" preflight "version mismatch"
change_release export_presets.cfg 's/^application\/short_version=.*/application\/short_version=""/' "restore short version"
change_release export_presets.cfg 's/^application\/version="7"/application\/version=""/' "drop build"
fails_before_upload "a missing build stops the run" preflight "build missing"
change_release export_presets.cfg 's/^application\/version=""/application\/version="7b"/' "odd build"
fails_before_upload "a build that is not a whole number stops the run" preflight "not a whole number"
change_release export_presets.cfg 's/^application\/version="7b"/application\/version="7"/' "restore build"
change_release export_presets.cfg 's/com.example.shiptest/com.example.wrong/' "bundle"
fails_before_upload "a preset bundle id that differs from app.json stops the run" preflight "bundle id"
change_release export_presets.cfg 's/com.example.wrong/com.example.shiptest/' "restore bundle"
change_release export_presets.cfg 's/app_store_team_id="ABCDE12345"/app_store_team_id="ZZZZZ99999"/' "team"
fails_before_upload "a preset team that differs from app.json stops the run" preflight "has team"
change_release export_presets.cfg 's/app_store_team_id="ZZZZZ99999"/app_store_team_id="ABCDE12345"/' "restore team"
change_release export_presets.cfg 's/min_ios_version="15.0"/min_ios_version="14.0"/' "min ios"
fails_before_upload "a minimum iOS below 15.0 stops the run" preflight "below 15.0"
change_release export_presets.cfg 's/min_ios_version="14.0"/min_ios_version="15.0"/' "restore min ios"
echo "- an entry" >"$A/changelog.d/feat-x.md"; release "leftover entry"
fails_before_upload "a leftover changelog.d entry stops the run" preflight "changelog.d still has entries"
git -C "$A" rm -q changelog.d/feat-x.md; release "moved entry"
rm -rf "$A/changelog.d"; release "no changelog.d"
echo "7 VALID" >"$FAKE_ASC_BUILDS"
fails_before_upload "a build number App Store Connect already holds stops the run" preflight "not higher than 7"
echo "12 VALID" >"$FAKE_ASC_BUILDS"
fails_before_upload "a build number below App Store Connect's highest stops the run" preflight "not higher than 12"
echo "6 VALID" >"$FAKE_ASC_BUILDS"
FAKE_ASC_FAIL=1 fails_before_upload "an App Store Connect error stops the run" preflight "could not list App Store Connect builds: HTTP 401"
ASC_KEY_ID="" ASC_ISSUER_ID="" ASC_KEY_PATH="" fails_before_upload "missing credentials stop the run before any build" preflight "No credentials"
echo 'not json' >"$A/data/shop.json"; release "broken shop"
fails_before_upload "an unreadable shop file stops the run" preflight "cannot read the shop file"
echo '{"enabled": false}' >"$A/data/shop.json"; release "fixed shop"
[[ $(calls godot) -eq 0 && $(calls xcodebuild) -eq 0 && $(calls tests) -eq 0 ]] && ok "ship: no preflight failure reached the tests or the build" \
  || bad "ship: a preflight failure went on (godot $(calls godot), xcodebuild $(calls xcodebuild), tests $(calls tests))"

# --- tests ---------------------------------------------------------------------------------------------
FAKE_TEST_EXIT=1 fails_before_upload "failing tests stop the run" tests "the tests failed"
[[ $(calls godot) -eq 0 ]] && ok "ship: failing tests stop it before the build" || bad "ship: built after failing tests"
grep -q "^tests fast in $T/shiphome/run-ShipTest" "$FAKE_LOG" && ok "ship: tests run in a scratch copy of the commit, outside the repo" \
  || bad "ship: tests did not run in the scratch copy: $(grep '^tests' "$FAKE_LOG")"

# --- build: each check on the exported project ------------------------------------------------------------
for c in "marketing|MARKETING_VERSION isn't 1.2.0" "build|CURRENT_PROJECT_VERSION isn't 7" \
         "gamekit|GameKit.framework missing" "encryption|ITSAppUsesNonExemptEncryption isn't NO" \
         "encryption-missing|ITSAppUsesNonExemptEncryption isn't NO" \
         "privacy-reason|missing a required reason: NSPrivacyAccessedAPICategoryDiskSpace" \
         "privacy-tracking|tracking is on" "privacy-collected|declares collected data" \
         "privacy-missing|privacy manifest missing" \
         "icon-alpha|alpha channel" "icon-missing|no 1024 px app icon" "pack-gut|addons/gut/GutScene" \
         "pack-test|tests/unit/canvas.gd" "iap-in-project|purchase plugin is in the Xcode project but the shop is off" \
         "export-fail|godot --export-release 'iOS' failed" "pck-missing|made no ShipTest.pck" \
         "no-xcodeproj|made no ShipTest.xcodeproj"; do
  FAKE_GODOT_BREAK=${c%%|*} fails_before_upload "build check: ${c%%|*}" build "${c#*|}"
done
FAKE_XCB_BREAK=archive-fail fails_before_upload "a failed archive stops the run" build "xcodebuild archive failed"
FAKE_PREPARE_EXIT=1 fails_before_upload "a failed preparation step stops the run" build "preparation step failed: scripts/prepare.sh"
# With the shop on, the purchase plugin is built and linked, and checked.
echo '{"enabled": true}' >"$A/data/shop.json"; release "shop on"
FAKE_IAP_EXIT=1 fails_before_upload "shop on: a plugin that cannot be built stops the run" build "purchase plugin could not be built"
FAKE_GODOT_BREAK=storekit fails_before_upload "shop on: StoreKit missing stops the run" build "StoreKit.framework missing"
FAKE_GODOT_BREAK=deploy-missing fails_before_upload "shop on: no deployment target stops the run" build "deployment target is missing or not 15.0"
FAKE_GODOT_BREAK=deploy-low fails_before_upload "shop on: a lower deployment target stops the run" build "deployment target is missing or not 15.0"
ship "$A" --no-upload
if [[ $CODE -eq 0 ]] && grep -q 'purchase plugin: included' <<<"$OUT" && grep -q '^build_iap' "$FAKE_LOG"; then ok "ship: shop on builds and links the purchase plugin"
else bad "ship: shop on (exit $CODE): $(tail -n 5 <<<"$OUT")"; fi
rm -rf "$T/shiphome"/ShipTest-*
# --- afterExport: the app's own edits to the exported project, and alternate icons -------------------------------------
cp "$A/.claude/app.json" "$T/app.json.noafter"
# The hook: logs where it ran and what it was given, then (FAKE_AFTER_MODE)
# fails, edits the version (which the checks must then see), or adds two
# alternate icon sets as the game's own script would, each in a broken variant.
cat >"$A/scripts/after_export.py" <<'EOF'
#!/usr/bin/env python3
import json, os, re, struct, sys, zlib
xc, name, mode = os.environ["SHIP_XCODE_DIR"], os.environ["SHIP_EXPORT_NAME"], os.environ.get("FAKE_AFTER_MODE", "")
open(os.environ["FAKE_LOG"], "a").write(f"after-export in {os.getcwd()} dir={xc} name={name} args={' '.join(sys.argv[1:])}\n")
open("after_export_ran", "w").write("a relative path: the copy, never the repo\n")
if mode == "fail":
    sys.exit("after-export: cannot edit the project")
pbx_path = f"{xc}/{name}.xcodeproj/project.pbxproj"
lines = open(pbx_path).read().splitlines()
if mode == "version":
    open(pbx_path, "w").write("\n".join(re.sub(r"^MARKETING_VERSION = .*;", "MARKETING_VERSION = 0.0.1;", l) for l in lines) + "\n")
    sys.exit(0)
if not mode.startswith("alt"):
    sys.exit(0)
alts = ["AppIconRed", "AppIconOrange"]
settings = [l for l in lines if re.fullmatch(r"[A-Z_]+ = \S+;", l)]
other = [l for l in lines if l not in settings]
def config(cid, cname, names):
    body = "".join(f"\t\t\t\t{l}\n" for l in settings)
    body += f'\t\t\t\tASSETCATALOG_COMPILER_APPICON_NAME = AppIcon;\n\t\t\t\tASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES = "{" ".join(names)}";\n'
    return f"\t\t{cid} /* {cname} */ = {{\n\t\t\tisa = XCBuildConfiguration;\n\t\t\tbuildSettings = {{\n{body}\t\t\t}};\n\t\t\tname = {cname};\n\t\t}};\n"
files = "".join(f'\t\t\t\t"{l}",\n' for l in other)
pbx = ("// !$*UTF8*$!\n{\n\tarchiveVersion = 1;\n\tobjects = {\n"
       + f"\t\tF1 = {{\n\t\t\tisa = PBXFrameworksBuildPhase;\n\t\t\tfiles = (\n{files}\t\t\t);\n\t\t}};\n"
       + config("C1", "Debug", alts) + config("C2", "Release", alts[:1] if mode == "alt-mismatch" else alts)
       + "\t};\n\trootObject = F1;\n}\n")
open(pbx_path, "w").write(pbx)
def png(color_type):
    ch = {2: 3, 6: 4}[color_type]
    raw = b"".join(b"\0" + b"\x80" * (1024 * ch) for _ in range(1024))
    def chunk(k, d):
        return struct.pack(">I", len(d)) + k + d + struct.pack(">I", zlib.crc32(k + d) & 0xffffffff)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 1024, 1024, 8, color_type, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))
for n in alts:
    if mode == "alt-missing-set" and n == "AppIconOrange":
        continue
    d = f"{xc}/{name}/Images.xcassets/{n}.appiconset"
    os.makedirs(d)
    images = [{"filename": f"{n}-1024.png", "idiom": "universal", "platform": "ios", "size": "1024x1024"}]
    dark = {"appearances": [{"appearance": "luminosity", "value": "dark"}], "filename": f"{n}-dark.png",
            "idiom": "universal", "platform": "ios", "size": "1024x1024"}
    if n == "AppIconOrange" and mode in ("alt-dark-alpha", "alt-dark-only"):
        # A dark variant may be transparent; it does not count as the icon.
        images = images + [dark] if mode == "alt-dark-alpha" else [dark]
        open(f"{d}/{n}-dark.png", "wb").write(png(6))
    json.dump({"images": images, "info": {"author": "xcode", "version": 1}}, open(f"{d}/Contents.json", "w"))
    if mode == "alt-missing-image" and n == "AppIconOrange":
        continue
    open(f"{d}/{n}-1024.png", "wb").write(png(6 if mode == "alt-alpha" and n == "AppIconOrange" else 2))
EOF
chmod +x "$A/scripts/after_export.py"
python3 - "$A/.claude/app.json" <<'PY2'
import json, sys
cfg = json.load(open(sys.argv[1])); cfg["ship"]["godot"]["afterExport"] = [["scripts/after_export.py", "--edit"]]
json.dump(cfg, open(sys.argv[1], "w"), indent=2)
PY2
release "afterExport hook"
CFG=$(python3 "$K/lib/ship.py" config "$A")
mkdir -p "$T/cfgnoafter/.claude"; cp "$T/app.json.noafter" "$T/cfgnoafter/.claude/app.json"
CFG0=$(python3 "$K/lib/ship.py" config "$T/cfgnoafter")
grep -qx 'SHIP_AFTER_EXPORT_COUNT=1' <<<"$CFG" && grep -qx 'SHIP_AFTER_EXPORT_0=(scripts/after_export.py --edit)' <<<"$CFG" \
  && grep -qx 'SHIP_AFTER_EXPORT_COUNT=0' <<<"$CFG0" && ! grep -q 'SHIP_AFTER_EXPORT_0' <<<"$CFG0" \
  && ok "config: ship.godot.afterExport is read into SHIP_AFTER_EXPORT_COUNT and SHIP_AFTER_EXPORT_<i> (0 when left out)" \
  || bad "config: afterExport: $(grep AFTER <<<"$CFG")"
rm -rf "$T/cfgnoafter"
REFUSED=0
for bad_value in '"scripts/after_export.py"' '[[]]' '[["scripts/after_export.py", ""]]' '[["scripts/after_export.py", 3]]'; do
  mkdir -p "$T/cfgbad/.claude"
  python3 - "$A/.claude/app.json" "$T/cfgbad/.claude/app.json" "$bad_value" <<'PY2'
import json, sys
cfg = json.load(open(sys.argv[1])); cfg["ship"]["godot"]["afterExport"] = json.loads(sys.argv[3])
json.dump(cfg, open(sys.argv[2], "w"))
PY2
  code=0; out=$(python3 "$K/lib/ship.py" config "$T/cfgbad" 2>&1) || code=$?
  if [[ $code -eq 2 ]] && grep -q 'ship.godot.afterExport must be a list of commands' <<<"$out"; then REFUSED=$((REFUSED + 1))
  else bad "config: a malformed afterExport ($bad_value) is not refused (exit $code): $out"; fi
done
rm -rf "$T/cfgbad"
[[ $REFUSED -eq 4 ]] && ok "config: a malformed ship.godot.afterExport (a string, an empty command, an empty or non-string argument) is refused"
# A plain hook: runs once, in the scratch copy, after the export, with both
# variables naming the copy's exported project; nothing else changes.
# (macOS reports the temp folder as /private/var/..., so match on its name.)
ship "$A" --no-upload
HOOK=$(grep '^after-export' "$FAKE_LOG" | tail -n 1)
if [[ $CODE -eq 0 && $(grep -c '^after-export' "$FAKE_LOG") -eq 1 ]] \
   && [[ "$HOOK" == "after-export in "*"${T##*/}/shiphome/run-ShipTest."*"/src dir="*"${T##*/}/shiphome/run-ShipTest."*"/xcode name=ShipTest args=--edit" ]] \
   && ! grep -q 'alternate app icons' <<<"$OUT"; then
  ok "ship: an afterExport command runs once, in the scratch copy, with SHIP_XCODE_DIR and SHIP_EXPORT_NAME"
else bad "ship: afterExport hook (exit $CODE): $HOOK / $(tail -n 3 <<<"$OUT")"; fi
ORDER=$(grep -E '^(godot .*--export-release|after-export |xcodebuild archive)' "$FAKE_LOG" | tail -n 3 | awk '{print $1}' | tr '\n' ' ')
[[ "$ORDER" == "godot after-export xcodebuild " ]] && ok "ship: afterExport runs after the export and before the archive" || bad "ship: afterExport order: $ORDER"
rm -rf "$T/shiphome"/ShipTest-*
# The checks see the edited project, and a failing hook stops the run before xcodebuild.
FAKE_AFTER_MODE=version fails_before_upload "afterExport runs before the checks, which see its edits" build "MARKETING_VERSION isn't 1.2.0"
X0=$(calls "xcodebuild archive")
FAKE_AFTER_MODE=fail fails_before_upload "a failed afterExport step stops the run" build "after-export step failed: scripts/after_export.py --edit"
[[ $(calls "xcodebuild archive") -eq $X0 ]] && ok "ship: a failed afterExport step stops the run before xcodebuild" || bad "ship: archived after a failed afterExport step"
[[ $(grep -c '^after-export' "$FAKE_LOG") -ge 3 && ! -e "$A/after_export_ran" && -z "$(git -C "$A" status --porcelain)" ]] && ok "ship: afterExport never edits the repo (the hook's relative file lands in the copy)" || bad "ship: afterExport edited the repo: $(git -C "$A" status --porcelain)"
# Alternate icons: right, then each way the export check and the archive check fail.
FAKE_AFTER_MODE=alt ship "$A" --no-upload
if [[ $CODE -eq 0 ]] && grep -q '^ship: build: alternate app icons: AppIconRed AppIconOrange$' <<<"$OUT" && grep -q '^ship: export: passed' <<<"$OUT"; then
  ok "ship: two alternate icon sets, each a 1024 image without alpha, listed in every configuration and in the archive, pass"
else bad "ship: alternate icons (exit $CODE): $(tail -n 5 <<<"$OUT")"; fi
rm -rf "$T/shiphome"/ShipTest-*
FAKE_AFTER_MODE=alt-dark-alpha ship "$A" --no-upload
[[ $CODE -eq 0 ]] && grep -q '^ship: build: alternate app icons: AppIconRed AppIconOrange$' <<<"$OUT" \
  && ok "ship: an alternate set's dark 1024 image may have alpha, beside a universal one without" \
  || bad "ship: alternate icons with a dark variant (exit $CODE): $(tail -n 5 <<<"$OUT")"
rm -rf "$T/shiphome"/ShipTest-*
X0=$(calls "xcodebuild archive")
FAKE_AFTER_MODE=alt-dark-only fails_before_upload "alt icons: a set with only a dark image stops the run" build "the alternate icon AppIconOrange has no 1024x1024 image with no appearance"
FAKE_AFTER_MODE=alt-missing-set fails_before_upload "alt icons: a missing icon set stops the run" build "the alternate icon AppIconOrange has no readable AppIconOrange.appiconset/Contents.json"
FAKE_AFTER_MODE=alt-missing-image fails_before_upload "alt icons: a missing 1024 image stops the run" build "the alternate icon AppIconOrange's image AppIconOrange-1024.png is missing"
FAKE_AFTER_MODE=alt-alpha fails_before_upload "alt icons: an icon with alpha stops the run" build "the alternate icon AppIconOrange's image AppIconOrange-1024.png has an alpha channel"
FAKE_AFTER_MODE=alt-mismatch fails_before_upload "alt icons: configurations that list different icons stop the run" build "configuration Release lists alternate icons AppIconRed, another lists AppIconRed AppIconOrange"
[[ $(calls "xcodebuild archive") -eq $X0 ]] && ok "ship: every alternate icon export check stops the run before xcodebuild" || bad "ship: archived after a failed alternate icon check"
FAKE_AFTER_MODE=alt FAKE_XCB_BREAK=alt-icon-drop fails_before_upload "alt icons: an archive whose Info.plist lacks one stops the run" build "the archive does not include the alternate icon AppIconOrange"
# With the hook still in the repo but no afterExport key, nothing runs it,
# and a project without the setting reports no alternate icons.
cp "$T/app.json.noafter" "$A/.claude/app.json"; release "afterExport off"
H0=$(grep -c '^after-export' "$FAKE_LOG")
FAKE_AFTER_MODE=alt ship "$A" --no-upload
[[ $CODE -eq 0 && $(grep -c '^after-export' "$FAKE_LOG") -eq $H0 ]] && ! grep -q 'alternate app icons' <<<"$OUT" \
  && ok "ship: with no afterExport and no alternate icons, no hook runs and no icon check reports" \
  || bad "ship: a run with no afterExport (exit $CODE) ran the hook or reported alternate icons: $(tail -n 3 <<<"$OUT")"
rm -rf "$T/shiphome"/ShipTest-*
rm -f "$A/scripts/after_export.py"; release "afterExport hook removed"
rm -f "$T/app.json.noafter"
# godot-alt-icons' refusals, on small exported projects: alt_fixture <case>
# writes $T/alt/X.xcodeproj and X/Images.xcassets, right but for that case.
alt_fixture() {
  rm -rf "$T/alt"; mkdir -p "$T/alt"
  python3 - "$T/alt" "$1" <<'PY2'
import json, os, struct, sys, zlib
root, case = sys.argv[1], sys.argv[2]
names = {"bad-name": '"A;rm Red"', "no-name": '""'}.get(case, '"Red Blue"')
def config(cid, cname, alt=True, icon=True):
    body = "MARKETING_VERSION = 1.0;\n"
    if icon:
        body += "ASSETCATALOG_COMPILER_APPICON_NAME = AppIcon;\n"
    if alt:
        body += f"ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES = {names};\n"
    return f"{cid} = {{ isa = XCBuildConfiguration; buildSettings = {{ {body} }}; name = {cname}; }};\n"
icon = case != "no-icon-name"
cfgs = config("C1", "Debug", icon=icon) + config("C2", "Release", alt=case != "missing-key", icon=icon)
os.makedirs(f"{root}/X.xcodeproj")
open(f"{root}/X.xcodeproj/project.pbxproj", "w").write("// !$*UTF8*$!\n{ objects = {\n" + cfgs + "}; }\n")
def png(size):
    raw = b"".join(b"\0" + b"\x80" * (size * 3) for _ in range(size))
    def chunk(k, d):
        return struct.pack(">I", len(d)) + k + d + struct.pack(">I", zlib.crc32(k + d) & 0xffffffff)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))
for n in ("Red", "Blue"):
    d = f"{root}/X/Images.xcassets/{n}.appiconset"
    os.makedirs(d)
    json.dump({"images": [{"filename": "i.png", "idiom": "universal", "size": "1024x1024"}]}, open(f"{d}/Contents.json", "w"))
    open(f"{d}/i.png", "wb").write(png(512 if case == "small" and n == "Blue" else 1024))
PY2
}
alt_fixture ok
code=0; out=$(python3 "$K/lib/ship.py" godot-alt-icons "$T/alt" X 2>&1) || code=$?
[[ $code -eq 0 && "$out" == "SHIP_ALT_ICONS=(Red Blue)" ]] && ok "godot-alt-icons: a right project prints its names" || bad "godot-alt-icons ok (exit $code): $out"
for c in "bad-name|names 'A;rm', not an icon set name" \
         "missing-key|configuration Release lists alternate icons (none), another lists Red Blue" \
         "small|the alternate icon Blue: the 1024 icon is 512x512" \
         "no-name|ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES is set but names no icon" \
         "no-icon-name|no configuration sets ASSETCATALOG_COMPILER_APPICON_NAME"; do
  alt_fixture "${c%%|*}"
  code=0; out=$(python3 "$K/lib/ship.py" godot-alt-icons "$T/alt" X 2>&1) || code=$?
  [[ $code -eq 1 ]] && grep -q -F -- "${c#*|}" <<<"$out" && ok "godot-alt-icons refuses: ${c%%|*}" || bad "godot-alt-icons ${c%%|*} (exit $code): $out"
done
rm -rf "$T/alt"

# The smallest config: requiredInProject [], no editorPlugins, an iap with no
# presetOptions (this preset turns the plugin on itself). Under macOS's bash
# 3.2 each empty array once aborted the run with exit 0, having built nothing.
cp "$A/.claude/app.json" "$T/app.json.full"; cp "$A/export_presets.cfg" "$T/presets.full"
python3 - "$A/.claude/app.json" <<'PY2'
import json, sys
cfg = json.load(open(sys.argv[1])); g = cfg["ship"]["godot"]
del g["editorPlugins"]; g["requiredInProject"] = []; del g["iap"]["presetOptions"]
json.dump(cfg, open(sys.argv[1], "w"), indent=2)
PY2
sed -i.bak 's/^application\/version="7"/plugins\/IOSInAppPurchase=true\napplication\/version="7"/' "$A/export_presets.cfg"; rm -f "$A/export_presets.cfg.bak"
release "minimal ship config"
X0=$(calls "xcodebuild archive")
ship "$A" --no-upload
if [[ $CODE -eq 0 && -f "$T/shiphome/ShipTest-1.2.0-7/ShipTest.ipa" && $(calls "xcodebuild archive") -eq $((X0 + 1)) ]] \
   && grep -q '^ship: export: passed' <<<"$OUT" && grep -q 'purchase plugin: included' <<<"$OUT"; then
  ok "ship: empty requiredInProject, editorPlugins and presetOptions still build ($SHIP_BASH)"
else bad "ship: empty config arrays (exit $CODE, $SHIP_BASH): $(tail -n 5 <<<"$OUT")"; fi
rm -rf "$T/shiphome"/ShipTest-*
cp "$T/app.json.full" "$A/.claude/app.json"; cp "$T/presets.full" "$A/export_presets.cfg"
echo '{"enabled": false}' >"$A/data/shop.json"; release "shop off"
REL_SHOP_OFF=$(git -C "$A" rev-parse HEAD)
[[ -z "$(git -C "$A" status --porcelain)" ]] && grep -q 'res://addons/gut/plugin.cfg")$' "$A/project.godot" \
  && ! grep -q IOSInAppPurchase "$A/export_presets.cfg" && ok "ship: the repo itself is never edited (plugins are enabled in the scratch copy)" \
  || bad "ship: the repo was edited: $(git -C "$A" status --porcelain)"

# --- export ---------------------------------------------------------------------------------------------------
FAKE_XCB_BREAK=export-fail fails_before_upload "a failed -exportArchive stops the run" export "xcodebuild -exportArchive failed"
FAKE_XCB_BREAK=export-none fails_before_upload "an export with no .ipa stops the run" export "expected one .ipa from the export, found 0"
FAKE_XCB_BREAK=ipa-bundle fails_before_upload "an .ipa with another bundle id stops the run" export "bundle id is com.example.other"
FAKE_XCB_BREAK=ipa-build fails_before_upload "an .ipa with another build stops the run" export "the .ipa is 1.2.0 (1)"

# --- --rehearse: a dry run on any clean commit, never an upload -------------------------------------------------------------
# A commit that is not pushed, not a release merge commit, holds a changelog.d
# entry, and whose build (7) is not above App Store Connect's highest (7):
# each would stop a real ship, and none may stop a rehearsal.
rm -rf "$T/shiphome"/ShipTest-*
[[ -z "$(ls -A "$T/shiphome" 2>/dev/null)" ]] || bad "test setup: shiphome not empty before --rehearse: $(ls -A "$T/shiphome")"
mkdir -p "$A/changelog.d"; echo "- mid-fold" >"$A/changelog.d/feat-y.md"
echo "branch work" >"$A/branch.txt"; git -C "$A" add -A; git -C "$A" commit -qm "release PR branch, not merged"
RH=$(git -C "$A" rev-parse HEAD)
echo "7 VALID" >"$FAKE_ASC_BUILDS"
R_ASC=$(calls asc); R_UP=$(uploads); R_G=$(calls godot); R_XA=$(calls "xcodebuild archive"); R_XE=$(grep -c -- '-exportArchive' "$FAKE_LOG" || true); R_T=$(calls tests)
ship "$A" --rehearse
if [[ $CODE -eq 0 ]] && grep -q "^ship: report: REHEARSAL: ShipTest 1.2.0 (7), commit ${RH:0:7}, .ipa [0-9.]* MB; nothing was uploaded, tagged, or kept$" <<<"$OUT"; then
  ok "ship --rehearse passes off origin/main, at a non-release commit, with changelog.d entries and a build not above App Store Connect's"
else bad "ship --rehearse (exit $CODE): $(tail -n 5 <<<"$OUT")"; fi
[[ $(calls tests) -eq $((R_T + 1)) && $(calls godot) -gt $R_G && $(calls "xcodebuild archive") -eq $((R_XA + 1)) \
   && $(grep -c -- '-exportArchive' "$FAKE_LOG") -eq $((R_XE + 1)) ]] && ok "ship --rehearse runs the tests, the build, and the export" \
  || bad "ship --rehearse skipped a stage (tests $R_T -> $(calls tests), archive $R_XA -> $(calls "xcodebuild archive"))"
for s in preflight tests build export; do
  grep -q "^ship: $s: passed" <<<"$OUT" || bad "ship --rehearse: no pass line for $s"
done
for s in upload verify tag; do
  grep -q "^ship: $s: skipped (--rehearse)" <<<"$OUT" || bad "ship --rehearse: $s not skipped"
done
[[ $(calls asc) -eq $R_ASC ]] && ok "ship --rehearse never calls App Store Connect" || bad "ship --rehearse called asc.py ($R_ASC -> $(calls asc))"
[[ $(uploads) -eq $R_UP ]] && ok "ship --rehearse never calls the upload tool" || bad "ship --rehearse uploaded ($R_UP -> $(uploads))"
[[ -z "$(ls -A "$T/shiphome")" && ! -e "$T/lock/ship.lock" ]] && ok "ship --rehearse leaves nothing in SHIP_HOME (no .ipa, ship.json, or upload marker) and no lock" \
  || bad "ship --rehearse left: $(cd "$T/shiphome" && find . | head)"
[[ -z "$(git -C "$A" ls-remote --tags origin)" && -z "$(git -C "$A" tag)" ]] && ok "ship --rehearse tags nothing" || bad "ship --rehearse tagged: $(git -C "$A" ls-remote --tags origin)"
# It needs no credentials.
ASC_KEY_ID="" ASC_ISSUER_ID="" ASC_KEY_PATH="" ship "$A" --rehearse
[[ $CODE -eq 0 ]] && grep -q '^ship: export: passed.*signed in with the Xcode account' <<<"$OUT" \
  && ok "ship --rehearse needs no App Store Connect credentials" || bad "ship --rehearse without credentials (exit $CODE): $(tail -n 3 <<<"$OUT")"
# Every other check still runs.
echo stray >"$A/stray.txt"
fails_before_upload "--rehearse still stops on a dirty tree" preflight "uncommitted or untracked" --rehearse
rm "$A/stray.txt"
# rcommit <file> <sed expr>: edit and commit locally (a rehearsal needs no release).
rcommit() { sed -i.bak "$2" "$A/$1" && rm -f "$A/$1.bak"; git -C "$A" add -A; git -C "$A" commit -qm "rehearse: $2"; }
rcommit export_presets.cfg 's/com.example.shiptest/com.example.wrong/'
fails_before_upload "--rehearse still stops on a preset bundle id that differs from app.json" preflight "bundle id" --rehearse
git -C "$A" reset -q --hard "$RH"
rcommit export_presets.cfg 's/min_ios_version="15.0"/min_ios_version="14.0"/'
fails_before_upload "--rehearse still stops on a minimum iOS below 15.0" preflight "below 15.0" --rehearse
git -C "$A" reset -q --hard "$RH"
rcommit project.godot 's/^config\/version=.*/config\/version=""/'
fails_before_upload "--rehearse still stops on a missing version" preflight "version missing" --rehearse
git -C "$A" reset -q --hard "$RH"
FAKE_TEST_EXIT=1 fails_before_upload "--rehearse still stops on failing tests" tests "the tests failed" --rehearse
FAKE_GODOT_BREAK=pack-test fails_before_upload "--rehearse still runs the build checks" build "tests/unit/canvas.gd" --rehearse
FAKE_XCB_BREAK=ipa-build fails_before_upload "--rehearse still checks the exported .ipa" export "the .ipa is 1.2.0 (1)" --rehearse
[[ $(calls asc) -eq $R_ASC && $(uploads) -eq $R_UP && -z "$(ls -A "$T/shiphome")" ]] && ok "ship --rehearse: no failed rehearsal called App Store Connect, uploaded, or kept anything" \
  || bad "ship --rehearse failures: asc $R_ASC -> $(calls asc), uploads $R_UP -> $(uploads), left $(ls -A "$T/shiphome")"
# It cannot be combined with any other mode.
mkdir -p "$T/somefolder"
R_T=$(calls tests); R_G=$(calls godot)
for c in "--rehearse --no-upload" "--no-upload --rehearse" "--rehearse --verify-only" "--verify-only --rehearse" \
         "--rehearse --upload-only $T/somefolder" "--upload-only $T/somefolder --rehearse" "--rehearse --rehearse"; do
  code=0; out=$(env SHIP_HOME="$T/shiphome" SHIP_LOCK_DIR="$T/lock" "$SHIP_BASH" "$K/bin/ship.sh" "$A" $c 2>&1) || code=$?
  [[ $code -eq 2 ]] && grep -q usage <<<"$out" || bad "ship: $c is not refused (exit $code): $out"
done
[[ $(calls asc) -eq $R_ASC && $(uploads) -eq $R_UP && $(calls tests) -eq $R_T && $(calls godot) -eq $R_G ]] && ok "ship: --rehearse with any other mode is a usage error, before anything runs" \
  || bad "ship: a refused --rehearse combination ran something (tests $R_T -> $(calls tests))"
rmdir "$T/somefolder"
git -C "$A" reset -q --hard "$REL_SHOP_OFF"
echo "6 VALID" >"$FAKE_ASC_BUILDS"

# --- a run that stops early with exit 0 is a failure ---------------------------------------------------------------
# A copy of the toolkit whose backend exits 0 in the middle of the build, as
# bash 3.2's unbound-variable abort does: on any bash, the run must end with a
# FAILED line and exit 1, not report success.
mkdir -p "$T/kit"; cp -R "$K/bin" "$K/lib" "$T/kit/"
python3 - "$T/kit/lib/ship-godot.sh" <<'PY2'
import sys
p = sys.argv[1]; s = open(p).read()
assert s.count("backend_build() {\n") == 1
open(p, "w").write(s.replace("backend_build() {\n", "backend_build() {\n  exit 0\n"))
PY2
SHIP_SCRIPT="$T/kit/bin/ship.sh" fails_before_upload "a run that stops early with exit 0 ends FAILED, exit 1" build "stopped early with no reason given" --no-upload
[[ -z "$(ls -A "$T/shiphome")" ]] && ok "ship: the early stop keeps nothing" || bad "ship: early stop left $(ls -A "$T/shiphome")"
rm -rf "$T/kit"

# --- kept builds App Store Connect has passed are deleted at startup ---------------------------------------------------
# kept <folder> <app> <build>: a folder as a --no-upload run keeps it.
kept() { mkdir -p "$T/shiphome/$1"; printf '{"app": "%s", "build": "%s"}\n' "$2" "$3" >"$T/shiphome/$1/ship.json"; }
kept ShipTest-1.1.0-5 ShipTest 5; kept ShipTest-1.1.0-6 ShipTest 6; kept ShipTest-1.3.0-99 ShipTest 99
kept Other-1.0-3 Other 3; mkdir -p "$T/shiphome/ShipTest-no-manifest"
ship "$A" --no-upload
if [[ $CODE -eq 0 && ! -e "$T/shiphome/ShipTest-1.1.0-5" && ! -e "$T/shiphome/ShipTest-1.1.0-6" && -d "$T/shiphome/ShipTest-1.3.0-99" \
      && -d "$T/shiphome/Other-1.0-3" && -d "$T/shiphome/ShipTest-no-manifest" && -f "$T/shiphome/ShipTest-1.2.0-7/ShipTest.ipa" ]] \
   && [[ $(grep -c '^ship: deleting the kept build .*(not above 6, App Store Connect' <<<"$OUT") -eq 2 ]] \
   && grep -q "deleting the kept build $T/shiphome/ShipTest-1.1.0-5 " <<<"$OUT" && grep -q "deleting the kept build $T/shiphome/ShipTest-1.1.0-6 " <<<"$OUT"; then
  ok "ship: deletes this app's kept builds at or below App Store Connect's highest, one line each, and nothing else"
else bad "ship: stale kept builds (exit $CODE): $(ls -A "$T/shiphome"); $(grep deleting <<<"$OUT")"; fi
rm -rf "$T/shiphome"/ShipTest-* "$T/shiphome"/Other-*

# --- --no-upload, then --upload-only sends the same file -----------------------------------------------------------
G0=$(calls godot); X0=$(calls xcodebuild)
ship "$A" --no-upload
KEPT="$T/shiphome/ShipTest-1.2.0-7"
if [[ $CODE -eq 0 && -f "$KEPT/ShipTest.ipa" && -f "$KEPT/ship.json" && $(uploads) -eq 0 ]] && grep -q "kept $KEPT/ShipTest.ipa" <<<"$OUT" \
   && [[ -z "$(git -C "$A" ls-remote --tags origin)" ]]; then ok "ship --no-upload keeps one .ipa and its manifest, uploads nothing, tags nothing"
else bad "ship --no-upload (exit $CODE, uploads $(uploads)): $(tail -n 5 <<<"$OUT")"; fi
for s in preflight tests build export; do
  grep -q "^ship: $s: started" <<<"$OUT" && grep -q "^ship: $s: passed" <<<"$OUT" || bad "ship --no-upload: no start and pass lines for $s"
done
[[ $(ls -A "$T/shiphome" | grep -c .) -eq 1 ]] && ok "ship --no-upload leaves only the kept build in the scratch home" || bad "ship --no-upload left: $(ls -A "$T/shiphome")"
INPUT=$(grep '^godot-input ' "$FAKE_LOG" | tail -n 1)
if grep -q ' project.godot' <<<"$INPUT" && ! grep -q -e 'untracked-from-tests.txt' -e 'imported-by-tests' <<<"$INPUT"; then
  ok "ship: files the tests wrote (untracked or ignored) never reach the build"
else bad "ship: the build saw files the tests wrote: $INPUT"; fi
KEPT_SHA=$(python3 "$K/lib/ship.py" sha256 "$KEPT/ShipTest.ipa")
grep -q "\"sha256\": \"$KEPT_SHA\"" "$KEPT/ship.json" && grep -q "\"commit\": \"$(git -C "$A" rev-parse HEAD)\"" "$KEPT/ship.json" \
  && ok "ship.json records the .ipa's sha256 and the commit" || bad "ship.json: $(cat "$KEPT/ship.json")"
G1=$(calls godot); X1=$(calls xcodebuild)
# A changed .ipa is refused.
cp "$KEPT/ShipTest.ipa" "$T/ipa.orig"; echo tamper >>"$KEPT/ShipTest.ipa"
fails_before_upload "--upload-only refuses an .ipa that changed since it was built" preflight "changed since it was built" --upload-only "$KEPT"
cp "$T/ipa.orig" "$KEPT/ShipTest.ipa"
# A kept build of another commit is refused.
cp "$KEPT/ship.json" "$T/ship.json.orig"; sed -i.bak "s/\"commit\": \"[0-9a-f]*\"/\"commit\": \"$REL\"/" "$KEPT/ship.json"; rm -f "$KEPT/ship.json.bak"
fails_before_upload "--upload-only refuses a build of another commit" preflight "was built from ${REL:0:7}" --upload-only "$KEPT"
cp "$T/ship.json.orig" "$KEPT/ship.json"
# A kept build whose manifest names another version, build, or bundle id is refused.
for c in 'version|1.2.0|1.1.9|the kept .ipa is 1.1.9 (7), the source says 1.2.0 (7)' \
         'build|7|70|the kept .ipa is 1.2.0 (70), the source says 1.2.0 (7)' \
         'bundleId|com.example.shiptest|com.example.other|the kept .ipa is for com.example.other, not com.example.shiptest'; do
  IFS='|' read -r key was now msg <<<"$c"
  sed "s/\"$key\": \"$was\"/\"$key\": \"$now\"/" "$T/ship.json.orig" >"$KEPT/ship.json"
  grep -q "\"$key\": \"$now\"" "$KEPT/ship.json" || bad "test setup: $key not changed in ship.json"
  fails_before_upload "--upload-only refuses a kept build whose $key differs" preflight "$msg" --upload-only "$KEPT"
done
cp "$T/ship.json.orig" "$KEPT/ship.json"
ship "$A" --upload-only "$KEPT"
if [[ $CODE -eq 0 && $(uploads) -eq 1 && "$(cat "$FAKE_UPLOADS")" == "$KEPT_SHA" && $(calls godot) -eq $G1 && $(calls xcodebuild) -eq $X1 ]]; then
  ok "ship --upload-only uploads the identical .ipa and never rebuilds"
else bad "ship --upload-only (exit $CODE, uploads $(uploads), godot $G1 -> $(calls godot), xcodebuild $X1 -> $(calls xcodebuild)): $(tail -n 5 <<<"$OUT")"; fi
[[ ! -e "$KEPT" ]] && ok "ship --upload-only deletes the kept build after it ships" || bad "ship --upload-only left $KEPT"
MK="$T/shiphome/upload-ShipTest.json"
[[ ! -e "$MK" ]] && ok "ship --upload-only deletes the upload marker once the tag is pushed" || bad "ship --upload-only left the marker: $(cat "$MK" 2>/dev/null)"
# marker <version> <build> <commit> [app]: an upload marker as the upload stage writes it.
marker() { python3 "$K/lib/ship.py" marker-write "$MK" "app=${4:-ShipTest}" bundleId=com.example.shiptest "version=$1" "build=$2" "commit=$3" sha256=0123abcd; }
SHIPPED=$(git -C "$A" rev-parse HEAD)
[[ "$(git -C "$T/origin.git" rev-parse refs/tags/v1.2.0 2>/dev/null)" == "$SHIPPED" ]] && ok "ship pushes a v<version> tag on the shipped commit" \
  || bad "ship tag: $(git -C "$T/origin.git" show-ref --tags)"
[[ "$(git -C "$T/origin.git" cat-file -t refs/tags/v1.2.0)" == commit ]] && ok "the tag is lightweight" || bad "the tag is not lightweight"
[[ "$(git -C "$A" rev-parse refs/tags/v1.2.0 2>/dev/null)" == "$SHIPPED" ]] && ok "the local tag matches" || bad "the local tag was not updated"
grep -q "^ship: report: ShipTest 1.2.0 (7), commit ${SHIPPED:0:7}, .ipa [0-9.]* MB, uploaded and VALID, tagged v1.2.0" <<<"$OUT" \
  && ok "the report names app, version, build, commit and .ipa size" || bad "ship report: $(tail -n 3 <<<"$OUT")"
for s in preflight upload verify tag; do
  grep -q "^ship: $s: started" <<<"$OUT" && grep -q "^ship: $s: passed" <<<"$OUT" || bad "ship --upload-only: no start and pass lines for $s"
done

# --- a full run: re-shipping the same version from a new commit moves the tag -------------------------------------------
change_release export_presets.cfg 's/^application\/version="7"/application\/version="8"/' "Release 1.2.0 build 8"
git -C "$T/origin.git" tag v0.9 "$REL"
ship "$A"
NEW=$(git -C "$A" rev-parse HEAD)
if [[ $CODE -eq 0 && "$(git -C "$T/origin.git" rev-parse refs/tags/v1.2.0)" == "$NEW" ]] && grep -q "moving v1.2.0 from ${SHIPPED:0:7} to ${NEW:0:7}" <<<"$OUT"; then
  ok "ship: a re-ship of the same version moves its tag to the new commit"
else bad "ship: re-ship (exit $CODE): $(tail -n 5 <<<"$OUT")"; fi
[[ $(uploads) -eq 2 ]] && ok "ship: a full run builds and uploads once" || bad "ship: full run uploads $(uploads)"
[[ -z "$(ls -A "$T/shiphome")" && ! -e "$T/lock/ship.lock" ]] && ok "ship: a full run leaves no scratch build, no upload marker, and no lock" || bad "ship: left $(ls -A "$T/shiphome" "$T/lock")"
# v0.9 existed before that run, which reached the tag stage and moved v1.2.0.
[[ "$(git -C "$T/origin.git" rev-parse refs/tags/v0.9)" == "$REL" && "$(git -C "$T/origin.git" tag | sort | tr '\n' ' ')" == "v0.9 v1.2.0 " ]] \
  && ok "ship: other tags are never moved" || bad "ship: other tags changed: $(git -C "$T/origin.git" show-ref --tags)"
ship "$A"   # build 8 is now in App Store Connect
[[ $CODE -eq 1 ]] && grep -q 'not higher than 8' <<<"$OUT" && ok "ship: the same build cannot ship twice" || bad "ship: second run of build 8 (exit $CODE)"

# --- upload and verify failures ----------------------------------------------------------------------------------------------
change_release export_presets.cfg 's/^application\/version="8"/application\/version="9"/' "build 9"
B9=$(git -C "$A" rev-parse HEAD)
ship "$A" --no-upload; KEPT="$T/shiphome/ShipTest-1.2.0-9"
code0=$CODE; OUT0=$OUT
K9_SHA=$(python3 "$K/lib/ship.py" sha256 "$KEPT/ShipTest.ipa")
marker 1.2.0 8 "$NEW"   # an earlier upload's marker: the next upload replaces it
FAKE_ALTOOL_EXIT=1 ship "$A" --upload-only "$KEPT"
if [[ $code0 -eq 0 && $CODE -eq 1 ]] && grep -q '^ship: FAILED at upload: the upload failed' <<<"$(tail -n 1 <<<"$OUT")" \
   && grep -q -F "If App Store Connect lists build 9 anyway, run next, with HEAD still at $B9: $K/bin/ship.sh $A --verify-only" <<<"$(tail -n 1 <<<"$OUT")" \
   && [[ "$(git -C "$T/origin.git" rev-parse refs/tags/v1.2.0)" == "$NEW" && -f "$KEPT/ShipTest.ipa" ]]; then
  ok "ship: a failed upload stops before verify and tag, and keeps the --no-upload build for a retry"
else bad "ship: failed upload (exit $code0/$CODE): $(tail -n 3 <<<"$OUT0$OUT")"; fi
python3 - "$MK" "$B9" "$K9_SHA" <<'PY2' && ok "ship: the upload marker is written before the upload tool runs, replacing another build's, with no credential" \
  || bad "ship: upload marker after a failed upload: $(cat "$MK" 2>/dev/null)"
import json, sys
m = json.load(open(sys.argv[1]))
assert m == {"app": "ShipTest", "bundleId": "com.example.shiptest", "version": "1.2.0", "build": "9",
             "commit": sys.argv[2], "sha256": sys.argv[3]}, m
PY2
B=$(uploads)
FAKE_PROCESSED_STATE=PROCESSING ship "$A" --upload-only "$KEPT"
if [[ $CODE -eq 1 ]] && grep -q '^ship: FAILED at verify: build 9 not VALID after [0-9]* s; last state seen: PROCESSING' <<<"$(tail -n 1 <<<"$OUT")" \
   && grep -q -F "run next, with HEAD still at $B9: $K/bin/ship.sh $A --verify-only" <<<"$(tail -n 1 <<<"$OUT")" \
   && ! grep -q -e "--prepare-only" <<<"$(tail -n 1 <<<"$OUT")" \
   && [[ $(uploads) -eq $((B + 1)) && "$(git -C "$T/origin.git" rev-parse refs/tags/v1.2.0)" == "$NEW" ]]; then
  ok "ship: an --upload-only retry after a failed upload uploads; verify times out with the last state it saw, and does not tag"
else bad "ship: retry and verify timeout (exit $CODE, uploads $B -> $(uploads)): $(tail -n 3 <<<"$OUT")"; fi
# --verify-only finishes that run once App Store Connect shows the build VALID.
FAKE_PROCESSED_STATE=PROCESSING fails_before_upload "--verify-only still times out while the build is processing" verify "build 9 not VALID" --verify-only
[[ "$(git -C "$T/origin.git" rev-parse refs/tags/v1.2.0)" == "$NEW" ]] || bad "--verify-only tagged a build that was not VALID"
grep -q "\"commit\": \"$B9\"" "$MK" 2>/dev/null && ok "ship: the upload marker survives a failed run and both startup sweeps" || bad "ship: the marker is gone after a failed --verify-only"
sed -i.bak 's/^9 PROCESSING$/9 VALID/' "$FAKE_ASC_BUILDS"; rm -f "$FAKE_ASC_BUILDS.bak"
mkdir -p "$KEPT"; cp "$T/ship.json.orig" "$KEPT/ship.json"   # a kept build of 1.2.0 (9) still lying around
sed -i.bak 's/"build": "7"/"build": "9"/' "$KEPT/ship.json"; rm -f "$KEPT/ship.json.bak"
B=$(uploads); G0=$(calls godot); X0=$(calls xcodebuild); TS0=$(calls tests)
ship "$A" --verify-only
if [[ $CODE -eq 0 && $(uploads) -eq $B && $(calls godot) -eq $G0 && $(calls xcodebuild) -eq $X0 && $(calls tests) -eq $TS0 ]] \
   && [[ "$(git -C "$T/origin.git" rev-parse refs/tags/v1.2.0)" == "$B9" && ! -e "$KEPT" && ! -e "$MK" ]] \
   && grep -q "^ship: deleting the kept build $KEPT (not above 9, App Store Connect's highest)" <<<"$OUT" \
   && grep -q "^ship: report: ShipTest 1.2.0 (9), commit ${B9:0:7}, uploaded earlier, VALID, tagged v1.2.0 (--verify-only)" <<<"$OUT"; then
  ok "ship --verify-only verifies, tags, and reports the commit uploaded, with no tests, build, or upload; its kept folder goes at startup, the marker after the tag"
else bad "ship --verify-only (exit $CODE, uploads $B -> $(uploads)): $(tail -n 5 <<<"$OUT"); kept: $(ls -A "$T/shiphome")"; fi
for s in tests build export upload; do
  grep -q "^ship: $s: skipped (--verify-only" <<<"$OUT" || bad "ship --verify-only: $s not skipped"
done
for s in preflight verify tag; do
  grep -q "^ship: $s: passed" <<<"$OUT" || bad "ship --verify-only: no pass line for $s"
done
# Nothing but the upload marker ties HEAD to what went up. A later release
# commit that leaves version and build alone must not take the tag.
echo "notes" >"$A/notes.txt"; release "Release 1.2.0 notes, build unchanged"
fails_before_upload "--verify-only with no upload marker refuses a later commit of a build already tagged" preflight "no upload marker" --verify-only
[[ "$(git -C "$T/origin.git" rev-parse refs/tags/v1.2.0)" == "$B9" ]] && ok "ship: that refusal leaves v1.2.0 where it was" || bad "ship: --verify-only moved v1.2.0 with no marker"
marker 1.2.0 9 "$B9"   # as if build 9's tag had never been pushed
fails_before_upload "--verify-only refuses a commit other than the one uploaded" preflight "the last upload started was of commit ${B9:0:7}, but HEAD is" --verify-only
[[ "$(git -C "$T/origin.git" rev-parse refs/tags/v1.2.0)" == "$B9" && -f "$MK" ]] && ok "ship: that refusal leaves v1.2.0 and the marker alone" || bad "ship: --verify-only of another commit moved v1.2.0 or the marker"
marker 1.2.0 9 "$(git -C "$A" rev-parse HEAD)" Other
fails_before_upload "--verify-only refuses another app's upload marker" preflight "the upload marker is for Other" --verify-only
marker 1.2.0 9 "$B9"
change_release project.godot 's/^config\/version="1.2.0"/config\/version="1.3.0"/' "Release 1.3.0, build not bumped"
fails_before_upload "--verify-only refuses a new version whose build was not bumped" preflight "the last upload started was 1.2.0 (9), the source says 1.3.0 (9)" --verify-only
rm -f "$MK"
fails_before_upload "--verify-only refuses a new version whose build was not bumped, with no marker" preflight "no upload marker" --verify-only
[[ -z "$(git -C "$T/origin.git" tag -l v1.3.0)" ]] && ok "ship: the unbumped 1.3.0 gets no tag" || bad "ship: v1.3.0 was pushed"
change_release project.godot 's/^config\/version="1.3.0"/config\/version="1.2.0"/' "restore 1.2.0"
change_release export_presets.cfg 's/^application\/version="9"/application\/version="12"/' "build 12"
marker 1.2.0 12 "$(git -C "$A" rev-parse HEAD)"   # past the marker check, to reach App Store Connect's
fails_before_upload "--verify-only refuses a build App Store Connect does not list" preflight "App Store Connect does not list build 12" --verify-only
echo "12 VALID" >>"$FAKE_ASC_BUILDS"; echo "12 VALID" >>"$FAKE_ASC_BUILDS"
fails_before_upload "--verify-only refuses a build listed more than once" preflight "lists build 12 2 times" --verify-only
sed -i.bak '/^12 VALID$/d' "$FAKE_ASC_BUILDS"; rm -f "$FAKE_ASC_BUILDS.bak"
code=0; out=$("$SHIP_BASH" "$K/bin/ship.sh" "$A" --no-upload --verify-only 2>&1) || code=$?
[[ $code -eq 2 ]] && grep -q usage <<<"$out" && ok "ship: --verify-only with another mode is a usage error" || bad "ship: --no-upload --verify-only (exit $code)"
change_release export_presets.cfg 's/^application\/version="12"/application\/version="13"/' "build 13"
FAKE_PROCESSED_STATE=INVALID ship "$A"
[[ $CODE -eq 1 ]] && grep -q 'FAILED at verify: App Store Connect processed build 13 as INVALID' <<<"$OUT" && ok "ship: an INVALID build fails verify at once" \
  || bad "ship: INVALID (exit $CODE): $(tail -n 3 <<<"$OUT")"
rm -rf "$T/shiphome"/ShipTest-*

# --- the lock ---------------------------------------------------------------------------------------------------------------------
change_release export_presets.cfg 's/^application\/version="13"/application\/version="14"/' "build 14"
mkdir -p "$T/lock/ship.lock"; sleep 60 & LIVE_PID=$!; echo "$LIVE_PID" >"$T/lock/ship.lock/pid"; echo "Other /x" >"$T/lock/ship.lock/app"
B=$(uploads); ship "$A"
if [[ $CODE -eq 1 ]] && grep -q "FAILED at setup: another ship is running (pid $LIVE_PID, Other /x)" <<<"$OUT" && [[ $(uploads) -eq $B && -d "$T/lock/ship.lock" ]] \
   && [[ "$(cat "$T/lock/ship.lock/pid")" == "$LIVE_PID" ]]; then ok "ship: a second ship stops while one is running, and leaves its lock alone"
else bad "ship: live lock (exit $CODE): $(tail -n 3 <<<"$OUT")"; fi
kill "$LIVE_PID" 2>/dev/null; wait "$LIVE_PID" 2>/dev/null || true; LIVE_PID=""
( exit 0 ) & DEAD=$!; wait $DEAD; echo $DEAD >"$T/lock/ship.lock/pid"
mkdir -p "$T/shiphome/run-ShipTest.killed"; echo junk >"$T/shiphome/run-ShipTest.killed/big"
ship "$A" --no-upload
if [[ $CODE -eq 0 ]] && grep -q 'taking over a lock left by a ship that is gone' <<<"$OUT" && [[ ! -e "$T/lock/ship.lock" && ! -e "$T/shiphome/run-ShipTest.killed" ]]; then
  ok "ship: takes over a dead ship's lock and deletes its scratch folder"
else bad "ship: dead lock (exit $CODE): $(tail -n 3 <<<"$OUT")"; fi
rm -rf "$T/shiphome"/ShipTest-*

# --- export signs in with the key, and falls back to the Xcode account ----------------------------------------------------------
git -C "$A" status --porcelain | grep -q . && { git -C "$A" add -A; git -C "$A" commit -qm "tidy before export tests"; }
E0=$(grep -c -- '-exportArchive' "$FAKE_LOG" || true)
ship "$A" --rehearse
LASTX=$(grep -- '-exportArchive' "$FAKE_LOG" | tail -n 1)
if [[ $CODE -eq 0 && $(grep -c -- '-exportArchive' "$FAKE_LOG") -eq $((E0 + 1)) ]] && grep -q -- '-authenticationKeyPath' <<<"$LASTX"; then
  ok "ship: the export signs in with the App Store Connect key"
else bad "ship: export did not use the key (exit $CODE): $(tail -n 5 <<<"$OUT")"; fi
E0=$(grep -c -- '-exportArchive' "$FAKE_LOG" || true)
FAKE_XCB_BREAK=export-key-denied ship "$A" --rehearse
LASTX=$(grep -- '-exportArchive' "$FAKE_LOG" | tail -n 1)
if [[ $CODE -eq 0 && $(grep -c -- '-exportArchive' "$FAKE_LOG") -eq $((E0 + 2)) ]] && ! grep -q -- '-authenticationKeyPath' <<<"$LASTX" \
   && grep -q '^ship: export: passed.*signed in with the Xcode account' <<<"$OUT"; then
  ok "ship: a key that cannot sign falls back to the Xcode account"
else bad "ship: no fallback when the key cannot sign (exit $CODE): $(tail -n 5 <<<"$OUT")"; fi

# A separate signing key (ASC_SIGNING_CONFIG) is the one the export uses.
cp "$ASC_KEY_PATH" "$T/AuthKey_SIGNKEY99.p8"
printf '{"key_id": "SIGNKEY99", "issuer_id": "%s", "key_path": "%s"}\n' "$ASC_ISSUER_ID" "$T/AuthKey_SIGNKEY99.p8" >"$T/signing.json"
ASC_SIGNING_CONFIG="$T/signing.json" ship "$A" --rehearse
LASTX=$(grep -- '-exportArchive' "$FAKE_LOG" | tail -n 1)
if [[ $CODE -eq 0 ]] && grep -q 'export: passed.*signed in with the App Store Connect key' <<<"$OUT" && grep -q -- '-authenticationKeyID SIGNKEY99' <<<"$LASTX" && ! grep -q -F -- "-authenticationKeyID $ASC_KEY_ID" <<<"$LASTX"; then
  ok "ship: the export uses the separate signing key when one is configured"
else bad "ship: export ignored the signing key (exit $CODE): $(tail -n 5 <<<"$OUT")"; fi
# Both sign-ins failing shows xcodebuild's output (its command line included): scrubbed, and with the key attempt's error last.
ASC_SIGNING_CONFIG="$T/signing.json" FAKE_XCB_BREAK=export-fail ship "$A" --rehearse
if [[ $CODE -ne 0 ]] && grep -q 'Command line invocation' <<<"$OUT" && grep -q -F -- '-authenticationKeyID [redacted]' <<<"$OUT" \
   && grep -q 'both sign-ins failed; the key attempt said: .*EXPORT FAILED' <<<"$OUT" && ! grep -q -F -e "SIGNKEY99" -e "$T/signing.json" <<<"$OUT"; then
  ok "ship: a failed export shows xcodebuild's command line with the key's values scrubbed, and the key attempt's error"
else bad "ship: failed-export output (exit $CODE): $(tail -n 6 <<<"$OUT")"; fi
# An export error line far from the end of the output is still shown; the export still tries the Xcode account.
E0=$(grep -c -- '-exportArchive' "$FAKE_LOG" || true)
FAKE_XCB_BREAK=export-noisy-fail ship "$A" --rehearse
if [[ $CODE -ne 0 && $(grep -c -- '-exportArchive' "$FAKE_LOG") -eq $((E0 + 2)) ]] \
   && grep -q "^    | error: exportArchive: The data couldn't be read" <<<"$OUT"; then
  ok "ship: a failed export shows its error lines from the whole output, after trying both sign-ins"
else bad "ship: export error lines (exit $CODE): $(tail -n 6 <<<"$OUT")"; fi
# A signing key that is configured but cannot be loaded stops the export; it is not a silent fall back.
echo '{broken' >"$T/signing-broken.json"
E0=$(grep -c -- '-exportArchive' "$FAKE_LOG" || true)
ASC_SIGNING_CONFIG="$T/signing-broken.json" ship "$A" --rehearse
if [[ $CODE -ne 0 && $(grep -c -- '-exportArchive' "$FAKE_LOG") -eq $E0 ]] && grep -q "App Store Connect key could not be loaded" <<<"$OUT"; then
  ok "ship: a broken signing.json stops the export with that reason"
else bad "ship: broken signing.json (exit $CODE): $(tail -n 5 <<<"$OUT")"; fi
grep -q -F "SIGNKEY99" "$ALL_OUT" && bad "ship: the signing key id was printed" || ok "ship: the signing key id is not printed"

# --- prepare: App Store Connect writes from the Ship Card -------------------------------------------------------------
# The Ship Card is the release PR's description; the fake gh serves it.
# set_card <body file> [crlf]: the fake gh's answer for HEAD's release PR.
set_card() {
  python3 - "$1" "$(git -C "$A" rev-parse HEAD)" "$FAKE_GH_VIEW" "${2:-}" <<'PY2'
import json, sys
body = open(sys.argv[1], encoding="utf-8").read()
if sys.argv[4] == "crlf":
    body = body.replace("\n", "\r\n")
json.dump({"number": 77, "body": body, "mergeCommit": {"oid": sys.argv[2]}}, open(sys.argv[3], "w"))
PY2
  set_edits null
}
# set_edits <lastEditedAt|null> [editedAt...]: the fake gh's edit history of
# the release PR's description, merged at 2026-12-16T10:00:00Z.
MERGED_AT="2026-12-16T10:00:00Z"
set_edits() {
  python3 - "$FAKE_GH_EDITS" "$MERGED_AT" "$@" <<'PY2'
import json, sys
last = None if sys.argv[3] == "null" else sys.argv[3]
nodes = [{"editedAt": t} for t in sys.argv[4:]]
json.dump({"data": {"repository": {"pullRequest": {"number": 77, "mergedAt": sys.argv[2], "lastEditedAt": last,
          "userContentEdits": {"totalCount": len(nodes), "nodes": nodes}}}}}, open(sys.argv[1], "w"))
PY2
}
CARDS="$T/cards"; mkdir -p "$CARDS"
# The approved text, with what a shell or a flag parser would mangle: quotes,
# an emoji, a $, a backslash, a leading dash, and a line that looks like --yes.
cat >"$CARDS/wn.txt" <<'EOF'
- New: a "quoted" word, an 'apostrophe', and a rocket 🚀
  $HOME stays as typed, and so does a back\slash.
--yes is only text here.
EOF
printf '%s' "$(cat "$CARDS/wn.txt")" >"$CARDS/wn.exact"   # no final newline, as the card gives it
cat >"$CARDS/wt.txt" <<'EOF'
1. Water the tomatoes; check the timer.
2. Settings -> Units: switch to litres.
EOF
printf '%s' "$(cat "$CARDS/wt.txt")" >"$CARDS/wt.exact"
# good_card <file>: a card in the shape the real ones have, with a decoy
# heading inside a code block that must be ignored.
good_card() {
  { printf '# Ship Card: ShipTest 1.2.0\n\nIntro.\n\n```text\n## What'"'"'s New (App Store)\nnot this one\n```\n\n'
    printf "## What's New (App Store)\n\n"; cat "$CARDS/wn.txt"
    printf "\n### What to Test (TestFlight)\n"; cat "$CARDS/wt.txt"
    printf '\n## QA cards\n- TODO: a card (outside the two sections, so not checked)\n'; } >"$1"
}
good_card "$CARDS/good.md"
asc_writes() { grep -c -E '^asc (create-version|set-whats-new|attach-build|set-what-to-test|submit) ' "$FAKE_LOG" || true; }

# Card checks, straight through lib/ship.py: each stops with one line and writes nothing.
SHA_NOW=$(git -C "$A" rev-parse HEAD)
card_fails() {  # card_fails <label> <body file> <reason pattern> [crlf]
  set_card "$2" "${4:-}"; rm -rf "$T/cardout"; mkdir -p "$T/cardout"
  local code=0 out; out=$(python3 "$K/lib/ship.py" card "$FAKE_GH_VIEW" "$SHA_NOW" "$T/cardout" 2>&1) || code=$?
  if [[ $code -eq 1 && $(grep -c . <<<"$out") -eq 1 ]] && grep -q -- "$3" <<<"$out" && [[ -z "$(ls -A "$T/cardout")" ]]; then ok "card: $1"
  else bad "card: $1 (exit $code): $out"; fi
}
variant() {  # variant <name> <python expression on s, the good card's text>
  python3 - "$CARDS/good.md" "$CARDS/$1.md" "$2" <<'PY2'
import sys
s = open(sys.argv[1], encoding="utf-8").read()
out = eval(sys.argv[3])
assert out != s, "variant changed nothing"
open(sys.argv[2], "w", encoding="utf-8").write(out)
PY2
}
WN="## What's New (App Store)"; WT="### What to Test (TestFlight)"
variant no-wn "s.replace(\"$WN\n\", \"## What is new\n\")";                card_fails "no What's New heading" "$CARDS/no-wn.md" 'no "What.s New (App Store)" heading'
variant no-wt "s.replace(\"$WT\n\", \"## Testing notes\n\")";             card_fails "no What to Test heading" "$CARDS/no-wt.md" 'no "What to Test (TestFlight)" heading'
variant dup-wn "s + \"\n$WN\nmore\n\"";                                   card_fails "a duplicated What's New" "$CARDS/dup-wn.md" '2 "What.s New (App Store)" headings'
variant dup-wt "s + \"\n## What to Test (TestFlight)\nmore\n\"";          card_fails "a duplicated What to Test" "$CARDS/dup-wt.md" '2 "What to Test (TestFlight)" headings'
variant empty-wn "s.replace(open(\"$CARDS/wn.txt\").read(), \"\n  \n\")"; card_fails "an empty What's New" "$CARDS/empty-wn.md" 'New (App Store)" section is empty'
variant empty-wt "s.replace(open(\"$CARDS/wt.txt\").read(), \"\")";      card_fails "an empty What to Test" "$CARDS/empty-wt.md" 'Test (TestFlight)" section is empty'
variant tbd "s.replace(\"check the timer\", \"check the timer TBD\")";                card_fails "a TBD placeholder" "$CARDS/tbd.md" 'still has a placeholder (TBD)'
variant todo "s.replace(\"a rocket\", \"a rocket (todo)\")";              card_fails "a todo placeholder" "$CARDS/todo.md" 'still has a placeholder (todo)'
variant long "s.replace(\"--yes is only text here.\", \"x\" * 4000)";     card_fails "What's New over 4000 characters" "$CARDS/long.md" "What's New is [0-9]* characters; App Store Connect allows 4000"
variant sub "s.replace(\"--yes is only\", \"#### Fixed\n--yes is only\")"; card_fails "a sub-heading inside a section" "$CARDS/sub.md" 'has a sub-heading in it ("Fixed")'
variant fence "s.replace(\"--yes is only\", \"~~~\ncode\n~~~\n--yes is only\")"; card_fails "a code block inside a section" "$CARDS/fence.md" 'has a code block'
variant rule "s.replace(\"--yes is only\", \"---\n--yes is only\")";      card_fails "a horizontal rule inside a section" "$CARDS/rule.md" 'horizontal rule'
variant bold "s.replace(\"a rocket\", \"a **rocket**\")";                 card_fails "bold Markdown" "$CARDS/bold.md" 'bold Markdown'
variant comment "s.replace(\"check the timer.\", \"check the timer. <!-- hidden -->\")"; card_fails "a hidden HTML comment" "$CARDS/comment.md" 'an HTML comment'
variant link "s.replace(\"a rocket\", \"a [rocket](https://example.com)\")"; card_fails "a Markdown link" "$CARDS/link.md" 'a Markdown link'
# Markup GitHub would render, each on line 14 of the description (inside
# What's New, just before "--yes is only text here."); the line is named.
# insert <name> <text>: the good card with <text> (a line or more) there.
insert() {
  python3 - "$CARDS/good.md" "$CARDS/$1.md" "$2" <<'PY2'
import sys
s = open(sys.argv[1], encoding="utf-8").read()
assert "--yes is only text here." in s
open(sys.argv[2], "w", encoding="utf-8").write(s.replace("--yes is only text here.", sys.argv[3] + "\n--yes is only text here."))
PY2
}
while IFS='|' read -r name what text; do
  insert "m-$name" "$(printf '%b' "$text")"
  card_fails "$what is refused, naming its line" "$CARDS/m-$name.md" "has $what.* on line 14 of the description"
done <<'LIST'
tag|HTML|See <b>this</b> now.
details|HTML|<details>
close|HTML|Done.</p>
bang|HTML|<!doctype html>
task-open|a task-list box|- [ ] Water the beds
task-x|a task-list box|* [x] Sow the seeds
task-X|a task-list box|1. [X] Check the timer
entity-name|an HTML entity|Tips &amp; tricks
entity-dec|an HTML entity|A brace &#123; here
entity-hex|an HTML entity|A sprout &#x1F331; here
strike|strikethrough Markdown|The ~~old~~ timer
quote|a block quote|> Quoted from the forum
quote-indent|a block quote|  > Quoted, indented
table|a table row|| Plant | Days |
table-sep|a table separator|---|---
table-sep2|a table separator| :--- | ---: 
escape-dot|a Markdown backslash escape|1\\. is not a list
escape-star|a Markdown backslash escape|\\*not emphasis\\*
escape-under|a Markdown backslash escape|snake\\_case
emph-star|Markdown emphasis (\*text\*)|An *italic* word
emph-intra|Markdown emphasis (\*text\*)|Five*three*two
emph-under|Markdown emphasis (_text_)|An _italic_ word
LIST
insert m-emph-lines $'*Starts here\nand ends here*'
card_fails "*emphasis* over two lines of a paragraph is refused, naming the line it starts on" "$CARDS/m-emph-lines.md" 'Markdown emphasis (\*text\*) on line 14 of'
variant m-wt "s.replace(\"2. Settings\", \"2. Settings <i>now</i>\")"
card_fails "markup in What to Test is refused, naming its line" "$CARDS/m-wt.md" '"What to Test (TestFlight)" has HTML.* on line 18 of the description'
# Ordinary store text is not markup: each passes and comes out exactly as written.
card_passes() {  # card_passes <label> <body file> <line expected in What's New>
  set_card "$2"; rm -rf "$T/cardout"; mkdir -p "$T/cardout"
  local code=0 out; out=$(python3 "$K/lib/ship.py" card "$FAKE_GH_VIEW" "$SHA_NOW" "$T/cardout" 2>&1) || code=$?
  if [[ $code -eq 0 ]] && grep -q -x -F -- "$3" "$T/cardout/whats-new.txt"; then ok "card: $1 passes"
  else bad "card: $1 is refused or changed (exit $code): $out"; fi
}
while IFS='|' read -r name text; do
  insert "p-$name" "$text"
  card_passes "plain text: $text" "$CARDS/p-$name.md" "$text"
done <<'LIST'
dash|- A plain dash bullet
dot|• A dot bullet
num|3. A numbered item
num-paren|4) Another numbered item
amp|Tips & tricks for the garden
amp-words|Salt & pepper, rock & roll
times|5 * 3 = 15
times-two|2 * 3 * 4 = 24
snake|snake_case_word stays as typed
snakes|my_file and your_file
star-end|Free for a week*
star-start|*Terms apply.
under-lone|Use _ as a blank
heart|I <3 the new beds
less|If a < b, the timer wins
greater|Watering 10 > 5 times a week
arith|2 + 2 = 4, 10 - 3 = 7, 6 / 2 = 3
emoji|Fresh look 🌱🎉
url|See https://example.com/help/getting_started?a=1&b=2 for more
path|Saved in C:\Users\garden
LIST
set_card "$CARDS/good.md"
python3 - "$FAKE_GH_VIEW" <<'PY2'
import json, sys
d = json.load(open(sys.argv[1])); d["mergeCommit"]["oid"] = "0" * 40; json.dump(d, open(sys.argv[1], "w"))
PY2
cp "$FAKE_GH_VIEW" "$T/other-pr.json"
code=0; out=$(python3 "$K/lib/ship.py" card "$T/other-pr.json" "$SHA_NOW" "$T/cardout" 2>&1) || code=$?
[[ $code -eq 1 ]] && grep -q "was merged as 0000000, not HEAD ${SHA_NOW:0:7}" <<<"$out" && ok "card: a PR merged as another commit is refused" || bad "card: other merge commit (exit $code): $out"
# The good card, with Windows line endings: the text comes out with plain ones, byte for byte.
set_card "$CARDS/good.md" crlf; rm -rf "$T/cardout"; mkdir -p "$T/cardout"
python3 "$K/lib/ship.py" card "$FAKE_GH_VIEW" "$SHA_NOW" "$T/cardout" >/dev/null
cmp -s "$T/cardout/whats-new.txt" "$CARDS/wn.exact" && cmp -s "$T/cardout/what-to-test.txt" "$CARDS/wt.exact" \
  && ok "card: both sections come out exactly as written (Windows line endings read as plain ones)" || bad "card: text changed: $(od -c "$T/cardout/whats-new.txt" | head -3)"
# "Already set" comes from asc.py's --status-file, which the real asc.py
# writes (tests/test_asc.py); ship.sh never reads it from asc.py's output.
grep -q -- "--status-file" "$K/bin/asc.py" && ! grep -q -E "grep[^|]*already (matches|attached)" "$K/bin/ship.sh" \
  && ok "prepare: ship.sh decides 'already set' from asc.py's --status-file, never its output" || bad "prepare: ship.sh still reads asc.py's output for 'already set'"
# The editable version states are asc.py's EDITABLE_STATES alone.
EXPECT_ED=$(cd "$K/bin" && PYTHONDONTWRITEBYTECODE=1 python3 -c 'import asc; print(" ".join(asc.EDITABLE_STATES))')
GOT_ED=""; for st in $EXPECT_ED READY_FOR_DISTRIBUTION WAITING_FOR_REVIEW; do GOT_ED="$GOT_ED $st=$(python3 "$K/lib/ship.py" editable "$st")"; done
if [[ -n "$EXPECT_ED" && "$GOT_ED" == "$(for st in $EXPECT_ED; do printf ' %s=yes' "$st"; done) READY_FOR_DISTRIBUTION=no WAITING_FOR_REVIEW=no" ]] \
   && ! grep -q -e METADATA_REJECTED -e DEVELOPER_REJECTED -e INVALID_BINARY "$K/bin/ship.sh"; then
  ok "prepare: the editable version states come from asc.py's EDITABLE_STATES only, not a copy in ship.sh"
else bad "prepare: editable states: $GOT_ED; ship.sh: $(grep -n -e METADATA_REJECTED "$K/bin/ship.sh")"; fi

# asc-version-state reads asc.py versions' table: the exact version and platform, NONE, or an error for two rows.
VT=$'VERSION  PLATFORM  STATE                   RELEASE  CREATED\n1.2.0    MAC_OS    READY_FOR_DISTRIBUTION  MANUAL   x\n1.2.0    IOS       PREPARE_FOR_SUBMISSION  MANUAL   x\n1.2.01   IOS       READY_FOR_DISTRIBUTION  MANUAL   x'
[[ "$(python3 "$K/lib/ship.py" asc-version-state 1.2.0 IOS <<<"$VT")" == PREPARE_FOR_SUBMISSION && "$(python3 "$K/lib/ship.py" asc-version-state 1.2 IOS <<<"$VT")" == NONE ]] \
  && ok "asc-version-state: the exact version on that platform, or NONE" || bad "asc-version-state: $(python3 "$K/lib/ship.py" asc-version-state 1.2.0 IOS <<<"$VT" 2>&1)"
code=0; out=$(python3 "$K/lib/ship.py" asc-version-state 1.2.0 IOS <<<"$VT"$'\n1.2.0    IOS       READY_FOR_DISTRIBUTION  MANUAL   x' 2>&1) || code=$?
[[ $code -eq 1 ]] && grep -q 'lists IOS version 1.2.0 2 times' <<<"$out" && ok "asc-version-state: a version listed twice is an error" || bad "asc-version-state twice (exit $code): $out"
code=0; out=$(python3 "$K/lib/ship.py" asc-version-state 1.2.0 IOS <<<"HTTP 401" 2>&1) || code=$?
[[ $code -eq 1 ]] && grep -q 'other than its table' <<<"$out" && ok "asc-version-state: anything but the table is an error" || bad "asc-version-state not a table (exit $code): $out"

# Usage: --prepare only on a full ship; --step only with --prepare-only.
mkdir -p "$T/somefolder"
U_T=$(calls tests); U_A=$(calls asc); U_G=$(grep -c '^gh ' "$FAKE_LOG" || true)
for c in "--prepare --rehearse" "--rehearse --prepare" "--prepare --no-upload" "--prepare --verify-only" \
         "--prepare --upload-only $T/somefolder" "--prepare --prepare-only" "--prepare-only --prepare" "--prepare --prepare" \
         "--prepare-only --rehearse" "--prepare-only --no-upload" "--prepare-only --verify-only" "--prepare-only --prepare-only" \
         "--step whats-new" "--prepare --step whats-new" "--prepare --step what-to-test" "--prepare-only --step submit" \
         "--prepare-only --step" "--prepare-only --step whats-new --step attach-build" \
         "--accept-card-edit" "--rehearse --accept-card-edit" "--no-upload --accept-card-edit" "--verify-only --accept-card-edit" \
         "--upload-only $T/somefolder --accept-card-edit" "--prepare-only --accept-card-edit --accept-card-edit"; do
  code=0; out=$(env SHIP_HOME="$T/shiphome" SHIP_LOCK_DIR="$T/lock" "$SHIP_BASH" "$K/bin/ship.sh" "$A" $c 2>&1) || code=$?
  [[ $code -eq 2 ]] && grep -q usage <<<"$out" || bad "ship: $c is not refused (exit $code): $out"
done
rmdir "$T/somefolder"
[[ $(calls tests) -eq $U_T && $(calls asc) -eq $U_A && $(grep -c '^gh ' "$FAKE_LOG" || true) -eq $U_G ]] \
  && ok "ship: --prepare with another mode, --prepare-only with another mode, a bad or lone --step, and --accept-card-edit outside --prepare and --prepare-only are usage errors, before anything runs" \
  || bad "ship: a refused prepare combination ran something"

# A full ship with --prepare: build 15, with appleId and locale in app.json.
python3 - "$A/.claude/app.json" <<'PY2'
import json, sys
cfg = json.load(open(sys.argv[1])); cfg["ship"]["appleId"] = "1234567890"; cfg["ship"]["locale"] = "en-US"
json.dump(cfg, open(sys.argv[1], "w"), indent=2)
PY2
change_release export_presets.cfg 's/^application\/version="14"/application\/version="15"/' "Release 1.2.0 build 15"
B15=$(git -C "$A" rev-parse HEAD)
# A bad card stops a --prepare ship at preflight: nothing built, uploaded, or written.
set_card "$CARDS/tbd.md"
G0=$(calls godot); W0=$(asc_writes)
fails_before_upload "--prepare with a card that does not parse stops at preflight" preflight "still has a placeholder (TBD)" --prepare
[[ $(calls godot) -eq $G0 && $(asc_writes) -eq $W0 ]] && ok "ship --prepare: a bad card stops it before the build and any write" || bad "ship --prepare: built or wrote with a bad card"
FAKE_GH_VIEW_FAIL=1 fails_before_upload "--prepare when gh cannot read the release PR stops at preflight" preflight "could not read release PR #[0-9]* with gh" --prepare
set_card "$CARDS/good.md"
: >"$FAKE_ASC_ENV"
L0=$(wc -l <"$FAKE_LOG"); U0=$(uploads)
ASC_SIGNING_CONFIG="$T/signing.json" ship "$A" --prepare
NEWLOG=$(tail -n +$((L0 + 1)) "$FAKE_LOG")
if [[ $CODE -eq 0 && $(uploads) -eq $((U0 + 1)) && "$(git -C "$T/origin.git" rev-parse refs/tags/v1.2.0)" == "$B15" ]] \
   && grep -q '^ship: prepare: passed' <<<"$OUT"; then ok "ship --prepare: uploads, verifies, tags, then prepares"
else bad "ship --prepare (exit $CODE): $(tail -n 8 <<<"$OUT")"; fi
ORDER=$(grep -E '^asc (versions|create-version|set-whats-new|attach-build|set-what-to-test|submit) ' <<<"$NEWLOG" | cut -d' ' -f2 | tr '\n' ' ')
[[ "$ORDER" == "versions create-version set-whats-new attach-build set-what-to-test " ]] && ok "ship --prepare: reads the versions, then creates the version, sets What's New, attaches the build, sets What to Test, in that order" \
  || bad "ship --prepare: write order: $ORDER"
[[ $(grep -E '^asc (create-version|set-whats-new|attach-build|set-what-to-test) ' <<<"$NEWLOG" | grep -c -E -- ' --yes( --status-file [^ ]+)?$') -eq 4 ]] && ok "ship --prepare: each write is sent with --yes" || bad "ship --prepare: writes without --yes: $NEWLOG"
STAGES=$(grep -E '^ship: (tag: passed|prepare: started|prepare: passed|report: ShipTest)' <<<"$OUT" | sed -E 's/^ship: ([a-z]+: [a-zA-Z]+).*/\1/' | tr '\n' '|')
[[ "$STAGES" == "tag: passed|prepare: started|prepare: passed|report: ShipTest|" ]] && ok "ship --prepare: prepare runs after the tag and before the report" || bad "ship --prepare: stage order $STAGES"
cmp -s "$FAKE_ASC_STATE/whats-new-1.2.0" "$CARDS/wn.exact" && ok "ship --prepare: What's New reaches asc.py byte for byte (quotes, emoji, \$, backslash, leading dash, a line like --yes)" \
  || bad "ship --prepare: What's New changed: $(od -c "$FAKE_ASC_STATE/whats-new-1.2.0" | head -4)"
grep -q -- "^asc set-whats-new com.example.shiptest 1.2.0 --file .* --locale en-US --yes --status-file [^ ]*$" <<<"$NEWLOG" && ok "ship --prepare: ship.locale is passed to set-whats-new" || bad "ship --prepare: locale: $(grep set-whats-new <<<"$NEWLOG")"
[[ "$(cat "$FAKE_ASC_STATE/attached-1.2.0")" == 15 ]] && ok "ship --prepare: attaches the shipped build" || bad "ship --prepare: attached $(cat "$FAKE_ASC_STATE/attached-1.2.0")"
EXPECT_SHOWN=$(sed 's/^/    | /' "$CARDS/wn.txt")
grep -q -F -- "$EXPECT_SHOWN" <<<"$OUT" && [[ $(grep -n -F -- "    | --yes is only text here." <<<"$OUT" | head -n 1 | cut -d: -f1) -lt $(grep -n '^ship: prepare: whats-new: set' <<<"$OUT" | cut -d: -f1) ]] \
  && ok "ship --prepare: prints the exact What's New before setting it" || bad "ship --prepare: What's New not shown first: $(grep -n -e '    |' -e 'whats-new' <<<"$OUT")"
cmp -s "$FAKE_ASC_STATE/what-to-test-15" "$CARDS/wt.exact" && ok "ship --prepare: What to Test reaches asc.py byte for byte, for the shipped build" \
  || bad "ship --prepare: What to Test changed: $(od -c "$FAKE_ASC_STATE/what-to-test-15" 2>&1 | head -4)"
grep -q -- "^asc set-what-to-test com.example.shiptest --build 15 --version 1.2.0 --file .* --locale en-US --yes --status-file [^ ]*$" <<<"$NEWLOG" \
  && ok "ship --prepare: set-what-to-test gets the build, the version, and ship.locale" || bad "ship --prepare: set-what-to-test args: $(grep set-what-to-test <<<"$NEWLOG")"
EXPECT_WT=$(sed 's/^/    | /' "$CARDS/wt.txt")
grep -q -F -- "$EXPECT_WT" <<<"$OUT" && [[ $(grep -n -F -- "$(tail -n 1 <<<"$EXPECT_WT")" <<<"$OUT" | head -n 1 | cut -d: -f1) -lt $(grep -n '^ship: prepare: what-to-test: set' <<<"$OUT" | cut -d: -f1) ]] \
  && ok "ship --prepare: prints the exact What to Test before setting it" || bad "ship --prepare: What to Test not shown first: $(grep -n -e '    |' -e 'what-to-test' <<<"$OUT")"
for l in "^ship: prepare: create-version: created version 1.2.0$" "^ship: prepare: whats-new: set$" "^ship: prepare: attach-build: attached build 15$" \
         "^ship: prepare: what-to-test: set$" \
         "^ship: report:   filled in: version 1.2.0 exists; What's New set from release PR #77; build 15 attached; TestFlight What to Test set for build 15 from release PR #77$" \
         "^ship: report:   left for Joe: review the version page, Add for Review, and Submit. Nothing was submitted.$" \
         "^ship: report:   https://appstoreconnect.apple.com/apps/1234567890/distribution/ios/version/inflight$"; do
  grep -q -- "$l" <<<"$OUT" || bad "ship --prepare: no line matching $l"
done
# What to Test is set, so the block for Joe no longer asks him to paste it.
REPORT=$(sed -n '/^ship: report: App Store Connect/,$p' <<<"$OUT")
if [[ -n "$REPORT" ]] && ! grep -q -e 'paste' -e '    | ' <<<"$REPORT"; then
  ok "ship --prepare: ends with the block for Joe: what is filled in (What to Test included), what is his, and the link; nothing to paste"
else bad "ship --prepare: report block: $REPORT"; fi
grep -q "^gh pr view [0-9]* --repo " <<<"$NEWLOG" && ok "ship --prepare: reads the Ship Card of the release PR release-build-check found" || bad "ship --prepare: gh: $(grep '^gh' <<<"$NEWLOG")"
[[ "$(grep -E '^gh (pr view|api graphql)' <<<"$NEWLOG" | cut -d' ' -f2 | tr '\n' ' ')" == "pr api " ]] && grep -q -- "-F number=[0-9][0-9]* .*lastEditedAt.*userContentEdits" <<<"$NEWLOG" \
  && ! grep -q 'edited after the merge' <<<"$OUT" \
  && ok "ship --prepare: reads the card's edit history after the card; not edited, no warning" || bad "ship --prepare: edit history: $(grep '^gh' <<<"$NEWLOG")"
EVERY=$(cut -d' ' -f2 "$FAKE_ASC_ENV" | sort -u)
[[ "$EVERY" == "$ASC_CONFIG" ]] && ok "ship --prepare: every asc.py call uses the everyday key's config, never signing.json" || bad "ship --prepare: asc.py configs: $EVERY"

# Run again: every write is already done, and says so; no second version.
C0=$(grep -c '^asc create-version ' "$FAKE_LOG")
ship "$A" --prepare-only
if [[ $CODE -eq 0 && $(grep -c '^asc create-version ' "$FAKE_LOG") -eq $C0 && $(grep -c '^1.2.0 ' "$FAKE_ASC_STATE/versions") -eq 1 ]] \
   && grep -q '^ship: prepare: create-version: already set (version 1.2.0 exists, PREPARE_FOR_SUBMISSION)$' <<<"$OUT" \
   && grep -q '^ship: prepare: whats-new: already set$' <<<"$OUT" && grep -q '^ship: prepare: attach-build: already set (build 15)$' <<<"$OUT" \
   && grep -q '^ship: prepare: what-to-test: already set$' <<<"$OUT"; then
  ok "ship --prepare-only again: no second version; existing version, matching texts, and attached build are 'already set'"
else bad "ship --prepare-only re-run (exit $CODE): $(grep -e prepare -e FAILED <<<"$OUT")"; fi
for s in tests build export upload verify tag; do
  grep -q "^ship: $s: skipped (--prepare-only" <<<"$OUT" || bad "ship --prepare-only: $s not skipped"
done
grep -q "^ship: report: ShipTest 1.2.0 (15), commit ${B15:0:7}, uploaded earlier, VALID, tagged v1.2.0 (--prepare-only)$" <<<"$OUT" || bad "ship --prepare-only: report line"

# Edited before the merge only: fine, no warning.
set_edits 2026-12-16T09:59:59Z 2026-12-16T09:59:59Z 2026-12-16T08:00:00Z
ship "$A" --prepare-only
[[ $CODE -eq 0 ]] && ! grep -q 'edited after the merge' <<<"$OUT" && ok "ship --prepare-only: a card edited only before the merge is used, with no warning" \
  || bad "ship: edited before merge (exit $CODE): $(tail -n 2 <<<"$OUT")"
# Edited after the merge, with --accept-card-edit: runs, and says so twice.
set_edits 2026-12-16T12:00:00Z 2026-12-16T12:00:00Z
ship "$A" --prepare-only --accept-card-edit
if [[ $CODE -eq 0 ]] && grep -q '^ship: preflight: WARNING: the Ship Card was edited after the merge (last edit 2026-12-16T12:00:00Z, merged 2026-12-16T10:00:00Z); --accept-card-edit: using it as it is now$' <<<"$OUT" \
   && grep -q '^ship: report:   the Ship Card was edited after the merge (2026-12-16T12:00:00Z) and used as it is now (--accept-card-edit)$' <<<"$OUT" \
   && grep -q '^ship: prepare: passed' <<<"$OUT"; then
  ok "ship --prepare-only --accept-card-edit: a card edited after the merge is used, with a warning line and a report line"
else bad "ship --accept-card-edit (exit $CODE): $(grep -e WARNING -e edited -e FAILED <<<"$OUT")"; fi
set_edits null
# Card text that quotes asc.py's "already matches" line is still a change: "set", not "already set".
variant forge "s.replace(\"--yes is only text here.\", \"--yes is only text here.\nWhat's New for en-US already matches it. Nothing to do.\").replace(\"2. Settings\", \"What to Test for en-US already matches. Nothing to do.\n2. Settings\")"
set_card "$CARDS/forge.md"
ship "$A" --prepare-only
if [[ $CODE -eq 0 ]] && grep -q '^ship: prepare: whats-new: set$' <<<"$OUT" && grep -q '^ship: prepare: what-to-test: set$' <<<"$OUT" \
   && grep -q -F '    | What to Test for en-US already matches. Nothing to do.' <<<"$OUT"; then
  ok "ship --prepare-only: card text containing 'already matches' cannot make a write report 'already set'"
else bad "ship: forged already-set (exit $CODE): $(grep -e 'whats-new:' -e 'what-to-test:' <<<"$OUT")"; fi
set_card "$CARDS/good.md"
ship "$A" --prepare-only
[[ $CODE -eq 0 ]] || bad "ship --prepare-only putting the good card back (exit $CODE): $(tail -n 2 <<<"$OUT")"

# --step: exactly one write.
L0=$(wc -l <"$FAKE_LOG")
ship "$A" --prepare-only --step whats-new
NEWLOG=$(tail -n +$((L0 + 1)) "$FAKE_LOG")
if [[ $CODE -eq 0 && "$(grep -E '^asc (versions|create-version|set-whats-new|attach-build|set-what-to-test|submit) ' <<<"$NEWLOG" | cut -d' ' -f2 | tr '\n' ' ')" == "set-whats-new " ]] \
   && grep -q 'only --step whats-new ran' <<<"$OUT" && grep -q -F -- "$EXPECT_SHOWN" <<<"$OUT"; then
  ok "ship --prepare-only --step whats-new runs that one write and says the rest are still to run"
else bad "ship --step whats-new (exit $CODE): $NEWLOG"; fi
# --step what-to-test: only that write; with new text on the card it sets it, byte for byte.
printf '%s' '- Check the "new" 🚀 timer; $PATH stays.' >"$CARDS/wt2.exact"
python3 - "$CARDS/good.md" "$CARDS/wt2.md" "$CARDS/wt.txt" "$CARDS/wt2.exact" <<'PY2'
import sys
s = open(sys.argv[1], encoding="utf-8").read()
open(sys.argv[2], "w", encoding="utf-8").write(s.replace(open(sys.argv[3], encoding="utf-8").read(), open(sys.argv[4], encoding="utf-8").read() + "\n"))
PY2
set_card "$CARDS/wt2.md"
L0=$(wc -l <"$FAKE_LOG")
ship "$A" --prepare-only --step what-to-test
NEWLOG=$(tail -n +$((L0 + 1)) "$FAKE_LOG")
if [[ $CODE -eq 0 && "$(grep -E '^asc (versions|create-version|set-whats-new|attach-build|set-what-to-test|submit) ' <<<"$NEWLOG" | cut -d' ' -f2 | tr '\n' ' ')" == "set-what-to-test " ]] \
   && cmp -s "$FAKE_ASC_STATE/what-to-test-15" "$CARDS/wt2.exact" && grep -q '^ship: prepare: what-to-test: set$' <<<"$OUT" \
   && grep -q 'only --step what-to-test ran' <<<"$OUT"; then
  ok "ship --prepare-only --step what-to-test runs only that write and sets the card's new text byte for byte"
else bad "ship --step what-to-test (exit $CODE): $NEWLOG $(od -c "$FAKE_ASC_STATE/what-to-test-15" | head -3)"; fi
set_card "$CARDS/good.md"
# Put the good card's What to Test back (as a run with the good card would) for the 'already set' checks.
ship "$A" --prepare-only --step what-to-test
cmp -s "$FAKE_ASC_STATE/what-to-test-15" "$CARDS/wt.exact" || bad "ship --step what-to-test: the good card's text was not set back"
for st in create-version attach-build what-to-test; do
  L0=$(wc -l <"$FAKE_LOG")
  w=$st; [ $st = what-to-test ] && w=set-what-to-test
  ship "$A" --prepare-only --step $st
  W=$(tail -n +$((L0 + 1)) "$FAKE_LOG" | { grep -E '^asc (create-version|set-whats-new|attach-build|set-what-to-test|submit) ' || true; } | cut -d' ' -f2 | tr '\n' ' ')
  [[ $CODE -eq 0 && ( "$W" == "$w " || "$W" == "" ) ]] && grep -q "^ship: prepare: $st: already set" <<<"$OUT" && ok "ship --prepare-only --step $st runs only that write" || bad "ship --step $st (exit $CODE): writes '$W'"
done

# --prepare-only's own preflight: the build must be listed and VALID, and v<version> on HEAD.
cp "$FAKE_ASC_BUILDS" "$T/builds.keep"
sed -i.bak 's/^15 VALID$/15 PROCESSING/' "$FAKE_ASC_BUILDS"; rm -f "$FAKE_ASC_BUILDS.bak"
W0=$(asc_writes)
fails_before_upload "--prepare-only refuses a build that is not VALID" preflight "lists build 15 as PROCESSING, not VALID" --prepare-only
sed -i.bak '/^15 /d' "$FAKE_ASC_BUILDS"; rm -f "$FAKE_ASC_BUILDS.bak"
fails_before_upload "--prepare-only refuses a build App Store Connect does not list" preflight "does not list build 15" --prepare-only
cp "$T/builds.keep" "$FAKE_ASC_BUILDS"
git -C "$T/origin.git" tag -f v1.2.0 "$REL" >/dev/null
fails_before_upload "--prepare-only refuses when v<version> is on another commit" preflight "v1.2.0 is on ${REL:0:7}, not on HEAD ${B15:0:7}" --prepare-only
git -C "$T/origin.git" tag -d v1.2.0 >/dev/null
fails_before_upload "--prepare-only refuses when v<version> is not on origin" preflight "v1.2.0 is not on origin" --prepare-only
git -C "$T/origin.git" tag v1.2.0 "$B15"
echo stray >"$A/stray.txt"
fails_before_upload "--prepare-only refuses a dirty tree" preflight "uncommitted or untracked" --prepare-only
rm "$A/stray.txt"
set_card "$CARDS/no-wt.md"
fails_before_upload "--prepare-only refuses a card that does not parse" preflight 'no "What to Test (TestFlight)" heading' --prepare-only
set_card "$CARDS/good.md"
# The card must be the description as merged: its edit history is read, and
# an edit after the merge (10:00) stops preflight unless --accept-card-edit.
set_edits 2026-12-16T11:00:00Z 2026-12-16T11:00:00Z 2026-12-16T09:00:00Z
fails_before_upload "--prepare-only refuses a card edited after the merge, giving both times" preflight \
  "the Ship Card was edited after the merge (last edit 2026-12-16T11:00:00Z, merged 2026-12-16T10:00:00Z).*--accept-card-edit" --prepare-only
set_edits null 2026-12-16T10:30:00Z
fails_before_upload "--prepare-only refuses a card whose edit list (not lastEditedAt) shows an edit after the merge" preflight \
  "edited after the merge (last edit 2026-12-16T10:30:00Z" --prepare-only
FAKE_GH_EDITS_FAIL=1 fails_before_upload "--prepare-only refuses when gh cannot read the edit history" preflight \
  "could not read release PR #[0-9]*'s edit history with gh: HTTP 502.*not using a card that may have been edited" --prepare-only
for broken in '{"data": {"repository": {"pullRequest": {"number": 77, "mergedAt": "2026-12-16T10:00:00Z", "userContentEdits": {"totalCount": 0, "nodes": []}}}}}' \
              '{"data": {"repository": {"pullRequest": {"number": 77, "mergedAt": "2026-12-16T10:00:00Z", "lastEditedAt": null, "userContentEdits": {"totalCount": 101, "nodes": []}}}}}' \
              '{"data": {"repository": {"pullRequest": {"number": 77, "mergedAt": null, "lastEditedAt": null, "userContentEdits": {"totalCount": 0, "nodes": []}}}}}' \
              '{"errors": [{"message": "Something went wrong"}], "data": null}' 'not json'; do
  printf '%s' "$broken" >"$FAKE_GH_EDITS"
  fails_before_upload "--prepare-only refuses an edit history it cannot read: ${broken:0:60}" preflight "cannot read the release PR's edit history from GitHub" --prepare-only
done
G0=$(calls godot)
set_card "$CARDS/tbd.md"; set_edits 2026-12-16T11:00:00Z
fails_before_upload "--prepare --accept-card-edit is accepted, and the edited card is still checked" preflight "still has a placeholder (TBD)" --prepare --accept-card-edit
grep -q '^ship: preflight: WARNING: the Ship Card was edited after the merge (last edit 2026-12-16T11:00:00Z, merged 2026-12-16T10:00:00Z); --accept-card-edit: using it as it is now$' <<<"$OUT" \
  && [[ $(calls godot) -eq $G0 ]] && ok "ship --prepare --accept-card-edit: prints the edited-after-merge line, then checks the card before any build" || bad "ship --prepare --accept-card-edit: $(tail -n 3 <<<"$OUT")"
set_card "$CARDS/good.md"
[[ $(asc_writes) -eq $W0 ]] && ok "ship --prepare-only: no refused preflight sent a write" || bad "ship --prepare-only: a refused preflight wrote"
# A version App Store Connect has moved past preparing is not touched.
cp "$FAKE_ASC_STATE/versions" "$T/versions.keep"; echo "1.2.0 READY_FOR_DISTRIBUTION" >"$FAKE_ASC_STATE/versions"
ship "$A" --prepare-only
[[ $CODE -eq 1 && $(asc_writes) -eq $W0 ]] && grep -q "^ship: FAILED at prepare: uploaded, verified, and tagged; prepare failed at create-version: version 1.2.0 is READY_FOR_DISTRIBUTION in App Store Connect" <<<"$(tail -n 1 <<<"$OUT")" \
  && ok "ship --prepare-only: a version past preparing stops at create-version with no write" || bad "ship: live version (exit $CODE): $(tail -n 2 <<<"$OUT")"
cp "$T/versions.keep" "$FAKE_ASC_STATE/versions"

# A write that fails after upload, verify, and tag: says so, and names the
# --prepare-only command, which then finishes the job. Build 16, no appleId
# or locale.
python3 - "$A/.claude/app.json" <<'PY2'
import json, sys
cfg = json.load(open(sys.argv[1])); del cfg["ship"]["appleId"]; del cfg["ship"]["locale"]
json.dump(cfg, open(sys.argv[1], "w"), indent=2)
PY2
change_release export_presets.cfg 's/^application\/version="15"/application\/version="16"/' "Release 1.2.0 build 16"
B16=$(git -C "$A" rev-parse HEAD); set_card "$CARDS/good.md"
U0=$(uploads)
FAKE_ASC_FAIL_WRITE=attach-build ship "$A" --prepare
RETRY=$(printf '%q ' "$K/bin/ship.sh" "$A" --prepare-only); RETRY=${RETRY% }
if [[ $CODE -eq 1 && $(uploads) -eq $((U0 + 1)) && "$(git -C "$T/origin.git" rev-parse refs/tags/v1.2.0)" == "$B16" ]] \
   && [[ "$(tail -n 1 <<<"$OUT")" == "ship: FAILED at prepare: uploaded, verified, and tagged; prepare failed at attach-build: ENTITY_ERROR: fake refusal of attach-build; run next: $RETRY" ]] \
   && ! grep -q '^ship: report:' <<<"$OUT"; then
  ok "ship --prepare: a failed write ends FAILED, keeps the upload and the tag, and names the --prepare-only command"
else bad "ship --prepare failure (exit $CODE): $(tail -n 2 <<<"$OUT")"; fi
ERRBLOCK=$(sed -n '/^---- asc.py error output ----$/,/^----$/p' <<<"$OUT")
if grep -q -x -F '    PATCH https://api.appstoreconnect.apple.com/v1/x was refused with HTTP 409.' <<<"$ERRBLOCK" \
   && grep -q -x -F '      (sent with key [redacted])' <<<"$ERRBLOCK" && grep -q -x -F '      ENTITY_ERROR: fake refusal of attach-build' <<<"$ERRBLOCK" \
   && ! grep -q -F "$ASC_KEY_ID" <<<"$OUT" && [[ "$(tail -n 2 <<<"$OUT" | head -n 1)" == "----" ]]; then
  ok "ship --prepare: a failed write shows all of asc.py's error output, scrubbed of the key, just before the FAILED line"
else bad "ship --prepare failure output: $(tail -n 8 <<<"$OUT")"; fi
[[ "$(cat "$FAKE_ASC_STATE/attached-1.2.0")" == 15 ]] || bad "ship --prepare failure: the attach was made anyway"
ship "$A" --prepare-only
if [[ $CODE -eq 0 && "$(cat "$FAKE_ASC_STATE/attached-1.2.0")" == 16 ]] && grep -q '^ship: prepare: create-version: already set' <<<"$OUT" \
   && grep -q '^ship: prepare: whats-new: already set$' <<<"$OUT" && grep -q '^ship: prepare: attach-build: replaced build 15 with 16$' <<<"$OUT" \
   && grep -q '^ship: report:   https://appstoreconnect.apple.com/apps$' <<<"$OUT" && ! grep -q -- '--locale' <<<"$(grep '^asc set-whats-new' "$FAKE_LOG" | tail -n 1)"; then
  ok "ship --prepare-only finishes after a failed write, says it replaced build 15 with 16; with no appleId the link is App Store Connect's Apps page; no locale, no --locale"
else bad "ship --prepare-only after failure (exit $CODE): $(grep -e prepare -e report <<<"$OUT")"; fi
# Each other write failing names its own step.
for st in create-version whats-new; do
  w=$st; [ $st = whats-new ] && w=set-whats-new
  [ $st = create-version ] && : >"$FAKE_ASC_STATE/versions"
  FAKE_ASC_FAIL_WRITE=$w ship "$A" --prepare-only
  [[ $CODE -eq 1 ]] && grep -q "^ship: FAILED at prepare: uploaded, verified, and tagged; prepare failed at $st: .*fake refusal of $w; run next: " <<<"$(tail -n 1 <<<"$OUT")" \
    && ok "ship --prepare-only: a failed $st names that step" || bad "ship: failed $st (exit $CODE): $(tail -n 1 <<<"$OUT")"
done
FAKE_ASC_FAIL_WRITE=set-whats-new ship "$A" --prepare-only --step whats-new
grep -q -F "run next: $RETRY --step whats-new" <<<"$(tail -n 1 <<<"$OUT")" && ok "ship --prepare-only --step: the retry command keeps the step" || bad "ship --step retry: $(tail -n 1 <<<"$OUT")"
# What to Test failing: the three App Store writes are done and said so, Apple's
# reason is given, the retry is that one step, and the text is printed to paste.
ship "$A" --prepare-only
rm -f "$FAKE_ASC_STATE/what-to-test-16"
FAKE_ASC_FAIL_WRITE=set-what-to-test ship "$A" --prepare-only
LAST=$(tail -n 1 <<<"$OUT")
if [[ $CODE -eq 1 && ! -e "$FAKE_ASC_STATE/what-to-test-16" ]] \
   && [[ "$LAST" == "ship: FAILED at prepare: uploaded, verified, and tagged; the three App Store writes (create-version, whats-new, attach-build) succeeded; prepare failed at what-to-test: ENTITY_ERROR: fake refusal of set-what-to-test; run next: $RETRY --step what-to-test" ]] \
   && grep -q '^ship: prepare: attach-build: already set (build 16)$' <<<"$OUT" && ! grep -q '^ship: report:' <<<"$OUT"; then
  ok "ship --prepare-only: a failed What to Test says the three App Store writes succeeded, gives Apple's reason, and names --step what-to-test"
else bad "ship: failed what-to-test (exit $CODE): $LAST"; fi
AFTER=$(sed -n '/^ship: prepare: what-to-test: not set. To paste it by hand instead: TestFlight -> build 16 -> Test Details -> What to Test:$/,$p' <<<"$OUT")
grep -q -F -- "$EXPECT_WT" <<<"$AFTER" && ok "ship: a failed What to Test prints the text to paste by hand" || bad "ship: failed what-to-test, text not printed after the failure: $(tail -n 6 <<<"$OUT")"
FAKE_ASC_FAIL_WRITE=set-what-to-test ship "$A" --prepare-only --step what-to-test
LAST=$(tail -n 1 <<<"$OUT")
if [[ $CODE -eq 1 && "$LAST" == "ship: FAILED at prepare: uploaded, verified, and tagged; prepare failed at what-to-test: ENTITY_ERROR: fake refusal of set-what-to-test; run next: $RETRY --step what-to-test" ]] \
   && [[ $(grep -c -E '^asc (create-version|set-whats-new|attach-build) ' <<<"$(tail -n 3 "$FAKE_LOG")") -eq 0 ]]; then
  ok "ship --prepare-only --step what-to-test: a failure claims no other write and keeps the step"
else bad "ship --step what-to-test failure (exit $CODE): $LAST"; fi
ship "$A" --prepare-only --step what-to-test
[[ $CODE -eq 0 ]] && cmp -s "$FAKE_ASC_STATE/what-to-test-16" "$CARDS/wt.exact" && ok "ship: the --step what-to-test retry then sets it" || bad "ship: what-to-test retry (exit $CODE): $(tail -n 2 <<<"$OUT")"
ship "$A" --prepare-only
[[ $CODE -eq 0 ]] || bad "ship --prepare-only to tidy up (exit $CODE): $(tail -n 2 <<<"$OUT")"

# A --prepare run whose verify times out names both commands to run next:
# --verify-only (verify and tag), then --prepare-only (the writes).
change_release export_presets.cfg 's/^application\/version="16"/application\/version="17"/' "Release 1.2.0 build 17"
B17=$(git -C "$A" rev-parse HEAD); set_card "$CARDS/good.md"
W0=$(asc_writes)
FAKE_PROCESSED_STATE=PROCESSING ship "$A" --prepare
VCMD=$(printf '%q ' "$K/bin/ship.sh" "$A" --verify-only); VCMD=${VCMD% }
if [[ $CODE -eq 1 && $(asc_writes) -eq $W0 ]] \
   && [[ "$(tail -n 1 <<<"$OUT")" == "ship: FAILED at verify: build 17 not VALID after "*" s; last state seen: PROCESSING. It was uploaded: do not ship it again; run next, with HEAD still at $B17: $VCMD, then the prepare stage: $RETRY" ]]; then
  ok "ship --prepare: a verify timeout names --verify-only and then --prepare-only, both in full"
else bad "ship --prepare verify timeout (exit $CODE): $(tail -n 1 <<<"$OUT")"; fi

# Never a submit, in any run.
[[ $(grep -c '^asc submit' "$FAKE_LOG" || true) -eq 0 ]] && ok "ship: no run ever called asc.py submit" || bad "ship: asc.py submit was called"
# A malformed appleId or locale is an app.json error.
cp -r "$A" "$T/badid"
sed -i.bak 's/"bundleId": "com.example.shiptest"/"bundleId": "com.example.shiptest", "appleId": "12ab"/' "$T/badid/.claude/app.json"
ship "$T/badid"
[[ $CODE -eq 2 ]] && grep -q 'ship.appleId must be' <<<"$OUT" && ok "ship: a malformed appleId is refused" || bad "ship: bad appleId (exit $CODE): $OUT"
sed -i.bak 's/"appleId": "12ab"/"locale": "English"/' "$T/badid/.claude/app.json"
ship "$T/badid"
[[ $CODE -eq 2 ]] && grep -q 'ship.locale must be' <<<"$OUT" && ok "ship: a malformed locale is refused" || bad "ship: bad locale (exit $CODE): $OUT"
rm -rf "$T/badid"

# === The xcode engine: a native Swift app ==========================================================================
# A second fixture app, a native Xcode project shaped like PlowR's: an app
# target and a widget extension in synchronized folders, a unit-test target,
# every configuration based on Versions.xcconfig. The same fakes run it: the
# fake xcodebuild archives it from the xcconfig's version and exports an .ipa
# with the extension inside. Every check that reads the project runs on
# Linux, from lib/ship.py, before anything is built.
export FAKE_BUNDLE="com.example.xship"
git init -q --bare "$T/xorigin.git"
git -C "$T/xorigin.git" symbolic-ref HEAD refs/heads/main
git clone -q "$T/xorigin.git" "$T/xapp" 2>/dev/null
A="$T/xapp"
git -C "$A" checkout -q -b main
mkdir -p "$A/.claude" "$A/scripts" "$A/changelog.d" "$A/XShip.xcodeproj" "$A/XShip/Assets.xcassets/AppIcon.appiconset" "$A/XShipWidgets" "$A/XShipTests"
cat >"$A/.claude/app.json" <<'EOF'
{
  "app": "XShip",
  "project": "XShip.xcodeproj",
  "scheme": "XShip",
  "unitTestTarget": "XShipTests",
  "lintExcluded": [],
  "versionSource": "Versions.xcconfig",
  "ship": {
    "engine": "xcode",
    "teamId": "ABCDE12345",
    "bundleId": "com.example.xship",
    "testCommand": ["scripts/test.sh", "--unit-only"],
    "xcode": {
      "project": "XShip.xcodeproj",
      "scheme": "XShip",
      "versionFile": "Versions.xcconfig",
      "preflight": [
        {"command": ["scripts/schema.sh", "cloudkit/production.ckdb"], "ifExists": "cloudkit/production.ckdb"},
        ["scripts/qa.sh", "{commit}", "{toolkit}"]
      ]
    }
  }
}
EOF
cat >"$A/Versions.xcconfig" <<'EOF'
// Version numbers for every target.
MARKETING_VERSION = 2.0.0
CURRENT_PROJECT_VERSION = 30
EOF
# xsetting <target> <line>: one more build setting in both of a target's configurations.
cat >"$A/XShip.xcodeproj/project.pbxproj" <<'EOF'
// !$*UTF8*$!
{
	archiveVersion = 1;
	classes = {
	};
	objectVersion = 77;
	objects = {

/* Begin PBXFileReference section */
		F1 /* XShip.app */ = {isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = XShip.app; sourceTree = BUILT_PRODUCTS_DIR; };
		F2 /* XShipWidgets.appex */ = {isa = PBXFileReference; explicitFileType = "wrapper.app-extension"; includeInIndex = 0; path = XShipWidgets.appex; sourceTree = BUILT_PRODUCTS_DIR; };
		F3 /* XShipTests.xctest */ = {isa = PBXFileReference; explicitFileType = wrapper.cfbundle; includeInIndex = 0; path = XShipTests.xctest; sourceTree = BUILT_PRODUCTS_DIR; };
		F4 /* Versions.xcconfig */ = {isa = PBXFileReference; lastKnownFileType = text.xcconfig; path = Versions.xcconfig; sourceTree = "<group>"; };
/* End PBXFileReference section */

/* Begin PBXFileSystemSynchronizedBuildFileExceptionSet section */
		E1 /* Exceptions for "XShip" folder in "XShip" target */ = {
			isa = PBXFileSystemSynchronizedBuildFileExceptionSet;
			membershipExceptions = (
				Info.plist,
			);
			target = T1 /* XShip */;
		};
		E2 /* Exceptions for "XShipWidgets" folder in "XShipWidgets" target */ = {
			isa = PBXFileSystemSynchronizedBuildFileExceptionSet;
			membershipExceptions = (
				Info.plist,
			);
			target = T2 /* XShipWidgets */;
		};
/* End PBXFileSystemSynchronizedBuildFileExceptionSet section */

/* Begin PBXFileSystemSynchronizedRootGroup section */
		G1 /* XShip */ = {
			isa = PBXFileSystemSynchronizedRootGroup;
			exceptions = (
				E1 /* Exceptions for "XShip" folder in "XShip" target */,
			);
			path = XShip;
			sourceTree = "<group>";
		};
		G2 /* XShipWidgets */ = {
			isa = PBXFileSystemSynchronizedRootGroup;
			exceptions = (
				E2 /* Exceptions for "XShipWidgets" folder in "XShipWidgets" target */,
			);
			path = XShipWidgets;
			sourceTree = "<group>";
		};
		G3 /* XShipTests */ = {
			isa = PBXFileSystemSynchronizedRootGroup;
			path = XShipTests;
			sourceTree = "<group>";
		};
/* End PBXFileSystemSynchronizedRootGroup section */

/* Begin PBXGroup section */
		M1 = {
			isa = PBXGroup;
			children = (
				F4 /* Versions.xcconfig */,
				G1 /* XShip */,
				G2 /* XShipWidgets */,
				G3 /* XShipTests */,
				P1 /* Products */,
			);
			sourceTree = "<group>";
		};
		P1 /* Products */ = {
			isa = PBXGroup;
			children = (
				F1 /* XShip.app */,
				F2 /* XShipWidgets.appex */,
				F3 /* XShipTests.xctest */,
			);
			name = Products;
			sourceTree = "<group>";
		};
/* End PBXGroup section */

/* Begin PBXNativeTarget section */
		T1 /* XShip */ = {
			isa = PBXNativeTarget;
			buildConfigurationList = L1 /* Build configuration list for PBXNativeTarget "XShip" */;
			buildPhases = (
			);
			fileSystemSynchronizedGroups = (
				G1 /* XShip */,
			);
			name = XShip;
			productReference = F1 /* XShip.app */;
			productType = "com.apple.product-type.application";
		};
		T2 /* XShipWidgets */ = {
			isa = PBXNativeTarget;
			buildConfigurationList = L2 /* Build configuration list for PBXNativeTarget "XShipWidgets" */;
			buildPhases = (
			);
			fileSystemSynchronizedGroups = (
				G2 /* XShipWidgets */,
			);
			name = XShipWidgets;
			productReference = F2 /* XShipWidgets.appex */;
			productType = "com.apple.product-type.app-extension";
		};
		T3 /* XShipTests */ = {
			isa = PBXNativeTarget;
			buildConfigurationList = L3 /* Build configuration list for PBXNativeTarget "XShipTests" */;
			buildPhases = (
			);
			fileSystemSynchronizedGroups = (
				G3 /* XShipTests */,
			);
			name = XShipTests;
			productReference = F3 /* XShipTests.xctest */;
			productType = "com.apple.product-type.bundle.unit-test";
		};
/* End PBXNativeTarget section */

/* Begin PBXProject section */
		R1 /* Project object */ = {
			isa = PBXProject;
			buildConfigurationList = L0 /* Build configuration list for PBXProject "XShip" */;
			mainGroup = M1;
			productRefGroup = P1 /* Products */;
			targets = (
				T1 /* XShip */,
				T2 /* XShipWidgets */,
				T3 /* XShipTests */,
			);
		};
/* End PBXProject section */

/* Begin XCBuildConfiguration section */
		C0D /* Debug */ = {
			isa = XCBuildConfiguration;
			baseConfigurationReference = F4 /* Versions.xcconfig */;
			buildSettings = {
				IPHONEOS_DEPLOYMENT_TARGET = 26.0;
				SDKROOT = iphoneos;
			};
			name = Debug;
		};
		C0R /* Release */ = {
			isa = XCBuildConfiguration;
			baseConfigurationReference = F4 /* Versions.xcconfig */;
			buildSettings = {
				IPHONEOS_DEPLOYMENT_TARGET = 26.0;
				SDKROOT = iphoneos;
			};
			name = Release;
		};
		C1D /* Debug */ = {
			isa = XCBuildConfiguration;
			buildSettings = {
				/* app-debug */
				CODE_SIGN_STYLE = Automatic;
				DEVELOPMENT_TEAM = ABCDE12345;
				GENERATE_INFOPLIST_FILE = YES;
				INFOPLIST_FILE = XShip/Info.plist;
				INFOPLIST_KEY_ITSAppUsesNonExemptEncryption = NO;
				INFOPLIST_KEY_NSHumanReadableCopyright = "© 2026 Example; \"quoted\"";
				PRODUCT_BUNDLE_IDENTIFIER = com.example.xship;
			};
			name = Debug;
		};
		C1R /* Release */ = {
			isa = XCBuildConfiguration;
			buildSettings = {
				/* app-release */
				CODE_SIGN_STYLE = Automatic;
				DEVELOPMENT_TEAM = ABCDE12345;
				GENERATE_INFOPLIST_FILE = YES;
				INFOPLIST_FILE = XShip/Info.plist;
				INFOPLIST_KEY_ITSAppUsesNonExemptEncryption = NO;
				INFOPLIST_KEY_NSHumanReadableCopyright = "© 2026 Example; \"quoted\"";
				PRODUCT_BUNDLE_IDENTIFIER = com.example.xship;
			};
			name = Release;
		};
		C2D /* Debug */ = {
			isa = XCBuildConfiguration;
			buildSettings = {
				/* ext-debug */
				CODE_SIGN_STYLE = Automatic;
				DEVELOPMENT_TEAM = ABCDE12345;
				GENERATE_INFOPLIST_FILE = YES;
				INFOPLIST_FILE = XShipWidgets/Info.plist;
				PRODUCT_BUNDLE_IDENTIFIER = com.example.xship.Widgets;
			};
			name = Debug;
		};
		C2R /* Release */ = {
			isa = XCBuildConfiguration;
			buildSettings = {
				/* ext-release */
				CODE_SIGN_STYLE = Automatic;
				DEVELOPMENT_TEAM = ABCDE12345;
				GENERATE_INFOPLIST_FILE = YES;
				INFOPLIST_FILE = XShipWidgets/Info.plist;
				PRODUCT_BUNDLE_IDENTIFIER = com.example.xship.Widgets;
			};
			name = Release;
		};
		C3D /* Debug */ = {
			isa = XCBuildConfiguration;
			buildSettings = {
				CURRENT_PROJECT_VERSION = 1;
				DEVELOPMENT_TEAM = ZZZZZ99999;
				PRODUCT_BUNDLE_IDENTIFIER = com.example.other.tests;
			};
			name = Debug;
		};
		C3R /* Release */ = {
			isa = XCBuildConfiguration;
			buildSettings = {
				CURRENT_PROJECT_VERSION = 1;
				DEVELOPMENT_TEAM = ZZZZZ99999;
				PRODUCT_BUNDLE_IDENTIFIER = com.example.other.tests;
			};
			name = Release;
		};
/* End XCBuildConfiguration section */

/* Begin XCConfigurationList section */
		L0 /* Build configuration list for PBXProject "XShip" */ = {
			isa = XCConfigurationList;
			buildConfigurations = (
				C0D /* Debug */,
				C0R /* Release */,
			);
			defaultConfigurationIsVisible = 0;
			defaultConfigurationName = Release;
		};
		L1 /* Build configuration list for PBXNativeTarget "XShip" */ = {
			isa = XCConfigurationList;
			buildConfigurations = (
				C1D /* Debug */,
				C1R /* Release */,
			);
			defaultConfigurationIsVisible = 0;
			defaultConfigurationName = Release;
		};
		L2 /* Build configuration list for PBXNativeTarget "XShipWidgets" */ = {
			isa = XCConfigurationList;
			buildConfigurations = (
				C2D /* Debug */,
				C2R /* Release */,
			);
			defaultConfigurationIsVisible = 0;
			defaultConfigurationName = Release;
		};
		L3 /* Build configuration list for PBXNativeTarget "XShipTests" */ = {
			isa = XCConfigurationList;
			buildConfigurations = (
				C3D /* Debug */,
				C3R /* Release */,
			);
			defaultConfigurationIsVisible = 0;
			defaultConfigurationName = Release;
		};
/* End XCConfigurationList section */
	};
	rootObject = R1 /* Project object */;
}
EOF
printf '<?xml version="1.0" encoding="UTF-8"?>\n<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n<plist version="1.0">\n<dict>\n\t<key>CFBundleIconName</key>\n\t<string>AppIcon</string>\n</dict>\n</plist>\n' >"$A/XShip/Info.plist"
printf '<?xml version="1.0" encoding="UTF-8"?>\n<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n<plist version="1.0">\n<dict>\n\t<key>CFBundleShortVersionString</key>\n\t<string>$(MARKETING_VERSION)</string>\n\t<key>CFBundleVersion</key>\n\t<string>$(CURRENT_PROJECT_VERSION)</string>\n</dict>\n</plist>\n' >"$A/XShipWidgets/Info.plist"
python3 - "$A/XShip/PrivacyInfo.xcprivacy" "$A/XShip/Assets.xcassets/AppIcon.appiconset" <<'PY2'
import json, plistlib, struct, sys, zlib
plistlib.dump({"NSPrivacyTracking": False, "NSPrivacyCollectedDataTypes": [{"NSPrivacyCollectedDataType": "NSPrivacyCollectedDataTypePreciseLocation"}],
               "NSPrivacyAccessedAPITypes": [{"NSPrivacyAccessedAPIType": "NSPrivacyAccessedAPICategoryUserDefaults",
                                              "NSPrivacyAccessedAPITypeReasons": ["CA92.1"]}]}, open(sys.argv[1], "wb"))
def png(color_type):
    ch = {2: 3, 6: 4}[color_type]
    raw = b"".join(b"\0" + b"\x80" * (1024 * ch) for _ in range(1024))
    def chunk(k, d):
        return struct.pack(">I", len(d)) + k + d + struct.pack(">I", zlib.crc32(k + d) & 0xffffffff)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 1024, 1024, 8, color_type, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))
d = sys.argv[2]
open(d + "/appstore.png", "wb").write(png(2))
open(d + "/appstore-dark.png", "wb").write(png(6))   # a dark icon may be transparent
open(d + "/alpha.png", "wb").write(png(6))           # for the alpha case
json.dump({"images": [{"filename": "appstore.png", "idiom": "universal", "platform": "ios", "size": "1024x1024"},
                      {"filename": "appstore-dark.png", "appearances": [{"appearance": "luminosity", "value": "dark"}],
                       "idiom": "universal", "platform": "ios", "size": "1024x1024"}],
           "info": {"author": "xcode", "version": 1}}, open(d + "/Contents.json", "w"), indent=2)
PY2
echo "// app" >"$A/XShip/App.swift"; echo "// widget" >"$A/XShipWidgets/Widget.swift"; echo "// test" >"$A/XShipTests/Tests.swift"
echo "# changelog.d" >"$A/changelog.d/README.md"
printf 'build/\n*.xcuserstate\n' >"$A/.gitignore"
# The test command: logs where it ran, touches a tracked file, writes files,
# and, like xcodebuild test, leaves a DerivedData folder for the copy.
cat >"$A/scripts/test.sh" <<'EOF'
#!/usr/bin/env bash
echo "tests $* in $(pwd)" >>"$FAKE_LOG"
# Like the toolkit's bin/test.sh: its log and result bundle go to TEST_OUTPUT_DIR.
echo "test-output ${TEST_OUTPUT_DIR:-unset}" >>"$FAKE_LOG"
[ -z "${TEST_OUTPUT_DIR:-}" ] || { mkdir -p "$TEST_OUTPUT_DIR/XShip-test-bundle/result.xcresult" && echo log >"$TEST_OUTPUT_DIR/XShip-test.log"; }
# The preflight commands ran in this copy first; it must be the commit again.
if [ -e qa-report.txt ] || [ -n "$(git status --porcelain)" ]; then echo "tests: the copy is not the commit" >&2; exit 3; fi
echo "// touched by the tests" >>XShip/App.swift
echo "written by the tests" >untracked-from-tests.txt
mkdir -p build && echo cache >build/built-by-tests
dd="$SHIP_DERIVED_DATA/XShip-fake$$"; mkdir -p "$dd"
printf '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict><key>WorkspacePath</key><string>%s</string></dict></plist>\n' "$(pwd)/XShip.xcodeproj" >"$dd/info.plist"
exit "${FAKE_TEST_EXIT:-0}"
EOF
cat >"$A/scripts/qa.sh" <<'EOF'
#!/usr/bin/env bash
echo "qa $* in $(pwd)" >>"$FAKE_LOG"
echo "written by the pre-pass" >qa-report.txt
echo "// touched by the pre-pass" >>XShip/App.swift
exit "${FAKE_QA_EXIT:-0}"
EOF
cat >"$A/scripts/schema.sh" <<'EOF'
#!/usr/bin/env bash
echo "schema $* in $(pwd)" >>"$FAKE_LOG"
exit "${FAKE_SCHEMA_EXIT:-0}"
EOF
chmod +x "$A"/scripts/*.sh
# xrelease <subject>: as release(), for the xcode app.
xrelease() {
  git -C "$A" add -A
  git -C "$A" commit -qm "$1 (#$N_PR)"
  git -C "$A" push -q origin main 2>/dev/null
  printf '[{"headRefName":"chore/release-x","title":"Release x","mergeCommit":{"oid":"%s"},"mergedAt":"2026-12-%02dT00:00:00Z","number":%d}]\n' \
    "$(git -C "$A" rev-parse HEAD)" "$((N_PR % 28 + 1))" "$N_PR" >"$FAKE_GH_PRS"
  N_PR=$((N_PR + 1))
}
# xchange <file> <python expression on s> <subject>: edit a file and release it.
xedit() {
  python3 - "$A/$1" "$2" <<'PY2'
import sys
p = sys.argv[1]; s = open(p, encoding="utf-8").read()
out = eval(sys.argv[2])
assert out != s, "edit changed nothing"
open(p, "w", encoding="utf-8").write(out)
PY2
}
xchange() { xedit "$1" "$2"; xrelease "$3"; }
PBX=XShip.xcodeproj/project.pbxproj
xrelease "Release 2.0.0"
XREL=$(git -C "$A" rev-parse HEAD)
echo "29 VALID" >"$FAKE_ASC_BUILDS"
rm -rf "$T/shiphome" "$T/dd"; mkdir -p "$T/dd/Other-keep"
printf '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict><key>WorkspacePath</key><string>%s</string></dict></plist>\n' "$T/elsewhere/Other.xcodeproj" >"$T/dd/Other-keep/info.plist"
# nothing_left: no scratch folder, lock, or DerivedData of a scratch copy; the unrelated DerivedData stays.
nothing_left() { [[ -z "$(ls -d "$T/shiphome"/run-* 2>/dev/null)" && ! -e "$T/lock/ship.lock" && "$(ls -A "$T/dd")" == Other-keep ]]; }

# --- config ---------------------------------------------------------------------------------------------
python3 "$K/lib/app_config.py" "$A" >/dev/null && ok "xcode: app_config.py accepts the ship section" || bad "xcode: app_config.py rejects it"
CFG=$(python3 "$K/lib/ship.py" config "$A")
grep -q "^SHIP_XC_PREFLIGHT_COUNT=2$" <<<"$CFG" && grep -q "^SHIP_XC_PREFLIGHT_IF_0=cloudkit/production.ckdb$" <<<"$CFG" \
  && grep -q "^SHIP_XC_VERSION_KEY=MARKETING_VERSION$" <<<"$CFG" && grep -q "^SHIP_XC_APP_TARGET=XShip$" <<<"$CFG" \
  && ok "xcode config: keys, defaults (versionKey, appTarget), and the preflight list" || bad "xcode config: $CFG"
# xbadcfg <label> <python statement on x, ship.xcode> <reason>: a config error, exit 2, before anything runs.
xbadcfg() {
  rm -rf "$T/xbad"; cp -R "$A" "$T/xbad"
  python3 - "$T/xbad/.claude/app.json" "$2" <<'PY2'
import json, sys
cfg = json.load(open(sys.argv[1])); x = cfg["ship"]["xcode"]; ship = cfg["ship"]
exec(sys.argv[2])
json.dump(cfg, open(sys.argv[1], "w"))
PY2
  local t0; t0=$(calls tests)
  ship "$T/xbad"
  [[ $CODE -eq 2 ]] && grep -q -- "$3" <<<"$OUT" && [[ $(calls tests) -eq $t0 ]] && ok "xcode config: $1" || bad "xcode config: $1 (exit $CODE): $OUT"
}
xbadcfg "an unknown ship.xcode key is refused" 'x["schemes"] = "X"' "unknown keys in ship.xcode (typo?): schemes"
xbadcfg "no ship.xcode section is refused" 'del ship["xcode"]' "ship.xcode must be an object for engine xcode"
xbadcfg "a godot section beside engine xcode is refused" 'ship["godot"] = {}' "ship.godot is only for engine godot"
xbadcfg "a project outside the repo is refused" 'x["project"] = "../Other.xcodeproj"' "ship.xcode.project must be a path inside the repo ending in .xcodeproj"
xbadcfg "a version file that is not an .xcconfig is refused" 'x["versionFile"] = "Info.plist"' "versionFile must be a path inside the repo ending in .xcconfig"
xbadcfg "an unknown {token} in a preflight command is refused" 'x["preflight"][1] = ["scripts/qa.sh", "{comit}"]' "uses {comit}; only {commit}, {toolkit} are replaced"
xbadcfg "an empty preflight command is refused" 'x["preflight"].append([])' "preflight\[2\] must be a command"
xbadcfg "an unknown key in a preflight entry is refused" 'x["preflight"][0]["if"] = "x"' "unknown keys in ship.xcode.preflight\[0\]"
xbadcfg "equal version and build keys are refused" 'x["buildKey"] = "MARKETING_VERSION"' "versionKey and buildKey must differ"
xbadcfg "requiredIfChanged without ifExists is refused" 'x["preflight"][1] = {"command": ["scripts/qa.sh"], "requiredIfChanged": ["Models/**"]}' "preflight\[1\].requiredIfChanged needs ifExists"
xbadcfg "an empty requiredIfChanged is refused" 'x["preflight"][0]["requiredIfChanged"] = []' "preflight\[0\].requiredIfChanged must be a non-empty list of path globs"
xbadcfg "a requiredIfChanged glob outside the repo is refused" 'x["preflight"][0]["requiredIfChanged"] = ["../Models/*.swift"]' "requiredIfChanged: '../Models/\*.swift' must be a path glob inside the repo"
rm -rf "$T/xbad"

# --- preflight: each new check stops the run before the tests, the commands, and the build ----------------------
# xfails_pre <fails_before_upload args>: and no preflight command, test, or build ran.
xfails_pre() {
  local t q x; t=$(calls tests); q=$(calls qa); x=$(calls xcodebuild)
  fails_before_upload "$@"
  [[ $(calls tests) -eq $t && $(calls qa) -eq $q && $(calls xcodebuild) -eq $x ]] \
    || bad "$1: it reached the preflight commands, the tests, or the build (qa $q -> $(calls qa), tests $t -> $(calls tests))"
}
xchange Versions.xcconfig 's.replace("MARKETING_VERSION = 2.0.0\n", "")' "drop version"
xfails_pre "xcode: a missing version stops the run" preflight "version missing: no MARKETING_VERSION in Versions.xcconfig"
xchange Versions.xcconfig 's.replace("// Version", "MARKETING_VERSION = 2.0.0\n// Version")' "restore version"
xchange Versions.xcconfig 's.replace("= 2.0.0", "= 2.0.b")' "odd version"
xfails_pre "xcode: a malformed version stops the run" preflight "version '2.0.b' in Versions.xcconfig is not a version"
xchange Versions.xcconfig 's.replace("= 2.0.b", "= 2.0.0.1")' "four-part version"
xfails_pre "xcode: a four-part version stops the run" preflight "version '2.0.0.1' in Versions.xcconfig is not a version"
xchange Versions.xcconfig 's.replace("= 2.0.0.1", "= 2.0.0")' "restore version"
xchange Versions.xcconfig 's.replace("= 30", "= 30b")' "odd build"
xfails_pre "xcode: a build that is not a whole number stops the run" preflight "build '30b' in Versions.xcconfig is not a whole number"
xchange Versions.xcconfig 's.replace("CURRENT_PROJECT_VERSION = 30b\n", "")' "drop build"
xfails_pre "xcode: a missing build stops the run" preflight "build missing: no CURRENT_PROJECT_VERSION in Versions.xcconfig"
xchange Versions.xcconfig 's + "CURRENT_PROJECT_VERSION = 30\nCURRENT_PROJECT_VERSION = 31\n"' "build twice"
xfails_pre "xcode: a build set twice in the version file stops the run" preflight "build mismatch: Versions.xcconfig sets CURRENT_PROJECT_VERSION 2 times"
xchange Versions.xcconfig 's.replace("CURRENT_PROJECT_VERSION = 31\n", "")' "build once"
xchange "$PBX" 's.replace("/* ext-release */", "CURRENT_PROJECT_VERSION = 31;")' "widget build"
xfails_pre "xcode: an extension whose build differs stops the run" preflight "build mismatch: target XShipWidgets (Release) has CURRENT_PROJECT_VERSION 31, Versions.xcconfig says 30"
xchange "$PBX" 's.replace("CURRENT_PROJECT_VERSION = 31;", "/* ext-release */").replace("/* ext-debug */", "MARKETING_VERSION = 1.0;")' "widget version, Debug"
xfails_pre "xcode: an extension whose version differs in Debug stops the run" preflight "version mismatch: target XShipWidgets (Debug) has MARKETING_VERSION 1.0, Versions.xcconfig says 2.0.0"
xchange "$PBX" 's.replace("MARKETING_VERSION = 1.0;", "MARKETING_VERSION = \"$(inherited)\";")' "widget inherits"
ship "$A" --rehearse
[[ $CODE -eq 0 ]] && ok "xcode: a target that sets \$(inherited) takes the version file's value" || bad "xcode: \$(inherited) (exit $CODE): $(tail -n 3 <<<"$OUT")"
xchange "$PBX" 's.replace("MARKETING_VERSION = \"$(inherited)\";", "MARKETING_VERSION = \"$(APP_VERSION)\";")' "widget reference"
xfails_pre "xcode: a version the check cannot resolve stops the run" preflight "sets MARKETING_VERSION = \$(APP_VERSION) in its target settings; only a plain value"
xchange "$PBX" 's.replace("MARKETING_VERSION = \"$(APP_VERSION)\";", "\"MARKETING_VERSION[sdk=iphoneos*]\" = 2.0.0;")' "conditional"
xfails_pre "xcode: a conditional version stops the run" preflight "a conditional MARKETING_VERSION is not supported"
xchange "$PBX" 's.replace("\"MARKETING_VERSION[sdk=iphoneos*]\" = 2.0.0;", "/* ext-debug */")' "restore widget"
xchange "$PBX" 's.replace("baseConfigurationReference = F4 /* Versions.xcconfig */;\n\t\t\tbuildSettings = {\n\t\t\t\tIPHONEOS_DEPLOYMENT_TARGET = 26.0;\n\t\t\t\tSDKROOT = iphoneos;\n\t\t\t};\n\t\t\tname = Release;", "buildSettings = {\n\t\t\t\tIPHONEOS_DEPLOYMENT_TARGET = 26.0;\n\t\t\t\tSDKROOT = iphoneos;\n\t\t\t};\n\t\t\tname = Release;")' "Release not on the xcconfig"
xfails_pre "xcode: a configuration not based on the version file stops the run" preflight "version missing: target XShip (Release) has no MARKETING_VERSION; is its configuration based on Versions.xcconfig"
git -C "$A" checkout -q "$XREL" -- "$PBX"; xrelease "restore project"
xedit XShipWidgets/Info.plist 's.replace("$(CURRENT_PROJECT_VERSION)", "12")'; xrelease "widget plist build"
xfails_pre "xcode: an extension Info.plist that writes its own build stops the run" preflight "build mismatch: XShipWidgets/Info.plist (target XShipWidgets) has CFBundleVersion 12"
git -C "$A" checkout -q "$XREL" -- XShipWidgets/Info.plist; xrelease "restore widget plist"
xchange "$PBX" 's.replace("PRODUCT_BUNDLE_IDENTIFIER = com.example.xship;\n\t\t\t};\n\t\t\tname = Release;", "PRODUCT_BUNDLE_IDENTIFIER = com.example.wrong;\n\t\t\t};\n\t\t\tname = Release;")' "app bundle"
xfails_pre "xcode: an app bundle id that differs from app.json stops the run" preflight "target 'XShip' has bundle id 'com.example.wrong', app.json ship.bundleId is 'com.example.xship'"
git -C "$A" checkout -q "$XREL" -- "$PBX"; xrelease "restore project"
xchange "$PBX" 's.replace("/* app-release */\n\t\t\t\tCODE_SIGN_STYLE = Automatic;\n\t\t\t\tDEVELOPMENT_TEAM = ABCDE12345;", "CODE_SIGN_STYLE = Automatic;\n\t\t\t\tDEVELOPMENT_TEAM = ZZZZZ99999;")' "app team"
xfails_pre "xcode: an app team that differs from app.json stops the run" preflight "target 'XShip' has team 'ZZZZZ99999', app.json ship.teamId differs"
git -C "$A" checkout -q "$XREL" -- "$PBX"; xrelease "restore project"
xchange "$PBX" 's.replace("/* ext-release */\n\t\t\t\tCODE_SIGN_STYLE = Automatic;\n\t\t\t\tDEVELOPMENT_TEAM = ABCDE12345;", "CODE_SIGN_STYLE = Automatic;\n\t\t\t\tDEVELOPMENT_TEAM = ZZZZZ99999;")' "widget team"
xfails_pre "xcode: an extension whose team differs stops the run" preflight "target XShipWidgets (Release) has team ZZZZZ99999, app.json ship.teamId differs"
git -C "$A" checkout -q "$XREL" -- "$PBX"; xrelease "restore project"
xchange "$PBX" 's.replace("com.example.xship.Widgets;\n\t\t\t};\n\t\t\tname = Release;", "com.example.xshipWidgets;\n\t\t\t};\n\t\t\tname = Release;")' "widget bundle"
xfails_pre "xcode: an extension bundle id not under the app's stops the run" preflight "target XShipWidgets (Release) has bundle id com.example.xshipWidgets, which is not under com.example.xship"
git -C "$A" checkout -q "$XREL" -- "$PBX"; xrelease "restore project"
xchange "$PBX" 's.replace("INFOPLIST_KEY_ITSAppUsesNonExemptEncryption = NO;\n\t\t\t\tINFOPLIST_KEY_NSHumanReadableCopyright = \"© 2026 Example; \\\"quoted\\\"\";\n\t\t\t\tPRODUCT_BUNDLE_IDENTIFIER = com.example.xship;\n\t\t\t};\n\t\t\tname = Release;", "INFOPLIST_KEY_ITSAppUsesNonExemptEncryption = YES;\n\t\t\t\tPRODUCT_BUNDLE_IDENTIFIER = com.example.xship;\n\t\t\t};\n\t\t\tname = Release;")' "encryption yes"
xfails_pre "xcode: ITSAppUsesNonExemptEncryption YES (build setting) stops the run" preflight "ITSAppUsesNonExemptEncryption isn't NO in the build setting INFOPLIST_KEY_ITSAppUsesNonExemptEncryption"
xchange "$PBX" 's.replace("INFOPLIST_KEY_ITSAppUsesNonExemptEncryption = YES;\n", "")' "encryption absent"
xfails_pre "xcode: ITSAppUsesNonExemptEncryption absent stops the run" preflight "ITSAppUsesNonExemptEncryption is not set for target XShip (Release)"
xchange XShip/Info.plist 's.replace("</dict>", "\t<key>ITSAppUsesNonExemptEncryption</key>\n\t<false/>\n</dict>")' "encryption in the plist"
ship "$A" --rehearse
[[ $CODE -eq 0 ]] && ok "xcode: ITSAppUsesNonExemptEncryption NO in the Info.plist file alone passes" || bad "xcode: plist encryption key (exit $CODE): $(tail -n 3 <<<"$OUT")"
xchange XShip/Info.plist 's.replace("<false/>", "<true/>")' "encryption true in the plist"
xfails_pre "xcode: ITSAppUsesNonExemptEncryption true in the Info.plist stops the run" preflight "ITSAppUsesNonExemptEncryption isn't NO in XShip/Info.plist"
git -C "$A" checkout -q "$XREL" -- "$PBX" XShip/Info.plist; xrelease "restore project"
git -C "$A" rm -q XShip/PrivacyInfo.xcprivacy; xrelease "no privacy manifest"
xfails_pre "xcode: no privacy manifest in the app target stops the run" preflight "target XShip has 0 privacy manifests"
git -C "$A" checkout -q "$XREL" -- XShip/PrivacyInfo.xcprivacy
xchange "$PBX" 's.replace("\t\t\t\tInfo.plist,\n\t\t\t);\n\t\t\ttarget = T1", "\t\t\t\tInfo.plist,\n\t\t\t\tPrivacyInfo.xcprivacy,\n\t\t\t);\n\t\t\ttarget = T1")' "privacy manifest excluded"
xfails_pre "xcode: a privacy manifest excluded from the app target stops the run" preflight "target XShip has 0 privacy manifests"
git -C "$A" checkout -q "$XREL" -- "$PBX"; xrelease "restore project"
python3 - "$A/XShip/PrivacyInfo.xcprivacy" <<'PY2'
import plistlib, sys
d = plistlib.load(open(sys.argv[1], "rb")); d["NSPrivacyAccessedAPITypes"][0]["NSPrivacyAccessedAPITypeReasons"] = []
plistlib.dump(d, open(sys.argv[1], "wb"))
PY2
xrelease "privacy reason gone"
xfails_pre "xcode: a required-reason API with no reason stops the run" preflight "privacy manifest lists NSPrivacyAccessedAPICategoryUserDefaults with no reason"
git -C "$A" checkout -q "$XREL" -- XShip/PrivacyInfo.xcprivacy; xrelease "restore privacy manifest"
xchange XShip/Assets.xcassets/AppIcon.appiconset/Contents.json 's.replace("\"appstore.png\"", "\"alpha.png\"")' "icon with alpha"
xfails_pre "xcode: a 1024 App Store icon with alpha stops the run" preflight "the 1024 icon alpha.png has an alpha channel"
git -C "$A" checkout -q "$XREL" -- XShip/Assets.xcassets; xrelease "restore icon"
nothing_left && ok "xcode: the failed preflights left nothing behind" || bad "xcode: left $(ls -A "$T/shiphome" "$T/dd" 2>&1)"

# --- preflight commands ------------------------------------------------------------------------------------------
XHEAD=$(git -C "$A" rev-parse HEAD)
X_T=$(calls tests)
FAKE_QA_EXIT=1 fails_before_upload "xcode: a failing preflight command stops the run before the tests" preflight "preflight command failed: scripts/qa.sh {commit} {toolkit}"
[[ $(calls tests) -eq $X_T ]] && grep -q "^ship: preflight: skipped scripts/schema.sh cloudkit/production.ckdb (no cloudkit/production.ckdb in the commit)$" <<<"$OUT" \
  && ok "xcode: a command whose ifExists file is not in the commit is skipped, and says so" || bad "xcode: ifExists skip: $(grep -e preflight <<<"$OUT")"
grep -q "^qa $XHEAD $K in $T/shiphome/run-XShip\.[^/]*/src$" "$FAKE_LOG" \
  && ok "xcode: preflight commands run in the scratch copy, with {commit} and {toolkit} replaced" || bad "xcode: qa call: $(grep '^qa' "$FAKE_LOG")"
mkdir -p "$A/cloudkit"; echo "DEFINE SCHEMA" >"$A/cloudkit/production.ckdb"; xrelease "schema export"
X_Q=$(calls qa)
FAKE_SCHEMA_EXIT=1 fails_before_upload "xcode: a failing ifExists command stops the run when its file is there" preflight "preflight command failed: scripts/schema.sh cloudkit/production.ckdb"
[[ $(calls qa) -eq $X_Q ]] && ok "xcode: preflight commands run in order and stop at the first failure" || bad "xcode: qa ran after the schema failed"

# --- --rehearse: preflight commands, tests, archive, export; nothing kept --------------------------------------------
XU0=$(uploads); X_T=$(calls tests); X_Q=$(calls qa); X_S=$(calls schema); X_A=$(calls "xcodebuild archive"); X_E=$(grep -c -- '-exportArchive' "$FAKE_LOG" || true)
echo "40 VALID" >"$FAKE_ASC_BUILDS"   # above the source's 30: only a rehearsal passes
echo "branch work" >"$A/branch.txt"; git -C "$A" add -A; git -C "$A" commit -qm "release PR branch"
XRH=$(git -C "$A" rev-parse HEAD)
ship "$A" --rehearse
if [[ $CODE -eq 0 ]] && grep -q "^ship: report: REHEARSAL: XShip 2.0.0 (30), commit ${XRH:0:7}, .ipa [0-9.]* MB; nothing was uploaded, tagged, or kept$" <<<"$OUT"; then
  ok "xcode: --rehearse passes off origin/main with a build not above App Store Connect's"
else bad "xcode: --rehearse (exit $CODE): $(tail -n 6 <<<"$OUT")"; fi
[[ $(calls tests) -eq $((X_T + 1)) && $(calls qa) -eq $((X_Q + 1)) && $(calls schema) -eq $((X_S + 1)) && $(calls "xcodebuild archive") -eq $((X_A + 1)) \
   && $(grep -c -- '-exportArchive' "$FAKE_LOG") -eq $((X_E + 1)) ]] && ok "xcode: --rehearse runs the preflight commands, the tests, the archive, and the export, once each" \
  || bad "xcode: --rehearse stages (tests $X_T -> $(calls tests), qa $X_Q -> $(calls qa), archive $X_A -> $(calls "xcodebuild archive"))"
grep -q "^tests --unit-only in $T/shiphome/run-XShip" "$FAKE_LOG" && ok "xcode: the tests run in the scratch copy" || bad "xcode: tests ran elsewhere"
grep -q "^test-output $T/shiphome/run-XShip\.[^/]*/test-output$" <<<"$(grep '^test-output ' "$FAKE_LOG" | tail -n 1)" \
  && ok "xcode: the tests' log and result bundle (TEST_OUTPUT_DIR) go in the scratch folder" || bad "xcode: TEST_OUTPUT_DIR: $(grep '^test-output ' "$FAKE_LOG" | tail -n 1)"
ARCH=$(grep '^xcodebuild archive' "$FAKE_LOG" | tail -n 1)
if grep -q -- "^xcodebuild archive -project $T/shiphome/run-XShip\.[^/ ]*/src/XShip.xcodeproj -scheme XShip -configuration Release -destination generic/platform=iOS -archivePath $T/shiphome/run-XShip\.[^/ ]*/XShip.xcarchive -derivedDataPath $T/shiphome/run-XShip\.[^/ ]*/DerivedData -allowProvisioningUpdates -authenticationKeyPath " <<<"$ARCH"; then
  ok "xcode: xcodebuild archive, Release, generic iOS, archive and DerivedData in the scratch folder, signed in with the key"
else bad "xcode: archive command: $ARCH"; fi
grep -q '^ship: build: archived scheme XShip, Release, generic iOS; signed in with the App Store Connect key$' <<<"$OUT" || bad "xcode: archive pass line: $(grep '^ship: build' <<<"$OUT")"
grep -q '^ship: export: embedded apps and extensions at 2.0.0 (30): PlugIns/Widgets.appex; encryption NO; privacy manifest present$' <<<"$OUT" \
  && ok "xcode: the export checks the embedded extension (and skips the framework)" || bad "xcode: ipa line: $(grep '^ship: export' <<<"$OUT")"
grep -q '^ship: preflight: targets that ship: XShip XShipWidgets; version 2.0.0 and build 30 in each; icon: AppIcon.appiconset, 1 1024 image(s) without alpha$' <<<"$OUT" \
  && ok "xcode: preflight names the targets that ship (the test target is not one) and the icon checked" || bad "xcode: preflight line: $(grep '^ship: preflight' <<<"$OUT")"
INPUT=$(grep '^xcode-input ' "$FAKE_LOG" | tail -n 1)
if grep -q ' XShip/App.swift' <<<"$INPUT" && ! grep -q -e 'untracked-from-tests.txt' -e 'built-by-tests' -e 'qa-report.txt' <<<"$INPUT"; then
  ok "xcode: files the tests and the preflight commands wrote never reach the archive"
else bad "xcode: the archive saw: $INPUT"; fi
nothing_left && [[ -z "$(ls -A "$T/shiphome")" ]] && ok "xcode: --rehearse leaves nothing (no .ipa, no scratch folder, no DerivedData of the copy, no lock)" \
  || bad "xcode: --rehearse left: $(ls -A "$T/shiphome" "$T/dd")"
[[ -z "$(git -C "$A" ls-remote --tags origin)" && $(uploads) -eq $XU0 ]] && ok "xcode: --rehearse uploads and tags nothing" || bad "xcode: --rehearse uploaded or tagged"
ASC_KEY_ID="" ASC_ISSUER_ID="" ASC_KEY_PATH="" ship "$A" --rehearse
[[ $CODE -eq 0 ]] && grep -q '^ship: build: archived .*signed in with the Xcode account$' <<<"$OUT" && ! grep -q -- '-authenticationKeyPath' <<<"$(grep '^xcodebuild archive' "$FAKE_LOG" | tail -n 1)" \
  && ok "xcode: --rehearse needs no credentials; the archive then uses the Xcode account" || bad "xcode: --rehearse without credentials (exit $CODE): $(tail -n 3 <<<"$OUT")"

# --- tests, archive, and .ipa failures -------------------------------------------------------------------------------
FAKE_TEST_EXIT=1 fails_before_upload "xcode: failing tests stop the run" tests "the tests failed (scripts/test.sh --unit-only)" --rehearse
nothing_left && ok "xcode: the tests' DerivedData of the scratch copy is deleted after a failure too" || bad "xcode: DerivedData left: $(ls -A "$T/dd")"
# A compile error with the key configured: one archive, no second try with
# the Xcode account, and the error line shown though it is far from the end.
A0=$(calls "xcodebuild archive")
FAKE_XCB_BREAK=archive-fail fails_before_upload "xcode: a failed archive stops the run" build "xcodebuild archive failed" --rehearse
grep -q 'Command line invocation' <<<"$OUT" && grep -q -F -- '-authenticationKeyID [redacted]' <<<"$OUT" && ! grep -q -F -e "$ASC_KEY_ID" -e "$ASC_KEY_PATH" <<<"$OUT" \
  && ok "xcode: a failed archive shows xcodebuild's output with the key's values scrubbed" || bad "xcode: archive failure output: $(tail -n 8 <<<"$OUT")"
if [[ $(calls "xcodebuild archive") -eq $((A0 + 1)) ]] && ! grep -q -e 'could not sign; trying the Xcode account' -e 'both sign-ins failed' <<<"$OUT" \
   && grep -q "^    | /src/XShip/App.swift:3:5: error: cannot find 'Widgte' in scope$" <<<"$OUT" \
   && grep -q 'archive: failed with the App Store Connect key, and not at signing; not trying the Xcode account' <<<"$OUT"; then
  ok "xcode: a compile error is one archive, not retried with the Xcode account, and its error line is shown"
else bad "xcode: compile error (archives $A0 -> $(calls "xcodebuild archive")): $(tail -n 12 <<<"$OUT")"; fi
A0=$(calls "xcodebuild archive")
FAKE_XCB_BREAK=archive-key-denied ship "$A" --rehearse
if [[ $CODE -eq 0 && $(calls "xcodebuild archive") -eq $((A0 + 2)) ]] && ! grep -q -- '-authenticationKeyPath' <<<"$(grep '^xcodebuild archive' "$FAKE_LOG" | tail -n 1)" \
   && grep -q '^ship: build: archived .*signed in with the Xcode account$' <<<"$OUT"; then
  ok "xcode: an archive the key cannot sign is tried again with the Xcode account"
else bad "xcode: archive fallback (exit $CODE): $(tail -n 4 <<<"$OUT")"; fi
A0=$(calls "xcodebuild archive")
FAKE_XCB_BREAK=archive-all-denied fails_before_upload "xcode: an archive neither sign-in can sign stops the run" build "xcodebuild archive failed" --rehearse
[[ $(calls "xcodebuild archive") -eq $((A0 + 2)) ]] && grep -q 'archive: both sign-ins failed; the key attempt said: error: Signing for "XShip" requires a development team' <<<"$OUT" \
  && grep -q '^    | error: No Accounts: Add a new account' <<<"$OUT" \
  && ok "xcode: ... after trying both, with each attempt's error" || bad "xcode: both sign-ins failed (archives $A0 -> $(calls "xcodebuild archive")): $(tail -n 6 <<<"$OUT")"
ASC_SIGNING_CONFIG="$T/signing.json" ship "$A" --rehearse
[[ $CODE -eq 0 ]] && grep -q -- '-authenticationKeyID SIGNKEY99' <<<"$(grep '^xcodebuild archive' "$FAKE_LOG" | tail -n 1)" \
  && ok "xcode: the archive uses the separate signing key when one is configured" || bad "xcode: archive signing key (exit $CODE)"
A0=$(calls "xcodebuild archive")
ASC_SIGNING_CONFIG="$T/signing-broken.json" fails_before_upload "xcode: a broken signing.json stops the archive" build "xcodebuild archive failed" --rehearse
grep -q "the archive's App Store Connect key could not be loaded" <<<"$OUT" && [[ $(calls "xcodebuild archive") -eq $A0 ]] \
  && ok "xcode: ... with that reason, before xcodebuild runs" || bad "xcode: broken signing.json: $(tail -n 4 <<<"$OUT")"
for c in "appex-build|PlugIns/Widgets.appex in the .ipa is 2.0.0 (1), the app is 2.0.0 (30)" \
         "appex-version|PlugIns/Widgets.appex in the .ipa is 9.9 (30), the app is 2.0.0 (30)" \
         "ipa-encryption|does not say ITSAppUsesNonExemptEncryption NO" "ipa-privacy|the .ipa's app has no PrivacyInfo.xcprivacy" \
         "ipa-xctest|the .ipa holds a test bundle (Payload/XShip.app/PlugIns/AppTests.xctest)"; do
  FAKE_XCB_BREAK=${c%%|*} fails_before_upload "xcode .ipa check: ${c%%|*}" export "${c#*|}" --rehearse
done
nothing_left && ok "xcode: no failed run left anything" || bad "xcode: left $(ls -A "$T/shiphome" "$T/dd")"

# --- a killed run's DerivedData is deleted by the next run ------------------------------------------------------------
# ddfolder <name> <workspace path>: a DerivedData folder as Xcode makes one.
ddfolder() {
  mkdir -p "$T/dd/$1"
  printf '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict><key>WorkspacePath</key><string>%s</string></dict></plist>\n' "$2" >"$T/dd/$1/info.plist"
}
mkdir -p "$T/shiphome/run-XShip.killed1/src"
ddfolder XShip-killed "$T/shiphome/run-XShip.killed1/src/XShip.xcodeproj"   # its run folder is still there
ddfolder XShip-older "$T/shiphome/run-XShip.gone22/src/XShip.xcodeproj"     # its run folder was deleted earlier
ddfolder XShip-kept "$T/shiphome/XShip-1.0-1/XShip.xcodeproj"               # in SHIP_HOME, not a run folder
ddfolder XShip-mine "$A/XShip.xcodeproj"                                      # Joe's own build of the repo
ship "$A" --rehearse
if [[ $CODE -eq 0 && ! -e "$T/dd/XShip-killed" && ! -e "$T/dd/XShip-older" && -d "$T/dd/XShip-kept" && -d "$T/dd/XShip-mine" && -d "$T/dd/Other-keep" ]] \
   && grep -q "^ship: deleting $T/dd/XShip-killed, Xcode build data of a ship that was killed$" <<<"$OUT" \
   && grep -q "^ship: deleting $T/dd/XShip-older, Xcode build data of a ship that was killed$" <<<"$OUT"; then
  ok "xcode: a run deletes the DerivedData of killed runs' scratch copies, and nothing else in DerivedData"
else bad "xcode: stale DerivedData (exit $CODE, left $(ls -A "$T/dd" | tr '\n' ' ')): $(grep -e deleting -e FAILED <<<"$OUT")"; fi
rm -rf "$T/dd/XShip-kept" "$T/dd/XShip-mine"

# --- --no-upload, --upload-only, a full ship, --verify-only -----------------------------------------------------------
git -C "$A" reset -q --hard "$(git -C "$A" rev-parse origin/main)"
echo "29 VALID" >"$FAKE_ASC_BUILDS"
XB=$(git -C "$A" rev-parse HEAD)
X_Q=$(calls qa); XU0=$(uploads)
ship "$A" --no-upload
XKEPT="$T/shiphome/XShip-2.0.0-30"
if [[ $CODE -eq 0 && -f "$XKEPT/XShip.ipa" && $(uploads) -eq $XU0 && $(calls qa) -eq $((X_Q + 1)) ]] && nothing_left; then
  ok "xcode: --no-upload runs the preflight commands, keeps one .ipa, uploads nothing"
else bad "xcode: --no-upload (exit $CODE): $(tail -n 4 <<<"$OUT")"; fi
XK_SHA=$(python3 "$K/lib/ship.py" sha256 "$XKEPT/XShip.ipa")
X_Q=$(calls qa); X_T=$(calls tests); X_X=$(calls xcodebuild)
ship "$A" --upload-only "$XKEPT"
if [[ $CODE -eq 0 && $(uploads) -eq $((XU0 + 1)) && "$(tail -n 1 "$FAKE_UPLOADS")" == "$XK_SHA" && $(calls qa) -eq $X_Q && $(calls tests) -eq $X_T && $(calls xcodebuild) -eq $X_X ]] \
   && [[ "$(git -C "$T/xorigin.git" rev-parse refs/tags/v2.0.0 2>/dev/null)" == "$XB" && ! -e "$XKEPT" ]] && nothing_left; then
  ok "xcode: --upload-only sends the kept .ipa unchanged, runs no preflight command, test, or build, and tags v2.0.0"
else bad "xcode: --upload-only (exit $CODE, uploads $(uploads)): $(tail -n 4 <<<"$OUT")"; fi
xchange Versions.xcconfig 's.replace("= 30", "= 31")' "Release 2.0.0 build 31"
XB31=$(git -C "$A" rev-parse HEAD)
U0=$(uploads); X_Q=$(calls qa)
ship "$A"
if [[ $CODE -eq 0 && $(uploads) -eq $((U0 + 1)) && $(calls qa) -eq $((X_Q + 1)) && "$(git -C "$T/xorigin.git" rev-parse refs/tags/v2.0.0)" == "$XB31" ]] \
   && grep -q "^ship: report: XShip 2.0.0 (31), commit ${XB31:0:7}, .ipa [0-9.]* MB, uploaded and VALID, tagged v2.0.0$" <<<"$OUT" \
   && [[ -z "$(ls -A "$T/shiphome")" ]] && nothing_left; then
  ok "xcode: a full ship runs the preflight commands, builds once, uploads, verifies, tags, and leaves nothing"
else bad "xcode: full ship (exit $CODE): $(tail -n 5 <<<"$OUT")"; fi
for s in preflight tests build export upload verify tag; do
  grep -q "^ship: $s: passed" <<<"$OUT" || bad "xcode full ship: no pass line for $s"
done
fails_before_upload "xcode: the same build cannot ship twice" preflight "build 31 is not higher than 31"
xchange Versions.xcconfig 's.replace("= 31", "= 32")' "build 32"
XB32=$(git -C "$A" rev-parse HEAD)
FAKE_PROCESSED_STATE=PROCESSING ship "$A"
[[ $CODE -eq 1 ]] && grep -q 'FAILED at verify: build 32 not VALID' <<<"$OUT" || bad "xcode: verify timeout (exit $CODE): $(tail -n 2 <<<"$OUT")"
sed -i.bak 's/^32 PROCESSING$/32 VALID/' "$FAKE_ASC_BUILDS"; rm -f "$FAKE_ASC_BUILDS.bak"
X_Q=$(calls qa); U0=$(uploads)
ship "$A" --verify-only
[[ $CODE -eq 0 && $(calls qa) -eq $X_Q && $(uploads) -eq $U0 && "$(git -C "$T/xorigin.git" rev-parse refs/tags/v2.0.0)" == "$XB32" ]] && nothing_left \
  && ok "xcode: --verify-only finishes the run with no preflight command, test, build, or upload" || bad "xcode: --verify-only (exit $CODE): $(tail -n 3 <<<"$OUT")"
[[ -z "$(git -C "$A" status --porcelain)" ]] && ok "xcode: the repo itself is never written to" || bad "xcode: the repo changed: $(git -C "$A" status --porcelain)"
grep -q -F "SIGNKEY99" "$ALL_OUT" && bad "xcode: the signing key id was printed" || ok "xcode: the signing key id is not printed"

# --- requiredIfChanged: a skipped preflight command becomes required when matching files changed ---------------------
# v2.0.0 is on XB32 (above). The schema export goes away, and the schema
# command is required when anything under Models/ (any depth) changed since
# the previous release tag.
xedit .claude/app.json 's.replace("\"ifExists\": \"cloudkit/production.ckdb\"}", "\"ifExists\": \"cloudkit/production.ckdb\", \"requiredIfChanged\": [\"Models/**/*.swift\", \"XShip/Schema?.swift\"]}")'
git -C "$A" rm -q cloudkit/production.ckdb
xchange Versions.xcconfig 's.replace("= 32", "= 33")' "build 33, no model change"
X_S=$(calls schema); X_T=$(calls tests)
ship "$A" --no-upload
if [[ $CODE -eq 0 && $(calls schema) -eq $X_S ]] \
   && grep -q "^ship: preflight: skipped scripts/schema.sh cloudkit/production.ckdb (no cloudkit/production.ckdb in the commit; no file matching requiredIfChanged changed since v2.0.0)$" <<<"$OUT"; then
  ok "xcode requiredIfChanged: nothing matching changed since the last tag: skipped, and says so"
else bad "xcode requiredIfChanged skip (exit $CODE): $(grep -e preflight -e FAILED <<<"$OUT")"; fi
rm -rf "$T/shiphome"/XShip-*
mkdir -p "$A/Models/Deep/Sub"; echo "// model" >"$A/Models/Item.swift"; echo "// model" >"$A/Models/Deep/Sub/Route.swift"; echo "notes" >"$A/Models/README.md"
xrelease "model change"
X_T=$(calls tests); X_A=$(calls "xcodebuild archive")
fails_before_upload "xcode requiredIfChanged: a model change with no schema export stops a real run" preflight \
  "scripts/schema.sh cloudkit/production.ckdb is required: no cloudkit/production.ckdb in the commit, and 2 file(s) matching requiredIfChanged changed since v2.0.0$" --no-upload
[[ $(calls tests) -eq $X_T && $(calls "xcodebuild archive") -eq $X_A ]] && ok "xcode requiredIfChanged: ... before the tests and the build" || bad "xcode requiredIfChanged: went on past preflight"
ship "$A" --rehearse
[[ $CODE -eq 0 ]] && grep -q "^ship: preflight: REHEARSAL WARNING: a real ship would fail here: scripts/schema.sh cloudkit/production.ckdb is required: no cloudkit/production.ckdb in the commit, and 2 file(s) matching requiredIfChanged changed since v2.0.0$" <<<"$OUT" \
  && ok "xcode requiredIfChanged: --rehearse passes, with a line saying a real ship would fail" || bad "xcode requiredIfChanged rehearse (exit $CODE): $(grep -e preflight -e FAILED <<<"$OUT")"
git -C "$A" tag v2.0.1   # a tag on HEAD itself is not the previous release
ship "$A" --rehearse
grep -q "REHEARSAL WARNING: a real ship would fail here: .* 2 file(s) matching requiredIfChanged changed since v2.0.0$" <<<"$OUT" \
  && ok "xcode requiredIfChanged: a tag on HEAD itself is not the previous release" || bad "xcode requiredIfChanged tag on HEAD: $(grep -e preflight <<<"$OUT")"
git -C "$A" tag -d v2.0.1 >/dev/null
xedit .claude/app.json 's.replace("\"Models/**/*.swift\", ", "")'; git -C "$A" add -A; git -C "$A" commit -qm "only the Schema glob"
ship "$A" --rehearse
[[ $CODE -eq 0 ]] && grep -q "^ship: preflight: skipped scripts/schema.sh cloudkit/production.ckdb (no cloudkit/production.ckdb in the commit; no file matching requiredIfChanged changed since v2.0.0); a real ship would skip it too$" <<<"$OUT" \
  && ok "xcode requiredIfChanged: --rehearse says a real ship would skip it when nothing matching changed" || bad "xcode requiredIfChanged rehearse skip: $(grep -e preflight <<<"$OUT")"
git -C "$A" reset -q --hard HEAD~1
git -C "$A" tag -d v2.0.0 >/dev/null   # no earlier release tag at all
ship "$A" --rehearse
grep -q "REHEARSAL WARNING: a real ship would fail here: .* and 2 file(s) matching requiredIfChanged counted as changed: there is no earlier v\* tag$" <<<"$OUT" \
  && ok "xcode requiredIfChanged: with no earlier tag, every matching file counts as changed" || bad "xcode requiredIfChanged no tag: $(grep -e preflight <<<"$OUT")"
git -C "$A" tag v2.0.0 "$XB32"
mkdir -p "$A/cloudkit"; echo "DEFINE SCHEMA" >"$A/cloudkit/production.ckdb"; xrelease "schema export with the model change"
X_S=$(calls schema)
ship "$A" --rehearse
[[ $CODE -eq 0 && $(calls schema) -eq $((X_S + 1)) ]] && ! grep -q -e 'requiredIfChanged' -e 'REHEARSAL WARNING' <<<"$OUT" \
  && ok "xcode requiredIfChanged: with the export committed the command runs as before" || bad "xcode requiredIfChanged with export (exit $CODE): $(grep -e preflight <<<"$OUT")"

# changed-since-release on its own: the ** and ? globs, and the tags it picks.
G="$T/globrepo"; git init -q "$G"
mkdir -p "$G/a/b/c" "$G/x"; for f in top.swift a/one.swift a/b/c/deep.swift a/b/c/deep.txt x/M1.swift x/M12.swift; do echo 1 >"$G/$f"; done
git -C "$G" add -A; git -C "$G" commit -qm one
chg() { python3 "$K/lib/ship.py" changed-since-release "$G" HEAD "$@" | tr '\n' ' '; }
[[ "$(chg 'a/**/*.swift')" == "CHG_BASE='' CHG_COUNT=2 " ]] && ok "changed-since-release: no tag counts every matching file; ** matches zero folders and several" || bad "changed-since-release no tag: $(chg 'a/**/*.swift')"
[[ "$(chg '*.swift' 'x/M?.swift')" == "CHG_BASE='' CHG_COUNT=2 " ]] && ok "changed-since-release: * and ? never cross a folder" || bad "changed-since-release * ?: $(chg '*.swift' 'x/M?.swift')"
[[ "$(chg 'a/**')" == "CHG_BASE='' CHG_COUNT=3 " ]] && ok "changed-since-release: a trailing ** is everything below" || bad "changed-since-release a/**: $(chg 'a/**')"
git -C "$G" tag v1.9.0; git -C "$G" tag v1.10.0
echo 2 >"$G/a/b/c/deep.swift"; git -C "$G" commit -qam two; git -C "$G" tag v1.10.1
[[ "$(chg 'a/**/*.swift')" == "CHG_BASE=v1.10.0 CHG_COUNT=1 " ]] && ok "changed-since-release: the newest v* tag below HEAD (by version, not HEAD's own)" || bad "changed-since-release tags: $(chg 'a/**/*.swift')"
git -C "$G" checkout -q -b off HEAD~1; git -C "$G" commit -q --allow-empty -m offshoot; git -C "$G" tag v99.0.0; git -C "$G" checkout -q -
[[ "$(chg 'a/**/*.swift')" == "CHG_BASE=v1.10.0 CHG_COUNT=1 " ]] && ok "changed-since-release: a tag that is not an ancestor of HEAD is never the base" || bad "changed-since-release non-ancestor tag: $(chg 'a/**/*.swift')"

# --- .xcconfig #include and $(inherited) ---------------------------------------------------------------------------------
XC="$T/xcc"; mkdir -p "$XC/sub"
printf 'MARKETING_VERSION = 2.0.0\nCURRENT_PROJECT_VERSION = 30\nOTHER = base\n' >"$XC/sub/Versions.xcconfig"
printf '#include "sub/Versions.xcconfig"\nCURRENT_PROJECT_VERSION = 31\nMARKETING_VERSION = $(inherited)\nOTHER = $(inherited) more\nONLY_UP = $(inherited)\n#include? "missing.xcconfig"\n' >"$XC/Target.xcconfig"
xcc() { python3 -c 'import sys, json; sys.path.insert(0, sys.argv[1]); import ship; print(json.dumps(ship.parse_xcconfig(sys.argv[2]), sort_keys=True))' "$K/lib" "$@" 2>&1; }
[[ "$(xcc "$XC/Target.xcconfig")" == '{"CURRENT_PROJECT_VERSION": "31", "MARKETING_VERSION": "2.0.0", "ONLY_UP": "$(inherited)", "OTHER": "base more"}' ]] \
  && ok "xcconfig: #include is read in place, a later line wins, and a later \$(inherited) is the included value (not the next level up)" || bad "xcconfig include: $(xcc "$XC/Target.xcconfig")"
printf '#include "nowhere.xcconfig"\n' >"$XC/Bad.xcconfig"
grep -q "cannot read nowhere.xcconfig" <<<"$(xcc "$XC/Bad.xcconfig")" && ok "xcconfig: a missing #include stops the check" || bad "xcconfig missing include: $(xcc "$XC/Bad.xcconfig")"
printf '#include "Loop.xcconfig"\n' >"$XC/Loop.xcconfig"
grep -q "Loop.xcconfig includes itself" <<<"$(xcc "$XC/Loop.xcconfig")" && ok "xcconfig: an #include loop stops the check" || bad "xcconfig loop: $(xcc "$XC/Loop.xcconfig")"
# End to end: the widget's configurations based on an .xcconfig that includes
# the version file and says $(inherited).
git -C "$A" reset -q --hard "$(git -C "$A" rev-parse origin/main)"
printf '#include "Versions.xcconfig"\nCURRENT_PROJECT_VERSION = $(inherited)\n' >"$A/Widget.xcconfig"
xedit "$PBX" 's.replace("F4 /* Versions.xcconfig */ = {isa", "F5 = {isa = PBXFileReference; path = Widget.xcconfig; sourceTree = \"<group>\"; };\n\t\tF4 /* Versions.xcconfig */ = {isa").replace("C2D /* Debug */ = {\n\t\t\tisa = XCBuildConfiguration;", "C2D /* Debug */ = {\n\t\t\tisa = XCBuildConfiguration;\n\t\t\tbaseConfigurationReference = F5;").replace("C2R /* Release */ = {\n\t\t\tisa = XCBuildConfiguration;", "C2R /* Release */ = {\n\t\t\tisa = XCBuildConfiguration;\n\t\t\tbaseConfigurationReference = F5;").replace("F4 /* Versions.xcconfig */,\n", "F4 /* Versions.xcconfig */,\n\t\t\t\tF5,\n")'
XSRC=$(python3 "$K/lib/ship.py" xcode-source "$A" XShip.xcodeproj Versions.xcconfig MARKETING_VERSION CURRENT_PROJECT_VERSION XShip 2>&1 | tr "\n" " " || true)
[[ "$XSRC" == *"SRC_BUILD=33 "* && "$XSRC" == *"SRC_TARGETS='XShip XShipWidgets'"* ]] && ok "xcconfig: a target based on an .xcconfig that includes the version file passes" || bad "xcconfig e2e: $XSRC"
printf '#include "Versions.xcconfig"\nCURRENT_PROJECT_VERSION = 34\n' >"$A/Widget.xcconfig"
grep -q "build mismatch: target XShipWidgets (Debug) has CURRENT_PROJECT_VERSION 34" <<<"$(python3 "$K/lib/ship.py" xcode-source "$A" XShip.xcodeproj Versions.xcconfig MARKETING_VERSION CURRENT_PROJECT_VERSION XShip 2>&1)" \
  && ok "xcconfig: ... and one whose later line overrides the included build is caught" || bad "xcconfig e2e override"
git -C "$A" checkout -q -- . && rm -f "$A/Widget.xcconfig"

# --- credentials never appear in any output -------------------------------------------------------------------------------------
LEAKS=""
for v in "$ASC_KEY_ID" "$ASC_ISSUER_ID" "$ASC_KEY_PATH" "FAKEKEYBODYzXq81pL0wQ" "AuthKey_"; do
  grep -q -F -- "$v" "$ALL_OUT" && LEAKS="$LEAKS $v"
done
[[ -z "$LEAKS" ]] && ok "ship: no credential value appears in any output" || bad "ship: credentials printed:$LEAKS"
grep -q -F '[redacted]' "$ALL_OUT" && ok "ship: altool's output is scrubbed, not dropped" || bad "ship: never saw a scrubbed altool line"

echo
if [[ $FAILS -gt 0 ]]; then echo "test_ship: $FAILS check(s) failed"; exit 1; fi
echo "test_ship: all checks passed"
