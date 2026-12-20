# shellcheck shell=bash
# The Godot backend of bin/ship.sh (sourced; ship.engine "godot").
#
# A backend defines three functions, which bin/ship.sh calls in this order:
#   backend_source <root>  prints SRC_VERSION and SRC_BUILD (and anything else
#                          backend_preflight needs) as shell assignments,
#                          failing when either is missing or the source files
#                          disagree
#   backend_preflight      checks on the source, before anything is built
#   backend_build          makes $ARCHIVE (an .xcarchive) from the copy of the
#                          commit in $SRC, checking what it made on the way
# Export, upload, verify and tag are the same for every engine and stay in
# bin/ship.sh. A backend may also define optional hooks (lib/ship-xcode.sh
# has them; this backend needs none).
#
# These are the checks the games' scripts/archive_ios.sh, export_ios.sh and
# check_privacy.sh made (Via Belli's versions), now in one place.

GODOT=${GODOT:-godot}

# macOS runs this with bash 3.2, where "${a[@]}" on an empty array is an
# unbound-variable abort under set -u: every array that may be empty is
# expanded as ${a[@]+"${a[@]}"}. (The SHIP_PREPARE_*, SHIP_AFTER_EXPORT_* and
# SHIP_IAP_BUILD_* commands are never empty: lib/ship.py config refuses an
# empty one.)

backend_source() {
  shippy_out godot-source "$1" "$SHIP_GODOT_PRESET"
}

backend_preflight() {
  [ "$SRC_BUNDLE_ID" = "$SHIP_BUNDLE_ID" ] \
    || die "preset '$SHIP_GODOT_PRESET' has bundle id '${SRC_BUNDLE_ID}', app.json ship.bundleId is '$SHIP_BUNDLE_ID'"
  [ "$SRC_TEAM_ID" = "$SHIP_TEAM_ID" ] \
    || die "preset '$SHIP_GODOT_PRESET' has team '${SRC_TEAM_ID}', app.json ship.teamId differs"
  [ -n "$SRC_MIN_IOS" ] || die "preset '$SHIP_GODOT_PRESET' has no application/min_ios_version"
  "${SHIPPY[@]}" at-least "$SRC_MIN_IOS" "$SHIP_MIN_IOS" 2>/dev/null \
    || die "application/min_ios_version ($SRC_MIN_IOS) is below $SHIP_MIN_IOS"
  if [ "$SHIP_IAP" = yes ]; then
    local code=0
    "${SHIPPY[@]}" shop-on "$REPO/$SHIP_IAP_SHOP" 2>/dev/null || code=$?
    [ $code -le 1 ] || die "cannot read the shop file $SHIP_IAP_SHOP"
  fi
}

