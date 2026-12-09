#!/bin/bash

# SPDX-FileCopyrightText: 2020-2026 Tigerblue77 and the Dell iDRAC fan controller Docker image contributors
# SPDX-License-Identifier: AGPL-3.0-only

# Reads the output of "apt-get full-upgrade --simulate" on stdin and prints one
# Markdown table row per installed package the upgrade would replace :
#
#   | `name` | `installed version` | `new version` |
#
# Why the simulation and not "apt list --upgradable" : the list also names the
# packages apt keeps back, an update Ubuntu is still phasing in to a growing
# share of machines above all. The Dockerfile's upgrade leaves them where they
# are, so a rebuild would not change them, and a nightly release counting them
# would publish a new version every night with the very same packages inside.
# Asking the command the build runs is what makes "has an update" mean "a
# rebuild would change something".
#
# A simulated upgrade line reads
#   Inst name [installed-version] (new-version suite [arch])
# and only "Inst" lines carry an installation : "Conf" repeats them, and the
# "kept back" paragraph names packages without installing them. A package
# installed for the first time, a new dependency, has no installed version
# and is not listed : it only ever comes with an upgrade that is.
#
# Prints nothing when there is nothing to install. Always exits 0 : an apt that
# failed is the caller's to detect, from apt's own exit status.
#
# Usage : apt-get full-upgrade --simulate | .github/list_package_upgrades.sh

set -euo pipefail

awk '$1 == "Inst" && $3 ~ /^\[/ && $4 ~ /^\(/ {
  old = $3
  gsub(/^\[|\]$/, "", old)
  new = $4
  sub(/^\(/, "", new)
  printf "| `%s` | `%s` | `%s` |\n", $2, old, new
}'
