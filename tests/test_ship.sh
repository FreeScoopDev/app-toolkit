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
        sys.exit("** ARCHIVE FAILED **")
    pbx = open(os.path.join(opt("-project"), "project.pbxproj")).read()
    os.makedirs(opt("-archivePath"))
    json.dump({"version": re.search(r"MARKETING_VERSION = (.*);", pbx).group(1),
               "build": re.search(r"CURRENT_PROJECT_VERSION = (.*);", pbx).group(1),
               "name": os.path.basename(opt("-scheme"))},
              open(os.path.join(opt("-archivePath"), "fake.json"), "w"))
elif "-exportArchive" in a:
    # The real xcodebuild prints its whole command line, key arguments included.
    print("Command line invocation:\n    /usr/bin/xcodebuild " + " ".join(a))
    if brk == "export-fail":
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
    with zipfile.ZipFile(os.path.join(out, info["name"] + ".ipa"), "w") as z:
        z.writestr(f"Payload/{info['name']}.app/Info.plist", plistlib.dumps(plist))
        z.writestr(f"Payload/{info['name']}.app/{info['name']}", os.urandom(4096))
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

# asc.py builds: the table the real one prints, from FAKE_ASC_BUILDS.
cat >"$FB/asc.py" <<'EOF'
import os, sys
open(os.environ["FAKE_LOG"], "a").write("asc " + " ".join(sys.argv[1:]) + "\n")
if os.environ.get("FAKE_ASC_FAIL"):
    sys.exit("HTTP 401 from App Store Connect")
assert sys.argv[1] == "builds" and sys.argv[2] == os.environ["FAKE_BUNDLE"], sys.argv
print("BUILD  STATE       EXPIRED  UPLOADED                   COMMIT")
for line in reversed(open(os.environ["FAKE_ASC_BUILDS"]).read().split("\n")):
    if line.strip():
        b, s = line.split()
        print(f"{b:<5}  {s:<10}  False    2026-12-16T10:00:00-08:00  -")
print("COMMIT comes from the Xcode Cloud run that made the build; '-' means Xcode Cloud lists no such run.")
EOF

# gh: the release PR lookup in release-build-check.sh, from FAKE_GH_PRS.
cat >"$FB/gh" <<'EOF'
#!/usr/bin/env bash
q=""; while [ $# -gt 0 ]; do [ "$1" = "--jq" ] && q="$2"; shift; done
jq -r "$q" "$FAKE_GH_PRS"
EOF
chmod +x "$FB"/*
export FAKE_BUNDLE="com.example.shiptest" FAKE_GH_PRS="$T/prs.json"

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
    "$SHIP_BASH" "${SHIP_SCRIPT:-$K/bin/ship.sh}" "$@" 2>&1) || CODE=$?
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
[[ $CODE -eq 2 ]] && grep -q "engine 'xcode' is not supported yet" <<<"$OUT" && ok "ship: an engine with no backend is refused" || bad "ship: xcode engine (exit $CODE): $OUT"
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
# A signing key that is configured but cannot be loaded stops the export; it is not a silent fall back.
echo '{broken' >"$T/signing-broken.json"
E0=$(grep -c -- '-exportArchive' "$FAKE_LOG" || true)
ASC_SIGNING_CONFIG="$T/signing-broken.json" ship "$A" --rehearse
if [[ $CODE -ne 0 && $(grep -c -- '-exportArchive' "$FAKE_LOG") -eq $E0 ]] && grep -q "App Store Connect key could not be loaded" <<<"$OUT"; then
  ok "ship: a broken signing.json stops the export with that reason"
else bad "ship: broken signing.json (exit $CODE): $(tail -n 5 <<<"$OUT")"; fi
grep -q -F "SIGNKEY99" "$ALL_OUT" && bad "ship: the signing key id was printed" || ok "ship: the signing key id is not printed"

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