backend_build() {
  local i n cmd xc="$WORK/xcode" name="$SHIP_EXPORT_NAME" iap=no
  # 1. The app's own preparation (installing pinned plugins), in the copy.
  for ((i = 0; i < SHIP_PREPARE_COUNT; i++)); do
    eval "cmd=(\"\${SHIP_PREPARE_$i[@]}\")"
    ( cd "$SRC" && logged build "${cmd[@]}" ) || die "preparation step failed: ${cmd[*]}"
  done
  # 2. In-app purchases: the plugin is built and linked only when the shop is
  # on, and then every failure is fatal; otherwise the build has none at all.
  local opts=() shop=1
  if [ "$SHIP_IAP" = yes ]; then
    shop=0
    "${SHIPPY[@]}" shop-on "$SRC/$SHIP_IAP_SHOP" 2>/dev/null || shop=$?
    [ $shop -le 1 ] || die "cannot read the shop file $SHIP_IAP_SHOP"
  fi
  if [ $shop -eq 0 ]; then
    iap=yes
    for ((i = 0; i < SHIP_IAP_BUILD_COUNT; i++)); do
      eval "cmd=(\"\${SHIP_IAP_BUILD_$i[@]}\")"
      ( cd "$SRC" && logged build "${cmd[@]}" ) || die "the shop is on but the purchase plugin could not be built (${cmd[*]})"
    done
    for n in ${SHIP_IAP_OPTIONS[@]+"${SHIP_IAP_OPTIONS[@]}"}; do opts+=(--option "$n"); done
  fi
  for n in ${SHIP_EDITOR_PLUGINS[@]+"${SHIP_EDITOR_PLUGINS[@]}"}; do opts+=(--plugin "$n"); done
  # Changes only the scratch copy: the repo is never edited.
  [ ${#opts[@]} -eq 0 ] || shippy_out godot-patch "$SRC" "$SHIP_GODOT_PRESET" ${opts[@]+"${opts[@]}"} >/dev/null
  echo "ship: build: in-app purchase plugin: $([ "$iap" = yes ] && echo included || echo 'not included')"

  # 3. Export the Xcode project with the release engine.
  mkdir -p "$xc"
  ( cd "$SRC" && logged build "$GODOT" --headless --import ) || die "godot --import failed"
  ( cd "$SRC" && logged build "$GODOT" --headless --export-release "$SHIP_GODOT_PRESET" "$xc/$name.ipa" ) \
    || die "godot --export-release '$SHIP_GODOT_PRESET' failed"
  local pbx="$xc/$name.xcodeproj/project.pbxproj"
  [ -f "$pbx" ] || die "the export made no $name.xcodeproj (is ship.godot.exportName right?)"
  # The app's own edits to the exported project (alternate app icons, which
  # Godot's export cannot add), in the copy, before the checks see it.
  for ((i = 0; i < SHIP_AFTER_EXPORT_COUNT; i++)); do
    eval "cmd=(\"\${SHIP_AFTER_EXPORT_$i[@]}\")"
    ( cd "$SRC" && SHIP_XCODE_DIR="$xc" SHIP_EXPORT_NAME="$name" logged build "${cmd[@]}" ) \
      || die "after-export step failed: ${cmd[*]}"
  done
  [ -f "$pbx" ] || die "the after-export steps left no $name.xcodeproj/project.pbxproj"

  # 4. Check what was exported before spending time on an archive.
  grep -q "MARKETING_VERSION = $SRC_VERSION;" "$pbx" || die "the Xcode project's MARKETING_VERSION isn't $SRC_VERSION"
  grep -q "CURRENT_PROJECT_VERSION = $SRC_BUILD;" "$pbx" || die "the Xcode project's CURRENT_PROJECT_VERSION isn't $SRC_BUILD"
  for n in ${SHIP_REQUIRED_IN_PROJECT[@]+"${SHIP_REQUIRED_IN_PROJECT[@]}"}; do
    grep -q -- "$n" "$pbx" || die "$n missing from the Xcode project"
  done
  if [ "$iap" = yes ]; then
    for n in ${SHIP_IAP_REQUIRED[@]+"${SHIP_IAP_REQUIRED[@]}"}; do
      grep -q -- "$n" "$pbx" || die "$n missing from the Xcode project (the shop is on)"
    done
    # The plugin is built for the minimum iOS; the project must not allow less.
    # Read first, then judge: in a pipe, a grep that finds no target at all
    # would pass (Frontline Rush's copy did).
    local targets
    targets=$(grep -o 'IPHONEOS_DEPLOYMENT_TARGET = [0-9.]*' "$pbx" || true)
    if [ -z "$targets" ] || printf '%s\n' "$targets" | grep -v -q "IPHONEOS_DEPLOYMENT_TARGET = ${SHIP_MIN_IOS//./\\.}\$"; then
      die "the Xcode project's deployment target is missing or not $SHIP_MIN_IOS"
    fi
  elif [ -n "$SHIP_IAP_MARKER" ] && grep -q -- "$SHIP_IAP_MARKER" "$pbx"; then
    die "the purchase plugin is in the Xcode project but the shop is off"
  fi
  local plist="$xc/$name/$name-Info.plist"
  "${SHIPPY[@]}" plist-false "$plist" ITSAppUsesNonExemptEncryption 2>/dev/null \
    || die "ITSAppUsesNonExemptEncryption isn't NO in $name-Info.plist"
  shippy_out privacy "$xc/PrivacyInfo.xcprivacy" "$SHIP_APP" >/dev/null
  local icon="$xc/$name/Images.xcassets/AppIcon.appiconset/Icon-1024.png" code=0
  [ -f "$icon" ] || die "no 1024 px app icon"
  "${SHIPPY[@]}" png-alpha "$icon" 2>"$WORK/icon.err" || code=$?
  [ $code -ne 1 ] || die "$(cat "$WORK/icon.err" 2>/dev/null | tail -n 1 | grep . || echo 'the app icon has an alpha channel')"
  [ $code -eq 0 ] || die "the 1024 icon cannot be read"
  # Alternate app icons (ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES): each
  # set has a 1024 image without alpha, and every configuration lists them.
  local alt SHIP_ALT_ICONS=()
  alt=$(shippy_out godot-alt-icons "$xc" "$name")
  eval "$alt"
  [ ${#SHIP_ALT_ICONS[@]} -eq 0 ] || echo "ship: build: alternate app icons: ${SHIP_ALT_ICONS[*]}"
  local pck="$xc/$name.pck"
  [ -f "$pck" ] || die "the export made no $name.pck"
  for n in ${SHIP_PACK_FORBIDDEN[@]+"${SHIP_PACK_FORBIDDEN[@]}"}; do
    if grep -a -q -F -- "$n" "$pck"; then
      die "the pack contains test code ($n); check exclude_filter in export_presets.cfg"
    fi
  done
  echo "ship: build: exported $SRC_VERSION ($SRC_BUILD), checks passed"

  # 5. Archive. DerivedData stays in the scratch folder, deleted with it.
  ARCHIVE="$WORK/$name.xcarchive"
  logged build xcodebuild archive \
    -project "$xc/$name.xcodeproj" \
    -scheme "$name" \
    -configuration Release \
    -destination "generic/platform=iOS" \
    -archivePath "$ARCHIVE" \
    -derivedDataPath "$WORK/DerivedData" \
    -allowProvisioningUpdates \
    DEVELOPMENT_TEAM="$SHIP_TEAM_ID" \
    CODE_SIGN_STYLE=Automatic || die "xcodebuild archive failed"
  [ -d "$ARCHIVE" ] || die "xcodebuild archive made no archive"
  # 6. The alternate icons made it into the app (CFBundleAlternateIcons).
  if [ ${#SHIP_ALT_ICONS[@]} -gt 0 ]; then
    shippy_out archive-alt-icons "$ARCHIVE" "${SHIP_ALT_ICONS[@]}" >/dev/null
  fi
}
