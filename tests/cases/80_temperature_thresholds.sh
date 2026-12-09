#!/bin/bash

# SPDX-FileCopyrightText: 2020-2026 Tigerblue77 and the Dell iDRAC fan controller Docker image contributors
# SPDX-License-Identifier: AGPL-3.0-only

# The overheating decision. Everything here is safety-critical : a reading that
# cannot be trusted must send the server back to Dell's own dynamic profile, not
# leave it running on the low static speed the user asked for.

# is_any_CPU_overheating() answers through its exit code and reads the detected
# CPUs from globals, so these helpers keep the test cases readable and give the
# failure diagnostic the numbers that produced it
function given_the_detected_cpu_temperatures() {
  DETECTED_CPU_TEMPERATURES=("$@")
  DETECTED_CPU_ENTITY_IDS=()
  DETECTED_CPU_LABELS=()

  local INDEX
  for INDEX in "${!DETECTED_CPU_TEMPERATURES[@]}"; do
    DETECTED_CPU_ENTITY_IDS+=("3.$((INDEX + 1))")
    DETECTED_CPU_LABELS+=("CPU $((INDEX + 1))")
  done
}

function assert_a_cpu_is_overheating() {
  local -r MESSAGE="${1:-a CPU should be reported as overheating}"

  if is_any_CPU_overheating; then
    pass
  else
    fail "$MESSAGE" "readings:  [${DETECTED_CPU_TEMPERATURES[*]}]" "threshold: [$CPU_TEMPERATURE_THRESHOLD]"
  fi
}

function assert_no_cpu_is_overheating() {
  local -r MESSAGE="${1:-no CPU should be reported as overheating}"

  if is_any_CPU_overheating; then
    fail "$MESSAGE" "readings:  [${DETECTED_CPU_TEMPERATURES[*]}]" "threshold: [$CPU_TEMPERATURE_THRESHOLD]"
  else
    pass
  fi
}

function test_a_cpu_temperature_below_the_threshold_is_not_overheating() {
  export CPU_TEMPERATURE_THRESHOLD=50
  given_the_detected_cpu_temperatures 45 30

  assert_no_cpu_is_overheating
}

function test_a_cpu_temperature_equal_to_the_threshold_is_not_overheating() {
  # The README describes the threshold as the value "beyond which" Dell's profile
  # takes over : reaching it exactly is still fine
  export CPU_TEMPERATURE_THRESHOLD=50
  given_the_detected_cpu_temperatures 50 50

  assert_no_cpu_is_overheating
}

function test_a_cpu_temperature_above_the_threshold_is_overheating() {
  export CPU_TEMPERATURE_THRESHOLD=50
  given_the_detected_cpu_temperatures 51 51

  assert_a_cpu_is_overheating

  # A three-digit reading must be compared as a number, not as text
  given_the_detected_cpu_temperatures 100 100

  assert_a_cpu_is_overheating "100 degrees is above 50, not below it"
}

function test_any_of_the_detected_cpus_can_trigger_the_fallback() {
  # The whole point of issue #91 : a quad socket server whose CPU 3 or CPU 4 is
  # the only hot one must still fall back on Dell's profile
  export CPU_TEMPERATURE_THRESHOLD=50

  local HOT_CPU_INDEX
  for HOT_CPU_INDEX in 0 1 2 3; do
    local -a READINGS=(40 40 40 40)
    READINGS[HOT_CPU_INDEX]=75
    given_the_detected_cpu_temperatures "${READINGS[@]}"

    assert_a_cpu_is_overheating "CPU $((HOT_CPU_INDEX + 1)) alone above the threshold must trigger the fallback"
    assert_equals "CPU $((HOT_CPU_INDEX + 1))" "${OVERHEATING_CPUS_AND_TEMPERATURES[0]}" \
      "the comment must name the CPU that actually triggered the fallback"
  done
}

