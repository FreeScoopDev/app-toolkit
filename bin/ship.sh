#!/usr/bin/env bash
#
# Ships one app version to App Store Connect: one command for every app, run
# by Claude after Joe says "ship it". docs/ship.md is the full description.
#
#   ship.sh <repo>                          build, upload, verify, tag
#   ship.sh <repo> --no-upload              build and stop: the .ipa is kept
#                                           in a folder outside every repo
#   ship.sh <repo> --upload-only <folder>   upload the .ipa a --no-upload run
#                                           kept there; never rebuilds
#   ship.sh <repo> --verify-only            for a build already uploaded (a
#                                           verify timeout, or an upload error
#                                           that still landed): verify, tag,
#                                           report; never builds or uploads
#   ship.sh <repo> --rehearse               a dry run on any clean commit (a
#                                           release PR branch, today's main):
#                                           every check, tests, build, export;
#                                           no App Store Connect call, keeps
#                                           no .ipa, never uploads or tags
#   ship.sh <repo> --prepare                a full ship, then the prepare
#                                           stage: create the App Store
#                                           version, set What's New from the
#                                           release PR's Ship Card, attach
#                                           the build, set TestFlight's What
#                                           to Test. Never submits.
#   ship.sh <repo> --prepare-only [--step S]  only the prepare stage, for a
#                                           build already uploaded, VALID,
#                                           and tagged on HEAD; --step runs
#                                           one write: create-version,
#                                           whats-new, attach-build, or
#                                           what-to-test
#   --accept-card-edit                      with --prepare or --prepare-only:
#                                           use a Ship Card edited after the
#                                           merge (otherwise preflight stops)
#
# Stages, in order: preflight, tests, build, export, upload, verify, tag,
# prepare (only with --prepare or --prepare-only), report. Each prints one
# line when it starts and one when it passes; the first failure stops the run
# with one "ship: FAILED at <stage>: <reason>" line and exit 1 (2 for a usage
# or app.json error). A run that ends with exit 0 before its last line (DONE)
# is a failure too: macOS's bash 3.2 can abort a script that way, and the
# EXIT trap turns it into a FAILED line.
#
# Per-app values come from the "ship" section of <repo>/.claude/app.json
# (lib/ship.py checks it). The build backend is chosen by ship.engine and
# lives in lib/ship-<engine>.sh: "godot" (the games) or "xcode" (a native
# Swift app). Everything that is not build-specific is here, shared.
#
# Never set -x here: the upload step's credentials stay inside lib/ship.py.
#
# For the self-test (tests/test_ship.sh), every outside tool can be replaced:
#   SHIP_ASC        the asc.py to run (default bin/asc.py)
#   GODOT           the Godot binary (default godot)
#   SHIP_HOME       where builds are made and kept, and where the upload
#                   marker lives (default ~/Library/Caches/app-toolkit/ship)
#   SHIP_LOCK_DIR   where the one ship lock lives (default ~/Library/Caches/app-toolkit)
#   SHIP_VERIFY_INTERVAL, SHIP_VERIFY_TIMEOUT_SECONDS  polling, in seconds
#   SHIP_DERIVED_DATA  Xcode's DerivedData folder, where the xcode backend
#                   deletes the test run's build of the scratch copy
#                   (default ~/Library/Developer/Xcode/DerivedData)
# and xcodebuild, xcrun and gh are found on PATH.
set -euo pipefail

TOOLKIT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SHIPPY=(python3 "$TOOLKIT/lib/ship.py")
ASC=${SHIP_ASC:-"$TOOLKIT/bin/asc.py"}
SHIP_HOME=${SHIP_HOME:-"$HOME/Library/Caches/app-toolkit/ship"}
LOCK_DIR=${SHIP_LOCK_DIR:-"$HOME/Library/Caches/app-toolkit"}
VERIFY_INTERVAL=${SHIP_VERIFY_INTERVAL:-60}

usage() { echo "usage: ship.sh <repo> [--prepare | --no-upload | --upload-only <kept folder> | --verify-only | --rehearse | --prepare-only [--step create-version|whats-new|attach-build|what-to-test]] [--accept-card-edit (with --prepare or --prepare-only)]" >&2; exit 2; }

# --- output ------------------------------------------------------------------
STAGE=""
stage() { STAGE=$1; echo "ship: $STAGE: started${2:+ ($2)}"; }
passed() { echo "ship: $STAGE: passed${1:+ ($1)}"; }
skipped() { STAGE=$1; echo "ship: $STAGE: skipped ($2)"; }
die() { echo "ship: FAILED at ${STAGE:-setup}: $*" >&2; exit 1; }
usage_die() { echo "ship: $*" >&2; exit 2; }
size_mb() { awk -v b="$1" 'BEGIN { printf "%.1f MB", b / 1000000 }'; }
# logged <name> <cmd...>: output to <name>.log in the scratch folder; on
# failure its last lines go to stderr, ahead of the one-line reason.
logged() {
  local name=$1; shift
  local code=0
  "$@" >>"$WORK/$name.log" 2>&1 || code=$?
  if [ $code -ne 0 ]; then
    echo "---- last lines of $name output ----" >&2
    tail -n 40 "$WORK/$name.log" >&2 || true
    echo "----" >&2
  fi
  return $code
}
# shippy_out <cmd> [args]: lib/ship.py's output; a failure dies with its
# one-line reason. Inside $(...) the die only ends the subshell, so callers
# assign first (VAR=$(shippy_out ...)), which set -e stops on, then eval.
# Every array that may be empty is expanded as ${a[@]+"${a[@]}"} (bash 3.2
# and set -u; lib/ship-godot.sh says more).
shippy_out() {
  local out err code=0
  err=$(mktemp "$WORK/err.XXXXXX")
  out=$("${SHIPPY[@]}" "$@" 2>"$err") || code=$?
  if [ $code -ne 0 ]; then
    local reason; reason=$(tail -n 1 "$err"); rm -f "$err"
    die "${reason:-lib/ship.py $1 failed (exit $code)}"
  fi
  rm -f "$err"
  printf '%s\n' "$out"
}

