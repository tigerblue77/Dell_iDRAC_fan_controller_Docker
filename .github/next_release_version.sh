#!/bin/bash

# SPDX-FileCopyrightText: 2020-2026 Tigerblue77 and the Dell iDRAC fan controller Docker image contributors
# SPDX-License-Identifier: AGPL-3.0-only

# Prints the version the next automatic release takes : the highest
# "v<major>.<minor>" tag read on stdin, with its minor raised by one.
#
# The highest tag that EXISTS, not the highest one that was published. A tag
# whose build never pushed an image still names a version that has been
# announced in git, and reusing its number would make one version mean two
# different sources. Skipping a number costs nothing.
#
# sort -V, not sort : lexicographically "v1.9" sorts above "v1.19". Anything
# that is not exactly "v<digits>.<digits>" is ignored, which is the same shape
# "Docker image CI" fires on.
#
# With --highest, prints that highest tag itself instead : the release the
# next one would follow, which the nightly release checks is published before
# it follows it.
#
# With --previous <tag>, prints the highest version tag below <tag> : where the
# changelog of <tag>'s release note starts. Asked by version and not left to
# GitHub, which picks the same tag except when it points at the same commit :
# a nightly release of an unchanged source then compared itself to the version
# before, and listed again what the previous release had already announced
# (v1.112 against v1.110). Below and not "below and released" : every version
# tag is meant to have its release, and one that is missing has to be repaired
# by re-firing its build, not by folding its changes into the next note.
#
# Exit 0 : the version is printed.
# Exit 1 : no version tag on stdin, so there is nothing to follow ; with
#          --previous, no version tag below <tag>, the very first release.
# Exit 2 : called wrong.
#
# Usage : git tag --list | .github/next_release_version.sh [--highest | --previous <tag>]

set -euo pipefail

readonly VERSION_PATTERN='^v[0-9]+\.[0-9]+$'

usage() {
  echo "Usage : git tag --list | $0 [--highest | --previous <tag>]" >&2
  exit 2
}

case "${1:-}" in
  "" | --highest) ;;
  --previous)
    [ "$#" -eq 2 ] || usage
    [[ "$2" =~ $VERSION_PATTERN ]] || usage
    # The tag itself is added, so that the answer does not depend on it being
    # among the tags read : "sort -u" keeps it once when it is
    PREVIOUS="$({ grep -E "$VERSION_PATTERN" || true; printf '%s\n' "$2"; } | sort -V -u |
      awk -v tag="$2" '$0 == tag { print previous; exit } { previous = $0 }')"
    if [ -z "$PREVIOUS" ]; then
      echo "No v<major>.<minor> tag below $2" >&2
      exit 1
    fi
    echo "$PREVIOUS"
    exit 0
    ;;
  *)
    usage
    ;;
esac

HIGHEST="$(grep -E "$VERSION_PATTERN" | sort -V | tail -n 1 || true)"
if [ -z "$HIGHEST" ]; then
  echo "No v<major>.<minor> tag to follow" >&2
  exit 1
fi

if [ "${1:-}" = --highest ]; then
  echo "$HIGHEST"
  exit 0
fi

MAJOR="${HIGHEST#v}"
MAJOR="${MAJOR%%.*}"
MINOR="${HIGHEST##*.}"
# Base 10 forced, so that a minor written "08" is not read as an invalid octal
echo "v${MAJOR}.$((10#$MINOR + 1))"