function test_a_missing_reading_fails_safe_and_reports_overheating() {
  export CPU_TEMPERATURE_THRESHOLD=50
  given_the_detected_cpu_temperatures "" ""

  assert_a_cpu_is_overheating "an unreadable CPU must fall back on Dell's dynamic profile"
}

function test_a_non_numeric_reading_fails_safe_and_reports_overheating() {
  # A mis-parsed reading used to make bash throw "unary operator expected" and
  # crash the container, or worse, silently keep the user's low fan speed
  export CPU_TEMPERATURE_THRESHOLD=50

  local UNUSABLE_READING
  for UNUSABLE_READING in "n/a" "-" "Disabled" "4 5" "45.5" "no reading"; do
    given_the_detected_cpu_temperatures "$UNUSABLE_READING" 40

    assert_a_cpu_is_overheating "an unusable reading (\"$UNUSABLE_READING\") must fail safe"
  done
}

function test_a_sub_zero_reading_is_a_reading_not_a_parsing_accident() {
  # A negative reading is in-spec, not unusable : Dell rates the PowerEdge line
  # down to -5°C, and a disconnected CPU sensor reports around -40°C on some
  # iDRACs. Reading it unsigned is what used to invert the decision -- -40 came
  # back as +40 and tripped the overheating branch, ramping the fans on a
  # machine that was not hot -- so a sub-zero CPU must be treated as cold
  export CPU_TEMPERATURE_THRESHOLD=50

  local SUB_ZERO_READING
  for SUB_ZERO_READING in "-1" "-10" "-40"; do
    given_the_detected_cpu_temperatures "$SUB_ZERO_READING" "$SUB_ZERO_READING"

    assert_no_cpu_is_overheating "$SUB_ZERO_READING°C is below the threshold, no CPU is overheating"
  done

  # And it stays a comparison, not a string match : a threshold below the
  # reading still trips, whichever side of zero they are on
  export CPU_TEMPERATURE_THRESHOLD=-20
  given_the_detected_cpu_temperatures "-10"
  assert_a_cpu_is_overheating "-10°C is above a -20°C threshold"

  assert_equals " -10" "$(format_temperature_for_display "-10" 4)" "the sign is kept when printing"
}

function test_a_reading_with_a_leading_zero_is_not_read_as_octal() {
  # "09" is not a valid octal number : bash used to abort on it
  export CPU_TEMPERATURE_THRESHOLD=50
  given_the_detected_cpu_temperatures "09" "08"

  assert_no_cpu_is_overheating "09 and 08 degrees are 9 and 8 degrees, not invalid octal numbers"
}

function test_the_threshold_is_honored_whatever_its_value() {
  # The README suggests setting it just below the CPU's Tcase, which ranges from
  # about 60 degrees on an old Xeon E5 to over 90 on a recent Scalable
  local THRESHOLD
  for THRESHOLD in 0 40 60 63 85 100; do
    export CPU_TEMPERATURE_THRESHOLD="$THRESHOLD"

    given_the_detected_cpu_temperatures $((THRESHOLD + 1))
    assert_a_cpu_is_overheating "one degree above the threshold is overheating"

    given_the_detected_cpu_temperatures "$THRESHOLD"
    assert_no_cpu_is_overheating "reaching the threshold exactly is not overheating"
  done
}

function test_an_unreadable_reading_is_reported_as_such_and_not_as_too_hot() {
  # Reporting "temperature is too high" on a reading that was never obtained
  # sends the user chasing a cooling problem instead of the sensor problem they
  # have, and contradicts the "-" printed in that CPU's own column
  export CPU_TEMPERATURE_THRESHOLD=50
  given_the_detected_cpu_temperatures 75 ""

  assert_a_cpu_is_overheating
  local -r COMMENT=$(build_fan_control_fallback_comment "${OVERHEATING_CPUS_AND_TEMPERATURES[@]}")

  assert_contains "$COMMENT" "CPU 1 temperature is too high"
  assert_contains "$COMMENT" "CPU 2 temperature could not be read"
}