# --- prepare: App Store Connect writes ----------------------------------------------
# Runs after the tag (or alone with --prepare-only). Each write goes through
# asc.py with the everyday key (~/.config/asc/config.json, never
# signing.json) and --yes, one at a time, in this order: create-version,
# whats-new, attach-build, what-to-test. Each is safe to repeat: a version
# that exists, text that already matches, and a build already attached are
# "already set". It never submits for review: that is Joe's click, and
# nothing here calls asc.py submit.
PREPARE_DONE=""
# prepare_die <step> <reason>: the upload, verify, and tag already happened.
# What to Test is the last write and the only TestFlight one: when it fails,
# the line says the App Store writes before it succeeded, it names its own
# retry, and the text is printed first so Joe can paste it by hand instead.
prepare_die() {
  if [ "$1" = what-to-test ]; then
    echo "ship: prepare: what-to-test: not set. To paste it by hand instead: TestFlight -> build $SRC_BUILD -> Test Details -> What to Test:"
    show_text "$CARD/what-to-test.txt"
    local before=""
    [ -z "$STEP" ] && before="the three App Store writes (create-version, whats-new, attach-build) succeeded; "
    die "uploaded, verified, and tagged; ${before}prepare failed at what-to-test: $2; run next: $WTT_CMD"
  fi
  die "uploaded, verified, and tagged; prepare failed at $1: $2; run next: $PREPARE_CMD"
}
# asc_error <file>: asc.py's whole error output, scrubbed of the key's
# values, to stderr between two rulers; prints its last non-blank line (the
# reason: asc.py's own, or App Store Connect's) for the one-line FAILED.
asc_error() {
  local scrubbed
  scrubbed=$("${SHIPPY[@]}" scrub-file "$1" 2>/dev/null) || scrubbed="(asc.py's output could not be read)"
  { echo "---- asc.py error output ----"; sed '/^[[:space:]]*$/d; s/^/    /' <<<"$scrubbed"; echo "----"; } >&2
  sed '/^[[:space:]]*$/d' <<<"$scrubbed" | tail -n 1 | sed 's/^[[:space:]]*//'
}
# asc_write <step> <asc.py args...>: one asc.py call; its output goes to
# asc-<step>.log and its errors to asc-<step>.err, shown in full on failure.
# Every write but create-version (which the version list decides) is given
# --status-file, and ASC_STATUS is then what asc.py wrote there ("changed",
# "changed previous=<build>|none", or "unchanged"): "already set" is never
# read from asc.py's output, which echoes the card's text.
ASC_STATUS=""
asc_write() {
  local step=$1; shift
  local code=0 status="$WORK/asc-$step.status"
  local extra=(--status-file "$status")
  [ "$step" = create-version ] && extra=()
  rm -f -- "$status"
  python3 "$ASC" "$@" ${extra[@]+"${extra[@]}"} >"$WORK/asc-$step.log" 2>"$WORK/asc-$step.err" || code=$?
  if [ $code -ne 0 ]; then
    local reason src="$WORK/asc-$step.err"
    [ -s "$src" ] || src="$WORK/asc-$step.log"
    reason=$(asc_error "$src")
    prepare_die "$step" "${reason:-asc.py $1 exited $code}"
  fi
  [ "$step" = create-version ] && return 0
  ASC_STATUS=$(head -n 1 "$status" 2>/dev/null) || ASC_STATUS=""
  case "$ASC_STATUS" in
    changed | "changed previous="* | unchanged) ;;
    *) prepare_die "$step" "asc.py $1 succeeded but wrote no status (${ASC_STATUS:-no status file})" ;;
  esac
}
# show_text <file>: the exact text, one "    | " line per line.
show_text() { sed 's/^/    | /' "$1"; echo; }
LOCALE_ARGS=()
CARD_EDITED_AT=""
prepare_stage() {
  stage prepare "App Store Connect, ${STEP:-every write}; never submits"
  [ -n "$SHIP_LOCALE" ] && LOCALE_ARGS=(--locale "$SHIP_LOCALE")
  local steps="create-version whats-new attach-build what-to-test"
  [ -n "$STEP" ] && steps=$STEP
  local step
  for step in $steps; do
    case "$step" in
      create-version)
        local vout vstate veditable
        vout=$(python3 "$ASC" versions "$SHIP_BUNDLE_ID" 2>"$WORK/asc.err") \
          || prepare_die create-version "could not list App Store versions: $(asc_error "$WORK/asc.err")"
        vstate=$("${SHIPPY[@]}" asc-version-state "$SRC_VERSION" IOS <<<"$vout" 2>"$WORK/asc.err") \
          || prepare_die create-version "$(tail -n 1 "$WORK/asc.err")"
        if [ "$vstate" = NONE ]; then
          asc_write create-version create-version "$SHIP_BUNDLE_ID" "$SRC_VERSION" --yes
          echo "ship: prepare: create-version: created version $SRC_VERSION"
        else
          # Which states can still be edited is asc.py's EDITABLE_STATES, the one list.
          veditable=$("${SHIPPY[@]}" editable "$vstate" 2>"$WORK/asc.err") || prepare_die create-version "$(tail -n 1 "$WORK/asc.err")"
          [ "$veditable" = yes ] || prepare_die create-version "version $SRC_VERSION is $vstate in App Store Connect; prepare only fills a version that is being prepared"
          echo "ship: prepare: create-version: already set (version $SRC_VERSION exists, $vstate)"
        fi
        PREPARE_DONE="$PREPARE_DONE version $SRC_VERSION exists;" ;;
      whats-new)
        echo "ship: prepare: What's New, from release PR #$CARD_PR, exactly as it will be set:"
        show_text "$CARD/whats-new.txt"
        asc_write whats-new set-whats-new "$SHIP_BUNDLE_ID" "$SRC_VERSION" --file "$CARD/whats-new.txt" \
          ${LOCALE_ARGS[@]+"${LOCALE_ARGS[@]}"} --yes
        if [ "$ASC_STATUS" = unchanged ]; then
          echo "ship: prepare: whats-new: already set"
        else echo "ship: prepare: whats-new: set"; fi
        PREPARE_DONE="$PREPARE_DONE What's New set from release PR #$CARD_PR;" ;;
      attach-build)
        asc_write attach-build attach-build "$SHIP_BUNDLE_ID" "$SRC_VERSION" --build "$SRC_BUILD" --yes
        case "$ASC_STATUS" in
          unchanged) echo "ship: prepare: attach-build: already set (build $SRC_BUILD)" ;;
          "changed previous=none") echo "ship: prepare: attach-build: attached build $SRC_BUILD" ;;
          *) echo "ship: prepare: attach-build: replaced build ${ASC_STATUS#changed previous=} with $SRC_BUILD" ;;
        esac
        PREPARE_DONE="$PREPARE_DONE build $SRC_BUILD attached;" ;;
      what-to-test)
        echo "ship: prepare: What to Test, from release PR #$CARD_PR, exactly as it will be set:"
        show_text "$CARD/what-to-test.txt"
        asc_write what-to-test set-what-to-test "$SHIP_BUNDLE_ID" --build "$SRC_BUILD" --version "$SRC_VERSION" \
          --file "$CARD/what-to-test.txt" ${LOCALE_ARGS[@]+"${LOCALE_ARGS[@]}"} --yes
        if [ "$ASC_STATUS" = unchanged ]; then
          echo "ship: prepare: what-to-test: already set"
        else echo "ship: prepare: what-to-test: set"; fi
        PREPARE_DONE="$PREPARE_DONE TestFlight What to Test set for build $SRC_BUILD from release PR #$CARD_PR;" ;;
    esac
  done
  passed "${STEP:-create-version, whats-new, attach-build, what-to-test}"
}
# The block for Joe: what is filled in, what is his, and where.
prepare_report() {
  local link="https://appstoreconnect.apple.com/apps"
  [ -n "$SHIP_APPLE_ID" ] && link="https://appstoreconnect.apple.com/apps/$SHIP_APPLE_ID/distribution/ios/version/inflight"
  echo "ship: report: App Store Connect, $SHIP_APP $SRC_VERSION:"
  echo "ship: report:   filled in:${PREPARE_DONE%;}"
  if [ -n "$CARD_EDITED_AT" ]; then
    echo "ship: report:   the Ship Card was edited after the merge ($CARD_EDITED_AT) and used as it is now (--accept-card-edit)"
  fi
  if [ -n "$STEP" ]; then
    echo "ship: report:   only --step $STEP ran; the other writes are still to run (--prepare-only, or one --step at a time)"
  fi
  echo "ship: report:   left for Joe: review the version page, Add for Review, and Submit. Nothing was submitted."
  echo "ship: report:   $link"
}

