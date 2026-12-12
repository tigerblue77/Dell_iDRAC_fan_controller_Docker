#!/bin/bash

# SPDX-FileCopyrightText: 2020-2026 Tigerblue77 and the Dell iDRAC fan controller Docker image contributors
# SPDX-License-Identifier: AGPL-3.0-only

# The nightly release tags a version, drafts its note and starts "Docker image
# CI" with nobody watching, on a schedule no pull request runs. What can be read
# without a registry or GitHub is read here : the number it picks, the workflow
# it starts, and the upgrade the Dockerfile has to carry for a rebuild to bring
# anything new.

readonly NIGHTLY_VERSION_SCRIPT=".github/next_release_version.sh"
readonly NIGHTLY_WORKFLOW=".github/workflows/nightly_release.yml"

# The suite also runs inside the built image, which carries the shipped scripts
# but not the .github directory
# Usage : if ! nightly_release_can_be_read; then skip_test "..."; return 0; fi
function nightly_release_can_be_read() {
  [ -x "$REPO_ROOT/$NIGHTLY_VERSION_SCRIPT" ] && [ -f "$REPO_ROOT/$NIGHTLY_WORKFLOW" ]
}

function test_the_next_release_raises_the_minor_of_the_highest_version_tag() {
  if ! nightly_release_can_be_read; then
    skip_test "no .github next to the scripts"
    return 0
  fi

  # Out of order, and with a minor that sorts first as text : "v1.9" is above
  # "v1.108" lexicographically, and taking it would release v1.10 a second time
  local OUTPUT
  OUTPUT=$(printf 'v1.9\nv1.108\nv1.19\n' | "$REPO_ROOT/$NIGHTLY_VERSION_SCRIPT")

  assert_equals "v1.109" "$OUTPUT"
}

function test_the_next_release_ignores_what_is_not_a_version_tag() {
  if ! nightly_release_can_be_read; then
    skip_test "no .github next to the scripts"
    return 0
  fi

  # Only "v<major>.<minor>" starts "Docker image CI", so nothing else may be
  # taken as the version to follow
  local OUTPUT
  OUTPUT=$(printf 'v1.7\nv1.200-rc1\nv2\nrelease-9\nv1.8.1\n' | "$REPO_ROOT/$NIGHTLY_VERSION_SCRIPT")

  assert_equals "v1.8" "$OUTPUT"
}

function test_the_next_release_refuses_to_invent_a_first_version() {
  if ! nightly_release_can_be_read; then
    skip_test "no .github next to the scripts"
    return 0
  fi

  local EXIT_CODE=0
  "$REPO_ROOT/$NIGHTLY_VERSION_SCRIPT" < /dev/null > /dev/null 2>&1 || EXIT_CODE=$?

  assert_equals "1" "$EXIT_CODE"
}

function test_the_highest_version_is_the_one_the_next_release_would_follow() {
  if ! nightly_release_can_be_read; then
    skip_test "no .github next to the scripts"
    return 0
  fi

  # What the nightly release checks is published before following it : a
  # version tagged by hand and still building is a release in progress, and
  # following the one below it would tag a second version of the same source
  local OUTPUT
  OUTPUT=$(printf 'v1.9\nv1.109\nv1.19\n' | "$REPO_ROOT/$NIGHTLY_VERSION_SCRIPT" --highest)

  assert_equals "v1.109" "$OUTPUT"
}

function test_a_release_note_starts_at_the_version_just_below() {
  if ! nightly_release_can_be_read; then
    skip_test "no .github next to the scripts"
    return 0
  fi

  # v1.111 and v1.112 point at the same commit, and GitHub skipped v1.111 when
  # left to choose : v1.112 then announced again what v1.111 already had
  local OUTPUT
  OUTPUT=$(printf 'v1.110\nv1.111\nv1.112\nv1.9\n' | "$REPO_ROOT/$NIGHTLY_VERSION_SCRIPT" --previous v1.112)
  assert_equals "v1.111" "$OUTPUT"

  # By version and not as text, and ignoring what is not a version tag
  OUTPUT=$(printf 'v1.9\nv1.10\nv1.100\nrelease-1\nv1.9.1\n' | "$REPO_ROOT/$NIGHTLY_VERSION_SCRIPT" --previous v1.10)
  assert_equals "v1.9" "$OUTPUT"

  # The tag the note is for does not have to be among the tags read
  OUTPUT=$(printf 'v1.49\nv1.51\n' | "$REPO_ROOT/$NIGHTLY_VERSION_SCRIPT" --previous v1.50)
  assert_equals "v1.49" "$OUTPUT"
}

