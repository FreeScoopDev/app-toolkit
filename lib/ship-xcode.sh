# shellcheck shell=bash
# The Xcode backend of bin/ship.sh (sourced; ship.engine "xcode"), for a
# native Swift app whose Xcode project is in the repo.
#
# It defines the three functions every backend has (lib/ship-godot.sh says
# what each must do) and five optional ones bin/ship.sh calls when a backend
# has them:
#   backend_preflight_slow  at the end of preflight, after every quick check,
#                           only in runs that build (a full ship, --no-upload,
#                           --rehearse): ship.xcode.preflight's commands, in
#                           the scratch copy
#   backend_check_ipa <ipa> after the shared .ipa checks: every app and
#                           extension inside carries the version and build
#   backend_cleanup         on every exit: deletes the DerivedData the test
#                           command's xcodebuild made for the scratch copy
#   backend_sweep           at startup, holding the lock, before the stale
#                           run-* folders are deleted: deletes the DerivedData
#                           of those killed runs' scratch copies
# The project is read by lib/ship.py (xcode-source, xcode-check), never by
# xcodebuild, so every check runs before anything is built, and on Linux.
#
# macOS runs this with bash 3.2: every array that may be empty is expanded as
# ${a[@]+"${a[@]}"} (lib/ship-godot.sh says why). Each SHIP_XC_PREFLIGHT_<i>
# is never empty: lib/ship.py config refuses an empty command.

# Where Xcode keeps DerivedData (the test command builds there; the archive
# does not: it gets -derivedDataPath inside the scratch folder).
XC_DERIVED_ROOT=${SHIP_DERIVED_DATA:-"$HOME/Library/Developer/Xcode/DerivedData"}

backend_source() {
  shippy_out xcode-source "$1" "$SHIP_XC_PROJECT" "$SHIP_XC_VERSION_FILE" "$SHIP_XC_VERSION_KEY" \
    "$SHIP_XC_BUILD_KEY" "$SHIP_XC_APP_TARGET"
}

backend_preflight() {
  [ "$SRC_BUNDLE_ID" = "$SHIP_BUNDLE_ID" ] \
    || die "target '$SHIP_XC_APP_TARGET' has bundle id '${SRC_BUNDLE_ID}', app.json ship.bundleId is '$SHIP_BUNDLE_ID'"
  [ "$SRC_TEAM_ID" = "$SHIP_TEAM_ID" ] \
    || die "target '$SHIP_XC_APP_TARGET' has team '${SRC_TEAM_ID}', app.json ship.teamId differs"
  local out
  out=$(shippy_out xcode-check "$REPO" "$SHIP_XC_PROJECT" "$SHIP_XC_APP_TARGET" "$SHIP_BUNDLE_ID" "$SHIP_TEAM_ID")
  echo "ship: preflight: targets that ship: $SRC_TARGETS; version $SRC_VERSION and build $SRC_BUILD in each; $out"
}