# --- cleanup ---------------------------------------------------------------------
# Runs on every exit. bash 3.2 (macOS's /bin/bash) aborts on an unbound
# variable and the trap then sees status 0, so exit 0 counts as success only
# when the run reached its end and set DONE.
LOCKED=no
WORK=""
DONE=no
cleanup() {
  local code=$?
  trap - EXIT
  if [ $code -eq 0 ] && [ "$DONE" != yes ]; then
    echo "ship: FAILED at ${STAGE:-setup}: the run stopped early with no reason given (a bug in ship.sh or its backend)" >&2
    code=1
  fi
  # A backend's own tidying (the xcode backend: the tests' DerivedData). It
  # never fails and prints nothing, so the FAILED line stays the last line.
  if declare -F backend_cleanup >/dev/null; then backend_cleanup || true; fi
  [ -n "$WORK" ] && rm -rf -- "$WORK"
  [ "$LOCKED" = yes ] && rm -rf -- "$LOCK"
  exit $code
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

# --- arguments -----------------------------------------------------------------
[ $# -ge 1 ] || usage
REPO_ARG=$1; shift
MODE=full
KEPT=""
PREPARE=no
STEP=""
ACCEPT_EDIT=no
while [ $# -gt 0 ]; do
  case "$1" in
    --no-upload) [ "$MODE" = full ] || usage; MODE=no-upload; shift ;;
    --upload-only) [ "$MODE" = full ] && [ $# -ge 2 ] || usage; MODE=upload-only; KEPT=$2; shift 2 ;;
    --verify-only) [ "$MODE" = full ] || usage; MODE=verify-only; shift ;;
    # A rehearsal is never combined with another mode: nothing it does may
    # lead to an upload.
    --rehearse) [ "$MODE" = full ] || usage; MODE=rehearse; shift ;;
    # The prepare stage writes to App Store Connect: it runs only when asked,
    # after a full ship (--prepare) or on its own (--prepare-only).
    --prepare) [ "$PREPARE" = no ] || usage; PREPARE=yes; shift ;;
    --prepare-only) [ "$MODE" = full ] || usage; MODE=prepare-only; shift ;;
    --step) [ -z "$STEP" ] && [ $# -ge 2 ] || usage
      case "$2" in create-version | whats-new | attach-build | what-to-test) STEP=$2 ;; *) usage ;; esac
      shift 2 ;;
    # A Ship Card edited after the merge is used only when Joe says so.
    --accept-card-edit) [ "$ACCEPT_EDIT" = no ] || usage; ACCEPT_EDIT=yes; shift ;;
    *) usage ;;
  esac
