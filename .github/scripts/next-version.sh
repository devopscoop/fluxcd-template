#!/usr/bin/env bash
# Prints the next release tag for this repo.
#
# Usage: next-version.sh REQUIRED_MAJOR BUMP
#
#   REQUIRED_MAJOR  the major version the code on this commit expects
#                   (template_major_version; see UPGRADING.md)
#   BUMP            minor or patch: what to raise when the major is unchanged
#
# The major version is never chosen here. It follows the code: when
# REQUIRED_MAJOR is one above the newest tag's, the next tag is
# vREQUIRED_MAJOR.0.0, whatever BUMP says. Reads the tags of the git repo in
# the current directory.
set -euo pipefail

required=${1:?usage: next-version.sh REQUIRED_MAJOR BUMP}
bump=${2:?usage: next-version.sh REQUIRED_MAJOR BUMP}
[[ "$required" =~ ^[0-9]+$ ]] || { echo "ERROR: REQUIRED_MAJOR must be a number, got '$required'." >&2; exit 1; }
[[ "$bump" == minor || "$bump" == patch ]] || { echo "ERROR: BUMP must be minor or patch, got '$bump'." >&2; exit 1; }

# Newest vX.Y.Z tag by version order. grep -m1 stops at the first match;
# "|| true" because no tags at all is a valid state, not an error.
latest=$(git tag --list 'v[0-9]*' --sort=-v:refname | grep -m1 -E '^v[0-9]+\.[0-9]+\.[0-9]+$' || true)
if [[ -z "$latest" ]]; then
  echo "v${required}.0.0"
  exit 0
fi

IFS=. read -r major minor patch <<<"${latest#v}"
if ((required == major + 1)); then
  echo "v${required}.0.0"
elif ((required != major)); then
  echo "ERROR: the code expects major version ${required}, but the newest tag is ${latest}. Major versions go up one at a time and never down." >&2
  exit 1
elif [[ "$bump" == minor ]]; then
  echo "v${major}.$((minor + 1)).0"
else
  echo "v${major}.${minor}.$((patch + 1))"
fi
