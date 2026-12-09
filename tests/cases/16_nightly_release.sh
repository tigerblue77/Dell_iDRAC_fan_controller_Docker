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

  assert_contains "$RUN_INSTRUCTION" "apt-get upgrade -y"
}
