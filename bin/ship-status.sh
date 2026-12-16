#!/usr/bin/env bash
#
# Where each app's releases stand: live version, version in review or being
# prepared, newest build, newest v<version> tag, the repo's build number, and
# FLAG lines for what does not add up (a live version with no tag, a build
# newer than any tag, an unfinished ship, ...). Reads only: App Store Connect
# through asc.py's read commands, git without fetching, the ship cache.
# docs/ship.md, "ship-status", has the flags and where the repo list comes from.
#
#   ship-status.sh [--offline] [<repo>...]
#
# --offline: git and ship-cache checks only, no network.
# Exit 0 nothing flagged, 1 a FLAG or ERROR, 2 usage or no repos.
exec python3 "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/ship_status.py" "$@"