function test_temperatures_are_printed_right_aligned_on_three_characters() {
  assert_equals "  5" "$(format_temperature_for_display 5)"
  assert_equals " 45" "$(format_temperature_for_display 45)"
  assert_equals "100" "$(format_temperature_for_display 100)"
  assert_equals "  9" "$(format_temperature_for_display 09)" "a leading zero must not be read as octal"
}

function test_temperatures_are_printed_on_the_width_the_table_asks_for() {
  # The CPU columns widen with their labels, so the reading has to follow
  assert_equals "   45" "$(format_temperature_for_display 45 5)"
  assert_equals "    -" "$(format_temperature_for_display "" 5)"
}

function test_an_unreadable_temperature_is_printed_as_a_placeholder() {
  # printf %d would abort on any of these, taking the whole container down
  local UNUSABLE_READING
  for UNUSABLE_READING in "" "-" "n/a" "Disabled" "45.5"; do
    assert_equals "  -" "$(format_temperature_for_display "$UNUSABLE_READING")" \
      "\"$UNUSABLE_READING\" should be printed as a placeholder"
  done

  # A sub-zero reading is a reading : it must be printed, sign included, and not
  # replaced by the placeholder the unusable ones get
  assert_equals " -1" "$(format_temperature_for_display "-1")"
  assert_equals "-10" "$(format_temperature_for_display "-10")"
  assert_equals "-40" "$(format_temperature_for_display "-40")"
}

# The comment the controller prints when it hands the fans back to Dell. It is
# the only thing telling the user WHY : a server that is genuinely hot, or a
# sensor that stopped answering. Getting that wrong sends someone looking for a
# cooling problem they do not have, or ignoring one they do.
#
# The "too high" half of it is already exercised end to end in 90_integration.sh;
# what follows covers the "could not be read" half, which is what #163 added, and
# the mixed case where both reasons hold at once.
#
# The function is only ever called with CPUs the controller has already decided
# are overheating, so a valid reading here means "genuinely too hot" and an
# invalid one means "unreadable, failed safe".

readonly FAN_CONTROL_FALLBACK_ACTION="Dell default dynamic fan control profile applied for safety"

function test_the_fallback_comment_names_the_cpu_that_is_too_hot() {
  assert_equals "CPU 1 temperature is too high, $FAN_CONTROL_FALLBACK_ACTION" \
    "$(build_fan_control_fallback_comment "CPU 1" "70")"

  assert_equals "CPU 2 temperature is too high, $FAN_CONTROL_FALLBACK_ACTION" \
    "$(build_fan_control_fallback_comment "CPU 2" "70")"
}

function test_the_fallback_comment_puts_two_hot_cpus_in_the_plural() {
  assert_equals "CPU 1 and CPU 2 temperatures are too high, $FAN_CONTROL_FALLBACK_ACTION" \
    "$(build_fan_control_fallback_comment "CPU 1" "70" "CPU 2" "80")"
}

function test_the_fallback_comment_says_when_a_reading_could_not_be_read() {
  # The reason #163 exists : the fans ramping up because a sensor dropped out is
  # not the same event as the server being hot, and the log must not conflate them
  local -r COMMENT="$(build_fan_control_fallback_comment "CPU 1" "")"

  assert_equals "CPU 1 temperature could not be read, $FAN_CONTROL_FALLBACK_ACTION" "$COMMENT"
  assert_not_contains "$COMMENT" "too high" \
    "an unreadable sensor must not be reported as an overheating CPU"
}

function test_the_fallback_comment_puts_two_unreadable_cpus_in_the_plural() {
  assert_equals "CPU 1 and CPU 2 temperatures could not be read, $FAN_CONTROL_FALLBACK_ACTION" \
    "$(build_fan_control_fallback_comment "CPU 1" "" "CPU 2" "")"
}