done
# --prepare only on a full ship; --step only with --prepare-only.
if [ "$PREPARE" = yes ] && [ "$MODE" != full ]; then usage; fi
if [ -n "$STEP" ] && [ "$MODE" != prepare-only ]; then usage; fi
# --accept-card-edit only where a Ship Card is read.
if [ "$ACCEPT_EDIT" = yes ] && [ "$PREPARE" != yes ] && [ "$MODE" != prepare-only ]; then usage; fi
[ -d "$REPO_ARG" ] || usage_die "$REPO_ARG is not a folder"
REPO=$(cd "$REPO_ARG" && pwd)
git -C "$REPO" rev-parse --is-inside-work-tree >/dev/null 2>&1 || usage_die "$REPO is not a git checkout"
if [ "$MODE" = upload-only ]; then
  [ -d "$KEPT" ] || usage_die "$KEPT is not a folder"
  KEPT=$(cd "$KEPT" && pwd)
fi
# The command that finishes a run whose build reached App Store Connect.
VERIFY_CMD=$(printf '%q ' "$TOOLKIT/bin/ship.sh" "$REPO" --verify-only); VERIFY_CMD=${VERIFY_CMD% }
# The command that runs the prepare stage again (it is safe to re-run).
PREPARE_CMD=$(printf '%q ' "$TOOLKIT/bin/ship.sh" "$REPO" --prepare-only ${STEP:+--step "$STEP"}); PREPARE_CMD=${PREPARE_CMD% }
# What to Test's retry is always that one step: the writes before it are done.
WTT_CMD=$(printf '%q ' "$TOOLKIT/bin/ship.sh" "$REPO" --prepare-only --step what-to-test); WTT_CMD=${WTT_CMD% }

CONFIG_ERR=$(mktemp "${TMPDIR:-/tmp}/ship-config.XXXXXX")
if ! CONFIG=$("${SHIPPY[@]}" config "$REPO" 2>"$CONFIG_ERR"); then
  echo "ship: $(tail -n 1 "$CONFIG_ERR")" >&2; rm -f "$CONFIG_ERR"; exit 2
fi
rm -f "$CONFIG_ERR"
eval "$CONFIG"
BACKEND="$TOOLKIT/lib/ship-$SHIP_ENGINE.sh"
[ -f "$BACKEND" ] || usage_die "engine '$SHIP_ENGINE' has no backend (lib/ship-$SHIP_ENGINE.sh; docs/ship.md)"
# shellcheck source=/dev/null
source "$BACKEND"

# --- lock and scratch ------------------------------------------------------------
# One ship at a time on this Mac, whatever the app: two at once would fight
# over signing, the disk, and App Store Connect's build numbers. mkdir is
# atomic; the lock holds the owner's pid, and a lock whose pid is gone was
# left by a killed run and is taken over.
LOCK="$LOCK_DIR/ship.lock"
mkdir -p "$LOCK_DIR" || die "could not make $LOCK_DIR"
if ! mkdir "$LOCK" 2>/dev/null; then
  OWNER=$(cat "$LOCK/pid" 2>/dev/null || true)
  if { [ -n "$OWNER" ] && ! kill -0 "$OWNER" 2>/dev/null; } \
     || { [ -z "$OWNER" ] && [ -n "$(find "$LOCK" -maxdepth 0 -mmin +1 2>/dev/null)" ]; }; then
    echo "ship: taking over a lock left by a ship that is gone (pid ${OWNER:-unknown})"
    rm -rf -- "$LOCK"
    mkdir "$LOCK" 2>/dev/null || die "another ship took the lock at the same moment"
  else
    die "another ship is running (pid ${OWNER:-starting}, $(cat "$LOCK/app" 2>/dev/null || echo 'app unknown')); one at a time"
  fi
fi
LOCKED=yes
echo $$ >"$LOCK/pid" || die "could not write $LOCK/pid"
echo "$SHIP_APP $REPO" >"$LOCK/app" || die "could not write $LOCK/app"

mkdir -p "$SHIP_HOME" || die "could not make $SHIP_HOME"
SHIP_HOME=$(cd "$SHIP_HOME" && pwd) || die "could not open $SHIP_HOME"
if git -C "$SHIP_HOME" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  usage_die "SHIP_HOME $SHIP_HOME is inside a git checkout; builds go outside every repo"
fi
# Holding the lock, no other ship is running, so any run-* folder here was
# left by a run that was killed before its cleanup: delete it. A backend's
# own leftovers of such runs go first (the xcode backend: the DerivedData
# Xcode made for their scratch copies, which is not inside them).
if declare -F backend_sweep >/dev/null; then backend_sweep; fi
for old in "$SHIP_HOME"/run-*; do
  [ -e "$old" ] || continue
  echo "ship: deleting $old, left by a ship that was killed"
  rm -rf -- "$old" || die "could not delete $old"
done
WORK=$(mktemp -d "$SHIP_HOME/run-$SHIP_APP.XXXXXX") || die "could not make a scratch folder in $SHIP_HOME"
# The private copy of the commit that is tested and built, so nothing
# uncommitted can ride along and nothing here writes to the repo. --shared
# borrows its objects. Made by the tests stage, or earlier by a backend's
# preflight commands; put back to the commit after each.
SRC="$WORK/src"
make_src() {
  [ -d "$SRC" ] && return 0
  git clone -q --shared --no-checkout "$REPO" "$SRC" || die "could not copy the repo"
  git -C "$SRC" checkout -q --detach "$SHA" || die "could not check out ${SHA:0:7}"
}
# reset_src <what ran>: tracked files it touched are reset, and every file it
# wrote (ignored ones too) is deleted, so the build is the commit as it is.
reset_src() {
  git -C "$SRC" checkout -q -f --detach "$SHA" || die "could not reset the build copy to ${SHA:0:7} after $1"
  git -C "$SRC" clean -q -ffdx || die "could not delete the files $1 wrote in the build copy"
  STATUS=$(git -C "$SRC" status --porcelain --ignored) || die "could not read git status in the build copy"
  [ -z "$STATUS" ] || die "the build copy does not match ${SHA:0:7} after $1"
}
# The upload marker: written just before the upload tool runs, deleted once
# the tag is pushed. It records app, bundle id, version, build, commit, and
# the .ipa's sha256, so --verify-only can only tag the commit that went up.
# It is a file, not a run-* or kept folder, so neither sweep touches it; the
# next upload of this app replaces it.
MARKER="$SHIP_HOME/upload-$SHIP_APP.json"