function test_the_first_version_follows_nothing() {
  if ! nightly_release_can_be_read; then
    skip_test "no .github next to the scripts"
    return 0
  fi

  # Exit 1 is what the release workflow reads as "start the changelog at the
  # beginning", and exit 2 is a mistake it must not read that way
  local EXIT_CODE=0
  printf 'v1.0\n' | "$REPO_ROOT/$NIGHTLY_VERSION_SCRIPT" --previous v1.0 > /dev/null 2>&1 || EXIT_CODE=$?
  assert_equals "1" "$EXIT_CODE"

  EXIT_CODE=0
  "$REPO_ROOT/$NIGHTLY_VERSION_SCRIPT" --previous latest < /dev/null > /dev/null 2>&1 || EXIT_CODE=$?
  assert_equals "2" "$EXIT_CODE" "a tag that is not a version is called wrong"

  EXIT_CODE=0
  "$REPO_ROOT/$NIGHTLY_VERSION_SCRIPT" --previous < /dev/null > /dev/null 2>&1 || EXIT_CODE=$?
  assert_equals "2" "$EXIT_CODE" "--previous needs the tag it is asked about"
}

function test_the_nightly_release_checks_the_image_of_the_highest_version_and_not_latest() {
  if ! nightly_release_can_be_read; then
    skip_test "no .github next to the scripts"
    return 0
  fi

  # "latest" stays on the previous version until the new one is published, so
  # reading it while a release builds finds it out of date and releases again
  local WORKFLOW
  WORKFLOW=$(< "$REPO_ROOT/$NIGHTLY_WORKFLOW")

  assert_not_contains "$WORKFLOW" ':latest"'
  assert_contains "$WORKFLOW" "next_release_version.sh --highest"
  assert_contains "$WORKFLOW" "if: steps.highest.outputs.published == 'true'"
}

function test_the_nightly_release_starts_a_workflow_that_accepts_it() {
  if ! nightly_release_can_be_read; then
    skip_test "no .github next to the scripts"
    return 0
  fi

  # A tag created with the job's token starts no workflow, so the dispatch is
  # the only thing that publishes anything. A renamed release workflow would
  # leave every night tagging versions that never reach a registry
  local DISPATCHED
  DISPATCHED=$(grep -oE 'actions/workflows/[A-Za-z0-9_.-]+\.yml/dispatches' "$REPO_ROOT/$NIGHTLY_WORKFLOW" | head -n 1)
  assert_not_empty "$DISPATCHED" || return 1

  local TARGET="${DISPATCHED#actions/workflows/}"
  TARGET="$REPO_ROOT/.github/workflows/${TARGET%/dispatches}"
  local TRIGGER=""
  if [ -f "$TARGET" ]; then
    TRIGGER=$(grep -E '^  workflow_dispatch:' "$TARGET")
  fi

  assert_equals "  workflow_dispatch:" "$TRIGGER"
}

function test_the_image_upgrades_every_package_it_is_built_on() {
  if [ ! -f "$REPO_ROOT/Dockerfile" ]; then
    skip_test "no Dockerfile next to the scripts"
    return 0
  fi

  # Without it a rebuild ships whatever the base image froze, and the nightly
  # release would publish a new version with the very packages it was cut for.
  # In the same RUN as the update, which is what makes the lists it reads fresh
  local RUN_INSTRUCTION
  RUN_INSTRUCTION=$(awk '/^RUN apt-get update/ { in_run = 1 } in_run { print } in_run && !/\\$/ { exit }' "$REPO_ROOT/Dockerfile")

  assert_contains "$RUN_INSTRUCTION" "apt-get full-upgrade --no-install-recommends -y"
}

# What "apt-get full-upgrade --simulate" prints on an Ubuntu image, trimmed :
# three packages to upgrade, one from the security suite alone, one offered by
# two suites, one bug fix from "-updates" alone, one kept back, one installed
# for the first time as a new dependency, and the "Conf" lines
readonly NIGHTLY_UPGRADE_SIMULATION='Reading package lists...
Building dependency tree...
Reading state information...
Calculating upgrade...
The following packages have been kept back:
  libkept1
The following packages will be upgraded:
  gpgv tar util-linux
The following NEW packages will be installed:
  libnew2
3 upgraded, 1 newly installed, 0 to remove and 1 not upgraded.
Inst gpgv [2.4.4-2ubuntu17.2] (2.4.4-2ubuntu17.3 Ubuntu:24.04/noble-updates [amd64])
Inst libnew2 (2.0-1 Ubuntu:24.04/noble-updates [amd64])
Inst tar [1.35+dfsg-3ubuntu0.4] (1.35+dfsg-3ubuntu0.5 Ubuntu:24.04/noble-security [amd64])
Inst util-linux [2.39.3-9ubuntu6.6] (2.39.3-9ubuntu6.7 Ubuntu:24.04/noble-updates, Ubuntu:24.04/noble-security [amd64])
Conf gpgv (2.4.4-2ubuntu17.3 Ubuntu:24.04/noble-updates [amd64])
Conf tar (1.35+dfsg-3ubuntu0.5 Ubuntu:24.04/noble-security [amd64])
Conf util-linux (2.39.3-9ubuntu6.7 Ubuntu:24.04/noble-updates, Ubuntu:24.04/noble-security [amd64])'