function test_the_fallback_comment_tells_a_hot_cpu_from_an_unreadable_one() {
  # Both reasons hold at once : one CPU is genuinely too hot, the other's sensor
  # stopped answering. The comment must carry both, and attribute each to the
  # right CPU rather than collapsing them
  assert_equals "CPU 1 temperature is too high and CPU 2 temperature could not be read, $FAN_CONTROL_FALLBACK_ACTION" \
    "$(build_fan_control_fallback_comment "CPU 1" "70" "CPU 2" "")"

  # The reasons are grouped by kind, not by CPU order : whichever CPU is hot is
  # named first, so swapping the roles swaps the order of the two halves
  assert_equals "CPU 2 temperature is too high and CPU 1 temperature could not be read, $FAN_CONTROL_FALLBACK_ACTION" \
    "$(build_fan_control_fallback_comment "CPU 1" "" "CPU 2" "80")"
}

function test_every_shape_of_unusable_reading_is_reported_as_unreadable() {
  # Whatever the sensor answered, if it is not a number it is not a temperature
  local UNUSABLE_READING
  for UNUSABLE_READING in "" "-" "n/a" "Disabled" "45.5" "no reading"; do
    assert_equals "CPU 1 temperature could not be read, $FAN_CONTROL_FALLBACK_ACTION" \
      "$(build_fan_control_fallback_comment "CPU 1" "$UNUSABLE_READING")" \
      "\"$UNUSABLE_READING\" is not a reading"
  done
}

function test_the_fallback_comment_always_says_what_was_done_about_it() {
  # Whichever branch produced the reason, the user must be told the fans were
  # handed back to Dell's own profile
  local -r COMMENTS=(
    "$(build_fan_control_fallback_comment "CPU 1" "70")"
    "$(build_fan_control_fallback_comment "CPU 1" "")"
    "$(build_fan_control_fallback_comment "CPU 1" "70" "CPU 2" "80")"
    "$(build_fan_control_fallback_comment "CPU 1" "" "CPU 2" "")"
    "$(build_fan_control_fallback_comment "CPU 1" "70" "CPU 2" "")"
  )

  local COMMENT
  for COMMENT in "${COMMENTS[@]}"; do
    assert_contains "$COMMENT" "$FAN_CONTROL_FALLBACK_ACTION"
  done
}

function test_reasons_are_joined_the_way_a_sentence_is() {
  # join_with_and builds every list above. Its three-and-more branch is not
  # reachable with two CPUs, but it is written, and it is what a controller
  # monitoring every socket would use
  assert_equals "CPU 1" "$(join_with_and "CPU 1")"
  assert_equals "CPU 1 and CPU 2" "$(join_with_and "CPU 1" "CPU 2")"
  assert_equals "CPU 1, CPU 2 and CPU 3" "$(join_with_and "CPU 1" "CPU 2" "CPU 3")"
  assert_equals "CPU 1, CPU 2, CPU 3 and CPU 4" "$(join_with_and "CPU 1" "CPU 2" "CPU 3" "CPU 4")"
}

function test_an_unusable_threshold_fails_safe_like_an_unusable_reading() {
  # The decision compares two operands and "-gt" fails the same way on either
  # side. A failing test returns non-zero, which the caller reads as "not
  # overheating" -- the one answer that leaves a hot CPU on the user's low fan
  # speed. The reading side has been guarded since #134; this is the other side.
  #
  # Dell_iDRAC_fan_controller.sh validates the threshold before the loop starts
  # and makes it readonly, so the container cannot reach this state today. The
  # guard is what keeps the answer safe without depending on that
  given_the_detected_cpu_temperatures 95 95

  local UNUSABLE_THRESHOLD
  for UNUSABLE_THRESHOLD in "" "abc" "60°C" "60C" "50.5" "1e2"; do
    export CPU_TEMPERATURE_THRESHOLD="$UNUSABLE_THRESHOLD"
    assert_a_cpu_is_overheating \
      "CPUs at 95°C must fall back on Dell's profile when the threshold is \"$UNUSABLE_THRESHOLD\""
  done
}

