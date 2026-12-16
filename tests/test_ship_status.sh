#!/usr/bin/env bash
#
# bin/ship-status.sh end to end, run by tests/selftest.sh. A fake asc.py
# answers versions and builds from files and logs every call; the apps are
# temp git repos with bare origins; the ship cache is a temp folder. Nothing
# real is read: HOME, SHIP_HOME, and the ASC_* variables point into $T.
#
# Each flag has a case that must raise it and a clean app that must not, so
# a check that stopped flagging goes red here.
set -euo pipefail
K="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf -- "${T:?}"' EXIT
export GIT_AUTHOR_NAME=selftest GIT_AUTHOR_EMAIL=selftest@example.com
export GIT_COMMITTER_NAME=selftest GIT_COMMITTER_EMAIL=selftest@example.com
export PYTHONDONTWRITEBYTECODE=1
FAILS=0
ok()  { echo "ok    $1"; }
bad() { echo "FAIL  $1"; FAILS=$((FAILS + 1)); }

# Fake credentials. None of these may ever be printed.
mkdir -p "$T/keys" "$T/home" "$T/cache" "$T/asc"
export HOME="$T/home" SHIP_HOME="$T/cache" SHIP_STATUS_CONFIG="$T/home/no-such-file"
export ASC_KEY_ID="FAKEKEYID4242" ASC_ISSUER_ID="fake-issuer-0b7e-4d1a-8c2f-1234"
export ASC_KEY_PATH="$T/keys/AuthKey_FAKEKEYID4242.p8" ASC_CONFIG="$T/keys/no-config.json"
printf -- '-----BEGIN PRIVATE KEY-----\nFAKEKEYBODYq7Zt20vMx\n-----END PRIVATE KEY-----\n' >"$ASC_KEY_PATH"
unset SHIP_STATUS_REPOS

# Fake asc.py: "<cmd> <app> ..." -> $FAKE_ASC_DIR/<app>.<cmd>; logs argv.
export FAKE_ASC_DIR="$T/asc" FAKE_ASC_LOG="$T/asc.log"
cat >"$T/fake_asc.py" <<'PY'
import os, sys
with open(os.environ["FAKE_ASC_LOG"], "a") as f:
    f.write(" ".join(sys.argv[1:]) + "\n")
cmd, app = sys.argv[1], sys.argv[2]
if app == "fail.example.app":
    print("HTTP 401 for key " + os.environ["ASC_KEY_ID"] + " issuer " + os.environ["ASC_ISSUER_ID"], file=sys.stderr)
    sys.exit(1)
path = os.path.join(os.environ["FAKE_ASC_DIR"], f"{app}.{cmd}")
sys.stdout.write(open(path).read())
PY
export SHIP_STATUS_ASC="$T/fake_asc.py"
STATUS="$K/bin/ship-status.sh"

