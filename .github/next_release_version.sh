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
# Exit 0 : the version is printed.
# Exit 1 : no version tag on stdin, so there is nothing to follow.
# Exit 2 : called wrong.
#
# Usage : git tag --list | .github/next_release_version.sh [--highest]

set -euo pipefail

case "${1:-}" in
  "" | --highest) ;;
  *)
    echo "Usage : git tag --list | $0 [--highest]" >&2
    exit 2
    ;;
esac

HIGHEST="$(grep -E '^v[0-9]+\.[0-9]+$' | sort -V | tail -n 1 || true)"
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