# --- preflight --------------------------------------------------------------------
stage preflight "$SHIP_APP, $MODE$([ "$PREPARE" = yes ] && echo ', then prepare')"
g() { git -C "$REPO" --no-optional-locks "$@"; }
STATUS=$(g status --porcelain) || die "could not read git status in $REPO"
[ -z "$STATUS" ] || die "the tree at $REPO has uncommitted or untracked changes"
SHA=$(g rev-parse HEAD) || die "could not read HEAD in $REPO"
# The command that finishes a run whose build reached App Store Connect, and
# the commit it must be run at (the upload marker holds it).
VERIFY_HINT="run next, with HEAD still at $SHA: $VERIFY_CMD"
# A --prepare run that stops before its prepare stage needs both: verify and
# tag first, then the App Store Connect writes.
[ "$PREPARE" = yes ] && VERIFY_HINT="run next, with HEAD still at $SHA: $VERIFY_CMD, then the prepare stage: $PREPARE_CMD"
if [ "$MODE" = rehearse ]; then
  # The only checks a rehearsal skips: they tie a real ship to the release
  # merge commit and to App Store Connect, and a release PR branch (or
  # today's main) is neither. Everything else below runs as in a real ship.
  echo "ship: preflight: rehearsal: not checked: HEAD on origin/main, HEAD the release PR's merge commit, changelog.d folded, build above App Store Connect's highest (App Store Connect is not asked)"
else
  g fetch -q origin main 2>/dev/null || die "could not fetch origin/main"
  g merge-base --is-ancestor "$SHA" origin/main || die "HEAD ${SHA:0:7} is not on origin/main"
  RC_OUT=$("$TOOLKIT/bin/release-build-check.sh" "$REPO" "$SHA" 2>&1) \
    || die "HEAD ${SHA:0:7} is not the release PR's merge commit: $(head -n 1 <<<"$RC_OUT")"
fi
SRC_VARS=$(backend_source "$REPO"); eval "$SRC_VARS"
[ "$SRC_VERSION" ] && [ "$SRC_BUILD" ] || die "version or build missing"
backend_preflight
if [ "$MODE" != rehearse ] && [ -d "$REPO/changelog.d" ]; then
  LEFT=$(cd "$REPO/changelog.d" && find . -type f ! -name README.md ! -name .gitkeep | sed 's#^\./##' | sort | tr '\n' ' ') \
    || die "could not list changelog.d"
  [ -z "$LEFT" ] || die "changelog.d still has entries not moved into CHANGELOG.md: $LEFT"
fi
if [ "$MODE" = upload-only ]; then
  KEPT_VARS=$(shippy_out manifest-read "$KEPT"); eval "$KEPT_VARS"
  [ "$KEPT_COMMIT" = "$SHA" ] || die "the kept .ipa was built from ${KEPT_COMMIT:0:7}, but HEAD is ${SHA:0:7}"
  [ "$KEPT_VERSION" = "$SRC_VERSION" ] && [ "$KEPT_BUILD" = "$SRC_BUILD" ] \
    || die "the kept .ipa is $KEPT_VERSION ($KEPT_BUILD), the source says $SRC_VERSION ($SRC_BUILD)"
  [ "$KEPT_BUNDLEID" = "$SHIP_BUNDLE_ID" ] || die "the kept .ipa is for $KEPT_BUNDLEID, not $SHIP_BUNDLE_ID"
fi
if [ "$MODE" = verify-only ]; then
  # Only the commit an earlier run started uploading may be verified and
  # tagged: App Store Connect lists build numbers, not commits.
  MARKER_VARS=$(shippy_out marker-read "$MARKER"); eval "$MARKER_VARS"
  [ "$MARKER_APP" = "$SHIP_APP" ] && [ "$MARKER_BUNDLEID" = "$SHIP_BUNDLE_ID" ] \
    || die "the upload marker is for $MARKER_APP ($MARKER_BUNDLEID), not $SHIP_APP ($SHIP_BUNDLE_ID)"
  [ "$MARKER_VERSION" = "$SRC_VERSION" ] && [ "$MARKER_BUILD" = "$SRC_BUILD" ] \
    || die "the last upload started was $MARKER_VERSION ($MARKER_BUILD), the source says $SRC_VERSION ($SRC_BUILD)"
  [ "$MARKER_COMMIT" = "$SHA" ] \
    || die "the last upload started was of commit ${MARKER_COMMIT:0:7}, but HEAD is ${SHA:0:7}; --verify-only only finishes that commit"