# make_repo <dir> <app> <engine> <bundle>: a repo with a bare origin.
make_repo() {
  local dir=$1 app=$2 engine=$3 bundle=$4
  git init -q --bare "$dir.git"
  git init -q -b main "$dir"
  git -C "$dir" remote add origin "$dir.git"
  mkdir -p "$dir/.claude"
  if [ "$engine" = xcode ]; then
    cat >"$dir/.claude/app.json" <<JSON
{"app": "$app", "project": "$app.xcodeproj", "scheme": "$app", "unitTestTarget": "${app}Tests", "lintExcluded": [],
 "versionSource": "Versions.xcconfig",
 "ship": {"engine": "xcode", "teamId": "ABCDE12345", "bundleId": "$bundle", "testCommand": ["true"],
          "xcode": {"versionFile": "Versions.xcconfig"}}}
JSON
  elif [ "$engine" = godot ]; then
    cat >"$dir/.claude/app.json" <<JSON
{"app": "$app", "project": "project.godot", "scheme": "iOS", "unitTestTarget": "-", "lintExcluded": [],
 "ship": {"engine": "godot", "teamId": "ABCDE12345", "bundleId": "$bundle", "testCommand": ["true"],
          "godot": {"preset": "iOS", "requiredInProject": []}}}
JSON
  else
    cat >"$dir/.claude/app.json" <<JSON
{"app": "$app", "project": "$app.xcodeproj", "scheme": "$app", "unitTestTarget": "${app}Tests", "lintExcluded": []}
JSON
  fi
}
# set_build <dir> <engine> <version> <build>
set_build() {
  if [ "$2" = xcode ]; then
    printf 'MARKETING_VERSION = %s\nCURRENT_PROJECT_VERSION = %s // the build\n' "$3" "$4" >"$1/Versions.xcconfig"
  elif [ "$2" = godot ]; then
    printf '[application]\nconfig/version="%s"\n' "$3" >"$1/project.godot"
    printf '[preset.0]\nname="iOS"\n\n[preset.0.options]\napplication/version="%s"\n' "$4" >"$1/export_presets.cfg"
  else
    printf 'MARKETING_VERSION = %s\n' "$3" >"$1/Versions.xcconfig"
  fi
}
commit() { git -C "$1" add -A && git -C "$1" commit -q -m "$2"; }
push() { git -C "$1" push -q origin main --tags 2>/dev/null; }

versions() { # versions <bundle> <rows...> ("1.0 READY_FOR_DISTRIBUTION")
  local f="$T/asc/$1.versions"; shift
  printf 'VERSION  PLATFORM  STATE  RELEASE  CREATED\n' >"$f"
  for r in "$@"; do set -- $r; printf '%s  IOS  %s  MANUAL  2026-12-01T00:00:00Z\n' "$1" "$2" >>"$f"; done
}
builds() { # builds <bundle> <rows...> ("10 VALID [commit]"), newest upload first
  local f="$T/asc/$1.builds"; shift
  printf 'BUILD  STATE  EXPIRED  UPLOADED  COMMIT\n' >"$f"
  for r in "$@"; do set -- $r; printf '%s  %s  False  2026-12-01T00:00:00Z  %s\n' "$1" "$2" "${3:--}" >>"$f"; done
}
run() { # run <args...>: OUT, CODE
  CODE=0; OUT=$("$STATUS" "$@" 2>&1) || CODE=$?
}
block() { # block <app>: that app's block of $OUT
  awk -v h="== $1 (" 'index($0, h) == 1 {p = 1; print; next} /^== / {p = 0} /^ship-status: / {p = 0} p' <<<"$OUT"
}

# --- Clean: an Xcode app and a Godot app where everything adds up ---------------------
make_repo "$T/clean" Clean xcode com.example.clean
set_build "$T/clean" xcode 1.0 10; commit "$T/clean" one; git -C "$T/clean" tag v1.0
set_build "$T/clean" xcode 1.1 11; commit "$T/clean" two; push "$T/clean"
versions com.example.clean "1.1 PREPARE_FOR_SUBMISSION" "1.0 READY_FOR_DISTRIBUTION"
builds com.example.clean "10 VALID"

make_repo "$T/game" Game godot com.example.game
set_build "$T/game" godot 2.0 5; commit "$T/game" one; git -C "$T/game" tag v2.0
git -C "$T/game" tag v2.0-5           # an old build tag: ignored
push "$T/game"
versions com.example.game "2.0 READY_FOR_SALE" "1.9 REPLACED_WITH_NEW_VERSION"
builds com.example.game "5 VALID" "4 VALID"

