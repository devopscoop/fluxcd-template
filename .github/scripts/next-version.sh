#!/usr/bin/env bash
# Prints the next release tag for this repo.
#
# Usage: next-version.sh REQUIRED_MAJOR BUMP
#
#   REQUIRED_MAJOR  the major version the code on this commit expects
#                   (template_major_version; see UPGRADING.md)
#   BUMP            minor or patch: what to raise when the major is unchanged
#
# It looks up the newest vX.Y.Z tag in the git repo in the current directory
# and prints the one that comes after it. It only prints: the release-tag
# workflow creates and pushes the tag.
#
# Examples, when the newest tag is v1.4.2:
#
#   next-version.sh 1 patch   ->  v1.4.3
#   next-version.sh 1 minor   ->  v1.5.0
#   next-version.sh 2 patch   ->  v2.0.0   the code moved to major version 2
#   next-version.sh 2 minor   ->  v2.0.0   same: BUMP is ignored on a new major
#   next-version.sh 3 patch   ->  error    skips major version 2
#   next-version.sh 0 patch   ->  error    goes backwards
#
# With no version tags at all, "next-version.sh 1 patch" prints v1.0.0.
#
# The major version is never chosen here. It follows the code: the workflow
# reads REQUIRED_MAJOR from the commit it is tagging, so the first commit that
# raises it becomes vREQUIRED_MAJOR.0.0.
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