# ship.xcode.preflight: each command runs in the scratch copy of the commit,
# {commit} and {toolkit} replaced; one with ifExists runs only when that
# file is in the commit. With requiredIfChanged too, a missing file is a
# failure when files matching its globs changed since the previous release
# tag (lib/ship.py changed-since-release); a rehearsal only says so. Its
# output goes to preflight.log; a failure stops the run. The copy is then
# put back to the commit, as after the tests.
backend_preflight_slow() {
  [ "$SHIP_XC_PREFLIGHT_COUNT" -gt 0 ] || return 0
  make_src
  local i cmd cond req a vars since CHG_BASE CHG_COUNT
  for ((i = 0; i < SHIP_XC_PREFLIGHT_COUNT; i++)); do
    eval "cmd=(\"\${SHIP_XC_PREFLIGHT_$i[@]}\")"
    eval "cond=\${SHIP_XC_PREFLIGHT_IF_$i}"
    eval "req=(\${SHIP_XC_PREFLIGHT_REQ_$i[@]+\"\${SHIP_XC_PREFLIGHT_REQ_$i[@]}\"})"
    local run=()
    for a in "${cmd[@]}"; do
      a=${a//\{commit\}/$SHA}
      run+=("${a//\{toolkit\}/$TOOLKIT}")
    done
    if [ -n "$cond" ] && [ ! -e "$SRC/$cond" ]; then
      if [ ${#req[@]} -eq 0 ]; then
        echo "ship: preflight: skipped ${cmd[*]} (no $cond in the commit)"
        continue
      fi
      vars=$(shippy_out changed-since-release "$REPO" "$SHA" "${req[@]}"); eval "$vars"
      if [ -n "$CHG_BASE" ] && [ "$CHG_COUNT" -eq 0 ]; then
        echo "ship: preflight: skipped ${cmd[*]} (no $cond in the commit; no file matching requiredIfChanged changed since $CHG_BASE)$([ "$MODE" = rehearse ] && echo '; a real ship would skip it too')"
        continue
      fi
      if [ -n "$CHG_BASE" ]; then since="changed since $CHG_BASE"
      else since="counted as changed: there is no earlier v* tag"; fi
      local why="no $cond in the commit, and $CHG_COUNT file(s) matching requiredIfChanged $since"
      if [ "$MODE" = rehearse ]; then
        echo "ship: preflight: REHEARSAL WARNING: a real ship would fail here: ${cmd[*]} is required: $why"
        continue
      fi
      die "${cmd[*]} is required: $why"
    fi
    echo "ship: preflight: running ${cmd[*]}"
    ( cd "$SRC" && logged preflight "${run[@]}" ) || die "preflight command failed: ${cmd[*]}"
  done
  reset_src "the preflight commands"
}

backend_build() {
  local kind=project container="$SRC/$SHIP_XC_PROJECT"
  if [ -n "$SHIP_XC_WORKSPACE" ]; then kind=workspace; container="$SRC/$SHIP_XC_WORKSPACE"; fi
  ARCHIVE="$WORK/$SHIP_XC_SCHEME.xcarchive"
  # Through lib/ship.py, as the export is: it signs in with the App Store
  # Connect key (falling back to the Xcode account), and the key's values
  # never reach this script or the log. The archive and its DerivedData stay
  # in the scratch folder, deleted with it.
  logged build "${SHIPPY[@]}" archive "$kind" "$container" "$SHIP_XC_SCHEME" "$ARCHIVE" "$WORK/DerivedData" \
    || die "xcodebuild archive failed"
  [ -d "$ARCHIVE" ] || die "xcodebuild archive made no archive"
  local by="the App Store Connect key"
  if grep -q 'archive: .*trying the Xcode account\|archive: no App Store Connect key' "$WORK/build.log" 2>/dev/null; then
    by="the Xcode account"
  fi
  echo "ship: build: archived scheme $SHIP_XC_SCHEME, Release, generic iOS; signed in with $by"
}

backend_check_ipa() {
  local vars
  vars=$(shippy_out xcode-ipa "$1" "$SRC_VERSION" "$SRC_BUILD"); eval "$vars"
  echo "ship: export: embedded apps and extensions at $SRC_VERSION ($SRC_BUILD): ${IPA_EMBEDDED:-none}; encryption NO; privacy manifest present"
}

# Killed runs' DerivedData: only folders whose WorkspacePath is inside a
# run-* folder of SHIP_HOME (lib/ship.py derived-data-stale); nothing else
# in Xcode's DerivedData is touched.
backend_sweep() {
  local list d
  list=$("${SHIPPY[@]}" derived-data-stale "$XC_DERIVED_ROOT" "$SHIP_HOME") || die "could not read $XC_DERIVED_ROOT"
  while IFS= read -r d; do
    [ -n "$d" ] || continue
    echo "ship: deleting $d, Xcode build data of a ship that was killed"
    rm -rf -- "$d" || die "could not delete $d"
  done <<<"$list"
}

# Never fails and prints nothing: it runs inside the exit trap, after the
# FAILED line.
backend_cleanup() {
  [ -n "$WORK" ] || return 0
  local d
  { "${SHIPPY[@]}" derived-data-under "$XC_DERIVED_ROOT" "$WORK" 2>/dev/null | while IFS= read -r d; do
      [ -z "$d" ] || rm -rf -- "$d" || true
    done; } || true
  return 0
}