: >"$FAKE_ASC_LOG"
run "$T/clean" "$T/game"
C=$(block Clean); G=$(block Game)
if [[ $CODE -eq 0 ]] && ! grep -q 'FLAG\|ERROR' <<<"$OUT" \
   && grep -q '^  live: 1.0 (READY_FOR_DISTRIBUTION)$' <<<"$C" \
   && grep -q '^  in review or being prepared: 1.1 (PREPARE_FOR_SUBMISSION)$' <<<"$C" \
   && grep -q '^  newest build: 10 VALID' <<<"$C" \
   && grep -q '^  newest tag: v1.0 on [0-9a-f]\{12\} (origin.s tags)$' <<<"$C" \
   && grep -q '^  repo build number: 11 (origin/main ' <<<"$C" \
   && grep -q '^  CHECK: the Notion Releases row for Clean 1.0 should be Published' <<<"$C" \
   && grep -q '^  live: 2.0 (READY_FOR_SALE)$' <<<"$G" \
   && grep -q '^  note: build 5 is the one v2.0 shipped; the next release PR bumps it$' <<<"$G" \
   && grep -q '1 other v\* tag(s) not shaped v<version> ignored' <<<"$G" \
   && grep -q '^ship-status: nothing flagged$' <<<"$OUT"; then
  ok "ship-status: a clean Xcode app and a clean Godot app print their state and flag nothing"
else bad "ship-status clean apps (exit $CODE): $OUT"; fi
if awk '{print $1}' "$FAKE_ASC_LOG" | sort -u | tr '\n' ' ' | grep -qx 'builds versions '; then
  ok "ship-status calls asc.py versions and builds only"
else bad "ship-status asc.py calls: $(cat "$FAKE_ASC_LOG")"; fi

# --- Flag: a live version with no matching tag ---------------------------------------
make_repo "$T/f1" NoTag xcode com.example.notag
set_build "$T/f1" xcode 3.0 30; commit "$T/f1" one; git -C "$T/f1" tag v2.9
set_build "$T/f1" xcode 3.1 31; commit "$T/f1" two; push "$T/f1"
versions com.example.notag "3.0 READY_FOR_DISTRIBUTION" "2.9 REPLACED_WITH_NEW_VERSION"
builds com.example.notag "29 VALID"
run "$T/f1"
if [[ $CODE -eq 1 ]] && grep -q '^  FLAG: live version 3.0 has no tag v3.0' <<<"$OUT"; then
  ok "ship-status flags a live version with no matching tag"
else bad "ship-status live without tag (exit $CODE): $OUT"; fi

# --- Flag: a build newer than any tag ---------------------------------------------------
make_repo "$T/f2" Untagged godot com.example.untagged
set_build "$T/f2" godot 1.0 7; commit "$T/f2" one; git -C "$T/f2" tag v1.0
set_build "$T/f2" godot 1.1 9; commit "$T/f2" two; push "$T/f2"
versions com.example.untagged "1.1 PREPARE_FOR_SUBMISSION" "1.0 READY_FOR_DISTRIBUTION"
builds com.example.untagged "8 VALID" "7 VALID"
run "$T/f2"
if [[ $CODE -eq 1 ]] && grep -q '^  FLAG: build 8 is newer than any tag (the newest tagged build is 7)' <<<"$OUT" \
   && [[ $(grep -c FLAG <<<"$OUT") -eq 1 ]]; then
  ok "ship-status flags a build newer than any tag"
else bad "ship-status build newer than tags (exit $CODE): $OUT"; fi

# An Xcode Cloud app (no ship section): the tag's build comes from the commit
# App Store Connect lists for it; a later Release Flow build is flagged.
make_repo "$T/xc" Cloudy none ignored
set_build "$T/xc" none 4.0; commit "$T/xc" one; git -C "$T/xc" tag v4.0
XC_SHA=$(git -C "$T/xc" rev-parse HEAD)
set_build "$T/xc" none 4.1; commit "$T/xc" two; push "$T/xc"
XC_SHA2=$(git -C "$T/xc" rev-parse HEAD)
versions Cloudy "4.1 WAITING_FOR_REVIEW" "4.0 READY_FOR_DISTRIBUTION"
builds Cloudy "120 VALID $XC_SHA2" "110 VALID $XC_SHA"
run "$T/xc"
if [[ $CODE -eq 1 ]] && grep -q '^  release path: Xcode Cloud Release Flow' <<<"$OUT" \
   && grep -q '^  repo build number: not kept in the repo' <<<"$OUT" \
   && grep -q '^  FLAG: build 120 is newer than any tag (the newest tagged build is 110)' <<<"$OUT"; then
  ok "ship-status ties an Xcode Cloud app's tags to builds by commit, and flags an untagged build"