fi
if [ "$PREPARE" = yes ] || [ "$MODE" = prepare-only ]; then
  # The text the prepare stage sets comes only from the merged release PR's
  # Ship Card, read now so a card that does not parse stops the run before
  # anything is built or uploaded. release-build-check.sh named the PR.
  PR_NUM=$(sed -n 's/.*merge commit #\([0-9][0-9]*\)\..*/\1/p' <<<"$RC_OUT" | head -n 1)
  [ -n "$PR_NUM" ] || die "could not tell which PR is the release PR from: $(head -n 1 <<<"$RC_OUT")"
  SLUG=$(g remote get-url origin | sed -E 's#^(https://github.com/|git@github.com:)##; s#\.git$##') || die "could not read origin's URL"
  CARD="$WORK/card"
  mkdir -p "$CARD" || die "could not make $CARD"
  gh pr view "$PR_NUM" --repo "$SLUG" --json number,body,mergeCommit >"$CARD/pr.json" 2>"$WORK/gh.err" \
    || die "could not read release PR #$PR_NUM with gh: $(tail -n 1 "$WORK/gh.err")"
  # The description as it is now must be the one Joe merged: its edit
  # history, read after the body (so an edit in between shows up), has no
  # edit at or after the merge, unless --accept-card-edit. History that
  # cannot be read stops the run. lib/ship.py card-edits says more.
  EDITS_QUERY=$(shippy_out edits-query)
  gh api graphql -F owner="${SLUG%/*}" -F name="${SLUG##*/}" -F number="$PR_NUM" -f query="$EDITS_QUERY" \
    >"$CARD/edits.json" 2>"$WORK/gh.err" \
    || die "could not read release PR #$PR_NUM's edit history with gh: $(tail -n 1 "$WORK/gh.err"); not using a card that may have been edited after the merge"
  EDIT_VARS=$(shippy_out card-edits "$CARD/edits.json" "$ACCEPT_EDIT"); eval "$EDIT_VARS"
  if [ -n "$CARD_EDITED_AT" ]; then
    echo "ship: preflight: WARNING: the Ship Card was edited after the merge (last edit $CARD_EDITED_AT, merged $CARD_MERGED_AT); --accept-card-edit: using it as it is now"
  fi
  CARD_VARS=$(shippy_out card "$CARD/pr.json" "$SHA" "$CARD"); eval "$CARD_VARS"
fi
if [ "$MODE" != no-upload ] && [ "$MODE" != rehearse ]; then
  shippy_out creds-check >/dev/null
fi
HIGHEST=""
if [ "$MODE" != rehearse ]; then
  ASC_OUT=$(python3 "$ASC" builds "$SHIP_BUNDLE_ID" --limit 200 2>"$WORK/asc.err") \
    || die "could not list App Store Connect builds: $(tail -n 1 "$WORK/asc.err")"
  HIGHEST=$(shippy_out asc-highest <<<"$ASC_OUT")
fi
# A kept --no-upload build at or below App Store Connect's highest can never
# be uploaded: delete it. (The one an --upload-only run names is left for the
# check below to refuse.)
if [ -n "$HIGHEST" ]; then
  STALE=$(shippy_out kept-stale "$SHIP_HOME" "$SHIP_APP" "$HIGHEST")
  while IFS= read -r d; do
    [ -n "$d" ] || continue
    [ "$MODE" = upload-only ] && [ "$d" = "$KEPT" ] && continue
    echo "ship: deleting the kept build $d (not above $HIGHEST, App Store Connect's highest)"
    rm -rf -- "$d" || die "could not delete $d"
  done <<<"$STALE"
fi
if [ "$MODE" = verify-only ] || [ "$MODE" = prepare-only ]; then
  # The build went up in an earlier run: it must be there, not above it.
  shippy_out asc-listed "$SRC_BUILD" <<<"$ASC_OUT" >/dev/null
  if [ "$MODE" = prepare-only ]; then
    BSTATE=$(shippy_out asc-state "$SRC_BUILD" <<<"$ASC_OUT")
    [ "$BSTATE" = VALID ] || die "App Store Connect lists build $SRC_BUILD as $BSTATE, not VALID; --prepare-only is for a build that is uploaded and VALID"
    TREMOTE=$(g ls-remote origin "refs/tags/v$SRC_VERSION" "refs/tags/v$SRC_VERSION^{}" 2>/dev/null) || die "could not read tags from origin"
    TAT=$(awk '/\^\{\}$/ {print $1}' <<<"$TREMOTE")
    [ -n "$TAT" ] || TAT=$(awk 'NR == 1 {print $1}' <<<"$TREMOTE")
    [ "$TAT" = "$SHA" ] || die "v$SRC_VERSION is ${TAT:+on ${TAT:0:7}, not on HEAD ${SHA:0:7}}${TAT:-not on origin}; --prepare-only is for a build shipped and tagged from HEAD"
  fi
elif [ "$MODE" != rehearse ] && [ -n "$HIGHEST" ]; then
  "${SHIPPY[@]}" build-gt "$SRC_BUILD" "$HIGHEST" \
    || die "build $SRC_BUILD is not higher than $HIGHEST, the highest App Store Connect holds; bump it in the release PR"
fi
# A backend's slow checks (the xcode backend: ship.xcode.preflight, e.g. a
# QA pre-pass) come last, after every quick one, and only in runs that test
# and build: an --upload-only build ran them in its --no-upload run.
case "$MODE" in
  full | no-upload | rehearse)
    if declare -F backend_preflight_slow >/dev/null; then backend_preflight_slow; fi ;;
esac
if [ "$MODE" = rehearse ]; then
  passed "$SRC_VERSION ($SRC_BUILD) at ${SHA:0:7}, rehearsal: App Store Connect not asked"
else
  passed "$SRC_VERSION ($SRC_BUILD) at ${SHA:0:7}, App Store Connect's highest build ${HIGHEST:-none}"
fi

# --- tests, build, export -------------------------------------------------------------
if [ "$MODE" = upload-only ]; then
  skipped tests "they ran in the --no-upload run that built this .ipa"
  skipped build "uploading the .ipa kept in $KEPT"
  skipped export "uploading the .ipa kept in $KEPT"
  IPA_DIR=$KEPT
  IPA_NAME=$KEPT_IPA
elif [ "$MODE" = verify-only ]; then
  skipped tests "--verify-only: build $SRC_BUILD is already in App Store Connect"
  skipped build "--verify-only"
  skipped export "--verify-only"
elif [ "$MODE" = prepare-only ]; then
  for s in tests build export upload verify tag; do
    skipped $s "--prepare-only: build $SRC_BUILD is uploaded, VALID, and tagged v$SRC_VERSION"
  done