function test_the_nightly_release_lists_what_the_upgrade_would_install() {
  if [ ! -x "$REPO_ROOT/.github/list_package_upgrades.sh" ]; then
    skip_test "no .github next to the scripts"
    return 0
  fi

  local OUTPUT
  OUTPUT=$(printf '%s\n' "$NIGHTLY_UPGRADE_SIMULATION" | "$REPO_ROOT/.github/list_package_upgrades.sh")

  assert_equals '| `gpgv` | `2.4.4-2ubuntu17.2` | `2.4.4-2ubuntu17.3` | no |
| `tar` | `1.35+dfsg-3ubuntu0.4` | `1.35+dfsg-3ubuntu0.5` | yes |
| `util-linux` | `2.39.3-9ubuntu6.6` | `2.39.3-9ubuntu6.7` | yes |' "$OUTPUT"
}

function test_a_security_update_is_told_apart_from_a_bug_fix() {
  if [ ! -x "$REPO_ROOT/.github/list_package_upgrades.sh" ]; then
    skip_test "no .github next to the scripts"
    return 0
  fi

  # The suites on the line are those carrying the new version : one from
  # "-updates" alone is a bug fix, even with an older security fix of the same
  # package sitting in "-security", and one copied to both is a security fix
  local OUTPUT
  OUTPUT=$(printf '%s\n' "$NIGHTLY_UPGRADE_SIMULATION" | "$REPO_ROOT/.github/list_package_upgrades.sh" --security-only)

  assert_equals '| `tar` | `1.35+dfsg-3ubuntu0.4` | `1.35+dfsg-3ubuntu0.5` | yes |
| `util-linux` | `2.39.3-9ubuntu6.6` | `2.39.3-9ubuntu6.7` | yes |' "$OUTPUT"

  # A mistyped option is not "nothing to report", which would read as an
  # image with no security update in it
  local EXIT_CODE=0
  printf '%s\n' "$NIGHTLY_UPGRADE_SIMULATION" | "$REPO_ROOT/.github/list_package_upgrades.sh" --security > /dev/null 2>&1 || EXIT_CODE=$?
  assert_equals "2" "$EXIT_CODE"
}

function test_only_a_security_update_releases_on_its_own() {
  if ! nightly_release_can_be_read; then
    skip_test "no .github next to the scripts"
    return 0
  fi

  # Releasing for every bug fix Ubuntu publishes made a version a day. The
  # others ride along with the next release, so they are still listed, and only
  # the security ones decide
  local WORKFLOW
  WORKFLOW=$(< "$REPO_ROOT/$NIGHTLY_WORKFLOW")

  assert_contains "$WORKFLOW" 'list_package_upgrades.sh --security-only < "$LISTING"'
  assert_contains "$WORKFLOW" 'if [ "$PUBLISHED" != "$CURRENT" ] || [ "$SECURITY_COUNT" -gt 0 ]; then'
  assert_not_contains "$WORKFLOW" '[ "$COUNT" -gt 0 ]; then
            RELEASE=true'
}

function test_the_nightly_release_is_not_scheduled_on_the_hour() {
  if ! nightly_release_can_be_read; then
    skip_test "no .github next to the scripts"
    return 0
  fi

  # GitHub delays scheduled runs at the start of every hour the most : at
  # 00:00, the first three nights started more than twelve hours late
  local MINUTE
  MINUTE=$(awk '$1 == "-" && $2 == "cron:" { gsub(/"/, "", $3); print $3; exit }' "$REPO_ROOT/$NIGHTLY_WORKFLOW")
  assert_not_empty "$MINUTE" || return 1

  assert_not_equals "0" "$MINUTE"
  assert_not_equals "00" "$MINUTE"
}

function test_a_package_the_upgrade_keeps_back_is_not_an_update() {
  if [ ! -x "$REPO_ROOT/.github/list_package_upgrades.sh" ]; then
    skip_test "no .github next to the scripts"
    return 0
  fi

  # The Dockerfile's upgrade does not install it, an update Ubuntu is still
  # phasing in above all, so a rebuild would not change it : counting it would
  # release a new version every night with the same packages inside
  local OUTPUT
  OUTPUT=$(printf '%s\n' "$NIGHTLY_UPGRADE_SIMULATION" | "$REPO_ROOT/.github/list_package_upgrades.sh")
  assert_not_contains "$OUTPUT" "libkept1"

  local WORKFLOW
  WORKFLOW=$(< "$REPO_ROOT/$NIGHTLY_WORKFLOW")
  # The very command the Dockerfile runs, so that the two cannot disagree
  assert_contains "$WORKFLOW" "apt-get full-upgrade --no-install-recommends --simulate"
  assert_not_contains "$WORKFLOW" "apt list --upgradable"
}

function test_nothing_to_upgrade_lists_nothing() {
  if [ ! -x "$REPO_ROOT/.github/list_package_upgrades.sh" ]; then
    skip_test "no .github next to the scripts"
    return 0
  fi

  local OUTPUT
  OUTPUT=$(printf '0 upgraded, 0 newly installed, 0 to remove and 0 not upgraded.\n' | "$REPO_ROOT/.github/list_package_upgrades.sh")

  assert_empty "$OUTPUT"
}