else bad "ship-status Xcode Cloud app (exit $CODE): $OUT"; fi
builds Cloudy "110 VALID $XC_SHA"
run "$T/xc"
[[ $CODE -eq 0 ]] && ok "ship-status: an Xcode Cloud app whose newest build is tagged is not flagged" \
  || bad "ship-status Xcode Cloud app, tagged (exit $CODE): $OUT"

# A repo with no v<version> tag at all and a build.
make_repo "$T/f2b" Fresh godot com.example.fresh
set_build "$T/f2b" godot 0.1 1; commit "$T/f2b" one; push "$T/f2b"
versions com.example.fresh "0.1 PREPARE_FOR_SUBMISSION"
builds com.example.fresh "1 VALID"
run "$T/f2b"
if [[ $CODE -eq 1 ]] && grep -q '^  FLAG: build 1 is newer than any tag: the repo has no v<version> tag at all' <<<"$OUT"; then
  ok "ship-status flags a build when there is no tag at all"
else bad "ship-status no tags (exit $CODE): $OUT"; fi

# --- Flag: a tag whose version App Store Connect does not list ---------------------------
make_repo "$T/f3" Stray xcode com.example.stray
set_build "$T/f3" xcode 1.0 3; commit "$T/f3" one; git -C "$T/f3" tag v0.9; git -C "$T/f3" tag v1.0
set_build "$T/f3" xcode 1.1 4; commit "$T/f3" two; push "$T/f3"
versions com.example.stray "1.0 READY_FOR_DISTRIBUTION"
builds com.example.stray "3 VALID"
run "$T/f3"
if [[ $CODE -eq 1 ]] && grep -q '^  FLAG: tag v0.9 names a version App Store Connect does not list' <<<"$OUT" \
   && ! grep -q 'tag v1.0 names' <<<"$OUT"; then
  ok "ship-status flags a tag whose version App Store Connect does not list"
else bad "ship-status stray tag (exit $CODE): $OUT"; fi

# --- Flag: the repo's build number not above App Store Connect's highest ------------------
make_repo "$T/f4" Behind xcode com.example.behind
set_build "$T/f4" xcode 5.0 50; commit "$T/f4" one; git -C "$T/f4" tag v5.0
set_build "$T/f4" xcode 5.1 52; commit "$T/f4" two; push "$T/f4"
versions com.example.behind "5.0 READY_FOR_DISTRIBUTION"
# 53: an Xcode Cloud fallback build of v5.0's commit (its tag's build is then 53, by commit).
builds com.example.behind "53 VALID $(git -C "$T/f4" rev-parse v5.0)" "50 VALID"
run "$T/f4"
if [[ $CODE -eq 1 ]] && grep -q "^  FLAG: the repo's build number 52 is below App Store Connect's highest 53" <<<"$OUT" \
   && [[ $(grep -c FLAG <<<"$OUT") -eq 1 ]]; then
  ok "ship-status flags a repo build number below App Store Connect's highest"
else bad "ship-status repo build below (exit $CODE): $OUT"; fi
# Equal, and no tag shipped it: flagged. (Equal and tagged is the clean Godot app above.)
builds com.example.behind "52 VALID" "50 VALID"
run "$T/f4"
if [[ $CODE -eq 1 ]] && grep -q "^  FLAG: the repo's build number 52 is not above App Store Connect's highest 52, and no tag shipped it" <<<"$OUT"; then
  ok "ship-status flags a repo build number equal to App Store Connect's highest that no tag shipped"
else bad "ship-status repo build equal (exit $CODE): $OUT"; fi