else
  stage tests "${SHIP_TEST_CMD[*]}"
  make_src
  # The toolkit's bin/test.sh keeps its log and result bundle (kept after a
  # failure) in TEST_OUTPUT_DIR when set, else in $TMPDIR: here, the scratch
  # folder, so they go with it.
  ( cd "$SRC" && export TEST_OUTPUT_DIR="$WORK/test-output" && logged tests "${SHIP_TEST_CMD[@]}" ) \
    || die "the tests failed (${SHIP_TEST_CMD[*]})"
  # Tests may touch tracked files (an import rewriting a resource); the build
  # is made from the commit as it is.
  # Files the tests wrote (ignored ones too) would otherwise be exported.
  reset_src "the tests"
  passed

  stage build "$SHIP_ENGINE"
  backend_build   # sets ARCHIVE
  passed "archive made"

  stage export "app-store-connect .ipa"
  OPTIONS="$WORK/ExportOptions.plist"
  cat >"$OPTIONS" <<PLIST || die "could not write $OPTIONS"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>method</key>
	<string>app-store-connect</string>
	<key>destination</key>
	<string>export</string>
	<key>teamID</key>
	<string>$SHIP_TEAM_ID</string>
	<key>signingStyle</key>
	<string>automatic</string>
	<key>uploadSymbols</key>
	<true/>
	<key>manageAppVersionAndBuildNumber</key>
	<false/>