function test_an_unusable_threshold_names_every_cpu_in_the_fallback_comment() {
  # The comment is what the user has to diagnose the fallback with, so it must
  # still name the CPUs rather than come out empty
  export CPU_TEMPERATURE_THRESHOLD="abc"
  given_the_detected_cpu_temperatures 45 46

  is_any_CPU_overheating

  assert_equals "CPU 1 45 CPU 2 46" "${OVERHEATING_CPUS_AND_TEMPERATURES[*]}" \
    "every CPU should be reported when the threshold itself cannot be compared against"
}

function test_a_usable_threshold_still_decides_normally() {
  # The added guard must not turn every comparison into an overheat
  export CPU_TEMPERATURE_THRESHOLD=50

  given_the_detected_cpu_temperatures 45 30
  assert_no_cpu_is_overheating

  given_the_detected_cpu_temperatures 45 95
  assert_a_cpu_is_overheating
}

function test_a_threshold_with_a_leading_zero_is_not_read_as_octal() {
  # "070" would be an invalid octal number to bash's "-gt". The threshold reaches
  # the loop already normalized, so this only matters if it ever stops being
  export CPU_TEMPERATURE_THRESHOLD="070"

  given_the_detected_cpu_temperatures 65
  assert_no_cpu_is_overheating "070°C is 70°C, so a CPU at 65°C is not overheating"

  given_the_detected_cpu_temperatures 75
  assert_a_cpu_is_overheating "070°C is 70°C, so a CPU at 75°C is overheating"
}

# --- Waiting for a CPU that stopped being read (issue #569) ------------------------------------------

function test_a_cpu_that_only_could_not_be_read_beside_a_cool_one_can_be_waited_for() {
  CPU_TEMPERATURE_THRESHOLD=50
  given_the_detected_cpu_temperatures 42 "-"

  is_any_CPU_overheating
  if are_the_flagged_CPUs_only_unreadable; then
    pass
  else
    fail "an unreadable CPU next to one read at 42°C is what the wait is for"
  fi
}

function test_a_cpu_that_is_too_hot_is_never_waited_for() {
  CPU_TEMPERATURE_THRESHOLD=50
  given_the_detected_cpu_temperatures 81 "-"

  is_any_CPU_overheating
  if are_the_flagged_CPUs_only_unreadable; then
    fail "a CPU over the threshold must send the fans back to Dell at once, whatever the other one reads"
  else
    pass
  fi
}

function test_a_server_on_which_no_cpu_can_be_read_is_never_waited_for() {
  # Nothing is left to say the machine is fine, which is all the wait rests on
  CPU_TEMPERATURE_THRESHOLD=50
  given_the_detected_cpu_temperatures "-" ""

  is_any_CPU_overheating
  if are_the_flagged_CPUs_only_unreadable; then
    fail "with no CPU read at all, the fans must go back to Dell at once"
  else
    pass
  fi
}

function test_the_wait_for_an_unreadable_cpu_lasts_thirty_seconds() {
  # SECONDS values, taken as arguments so the test says what time it is
  if has_the_unreadable_CPU_grace_period_ended 129 100; then
    fail "29 seconds into the wait, it is not over"
  else
    pass
  fi
  if has_the_unreadable_CPU_grace_period_ended 130 100; then
    pass
  else
    fail "30 seconds into the wait, the fans go back to Dell"
  fi
}

function test_the_comment_opening_a_wait_names_every_unreadable_cpu() {
  local COMMENT
  COMMENT=$(build_unreadable_CPU_grace_comment "CPU 2" "-")
  assert_equals "CPU 2 temperature could not be read, fan speed kept and the reading retried every 2s, Dell default dynamic fan control profile applied if it is still unreadable after 30s" "$COMMENT"

  COMMENT=$(build_unreadable_CPU_grace_comment "CPU 2" "-" "CPU 3" "")
  assert_contains "$COMMENT" "CPU 2 and CPU 3 temperatures could not be read," "plural for two CPUs"
}