# --- Flags from the ship cache: an upload marker, a kept --no-upload folder ---------------
printf '{"app": "Clean", "bundle": "com.example.clean", "version": "1.1", "build": "11", "commit": "%s", "sha256": "ab"}\n' \
  "$(git -C "$T/clean" rev-parse HEAD)" >"$SHIP_HOME/upload-Clean.json"
mkdir -p "$SHIP_HOME/Clean-1.1-11" "$SHIP_HOME/Other-1.0-2" "$SHIP_HOME/run-Clean.abc"
printf '{"app": "Clean", "version": "1.1", "build": "11"}\n' >"$SHIP_HOME/Clean-1.1-11/ship.json"
printf '{"app": "Other", "version": "1.0", "build": "2"}\n' >"$SHIP_HOME/Other-1.0-2/ship.json"
run "$T/clean"
if [[ $CODE -eq 1 ]] && grep -q '^  FLAG: unfinished ship: the upload marker .*upload-Clean.json is left for 1.1 (11) at commit [0-9a-f]\{12\}' <<<"$OUT" \
   && grep -q "^  FLAG: kept --no-upload build $SHIP_HOME/Clean-1.1-11 (1.1 (11))" <<<"$OUT" \
   && ! grep -q 'Other-1.0-2' <<<"$OUT" && [[ $(grep -c FLAG <<<"$OUT") -eq 2 ]]; then
  ok "ship-status flags an upload marker and a kept --no-upload folder of that app only"
else bad "ship-status ship cache (exit $CODE): $OUT"; fi

# --- --offline: no App Store Connect call, git and cache checks still run --------------------
git -C "$T/clean" tag v1.1-local-only 2>/dev/null; git -C "$T/clean" tag v1.1
: >"$FAKE_ASC_LOG"
run --offline "$T/clean" "$T/game"
C=$(block Clean)
if [[ $CODE -eq 1 && ! -s "$FAKE_ASC_LOG" ]] && grep -q '^ship-status: OFFLINE: git and ship-cache checks only' <<<"$OUT" \
   && grep -q '^  App Store Connect: not read (--offline)$' <<<"$C" \
   && grep -q '^  newest tag: v1.1 on [0-9a-f]\{12\} (local tags)' <<<"$C" \
   && grep -q '^  FLAG: unfinished ship' <<<"$C" && grep -q '^  FLAG: kept --no-upload build' <<<"$C" \
   && grep -q 'not checked (--offline)' <<<"$C" && ! grep -q '^  live:' <<<"$OUT"; then
  ok "ship-status --offline makes no App Store Connect call, says so, and still checks git and the ship cache"