</dict>
</plist>
PLIST
  # Through lib/ship.py so the export can sign in with the App Store Connect
  # key (no dependence on the Xcode account's sign-in) without the key's
  # values ever reaching this script or the log.
  logged export "${SHIPPY[@]}" export "$ARCHIVE" "$OPTIONS" "$WORK/export" \
    || die "xcodebuild -exportArchive failed"
  # Which sign-in signed the export, for the pass line.
  if grep -q 'trying the Xcode account\|using the Xcode account' "$WORK/export.log" 2>/dev/null; then
    SIGNED_BY="signed in with the Xcode account"
  else SIGNED_BY="signed in with the App Store Connect key"; fi
  IPAS=()
  for f in "$WORK"/export/*.ipa; do [ -f "$f" ] && IPAS+=("$f"); done
  [ ${#IPAS[@]} -eq 1 ] || die "expected one .ipa from the export, found ${#IPAS[@]}"
  IPA_VARS=$(shippy_out ipa-info "${IPAS[0]}"); eval "$IPA_VARS"
  [ "$IPA_BUNDLE_ID" = "$SHIP_BUNDLE_ID" ] || die "the .ipa's bundle id is $IPA_BUNDLE_ID, not $SHIP_BUNDLE_ID"
  [ "$IPA_VERSION" = "$SRC_VERSION" ] && [ "$IPA_BUILD" = "$SRC_BUILD" ] \
    || die "the .ipa is $IPA_VERSION ($IPA_BUILD), the source says $SRC_VERSION ($SRC_BUILD)"
  # A backend's own checks on the .ipa (the xcode backend: every embedded
  # app and extension carries the same version and build).
  if declare -F backend_check_ipa >/dev/null; then backend_check_ipa "${IPAS[0]}"; fi
  if [ "$MODE" = rehearse ]; then
    # A rehearsal keeps nothing: no .ipa, no ship.json, no upload marker, so
    # no --upload-only run can ever send what it built.
    SIZE=$(wc -c <"${IPAS[0]}" | tr -d ' ') || die "could not read the size of ${IPAS[0]}"
    rm -rf -- "$SRC" "$WORK/xcode" "$WORK/DerivedData" "$WORK/export" "${ARCHIVE:?}" \
      || die "could not delete the rehearsal's archive, .ipa, and build copy"
    passed "rehearsal: the .ipa was checked, then deleted; $SIGNED_BY"
    skipped upload "--rehearse"
    skipped verify "--rehearse"
    skipped tag "--rehearse"
    echo "ship: report: REHEARSAL: $SHIP_APP $SRC_VERSION ($SRC_BUILD), commit ${SHA:0:7}, .ipa $(size_mb "$SIZE"); nothing was uploaded, tagged, or kept"
    DONE=yes
    exit 0
  fi
  IPA_NAME="$SHIP_APP.ipa"
  if [ "$MODE" = no-upload ]; then
    IPA_DIR="$SHIP_HOME/$SHIP_APP-$SRC_VERSION-$SRC_BUILD"
    if [ -e "$IPA_DIR" ]; then
      echo "ship: replacing the earlier kept build in $IPA_DIR"
      rm -rf -- "$IPA_DIR" || die "could not delete the earlier kept build in $IPA_DIR"
    fi
  else
    IPA_DIR="$WORK/ipa"
  fi
  mkdir -p "$IPA_DIR" || die "could not make $IPA_DIR"
  mv "${IPAS[0]}" "$IPA_DIR/$IPA_NAME" || die "could not move the .ipa to $IPA_DIR"
  shippy_out manifest-write "$IPA_DIR" "app=$SHIP_APP" "bundleId=$SHIP_BUNDLE_ID" "commit=$SHA" \
    "version=$SRC_VERSION" "build=$SRC_BUILD" "ipa=$IPA_NAME" >/dev/null
  # The archive, DerivedData and the exported project are not needed past here.
  rm -rf -- "$SRC" "$WORK/xcode" "$WORK/DerivedData" "$WORK/export" "${ARCHIVE:?}" || die "could not delete the archive and build copy"
  passed "$IPA_DIR/$IPA_NAME; $SIGNED_BY"
fi

if [ "$MODE" != verify-only ] && [ "$MODE" != prepare-only ]; then
  SIZE=$(wc -c <"$IPA_DIR/$IPA_NAME" | tr -d ' ') || die "could not read the size of $IPA_DIR/$IPA_NAME"
fi

if [ "$MODE" = no-upload ]; then
  skipped upload "--no-upload"
  skipped verify "--no-upload"
  skipped tag "--no-upload: tagged when this build is uploaded"
  echo "ship: report: $SHIP_APP $SRC_VERSION ($SRC_BUILD), commit ${SHA:0:7}, .ipa $(size_mb "$SIZE"), NOT uploaded"
  echo "ship: report: kept $IPA_DIR/$IPA_NAME; upload it with: ship.sh $REPO --upload-only $IPA_DIR"
  DONE=yes
  exit 0
fi

if [ "$MODE" = prepare-only ]; then
  prepare_stage
  echo "ship: report: $SHIP_APP $SRC_VERSION ($SRC_BUILD), commit ${SHA:0:7}, uploaded earlier, VALID, tagged v$SRC_VERSION (--prepare-only)"
  prepare_report
  DONE=yes
  exit 0
fi

# --- upload ------------------------------------------------------------------------------
if [ "$MODE" = verify-only ]; then
  skipped upload "--verify-only: App Store Connect lists build $SRC_BUILD"
else
  stage upload "altool, App Store Connect API key"
  # The bytes about to go are the bytes that were built: sha256 against the manifest.
  KEPT_VARS=$(shippy_out manifest-read "$IPA_DIR"); eval "$KEPT_VARS"
  [ "$KEPT_COMMIT" = "$SHA" ] && [ "$KEPT_BUILD" = "$SRC_BUILD" ] || die "the .ipa's manifest does not match this commit and build"
  # Before anything goes up, record what is going up: --verify-only needs it.
  # It replaces the marker of any earlier upload of this app.
  shippy_out marker-write "$MARKER" "app=$SHIP_APP" "bundleId=$SHIP_BUNDLE_ID" "version=$SRC_VERSION" \
    "build=$SRC_BUILD" "commit=$SHA" "sha256=$KEPT_SHA256" >/dev/null
  "${SHIPPY[@]}" upload "$IPA_DIR/$IPA_NAME" \
    || die "the upload failed (altool's output above). If App Store Connect lists build $SRC_BUILD anyway, $VERIFY_HINT"
  passed "sha256 ${KEPT_SHA256:0:12}"
fi

# --- verify --------------------------------------------------------------------------------
TIMEOUT=${SHIP_VERIFY_TIMEOUT_SECONDS:-$((SHIP_VERIFY_TIMEOUT_MINUTES * 60))}
stage verify "waiting up to $((TIMEOUT / 60)) min for build $SRC_BUILD to be VALID"
START=$SECONDS
LAST="none yet"
while :; do
  if OUT=$(python3 "$ASC" builds "$SHIP_BUNDLE_ID" --limit 20 2>"$WORK/asc.err"); then
    LAST=$("${SHIPPY[@]}" asc-state "$SRC_BUILD" <<<"$OUT" 2>/dev/null || echo "unreadable")
  else
    LAST="asc.py failed: $(tail -n 1 "$WORK/asc.err")"
  fi
  [ "$LAST" = VALID ] && break
  case "$LAST" in FAILED | INVALID) die "App Store Connect processed build $SRC_BUILD as $LAST (Apple's email says why)" ;; esac
  [ $((SECONDS - START)) -lt "$TIMEOUT" ] \
    || die "build $SRC_BUILD not VALID after $((SECONDS - START)) s; last state seen: $LAST. It was uploaded: do not ship it again; $VERIFY_HINT"
  sleep "$VERIFY_INTERVAL" || die "sleep $VERIFY_INTERVAL failed"
done
passed "build $SRC_BUILD is VALID"

# --- tag ---------------------------------------------------------------------------------------
TAG="v$SRC_VERSION"
stage tag "$TAG on ${SHA:0:7}"
REMOTE=$(g ls-remote origin "refs/tags/$TAG" "refs/tags/$TAG^{}" 2>/dev/null) || die "could not read tags from origin"
# A peeled line (^{}) is the commit an annotated tag points at; prefer it.
OLD=$(awk '/\^\{\}$/ {print $1}' <<<"$REMOTE")
[ -n "$OLD" ] || OLD=$(awk 'NR == 1 {print $1}' <<<"$REMOTE")
if [ -z "$OLD" ]; then
  g push -q origin "$SHA:refs/tags/$TAG" || die "could not push $TAG"
  NOTE="pushed"
elif [ "$OLD" = "$SHA" ]; then
  NOTE="already on this commit"
else
  # Re-shipping the same version from a new commit moves its tag. This is
  # the only tag ever moved, and the only forced push this script makes.
  echo "ship: moving $TAG from ${OLD:0:7} to ${SHA:0:7} (a re-ship of $SRC_VERSION)"
  g push -q origin "+$SHA:refs/tags/$TAG" || die "could not move $TAG"
  NOTE="moved from ${OLD:0:7}"
fi
g fetch -q origin "+refs/tags/$TAG:refs/tags/$TAG" 2>/dev/null || echo "ship: note: the local copy of $TAG was not updated (git fetch --tags fixes it)"
# The tag is out: this upload has nothing left for --verify-only to finish.
rm -f -- "$MARKER" || die "$TAG is pushed, but the upload marker $MARKER could not be deleted"
passed "$NOTE"

# --- prepare ---------------------------------------------------------------------------------------
if [ "$PREPARE" = yes ]; then
  prepare_stage
fi

# --- report --------------------------------------------------------------------------------------
if [ "$MODE" = verify-only ]; then
  echo "ship: report: $SHIP_APP $SRC_VERSION ($SRC_BUILD), commit ${SHA:0:7}, uploaded earlier, VALID, tagged $TAG (--verify-only)"
else
  echo "ship: report: $SHIP_APP $SRC_VERSION ($SRC_BUILD), commit ${SHA:0:7}, .ipa $(size_mb "$SIZE"), uploaded and VALID, tagged $TAG"
fi
if [ "$MODE" = upload-only ]; then
  rm -rf -- "$KEPT" || die "could not delete the kept build in $KEPT"
  echo "ship: report: deleted the kept build in $KEPT"
fi
# (A --verify-only run has no kept folder of its build left by now: App Store
# Connect lists that build, so the startup sweep deleted it.)
[ "$PREPARE" = yes ] && prepare_report
DONE=yes
