#!/usr/bin/env bash
# Prints the release tag that comes after the newest one.
#
# Usage: next-version.sh major|minor|patch
#
# It looks up the newest vX.Y.Z tag in the git repo in the current directory
# and raises the part you name. It only prints: the release-tag workflow
# decides which part to raise, and creates and pushes the tag.
#
# Examples, when the newest tag is v1.4.2:
#
#   next-version.sh patch   ->  v1.4.3
#   next-version.sh minor   ->  v1.5.0
#   next-version.sh major   ->  v2.0.0
#
# With no version tags at all it counts from v0.0.0, so "major" prints v1.0.0.
set -euo pipefail

bump=${1:?usage: next-version.sh major|minor|patch}

# Newest vX.Y.Z tag by version order. grep -m1 stops at the first match;
# "|| true" because no tags at all is a valid state, not an error.
latest=$(git tag --list 'v[0-9]*' --sort=-v:refname | grep -m1 -E '^v[0-9]+\.[0-9]+\.[0-9]+$' || true)
IFS=. read -r major minor patch <<<"${latest:-v0.0.0}"
major=${major#v}

case $bump in
  major) echo "v$((major + 1)).0.0" ;;
  minor) echo "v${major}.$((minor + 1)).0" ;;
  patch) echo "v${major}.${minor}.$((patch + 1))" ;;
  *)
    echo "ERROR: expected major, minor or patch, got '$bump'." >&2
    exit 1
    ;;
esac