else bad "ship-status --offline (exit $CODE, asc calls: $(cat "$FAKE_ASC_LOG")): $OUT"; fi
rm -rf "${SHIP_HOME:?}"/*
run --offline "$T/game"
[[ $CODE -eq 0 ]] && ok "ship-status --offline with nothing to flag exits 0" || bad "ship-status --offline clean (exit $CODE): $OUT"

# --- One app failing does not stop the others; no credential is printed -----------------------
make_repo "$T/broken" Broken xcode fail.example.app
set_build "$T/broken" xcode 1.0 1; commit "$T/broken" one; push "$T/broken"
mkdir -p "$T/notanapp"
run "$T/broken" "$T/notanapp" "$T/game"
if [[ $CODE -eq 1 ]] && grep -q '^  ERROR: asc.py versions failed (exit 1): HTTP 401 for key \[redacted\] issuer \[redacted\]' <<<"$OUT" \
   && grep -q "^== $T/notanapp ==" <<<"$OUT" && grep -q '^  ERROR: cannot read .*app.json' <<<"$OUT" \
   && grep -q '^  live: 2.0 (READY_FOR_SALE)$' <<<"$(block Game)" \
   && grep -q '^  repo build number: 1 ' <<<"$(block Broken)"; then
  ok "ship-status: one app's errors print in its block and the other apps still print"
else bad "ship-status one app failing (exit $CODE): $OUT"; fi

ALL=$( { run "$T/broken" "$T/clean" "$T/game"; echo "$OUT"; run --offline "$T/broken"; echo "$OUT"; } )
leak=""
for s in "$ASC_KEY_ID" "$ASC_ISSUER_ID" "$ASC_KEY_PATH" "AuthKey_FAKEKEYID4242.p8" "FAKEKEYBODYq7Zt20vMx"; do
  grep -qF -- "$s" <<<"$ALL" && leak+=" $s"
done
[[ -z "$leak" ]] && ok "ship-status prints no credential value" || bad "ship-status printed:$leak"

# The read-only guard: asked for anything but versions or builds, it refuses
# before any process starts.
: >"$FAKE_ASC_LOG"
refused=""
for w in create-version set-whats-new attach-build set-what-to-test submit start-build set-promo-text; do
  python3 -c '
import sys; sys.path.insert(0, sys.argv[1])
import ship_status
try:
    ship_status.asc(sys.argv[2], "com.example.clean")
except ship_status.AppError as e:
    sys.exit(0 if "only reads" in str(e) else 1)
sys.exit(1)' "$K/lib" "$w" || refused+=" $w"
done
[[ -z "$refused" && ! -s "$FAKE_ASC_LOG" ]] && ok "ship-status refuses every asc.py write before running it" \
  || bad "ship-status write guard:$refused (calls: $(cat "$FAKE_ASC_LOG"))"

# --- Where the repo list comes from -------------------------------------------------------
CODE=0; OUT=$(SHIP_STATUS_REPOS="$T/game" "$STATUS" --offline 2>&1) || CODE=$?
[[ $CODE -eq 0 ]] && grep -q '^== Game (' <<<"$OUT" && ok "ship-status reads SHIP_STATUS_REPOS" || bad "ship-status SHIP_STATUS_REPOS (exit $CODE): $OUT"
printf '# my apps\n%s\n\n%s\tCloudy\n' "$T/game" "$T/xc" >"$T/home/list"
: >"$FAKE_ASC_LOG"
CODE=0; OUT=$(SHIP_STATUS_CONFIG="$T/home/list" "$STATUS" 2>&1) || CODE=$?
if grep -q '^== Game (' <<<"$OUT" && grep -q '^== Cloudy (' <<<"$OUT" && grep -q '^versions Cloudy$' "$FAKE_ASC_LOG"; then
  ok "ship-status reads its list file, with an App Store Connect app named after a tab"
else bad "ship-status list file (exit $CODE): $OUT"; fi
CODE=0; OUT=$("$STATUS" 2>&1) || CODE=$?
[[ $CODE -eq 2 ]] && grep -q 'no repos' <<<"$OUT" && ok "ship-status with no repos exits 2 and says where to list them" \
  || bad "ship-status no repos (exit $CODE): $OUT"
CODE=0; OUT=$("$STATUS" --bogus 2>&1) || CODE=$?
[[ $CODE -eq 2 ]] && ok "ship-status refuses an unknown option" || bad "ship-status unknown option (exit $CODE)"

# It writes nothing: no repo changed, nothing in the ship cache.
before=$(cd "$T" && find clean game f1 f2 f3 f4 xc -path '*/.git' -prune -o -type f -print | sort | xargs cat | cksum)
run "$T/clean" "$T/game" "$T/f1" "$T/f2" "$T/f3" "$T/f4" "$T/xc"
after=$(cd "$T" && find clean game f1 f2 f3 f4 xc -path '*/.git' -prune -o -type f -print | sort | xargs cat | cksum)
st=$(for r in clean game f1 f2 f3 f4 xc; do git -C "$T/$r" status --porcelain; done)
[[ "$before" == "$after" && -z "$st" && -z "$(ls -A "$SHIP_HOME")" ]] && ok "ship-status changes no repo and writes nothing to the ship cache" \
  || bad "ship-status wrote something"

if [[ $FAILS -gt 0 ]]; then echo "test_ship_status: $FAILS check(s) failed"; exit 1; fi
echo "test_ship_status: all checks passed"
