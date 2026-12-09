#!/bin/bash

# SPDX-FileCopyrightText: 2020-2026 Tigerblue77 and the Dell iDRAC fan controller Docker image contributors
# SPDX-License-Identifier: AGPL-3.0-only

# shellcheck disable=SC2034  # Every function/constant here is consumed by the scripts that source this file, not by this file itself

# Define global functions
# This function applies Dell's default dynamic fan control profile
# In monitoring only mode, the profile is only logged, not actually applied
function apply_Dell_default_fan_control_profile() {
  if "$MONITORING_ONLY_MODE"; then
    CURRENT_FAN_CONTROL_PROFILE="Dell default dynamic fan control profile (monitoring only, not applied)"
    return
  fi
  # A server that answered "I will not do this" answers it again every cycle, so the command is not sent
  # any more once it has. The fans are Dell's own -- they are what the refused command would have taken
  # them from -- which is what the badge says
  if has_the_server_refused_fan_control; then
    CURRENT_FAN_CONTROL_PROFILE="Dell default dynamic fan control profile (refused)"
    return 1
  fi
  # Use ipmitool to send the raw command to set fan control to Dell default.
  # Some iDRAC/BMC firmwares print a harmless protocol warning on stderr (e.g. "Received an Unexpected
  # message...") even when the command actually succeeds. Rather than discard stderr unconditionally (which
  # would also hide a genuine failure to apply this safety-critical profile), capture it and only surface it
  # if the command actually failed (non-zero exit code)
  local ipmitool_stderr
  ipmitool_stderr=$(ipmitool -I $IDRAC_LOGIN_STRING raw 0x30 0x30 0x01 0x01 2>&1 >/dev/null)
  # shellcheck disable=SC2181  # $? here is the command substitution above, already run; there is no direct command left to negate
  if [ $? -ne 0 ]; then
    print_error "Failed to apply Dell default fan control profile. ipmitool said: $ipmitool_stderr"
    note_that_the_server_refuses_fan_control "$ipmitool_stderr"
    # The table says what the server is actually doing, not what was attempted : this profile is the
    # safety fallback, so claiming it while the command was refused is the one lie that matters here
    CURRENT_FAN_CONTROL_PROFILE="Dell default dynamic fan control profile (not applied)"
    return 1
  fi
  HAS_FAN_CONTROL_EVER_BEEN_ACCEPTED=true
  CURRENT_FAN_CONTROL_PROFILE="Dell default dynamic fan control profile"
}

# This function applies a user-specified fan control profile : FAN_SPEED by default, or any other speed
# a caller passes in (compute_interpolated_fan_speed's result, when LINE_INTERPOLATION_ENABLED is true).
# One function rather than a copy per speed source, so that every fan-control behaviour below -- the
# refusal memory, the per-fan identifier walk, the hand-back to Dell -- is never at risk of drifting
# between a "static" path and an "interpolated" one that duplicated it.
# In monitoring only mode, the profile is only logged, not actually applied
# Usage : apply_user_fan_control_profile [$TARGET_DECIMAL_FAN_SPEED $TARGET_HEXADECIMAL_FAN_SPEED [$PROFILE_LABEL]]
function apply_user_fan_control_profile() {
  local -r TARGET_DECIMAL_FAN_SPEED="${1:-$DECIMAL_FAN_SPEED}"
  local -r TARGET_HEXADECIMAL_FAN_SPEED="${2:-$HEXADECIMAL_FAN_SPEED}"
  # Distinct names rather than local shadows of DECIMAL_FAN_SPEED / HEXADECIMAL_FAN_SPEED : both globals
  # are readonly, and "local DECIMAL_FAN_SPEED=..." fails loudly on that ("local: DECIMAL_FAN_SPEED:
  # readonly variable") while "local -r DECIMAL_FAN_SPEED=$1" is accepted and silently keeps the global's
  # value instead -- the one bug this whole function exists to be safe against
  local -r PROFILE_LABEL="${3:-User static fan control profile}"

  if "$MONITORING_ONLY_MODE"; then
    CURRENT_FAN_CONTROL_PROFILE="$PROFILE_LABEL ($TARGET_DECIMAL_FAN_SPEED%) (monitoring only, not applied)"
    return
  fi
  # Same as above : a server that refused to hand its fans over is not asked again, and the profile it
  # is actually running -- Dell's own, since the refused command is the one that would have taken the
  # fans from it -- is what the table reports rather than a user profile that was never applied
  if has_the_server_refused_fan_control; then
    CURRENT_FAN_CONTROL_PROFILE="Dell default dynamic fan control profile (refused)"
    return 1
  fi
  # Use ipmitool to send the raw command to set fan control to user-specified value.
  # Same reasoning as apply_Dell_default_fan_control_profile: only surface stderr if the command
  # actually failed, instead of always discarding it (this profile changes real fan speed)
  # Both commands have to land for the profile to be the one the server is running : the first takes
  # fan control away from Dell's own dynamic profile, the second sets the speed. Failing the first and
  # succeeding the second is not a partial success but the worst case -- the fans are still Dell's to
  # drive -- so either failure means the profile was not applied
  WERE_THE_FANS_HANDED_BACK_THIS_CYCLE=false
  local ipmitool_stderr
  local IS_PROFILE_APPLIED=true
  # What the server answered to the command that takes the fans, kept until both commands have run so
  # that the verdict below is drawn after everything this cycle had to say, rather than between two
  # error lines it would then look like it did not cover
  local MANUAL_FAN_CONTROL_STDERR=""
  # Whether the server DECIDED not to run the speed command, as opposed to being unable to answer it
  # this once. Only a decision is worth acting on : see the hand-back below
  local WAS_THE_SPEED_DEFINITIVELY_REFUSED=false
  # Whether a check before this one already walked the whole identifier range and was refused at every
  # one of them. Read here rather than where it is used : the walk that sets it runs further down this
  # very function, so reading it afterwards would say "already" about something that just happened
  local -r WAS_THE_SPEED_ALREADY_REFUSED_EVERY_WAY="${HAS_THE_FAN_IDENTIFIER_WALK_FOUND_NOTHING:-false}"

  ipmitool_stderr=$(ipmitool -I $IDRAC_LOGIN_STRING raw 0x30 0x30 0x01 0x00 2>&1 >/dev/null)
  # shellcheck disable=SC2181  # $? here is the command substitution above, already run; there is no direct command left to negate
  if [ $? -ne 0 ]; then
    print_error "Failed to enable manual fan control. ipmitool said: $ipmitool_stderr"
    MANUAL_FAN_CONTROL_STDERR="$ipmitool_stderr"
    IS_PROFILE_APPLIED=false
  else
    HAS_FAN_CONTROL_EVER_BEEN_ACCEPTED=true
  fi
  # The speed, sent the way this server was found to accept it.
  #
  # A server already known to refuse the broadcast selector is not asked with it again : it answered
  # that question once, and re-asking would put one doomed command on the wire every cycle for the life
  # of the container, which is what issues #267 and #347 exist about
  if [ ${#DISCOVERED_FAN_IDENTIFIERS[@]} -gt 0 ]; then
    if ! set_the_fan_speed_on_each_fan_individually "$TARGET_HEXADECIMAL_FAN_SPEED" "$TARGET_DECIMAL_FAN_SPEED"; then
      IS_PROFILE_APPLIED=false
    fi
  else
    ipmitool_stderr=$(ipmitool -I $IDRAC_LOGIN_STRING raw 0x30 0x30 0x02 0xff $TARGET_HEXADECIMAL_FAN_SPEED 2>&1 >/dev/null)
    # shellcheck disable=SC2181  # $? here is the command substitution above, already run; there is no direct command left to negate
    if [ $? -ne 0 ]; then
      # A server that answered "invalid data field" ran the command and refused an argument rather than
      # the command itself, and on the hardware this was reported from that argument is the selector :
      # the fans are there and take the very same command addressed one at a time (issue #378). So the
      # speed is sent that way instead, and only a server that refuses it both ways has really refused it
      if ! does_the_server_reject_this_data_field "$ipmitool_stderr" ||
        ! set_the_fan_speed_on_each_fan_individually "$TARGET_HEXADECIMAL_FAN_SPEED" "$TARGET_DECIMAL_FAN_SPEED"; then
        IS_PROFILE_APPLIED=false
        # A walk that was abandoned mid-way answered nothing about this server : it was interrupted,
        # not refused. Saying "both ways were refused" there would be a verdict drawn from a moment,
        # and it would spend the one-off explanation that the real answer needs on the next check.
        # The walk has already said what happened, so there is nothing to add here either
        if ! "${WAS_THE_FAN_IDENTIFIER_WALK_ABANDONED:-false}"; then
          # Printed on the check that discovers it, not on every check after. A server already found to
          # refuse the speed at every identifier it has answers the same thing every 60 seconds for the
          # life of the container, and this line has nothing to add the second time. It is not replaced
          # by silence : the profile column names the state the fans are in on every row (issue #397)
          if ! "$WAS_THE_SPEED_ALREADY_REFUSED_EVERY_WAY"; then
            print_error "Failed to set fan speed to $TARGET_DECIMAL_FAN_SPEED%. ipmitool said: $ipmitool_stderr"
          fi
          # Explained once, rather than as a raw ipmitool line on every cycle. It settles nothing and
          # stops nothing being sent
          note_that_the_server_rejects_the_broadcast_fan_selector "$ipmitool_stderr" "$TARGET_DECIMAL_FAN_SPEED"
          # The server answered with a completion code that is a decision rather than a moment : it
          # rejected the selector byte and then rejected every fan it was offered one at a time, or it
          # answered that it does not have the command at all, or that this account may not run it.
          # A busy BMC, a dropped session or an answer nothing here recognizes is deliberately none of
          # those, and is left to the next check rather than concluded from
          if does_the_server_reject_this_data_field "$ipmitool_stderr" ||
            does_the_server_lack_this_command "$ipmitool_stderr" ||
            does_the_command_need_a_higher_privilege_level "$ipmitool_stderr"; then
            WAS_THE_SPEED_DEFINITIVELY_REFUSED=true
          fi
        fi
      fi
    else
      # The broadcast selector landed, on a server a walk had found no identifier on. That walk asked
      # "which of your fans take this command", and the answer it got was none -- an answer about a
      # server that was refusing 0xff. This server is not refusing 0xff, so the answer no longer
      # describes it, and keeping it would be the one way this container could hold a verdict older
      # than the machine it is about.
      #
      # It costs nothing while the broadcast keeps landing, since a server that takes 0xff is never
      # walked at all. It is what happens on the check after this one that matters : an iDRAC that was
      # reset, or a firmware that came back answering 0xcc the way an 11th generation one does, gets
      # its address space worked out again instead of being handed back fans it would now accept
      HAS_THE_FAN_IDENTIFIER_WALK_FOUND_NOTHING=false
      # The explanation of that refusal goes with it, for the same reason and at the same instant. It
      # describes a STATE -- the fans were taken, the speed was refused both ways, so they were handed
      # back to Dell -- and this server has just left that state. Left standing, it would be spent on
      # an episode that is over, and the check that re-enters the state would report it as a bare
      # completion code with nothing saying what it means (issue #425).
      #
      # This does not loosen what it guards. The flag exists to stop the explanation being repeated on
      # every check against a settled server, and a settled server never reaches this line : getting
      # here means the broadcast command LANDED, which is the server's answer changing rather than the
      # same answer arriving again. It is said once per episode instead of once per container
      HAS_THE_BROADCAST_FAN_SELECTOR_REJECTION_BEEN_REPORTED=false
    fi
  fi

  # Only the first of the two commands can settle whether this server lets its fans be taken at all.
  # The speed command runs on fans the controller already holds, so its refusal is a failure to obey and
  # not a refusal to hand anything over : concluding from it would stop the controller from ever giving
  # back fans it had already taken, which is the one outcome that leaves them pinned with nobody watching
  if [ -n "$MANUAL_FAN_CONTROL_STDERR" ]; then
    note_that_the_server_refuses_fan_control "$MANUAL_FAN_CONTROL_STDERR"
  fi

  # The fans were taken and the speed was refused, so they are on neither profile : Dell's own dynamic
  # fan control no longer has them, and the speed meant to replace it never landed. They run at whatever
  # this iDRAC does with manual control and no speed set, which nothing here can read back -- so the
  # table could only ever name a profile that is not running, which is the one thing it must not do.
  #
  # Handing them back is the only state this container can both reach and describe. It is not what makes
  # the server safe : is_any_CPU_overheating() already restores Dell's profile on a CPU above the
  # threshold, on a reading it cannot parse, on an unusable threshold and on a server reporting no CPU
  # at all, so the fans were never unwatched. What it removes is the window before any of those happen,
  # in which a cool server sits at a duty nobody chose -- possibly higher than the user asked for, which
  # is a noise complaint nothing in the table could have explained (issue #389).
  #
  # Only ever on a decision, and only if the fans were actually taken : an empty MANUAL_FAN_CONTROL_STDERR
  # is the command that takes them having landed. Where it did not, the fans never left Dell and there is
  # nothing to give back
  if $WAS_THE_SPEED_DEFINITIVELY_REFUSED && [ -z "$MANUAL_FAN_CONTROL_STDERR" ]; then
    WERE_THE_FANS_HANDED_BACK_THIS_CYCLE=true
    if apply_Dell_default_fan_control_profile; then
      CURRENT_FAN_CONTROL_PROFILE="Dell default dynamic fan control profile (speed refused)"
    else
      # The hand-back was refused too, so the fans are still on neither profile. apply_Dell_default_fan_control_profile()
      # has already named that state ; saying the user's profile was applied over it would be the lie this
      # whole branch exists to avoid
      # Shortened to fit the column it prints into : at 77 characters it ran 21 past
      # FAN_CONTROL_PROFILE_COLUMN_WIDTH and pushed every column after it out of line (#416). The detail
      # it dropped is in the error apply_Dell_default_fan_control_profile() has already printed
      CURRENT_FAN_CONTROL_PROFILE="Fans left on no profile (speed and hand-back refused)"
    fi
    return 1
  fi

  if ! $IS_PROFILE_APPLIED; then
    CURRENT_FAN_CONTROL_PROFILE="$PROFILE_LABEL ($TARGET_DECIMAL_FAN_SPEED%) (not applied)"
    return 1
  fi
  CURRENT_FAN_CONTROL_PROFILE="$PROFILE_LABEL ($TARGET_DECIMAL_FAN_SPEED%)"
}

# The fan identifiers this server was found to accept, discovered once and reused on every cycle after
# that. Empty until the broadcast selector has actually been refused : a server that takes 0xff never
# probes anything and never fills this
DISCOVERED_FAN_IDENTIFIERS=()

# Whether the last walk gave up before reaching the end of the range, because an identifier answered
# something that was not a refusal. It means the walk was interrupted rather than answered, which is
# the one thing that must not be read as a verdict about this server
WAS_THE_FAN_IDENTIFIER_WALK_ABANDONED=false

# Whether a walk has already run the whole range and been refused at every single identifier in it.
# That is the only walk result besides a set of fans that is worth remembering : the server stated it
# MAXIMUM_FAN_IDENTIFIER_PROBES times over, unanimously, in the completion code that means the data
# field was invalid -- a decision rather than a moment. An interrupted walk can never set it, because
# one answer that is not a refusal abandons the whole discovery without concluding anything.
#
# Without it the walk ran again on every check for the life of the container. DISCOVERED_FAN_IDENTIFIERS
# only ever holds identifiers the server ACCEPTED, so on the one server that accepts none it stayed
# empty and the guard meant to stop a re-walk never fired : 32 commands per cycle, all 32 known in
# advance to fail, each opening its own lanplus session (issue #397).
#
# What it deliberately does NOT remember is that the server refuses the speed. The single broadcast
# command still goes out on every check, so a server that starts accepting it is noticed on the very
# next one -- the controller never stops trying, which is what
# test_a_refused_fan_speed_never_stops_the_controller_from_trying() holds it to.
#
# And it is cleared the moment one of those broadcast commands lands. The walk's answer was about a
# server that was refusing 0xff ; a server that accepts it is no longer that server, so the answer is
# dropped rather than outliving the machine it describes. The alternative is a container that, having
# once been told "none", would hand back fans it could by then drive -- an iDRAC that was reset, or a
# firmware that came back answering 0xcc the way an 11th generation one does, would never be walked
# again for the life of the container
HAS_THE_FAN_IDENTIFIER_WALK_FOUND_NOTHING=false

# Set the fan speed one fan at a time, on a server that refuses to have them all addressed at once.
# Usage : set_the_fan_speed_on_each_fan_individually "$HEXADECIMAL_FAN_SPEED" ["$DECIMAL_FAN_SPEED"]
# The second argument is only for the messages below, which name the speed in the notation a reader
# expects ; it defaults to the static global so every existing call site keeps working unchanged
# Returns : 0 if every fan this server has was set, 1 if none was or the set is incomplete
#
# Only ever called after "raw 0x30 0x30 0x02 0xff <speed>" came back 0xcc, which is a BMC that has the
# command and refused the selector byte. An 11th generation iDRAC6 answers exactly that (issue #378).
#
# The identifiers are discovered by asking the server, rather than counted from "ipmitool sdr type fan".
# That distinction is the whole reason this waited for hardware to answer : the R510 in #378 exposes ten
# fan RPM sensors (five modules, each with an A and a B rotor) plus a "Fan Redundancy" row that is not a
# fan, and accepts eight identifiers, 0x00 to 0x07. Ten sensors, eight identifiers -- so the sensor list
# is not the address space, and a count taken from it would have addressed identifiers this server
# refuses. The server itself is the only thing that knows, and the probe is the question put to it.
#
# Every identifier in the range is tried, rather than stopping at the first refusal. Nothing says the
# ones a BMC accepts form an unbroken run from 0x00 : a set with a gap, or one numbered from 0x01, would
# otherwise be cut short, leaving the fans past the cut running at whatever speed they had while the
# profile was reported applied.
#
# Each probe is the real speed command rather than a test, so discovery costs no extra round trip and
# leaves every accepted fan already set to FAN_SPEED
function set_the_fan_speed_on_each_fan_individually() {
  local -r HEXADECIMAL_SPEED="$1"
  local -r TARGET_DECIMAL_FAN_SPEED="${2:-$DECIMAL_FAN_SPEED}"

  # Discovered once. A server does not grow fans while the container runs, and re-walking every cycle
  # would put one refused command per cycle in the log for the life of the container
  if [ ${#DISCOVERED_FAN_IDENTIFIERS[@]} -gt 0 ]; then
    local IDENTIFIER
    local IS_EVERY_FAN_SET=true
    for IDENTIFIER in "${DISCOVERED_FAN_IDENTIFIERS[@]}"; do
      local IPMITOOL_STDERR
      IPMITOOL_STDERR=$(ipmitool -I $IDRAC_LOGIN_STRING raw 0x30 0x30 0x02 "$IDENTIFIER" "$HEXADECIMAL_SPEED" 2>&1 >/dev/null)
      # shellcheck disable=SC2181  # $? here is the command substitution above, already run; there is no direct command left to negate
      if [ $? -ne 0 ]; then
        print_error "Failed to set fan $IDENTIFIER to $TARGET_DECIMAL_FAN_SPEED%, on a server that accepted it before. ipmitool said: $IPMITOOL_STDERR"
        IS_EVERY_FAN_SET=false
      fi
    done
    $IS_EVERY_FAN_SET
    return
  fi

  # Asked once, in the other direction. A walk refused at every identifier in the range answered this
  # server as completely as it can be answered, and running it again would put MAXIMUM_FAN_IDENTIFIER_PROBES
  # doomed commands on the wire every cycle for the life of the container (issue #397). Only the walk is
  # skipped : the caller still sends the broadcast command on every check
  if "${HAS_THE_FAN_IDENTIFIER_WALK_FOUND_NOTHING:-false}"; then
    return 1
  fi

  WAS_THE_FAN_IDENTIFIER_WALK_ABANDONED=false
  local -a ACCEPTED_IDENTIFIERS=()
  local PROBE
  local IDENTIFIER
  local PROBE_STDERR
  for ((PROBE = 0; PROBE < MAXIMUM_FAN_IDENTIFIER_PROBES; PROBE++)); do
    IDENTIFIER=$(convert_decimal_value_to_hexadecimal "$PROBE")
    PROBE_STDERR=$(ipmitool -I $IDRAC_LOGIN_STRING raw 0x30 0x30 0x02 "$IDENTIFIER" "$HEXADECIMAL_SPEED" 2>&1 >/dev/null)
    # shellcheck disable=SC2181  # $? here is the command substitution above, already run; there is no direct command left to negate
    if [ $? -ne 0 ]; then
      # Only "invalid data field" says this identifier is not one of the server's fans. Every other
      # answer describes a moment rather than a decision -- a busy BMC, a dropped session, an iDRAC
      # being reset -- and ipmitool exits non-zero for all of them alike, which is why the completion
      # code has to be read rather than the exit status.
      #
      # Concluding from one would end the discovery early and freeze a set missing the fans past it,
      # for the life of the container, while the profile was reported applied : precisely the failure
      # this fallback exists to remove. So nothing is remembered and nothing is concluded -- the whole
      # discovery is abandoned, and the next cycle starts it again against a server that may by then
      # be answering normally
      if ! does_the_server_reject_this_data_field "$PROBE_STDERR"; then
        WAS_THE_FAN_IDENTIFIER_WALK_ABANDONED=true
        print_error "Gave up working out which fans this server accepts : identifier $IDENTIFIER answered something that is not a refusal, so the set would have been incomplete. It will be worked out again on the next check. ipmitool said: $PROBE_STDERR"
        return 1
      fi
      # Not a fan of this server. The walk carries on rather than stopping here : nothing says the
      # identifiers a BMC accepts form an unbroken run from 0x00, and stopping at the first gap would
      # leave every fan above it unset while the profile claimed to be applied. The reporter's R510
      # happens to accept 0x00 to 0x07, but one machine is not the rule
      continue
    fi
    ACCEPTED_IDENTIFIERS+=("$IDENTIFIER")
  done

  # Nothing was accepted, so this server refuses the command whichever way it is addressed and the
  # selector was never what stood in the way. Saying so is the caller's job ; there is no set to keep,
  # only the fact that the whole range was walked and answered
  if [ ${#ACCEPTED_IDENTIFIERS[@]} -eq 0 ]; then
    HAS_THE_FAN_IDENTIFIER_WALK_FOUND_NOTHING=true
    return 1
  fi

  DISCOVERED_FAN_IDENTIFIERS=("${ACCEPTED_IDENTIFIERS[@]}")

  local TIMESTAMP
  set_log_timestamp TIMESTAMP
  printf "%19s  This server refuses to have every fan addressed at once, so its fans are set one at a time. It accepts %d of them (%s), and they are now running at %d%%.\n" \
    "$TIMESTAMP" "${#DISCOVERED_FAN_IDENTIFIERS[@]}" "${DISCOVERED_FAN_IDENTIFIERS[*]}" "$TARGET_DECIMAL_FAN_SPEED"
  return 0
}

# Convert first parameter given ($DECIMAL_NUMBER) to hexadecimal
# Usage : convert_decimal_value_to_hexadecimal $DECIMAL_NUMBER
# Returns : hexadecimal value of DECIMAL_NUMBER
function convert_decimal_value_to_hexadecimal() {
  local -r DECIMAL_NUMBER=$1
  local -r HEXADECIMAL_NUMBER=$(printf '0x%02x' $DECIMAL_NUMBER)
  echo $HEXADECIMAL_NUMBER
}

# Convert first parameter given ($HEXADECIMAL_NUMBER) to decimal
# Usage : convert_hexadecimal_value_to_decimal "$HEXADECIMAL_NUMBER"
# Returns : decimal value of HEXADECIMAL_NUMBER
function convert_hexadecimal_value_to_decimal() {
  local -r HEXADECIMAL_NUMBER=$1
  local -r DECIMAL_NUMBER=$(printf '%d' $HEXADECIMAL_NUMBER)
  echo $DECIMAL_NUMBER
}

# Convert a duration into a number of seconds, so it can be compared against a threshold
# Usage : convert_duration_to_seconds "5m"
#
# Shared by every parameter written in that grammar -- CHECK_INTERVAL and
# MAXIMUM_IPMI_UNREACHABLE_DURATION -- so they accept the exact same spellings
# Returns : the equivalent number of seconds
#
# The value must already have passed validate_check_interval_parameter's format check : this only
# reads the shapes that regex allows. The suffix is stripped and 10# forces base 10 so that a padded
# value ("00", "08") is read as the decimal number the user meant instead of an invalid octal one
function convert_duration_to_seconds() {
  local -r VALUE="$1"
  local -r NUMBER="$((10#${VALUE%[smhd]}))"

  case "$VALUE" in
    *m) echo "$((NUMBER * 60))" ;;
    *h) echo "$((NUMBER * 3600))" ;;
    *d) echo "$((NUMBER * 86400))" ;;
    *) echo "$NUMBER" ;;
  esac
}

# Stop the container unless the given parameter is a usable fan speed, in either accepted notation
# Usage : validate_fan_speed_parameter "$PARAMETER_NAME" "$VALUE"
#
# bash's printf applies base detection, so an unchecked value never fails visibly : "09" is an invalid
# octal number, "abc" an invalid number, an empty value produces no diagnostic at all, and all three
# convert to 0x00 -- the documented Dell command for 0% fan duty. Only one stderr line at startup says
# so, and every temperature table row printed afterwards keeps naming the speed the user asked for
# while the fans sit at zero, the profile being re-sent unchanged every cycle. The machine recovers
# only once a CPU crosses CPU_TEMPERATURE_THRESHOLD, i.e. after it has already heated up
function validate_fan_speed_parameter() {
  local -r PARAMETER_NAME="$1"
  local -r VALUE="$2"
  local DECIMAL_VALUE

  # One command substitution per statement, which is why these are hoisted rather than expanded inside
  # the messages below (see test_no_statement_expands_two_command_substitutions)
  local -r MINIMUM_HEXADECIMAL_FAN_SPEED=$(convert_decimal_value_to_hexadecimal "$MINIMUM_FAN_SPEED_PERCENTAGE")
  local -r MAXIMUM_HEXADECIMAL_FAN_SPEED=$(convert_decimal_value_to_hexadecimal "$MAXIMUM_FAN_SPEED_PERCENTAGE")
  local -r ACCEPTED_RANGE="a percentage from ${MINIMUM_FAN_SPEED_PERCENTAGE} to ${MAXIMUM_FAN_SPEED_PERCENTAGE}, or the same value in hexadecimal from ${MINIMUM_HEXADECIMAL_FAN_SPEED} to ${MAXIMUM_HEXADECIMAL_FAN_SPEED}"

  if [[ "$VALUE" =~ ^0[xX][0-9A-Fa-f]{1,2}$ ]]; then
    DECIMAL_VALUE=$(convert_hexadecimal_value_to_decimal "$VALUE")
  elif [[ "$VALUE" =~ ^[0-9]+$ ]]; then
    DECIMAL_VALUE=$(normalize_decimal_value "$VALUE")
  else
    print_configuration_error_and_exit "$PARAMETER_NAME" "$VALUE" "$ACCEPTED_RANGE. The \"0x\" prefix is what tells the two notations apart"
  fi

  if [ "$DECIMAL_VALUE" -gt "$MAXIMUM_FAN_SPEED_PERCENTAGE" ]; then
    print_configuration_error_and_exit "$PARAMETER_NAME" "$VALUE" "$ACCEPTED_RANGE (this is ${DECIMAL_VALUE}%)"
  fi
}

# Stop the container unless the given parameter is a usable CPU_TEMPERATURE_THRESHOLD_TO_START_LINE_INTERPOLATION,
# only ever called once LINE_INTERPOLATION_ENABLED is known to be true, i.e. once HIGH_FAN_SPEED is
# known to be set
# Usage : validate_CPU_temperature_threshold_to_start_line_interpolation_parameter "$PARAMETER_NAME" "$VALUE"
#
# Held to the same plausibility window as CPU_TEMPERATURE_THRESHOLD, for the same reason : a value
# outside it can never be the temperature at which a real CPU starts the ramp, and letting the container
# start on one would silently run the whole cycle unpaced by anything but a typo. It carries no "auto"
# of its own -- unlike CPU_TEMPERATURE_THRESHOLD, this parameter has no lm-sensors equivalent to fall
# back on -- so a bare decimal integer is the only accepted form
function validate_CPU_temperature_threshold_to_start_line_interpolation_parameter() {
  local -r PARAMETER_NAME="$1"
  local -r VALUE="$2"
  local -r ACCEPTED_RANGE="a temperature in degrees Celsius between ${MINIMUM_PLAUSIBLE_CPU_TEMPERATURE_THRESHOLD} and ${MAXIMUM_PLAUSIBLE_CPU_TEMPERATURE_THRESHOLD}"

  if [[ ! "$VALUE" =~ ^[0-9]{1,3}$ ]]; then
    print_configuration_error_and_exit "$PARAMETER_NAME" "$VALUE" "$ACCEPTED_RANGE"
  fi

  # Leading zeros are dropped before the comparison, the same way CPU_TEMPERATURE_THRESHOLD's own
  # resolution does, so a value such as "030" is not read as octal 24
  local -r DECIMAL_VALUE=$((10#$VALUE))

  if [ "$DECIMAL_VALUE" -lt "$MINIMUM_PLAUSIBLE_CPU_TEMPERATURE_THRESHOLD" ] || [ "$DECIMAL_VALUE" -gt "$MAXIMUM_PLAUSIBLE_CPU_TEMPERATURE_THRESHOLD" ]; then
    print_configuration_error_and_exit "$PARAMETER_NAME" "${DECIMAL_VALUE}°C" "$ACCEPTED_RANGE"
  fi
}

# Stop the container unless the given parameter is one of the two literals the shell can safely run
# Usage : validate_boolean_parameter "$PARAMETER_NAME" "$VALUE"
#
# Boolean parameters are dispatched by running their value as a command : "if $MONITORING_ONLY_MODE".
# The idiom is exact for "true" and "false", which really are commands returning 0 and 1, and it is a
# trap for every other spelling, because every other spelling is a command too.
#
# A value naming nothing exits 127, which the branch reads as false. "True", "TRUE", "1", "on" and
# "Yes" therefore all silently mean false : MONITORING_ONLY_MODE=True seizes manual fan control and
# pins the fans on a server the operator explicitly asked it not to touch, while logging "Monitoring
# only mode: Disabled", and KEEP_THIRD_PARTY_PCIE_CARD_COOLING_RESPONSE_STATE_ON_EXIT=True resets on
# exit the very state it names.
#
# A value that does name a real command is worse. "yes" is /usr/bin/yes, so the branch never returns :
# it fills the log at hundreds of megabytes a second and, running in the foreground, defers the
# graceful_exit trap indefinitely, so docker stop cannot end the container and only SIGKILL does. The
# unquoted occurrences word-split on top of that, so a value carrying arguments runs with them.
#
# Refusing anything but the two literals is what makes that idiom safe, which is why the call sites
# keep it instead of being rewritten. No coherent configuration stops working : the rejected spellings
# were already read as false, or already hanging the container. The one that did reach the monitoring
# branch is an empty MONITORING_ONLY_MODE, which the unquoted dispatch expanded to no words at all, so
# the branch tested nothing and succeeded ; it reached it while validate_check_interval_parameter, given
# that same empty value and defaulting it with "${3:-false}", judged the interval as if the fans were
# being driven. That value never meant one thing, so refusing it settles a contradiction rather than
# taking a working setup away.
#
# This function must be called as a statement, never through a command substitution : the exit inside
# print_configuration_error_and_exit would otherwise only leave the subshell and the container would
# keep running
function validate_boolean_parameter() {
  local -r PARAMETER_NAME="$1"
  local -r VALUE="$2"

  if [ "$VALUE" != "true" ] && [ "$VALUE" != "false" ]; then
    print_configuration_error_and_exit "$PARAMETER_NAME" "$VALUE" "exactly \"true\" or \"false\". Spellings such as \"True\", \"1\", \"yes\" or \"on\" are not accepted : this parameter is dispatched by running its value, so anything else is either read as false without a word or run as whatever command it names"
  fi
}

# Express the unreachable-iDRAC escalation as a number of cycles, whichever way it was configured
# Usage : resolve_IPMI_failures_before_exit "$COUNT" "$DURATION" $CHECK_INTERVAL_IN_SECONDS
# Returns : IPMI_FAILURES_BEFORE_EXIT, empty when the escalation is disabled
#
# The duration is the one users configure : it is what they actually care about ("give up after a
# minute"), and it keeps meaning the same thing when CHECK_INTERVAL changes, where a raw cycle count
# silently would not. The count remains for anyone who wants the threshold in cycles exactly, and
# takes precedence when set, being the more specific of the two.
#
# Rounded up, and never below 1 : a duration shorter than one cycle still has to allow one failure to
# be observed before anything can be concluded from it
function resolve_IPMI_failures_before_exit() {
  local -r COUNT="$1"
  local -r DURATION="$2"
  local -r CYCLE_IN_SECONDS="$3"

  if [ -n "$COUNT" ]; then
    IPMI_FAILURES_BEFORE_EXIT="$((10#$COUNT))"
    return 0
  fi

  if [ -z "$DURATION" ]; then
    IPMI_FAILURES_BEFORE_EXIT=""
    return 0
  fi

  local -r DURATION_IN_SECONDS=$(convert_duration_to_seconds "$DURATION")
  IPMI_FAILURES_BEFORE_EXIT=$(( (DURATION_IN_SECONDS + CYCLE_IN_SECONDS - 1) / CYCLE_IN_SECONDS ))
  if [ "$IPMI_FAILURES_BEFORE_EXIT" -lt 1 ]; then
    IPMI_FAILURES_BEFORE_EXIT=1
  fi
}

# Stop the container when the iDRAC has been unreachable for the configured number of cycles
# Usage : exit_if_iDRAC_unreachable_for_too_long
#
# Reads CONSECUTIVE_IPMI_FAILURES, IPMI_FAILURES_BEFORE_EXIT and CHECK_INTERVAL_IN_SECONDS.
# Does nothing when the escalation is disabled, which is the default.
#
# Called from both waiting points -- the startup sensor detection and the monitoring loop -- because
# the failure that matters most, a wrong host or wrong credentials, happens before the loop is ever
# entered : without it there, the container would sit printing the same line forever having never
# supervised anything.
#
# This function must be called as a statement, never through a command substitution : the exit inside
# print_error_and_exit would otherwise only leave the subshell and the container would keep running
function exit_if_iDRAC_unreachable_for_too_long() {
  [ -n "$IPMI_FAILURES_BEFORE_EXIT" ] || return 0
  [ "$CONSECUTIVE_IPMI_FAILURES" -ge "$IPMI_FAILURES_BEFORE_EXIT" ] || return 0

  # The duration is computed into a local first : this is a runtime condition, not a refused
  # configuration, and it must not read like one -- nor name a parameter in its message
  local -r UNREACHABLE_FOR_SECONDS=$(( CONSECUTIVE_IPMI_FAILURES * CHECK_INTERVAL_IN_SECONDS ))

  print_error_and_exit "The iDRAC could not be reached $CONSECUTIVE_IPMI_FAILURES times in a row, i.e. for about $UNREACHABLE_FOR_SECONDS seconds. Exiting so that a restart policy can retry with a fresh IPMI session. An unreachable iDRAC accepts no command, so this cannot and does not try to move the fans : they keep the speed they were last set to until something reaches the iDRAC again"
}

# Describe the resolved escalation, for the startup log
# Usage : describe_IPMI_unreachable_escalation "$COUNT" "$DURATION" $IPMI_FAILURES_BEFORE_EXIT
#
# Every other configured parameter states what it resolved to, and this one is the only whose
# resolution performs a conversion the user did not write : a duration becomes a number of checks,
# rounded up against CHECK_INTERVAL. Leaving that unsaid is what let a value collapse to a single
# check without anybody being able to see it from the log (issue #332)
function describe_IPMI_unreachable_escalation() {
  local -r COUNT="$1"
  local -r DURATION="$2"
  local -r FAILURES_BEFORE_EXIT="$3"

  if [ -z "$FAILURES_BEFORE_EXIT" ]; then
    echo "Disabled (the iDRAC is retried until it answers)"
    return 0
  fi

  # The count is the user's own number of checks, so there is no conversion to report -- only which
  # of the two parameters is the one in force, the count taking precedence when both are set
  if [ -n "$COUNT" ]; then
    echo "After $(pluralize_checks "$FAILURES_BEFORE_EXIT") (set by MAXIMUM_CONSECUTIVE_IPMI_FAILURES)"
    return 0
  fi

  echo "After $(pluralize_checks "$FAILURES_BEFORE_EXIT") ($DURATION, rounded up to whole check intervals)"
}

# "1 check" / "12 checks", so the line reads as a sentence in the case that matters most
# Usage : pluralize_checks $COUNT
function pluralize_checks() {
  local -r COUNT="$1"

  if [ "$COUNT" -eq 1 ]; then
    echo "1 check"
    return 0
  fi

  echo "$COUNT checks"
}

# Warn when the escalation would exit on the very first unreachable reading
# Usage : warn_if_the_escalation_exits_on_the_first_failure "$COUNT" "$DURATION" $IPMI_FAILURES_BEFORE_EXIT
#
# A single check is exiting on the first unreachable reading -- word for word the behaviour
# validate_IPMI_unreachable_duration_parameter refuses a zero for. It is reached two ways, and both
# are warned about : the consequence is the same for the server whichever parameter produced it, and
# a warning that fires on one and not the other would read as the other being safe.
#
# They are worded apart because they are not the same mistake. A duration at or below CHECK_INTERVAL
# was rounded there without the user seeing it -- the rounding itself is right, nothing being
# concluded from less than one observed failure -- while a count of one was typed. Neither is refused,
# both being legitimate on a rock-solid LAN ; this only makes sure nobody arrives there unaware, the
# way validate_check_interval_parameter warns above its own threshold rather than accepting in silence
function warn_if_the_escalation_exits_on_the_first_failure() {
  local -r COUNT="$1"
  local -r DURATION="$2"
  local -r FAILURES_BEFORE_EXIT="$3"

  [ "$FAILURES_BEFORE_EXIT" == "1" ] || return 0

  local WHAT_WAS_CONFIGURED
  if [ -n "$COUNT" ]; then
    WHAT_WAS_CONFIGURED="MAXIMUM_CONSECUTIVE_IPMI_FAILURES is \"$COUNT\""
  elif [ -n "$DURATION" ]; then
    WHAT_WAS_CONFIGURED="MAXIMUM_IPMI_UNREACHABLE_DURATION is \"$DURATION\", at or below CHECK_INTERVAL, so it resolves to a single check"
  else
    # Unreachable through resolve_IPMI_failures_before_exit, which leaves the threshold empty when
    # neither parameter is set. Guarded all the same rather than naming a parameter nobody configured
    return 0
  fi

  print_warning "$WHAT_WAS_CONFIGURED : the container will exit on the very first unreachable reading, i.e. on any transient glitch, which is what a zero is refused for. Raise it so that more than one failure has to be observed before anything is concluded"
}

# Stop the container unless the given parameter is a usable unreachable-iDRAC duration
# Usage : validate_IPMI_unreachable_duration_parameter "$PARAMETER_NAME" "$VALUE"
#
# Same grammar as CHECK_INTERVAL, deliberately : both are durations, and a user who has learnt that
# "5m" works in one should not discover it does not in the other. Empty disables the escalation
function validate_IPMI_unreachable_duration_parameter() {
  local -r PARAMETER_NAME="$1"
  local -r VALUE="$2"

  [ -n "$VALUE" ] || return 0

  if [[ ! "$VALUE" =~ ^[0-9]+[smhd]?$ ]]; then
    print_configuration_error_and_exit "$PARAMETER_NAME" "$VALUE" "a number of seconds, optionally suffixed with s, m, h or d, or empty to disable the escalation"
  fi

  # Zero would exit on the very first unreachable cycle, i.e. on any transient glitch, which is the
  # opposite of riding one out
  if [ "$(convert_duration_to_seconds "$VALUE")" -eq 0 ]; then
    print_configuration_error_and_exit "$PARAMETER_NAME" "$VALUE" "greater than zero : a zero duration would exit on the very first unreachable cycle, i.e. on any transient glitch"
  fi
}

# Stop the container unless the given parameter is a usable consecutive-failure threshold
# Usage : validate_maximum_consecutive_IPMI_failures_parameter "$PARAMETER_NAME" "$VALUE"
#
# Empty means the escalation is off, which is the default : exiting only helps a container something
# restarts, and Docker's default restart policy is "no". Left enabled by default it would turn a blind
# supervisor into an absent one -- graceful_exit's attempt to restore Dell's profile goes through the
# same unreachable iDRAC and fails too, so the fans would stay pinned with nothing watching them
function validate_maximum_consecutive_IPMI_failures_parameter() {
  local -r PARAMETER_NAME="$1"
  local -r VALUE="$2"

  [ -n "$VALUE" ] || return 0

  if [[ ! "$VALUE" =~ ^[0-9]+$ ]]; then
    print_configuration_error_and_exit "$PARAMETER_NAME" "$VALUE" "a whole number of consecutive failed cycles (1 or more), or empty to disable the escalation"
  fi

  # Zero would exit on the very first unreachable cycle, i.e. on any transient glitch, which is the
  # opposite of riding one out
  if [ "$((10#$VALUE))" -lt 1 ]; then
    print_configuration_error_and_exit "$PARAMETER_NAME" "$VALUE" "at least 1 : zero would exit on the very first unreachable cycle, i.e. on any transient glitch. If you meant to switch the escalation off rather than to make it immediate, leave this parameter empty : that is what disables it"
  fi
}

# Stop the container unless the given parameter is a duration sleep can actually wait for, and unless
# that duration is short enough for the controller to still be reacting to temperature changes
# Usage : validate_check_interval_parameter "$PARAMETER_NAME" "$VALUE" ["$MONITORING_ONLY_MODE"]
#
# The value is passed straight to sleep, whose exit status the loop discards, so an unusable one
# doesn't stop anything : sleep returns in a few milliseconds and the monitoring loop starts spinning
# at full speed, opening an IPMI session per iteration and flooding the logs.
#
# The interval is bounded from above too, because it is the controller's reaction time. Once
# apply_user_fan_control_profile has run, Dell's own dynamic fan control is disabled (raw 0x30 0x30
# 0x01 0x00) and the fans are pinned at FAN_SPEED (raw 0x30 0x30 0x02 0xff ...), so nothing raises them
# again until a later check reads a temperature above CPU_TEMPERATURE_THRESHOLD. The interval is
# therefore the longest the server can heat up with its cooling frozen at a speed chosen for an idle
# machine, which is why a long one is worth a warning and a very long one is refused outright.
#
# Both bounds are lifted in monitoring only mode : no fan control profile is ever applied there, Dell's
# dynamic fan control keeps the fans, and the interval is only how often temperatures are logged. There
# is no reaction time to warn about, and refusing a slow logging cadence would reject a configuration
# that carries no thermal risk whatsoever. The argument defaults to false so that a call that omits it
# keeps the strictest reading, fan control being the assumption that fails safe.
#
# This function must be called as a statement, never through a command substitution : the exit inside
# print_configuration_error_and_exit would otherwise only leave the subshell and the container would
# keep running
function validate_check_interval_parameter() {
  local -r PARAMETER_NAME="$1"
  local -r VALUE="$2"
  local -r IS_MONITORING_ONLY_MODE="${3:-false}"

  if [[ ! "$VALUE" =~ ^[0-9]+[smhd]?$ ]]; then
    print_configuration_error_and_exit "$PARAMETER_NAME" "$VALUE" "a number of seconds, optionally suffixed with s, m, h or d (for example 60, 90s, 5m or 1h)"
  fi

  local -r VALUE_IN_SECONDS=$(convert_duration_to_seconds "$VALUE")

  # Zero is the third failing case, and the only one sleep itself accepts : it parses fine, returns
  # immediately, and spins the loop just like an unparseable value. It is therefore rejected on its own
  # terms rather than on its format
  if [ "$VALUE_IN_SECONDS" -eq 0 ]; then
    print_configuration_error_and_exit "$PARAMETER_NAME" "$VALUE" "a duration greater than zero, otherwise the monitoring loop would never pause between two readings"
  fi

  if [ "$IS_MONITORING_ONLY_MODE" == "true" ]; then
    return
  fi

  if [ "$VALUE_IN_SECONDS" -gt "$MAXIMUM_CHECK_INTERVAL_IN_SECONDS" ]; then
    print_configuration_error_and_exit "$PARAMETER_NAME" "$VALUE" "at most $((MAXIMUM_CHECK_INTERVAL_IN_SECONDS / 60)) minutes when this container drives the fans. Between two checks the fans stay pinned at the FAN_SPEED you configured, with Dell's dynamic fan control disabled, so the server would be left heating up unattended for that long. Use a shorter interval, or set MONITORING_ONLY_MODE=true if all you want is temperature logging"
  fi

  if [ "$VALUE_IN_SECONDS" -gt "$CHECK_INTERVAL_WARNING_THRESHOLD_IN_SECONDS" ]; then
    print_warning "$PARAMETER_NAME is \"$VALUE\", over $CHECK_INTERVAL_WARNING_THRESHOLD_IN_SECONDS seconds. Between two checks the fans stay pinned at the FAN_SPEED you configured, with Dell's dynamic fan control disabled, so the controller will take up to that long to react to a temperature spike"
  fi
}

# Express an already validated fan speed parameter in both notations at once
# Usage : convert_fan_speed_parameter "$VALUE"
# Returns : DECIMAL_SPEED, HEXADECIMAL_SPEED
function convert_fan_speed_parameter() {
  local -r VALUE="$1"

  if [[ "$VALUE" == 0[xX]* ]]; then
    DECIMAL_SPEED=$(convert_hexadecimal_value_to_decimal "$VALUE")
    HEXADECIMAL_SPEED="$VALUE"
  else
    # Leading zeros are stripped before the conversion, printf would otherwise read "09" as an invalid
    # octal number and hand back 0x00
    DECIMAL_SPEED=$(normalize_decimal_value "$VALUE")
    HEXADECIMAL_SPEED=$(convert_decimal_value_to_hexadecimal "$DECIMAL_SPEED")
  fi
}

# Where the Linux IPMI driver exposes its character device, under the three names it has carried across
# kernel versions and distributions. Local mode needs one of them to be visible inside the container.
#
# Kept in a variable rather than written into the check so that the test suite can point the lookup at a
# file of its own : /dev is machine-global, and creating the real path there to exercise the "device is
# present" branch is what used to make two runs on the same machine interfere with each other, one
# silently skipping a case the other had made unreachable.
#
# It is out of reach of the container's environment all the same, being an array : bash cannot export
# one, so "docker run -e IPMI_DEVICE_PATHS=..." cannot reach this. Declared here rather than in
# constants.sh because healthcheck.sh sources this file alone, and it takes the local mode path too.
# Not readonly, that being the whole point
IPMI_DEVICE_PATHS=("/dev/ipmi0" "/dev/ipmi/0" "/dev/ipmidev/0")

# Where the kernel exposes what the machine running this container says about itself. Read to answer one
# question and one only : is that machine the very server whose iDRAC is being addressed (issue #465) ?
#
# Kept in an array for both of the reasons the one above is. The test suite points the lookup at files of
# its own, /sys being machine-global and unwritable ; and bash cannot export an array, so
# "docker run -e HOST_DMI_SERIAL_PATHS=..." cannot reach it. That second half matters more here than it
# does above : this is the value that decides whether the CPUs of the machine running the container may
# answer for a server reached over the network, and a user able to set it could point it at a file
# holding the controlled server's tag and defeat the check entirely.
#
# product_serial first : on a Dell it is the service tag, which is what the iDRAC's FRU reports back.
# Not readonly, that being the whole point
HOST_DMI_SERIAL_PATHS=("/sys/class/dmi/id/product_serial" "/sys/class/dmi/id/board_serial")

# What each of those paths is compared against, BY THE SAME INDEX. The pairing is the whole point : a
# chassis service tag and a motherboard serial are two different identifiers of the same machine, and
# comparing one against the other can only ever refuse.
#
# That is not hypothetical. The R510 of issue #378 -- the only real hardware this has ever run on --
# carries NO "Product Serial" in its FRU at all. With the two sides falling back independently, the host
# kept product_serial while the iDRAC fell through to Board Serial, so the check compared a seven
# character service tag against a fourteen character board serial and refused a machine that was the
# right one (issue #469). Same index on both arrays, or no comparison at all
CONTROLLED_SERVER_SERIAL_FRU_FIELDS=("Product Serial" "Board Serial")

# Whether this container was found to be running on the controlled server, settled once and remembered.
# Empty until the question has been asked.
#
# An array rather than a boolean for the reason the paths above are one : bash cannot export an array, and
# this value decides whether the host's CPU temperatures may drive a remote server's fans. A scalar here
# let "docker run -e IS_THE_CONTAINER_ON_THE_CONTROLLED_SERVER=true" reach a proven verdict with nothing
# read (issue #469). Not readonly, that being the whole point
SAME_MACHINE_VERDICT=()

# Where the monitoring loop records that it completed a cycle, and how stale that record may get before
# the healthcheck calls the container unhealthy.
#
# Declared here rather than in constants.sh for the same reason as the array above : healthcheck.sh
# sources this file alone, and it is the one that reads them.
#
# Not under /app : that is WORKDIR and holds every script, so a bind mount there would shadow the
# program itself. /run exists in the base image and is writable, and a container that cannot write it
# leaves the file absent -- which is_the_monitoring_loop_still_reporting() reads as healthy, so a
# filesystem this cannot use costs the supervision it would have added and nothing else.
HEARTBEAT_FILE="/run/dell_idrac_fan_controller.heartbeat"

# Three cycles rather than one, so that a slow iDRAC does not restart a container that is working, and
# never fewer than a minute, so that a very short CHECK_INTERVAL cannot make the deadline tighter than
# a single cycle's own IPMI round trips take. Docker's own "--retries=3" sits on top of both : three
# consecutive failures are needed before the container is called unhealthy at all
readonly HEARTBEAT_STALENESS_FACTOR=3
readonly MINIMUM_HEARTBEAT_STALENESS_IN_SECONDS=60

# Set the IDRAC_LOGIN_STRING variable based on connection type
# Usage : set_iDRAC_login_string $IDRAC_HOST $IDRAC_USERNAME $IDRAC_PASSWORD
# Returns : IDRAC_LOGIN_STRING
function set_iDRAC_login_string() {
  local IDRAC_HOST="$1"
  local IDRAC_USERNAME="$2"
  local IDRAC_PASSWORD="$3"

  IDRAC_LOGIN_STRING=""

  # Check if the iDRAC host is set to 'local' or not then set the IDRAC_LOGIN_STRING accordingly
  if [[ "$IDRAC_HOST" == "local" ]]; then
    # Check that the Docker host IPMI device (the iDRAC) has been exposed to the Docker container
    local IPMI_DEVICE_PATH
    local IS_IPMI_DEVICE_EXPOSED=false
    for IPMI_DEVICE_PATH in "${IPMI_DEVICE_PATHS[@]}"; do
      if [ -e "$IPMI_DEVICE_PATH" ]; then
        IS_IPMI_DEVICE_EXPOSED=true
        break
      fi
    done

    if ! $IS_IPMI_DEVICE_EXPOSED; then
      # A device path holds no space, so joining on the separator is enough to enumerate them the way
      # the error always has : "/dev/ipmi0 or /dev/ipmi/0 or /dev/ipmidev/0"
      local -r IPMI_DEVICE_PATHS_ENUMERATION="${IPMI_DEVICE_PATHS[*]}"
      # IDRAC_HOST is what is named, it being the parameter that makes the device mandatory : the
      # device itself is not a parameter the user can be told to correct, only to add
      print_configuration_error_and_exit "IDRAC_HOST" "$IDRAC_HOST" \
        "local mode needs the host's IPMI device inside the container. Could not open device at ${IPMI_DEVICE_PATHS_ENUMERATION// / or }, none of them being visible from here" \
        "Add \"--device=${IPMI_DEVICE_PATHS[0]}\" to your \"docker run\" command, or a \"devices:\" section to
your docker-compose.yml, then start the container again. Alternatively, set IDRAC_HOST to
your iDRAC's address to use network mode instead."
    fi
    IDRAC_LOGIN_STRING='open'
  else
    echo "iDRAC/IPMI username: $IDRAC_USERNAME"
    #echo "iDRAC/IPMI password: $IDRAC_PASSWORD"
    # Pass the password via the IPMI_PASSWORD environment variable (-E) instead of the command line (-P)
    # so it never appears in the container's process list (e.g. `ps aux`, /proc/<pid>/cmdline) or logs
    export IPMI_PASSWORD="$IDRAC_PASSWORD"
    IDRAC_LOGIN_STRING="lanplus -H $IDRAC_HOST -U $IDRAC_USERNAME -E"
  fi
}

# Retrieve the "high" temperature the CPU manufacturer itself defines, as reported by the lm-sensors
# utility ("Package id 0:  +45.0°C  (high = +62.0°C, crit = +72.0°C)")
# Usage : retrieve_CPU_high_temperature_from_lm_sensors
# Returns : the lowest "high" temperature in degrees Celsius (integer), or an empty string if lm-sensors
#           is unavailable or exposes no such value
#
# /!\ lm-sensors reads the CPUs of the machine this script runs on, so this is only meaningful in local
# mode, where that machine is the very server whose fans are being controlled /!\
#
# Only Intel's "coretemp" chips are read. The other chips lm-sensors exposes (chipset, NVMe drives...)
# publish their own unrelated "high" values, which would silently become the CPU threshold, and AMD's
# drivers publish nothing usable : k10temp hides both "high" and "crit" on every Zen part (so on every
# EPYC PowerEdge), its "high" on older parts is a hardcoded 70°C driver constant on the non-physical
# Tctl scale rather than a manufacturer value, and k8temp exposes no limit at all. An AMD server
# therefore falls back to FALLBACK_CPU_TEMPERATURE_THRESHOLD, which the startup log states explicitly,
# instead of silently adopting a number that means nothing
function retrieve_CPU_high_temperature_from_lm_sensors() {
  if ! command -v sensors > /dev/null 2>&1; then
    return
  fi

  # "sensors -u" prints raw sub-feature values ("temp1_max: 62.000") instead of the decorated, localized
  # human-readable format ("high = +62.0°C"), which keeps the parsing independent from locale and layout
  local -r HIGH_TEMPERATURE=$(sensors -u 2>/dev/null | awk '
    # Chip names are the only unindented lines that are neither "Adapter: ..." nor a feature label such as
    # "Package id 0:", which always ends with a colon
    /^[^[:space:]]/ {
      if ($0 !~ /^Adapter:/ && $0 !~ /:[[:space:]]*$/) {
        chip = $0
        is_CPU_chip = (chip ~ /^coretemp-/)
      }
      next
    }
    !is_CPU_chip { next }
    # "high" is the "_max" sub-feature and "crit" the "_crit" one. Both are collected per sensor, so that
    # they can be compared below ("_crit_alarm" and "_crit_hyst" do not match, the colon must follow)
    $1 ~ /^temp[0-9]+_(max|crit):$/ && $2 ~ /^[0-9]+(\.[0-9]+)?$/ {
      split($1, subfeature, "_")
      sub(/:$/, "", subfeature[2])
      if (subfeature[2] == "max") {
        high[chip, subfeature[1]] = $2 + 0
      } else {
        critical[chip, subfeature[1]] = $2 + 0
      }
    }
    END {
      for (sensor in high) {
        # "high" must sit strictly below "crit". coretemp derives "high" by subtracting an offset from
        # TjMax that Intel documents as reserved : when a CPU leaves it at zero, "high" comes back equal
        # to "crit", i.e. to the temperature at which the CPU already throttles itself. Adopting that as
        # the threshold would keep the fans low until the hardware has acted, so such a sensor is skipped
        # and the caller falls back instead
        if ((sensor in critical) && high[sensor] >= critical[sensor]) continue
        # Keep the lowest, so the most constrained CPU of a multi-socket server is the one being protected
        if (lowest == "" || high[sensor] < lowest) lowest = high[sensor]
      }
      # Truncate rather than round, so the threshold is never set above what the CPU manufacturer defined
      if (lowest != "") printf "%d", lowest
    }')

  # Ignore implausible readings (unsupported or misreporting sensor) instead of letting them become the
  # threshold that protects the hardware
  if [[ "$HIGH_TEMPERATURE" =~ ^[0-9]+$ ]] \
    && [ "$HIGH_TEMPERATURE" -ge "$MINIMUM_PLAUSIBLE_CPU_TEMPERATURE_THRESHOLD" ] \
    && [ "$HIGH_TEMPERATURE" -le "$MAXIMUM_PLAUSIBLE_CPU_TEMPERATURE_THRESHOLD" ]; then
    echo "$HIGH_TEMPERATURE"
  fi
}

# Where the CPU temperatures the controller supervises are actually being read from : "ipmi" (the
# iDRAC's sensor records) or "lm-sensors" (the host's own hwmon chips). It is not the CPU_TEMPERATURE_SOURCE
# parameter, which is what the user asked for : on "auto" this starts at "ipmi" and only ever becomes
# "lm-sensors" once the iDRAC has proven it reports no CPU temperature at all
CPU_TEMPERATURE_SOURCE_IN_USE="ipmi"

# Normalize a CPU_TEMPERATURE_SOURCE value into one of "auto", "ipmi" or "lm-sensors"
# Usage : normalize_CPU_temperature_source "$CPU_TEMPERATURE_SOURCE"
# Returns : the normalized value, or the input itself when it is none of them, so that the caller can
#           report what the user actually wrote
#
# The same shapes CPU_TEMPERATURE_THRESHOLD has to tolerate reach this parameter : Docker's --env-file
# parser keeps the trailing space of a "CPU_TEMPERATURE_SOURCE=ipmi " line, and copying the documented
# placeholder can carry quotes along. The separator inside "lm-sensors" is accepted in its three
# plausible spellings, none of which can be confused with another value
function normalize_CPU_temperature_source() {
  local VALUE="$1"

  VALUE="${VALUE//[[:space:]]/}"
  VALUE="${VALUE#[\"\']}"
  VALUE="${VALUE%[\"\']}"
  VALUE="${VALUE,,}"
  VALUE="${VALUE:-auto}"

  case "$VALUE" in
    lm_sensors | lmsensors) VALUE="lm-sensors" ;;
  esac

  printf '%s' "$VALUE"
}

# Read the CPUs' current temperatures from the lm-sensors utility
# Usage : retrieve_CPU_temperatures_from_lm_sensors
# Returns : one "<socket> <chip> <temperature>" line per populated socket, sorted by socket number,
#           or nothing at all when lm-sensors is unavailable or exposes no CPU temperature
#
# /!\ lm-sensors reads the CPUs of the machine this script runs on, so this is only meaningful in local
# mode, where that machine is the very server whose fans are being controlled /!\
#
# Only Intel's "coretemp" chips are read, for the same reason threshold detection only reads them : the
# other chips lm-sensors exposes (chipset, NVMe drives...) are not CPUs, and AMD's k10temp publishes
# "Tctl", a control value on a scale that is not the physical temperature the iDRAC reports on the very
# same server. An AMD server therefore keeps reading its CPUs through IPMI, which is where they are
# right, instead of silently being supervised against a number that means something else
#
# Only the package sub-feature is read. The per-core ones ("Core 0", "Core 1"...) describe parts of the
# same die and would each get a column of their own, turning a two-socket server into a twenty-CPU table
function retrieve_CPU_temperatures_from_lm_sensors() {
  if ! command -v sensors > /dev/null 2>&1; then
    return
  fi

  # "sensors -u" prints raw sub-feature values ("temp1_input: 45.000") instead of the decorated,
  # localized human-readable format ("Package id 0:  +45.0°C"), which keeps the parsing independent
  # from locale and layout
  sensors -u 2>/dev/null | awk '
    # Chip names, feature labels and sub-features are told apart by their indentation : a chip name and
    # a feature label are both unindented, but a feature label always ends with a colon ("Package id 0:")
    # and a chip name never does. "Adapter:" is neither
    /^[^[:space:]]/ {
      if ($0 ~ /^Adapter:/) next
      if ($0 ~ /:[[:space:]]*$/) next
      CHIP = $0
      IS_CPU_CHIP = (CHIP ~ /^coretemp-/)
      if (IS_CPU_CHIP) {
        # The socket is read from the chip name -- coretemp registers one platform device per physical
        # package, "coretemp-isa-0000" being package 0 -- rather than from the "Package id N" feature
        # label the readings used to be located by. A chip that exposes no package has no such label at
        # all, so numbering the sockets from it would have left the fallback below with nothing to
        # number by, and two schemes that can disagree instead of the one used everywhere
        SOCKET_NAME = CHIP
        sub(/^.*-/, "", SOCKET_NAME)
        if (SOCKET_NAME ~ /^[0-9]+$/) {
          SOCKET = SOCKET_NAME + 0
        } else {
          # A chip named in a shape this does not recognize still gets a column rather than being
          # dropped : an unmonitored CPU is the one outcome worse than an oddly numbered one. The first
          # free number is taken rather than a counter of its own, which started at an unset variable --
          # i.e. at 0 -- and so collided with a normally named coretemp-isa-0000, overwriting its name
          # and losing its reading to the first-wins guard below.
          # /!\ libsensors formats that address with %04x, so a machine with sixteen or more packages
          # would name one "coretemp-isa-000a" and reach this branch rather than the numeric one above
          for (FREE_SOCKET = 0; FREE_SOCKET in CHIP_OF; FREE_SOCKET++);
          SOCKET = FREE_SOCKET
        }
        CHIP_OF[SOCKET] = CHIP
      }
      next
    }
    !IS_CPU_CHIP { next }

    # The sub-feature number is what identifies the package, not the label above it. coretemp puts the
    # package on temp1 and the cores on temp2 upwards ("core N" becoming temp(N+2)), and the label is
    # the one part a user can rewrite : /etc/sensors.d can rename any feature, and unraid ships a
    # configuration that renames a coretemp feature to "CPU Temp" (issue #378). Matching the label
    # therefore lost the reading on a machine that had it, which the sub-feature number cannot.
    # /!\ This is the driver -- consistent across every dump this repository has seen, including a
    # package-less chip whose cores still start at temp2, leaving temp1 empty rather than reusing it --
    # rather than the documented hwmon interface, which is the label. If a kernel ever renumbers them,
    # a core would be read where a package is expected
    $1 ~ /^temp[0-9]+_input:$/ && $2 ~ /^-?[0-9]+(\.[0-9]+)?$/ {
      SUBFEATURE = $1
      sub(/^temp/, "", SUBFEATURE)
      sub(/_input:$/, "", SUBFEATURE)

      if (SUBFEATURE + 0 == 1) {
        if (!(SOCKET in PACKAGE)) PACKAGE[SOCKET] = $2 + 0
        next
      }

      # The hottest core, not their average : the threshold they are compared against is itself a
      # per-core value ("temp<N>_max", what the CPU manufacturer set for one core), and the package
      # sensor this stands in for tracks the hottest point of the die rather than a mean. An average
      # would read far below both on a partly loaded CPU -- one core at 70°C among five idle ones
      # averages to about 37°C -- and keep the fans low while a core approached throttling
      if (!(SOCKET in HOTTEST_CORE) || $2 + 0 > HOTTEST_CORE[SOCKET]) HOTTEST_CORE[SOCKET] = $2 + 0
    }
    END {
      for (SOCKET in CHIP_OF) {
        if (SOCKET in PACKAGE) {
          KIND = "package"
          READING = PACKAGE[SOCKET]
        } else if (SOCKET in HOTTEST_CORE) {
          KIND = "hottest-core"
          READING = HOTTEST_CORE[SOCKET]
        } else {
          continue
        }
        # Rounded rather than truncated : this is a reading, not the threshold it is compared against,
        # and reporting a 45.8°C CPU as 45°C would under-report it by nearly a degree on every cycle.
        # iDRAC hands out whole degrees too, so this keeps both sources on the same scale
        printf "%d %s %s %d\n", SOCKET, CHIP_OF[SOCKET], KIND, (READING >= 0 ? READING + 0.5 : READING - 0.5)
      }
    }' | sort -n -k1,1
}

# Returns 0 (true) if lm-sensors exposes at least one CPU temperature on this machine
# Usage : is_lm_sensors_reporting_CPU_temperatures
function is_lm_sensors_reporting_CPU_temperatures() {
  [ -n "$(retrieve_CPU_temperatures_from_lm_sensors)" ]
}

# Render the CPU temperatures lm-sensors reports as the "ipmitool sdr type temperature" lines the rest
# of the controller already parses
# Usage : build_CPU_temperature_sdr_lines_from_lm_sensors
#
# Everything downstream -- detecting the CPUs, reading them by entity, following the ones that appear or
# go silent, building the table -- is written against that one shape. Rendering the readings into it,
# rather than teaching each of those steps about a second source, is what keeps a single code path
# supervising the temperatures whichever source they came from.
#
# Sockets are numbered after the coretemp chip that carries them -- see retrieve_CPU_temperatures_from_lm_sensors()
# above, which reads the number from the chip name -- so socket 0 becomes processor entity 3.1, exactly
# as the iDRAC would report it. A depopulated socket therefore
# leaves a gap, which is a shape the detection already handles (entity instances are not required to be
# contiguous). The chip name is carried in the sensor name column so that the startup log can name the
# chip each CPU column is read from, and the sensor ID column holds "--" : there is no IPMI sensor here
# and inventing a plausible hexadecimal ID would be the one thing that could mislead
function build_CPU_temperature_sdr_lines_from_lm_sensors() {
  local SOCKET CHIP KIND TEMPERATURE SOURCE
  while read -r SOCKET CHIP KIND TEMPERATURE; do
    [ -n "$CHIP" ] || continue
    # A column filled from a CPU's cores is indistinguishable from one filled from its package, and the
    # two are not the same measurement : the package sensor tracks the hottest point of the die, the
    # hottest core is the closest stand-in for it, and it runs slightly warmer. So the chip name carries
    # which one it is, and format_detected_CPU_temperature_sensors() -- which already names the source
    # of every CPU column at startup and on every set change -- says it without needing a line of its own.
    #
    # /!\ It travels in the data rather than in a variable for a reason worth keeping: every production
    # caller reaches this function through "$(retrieve_temperature_data)", so a global set here would be
    # assigned in a subshell and lost. The data is what crosses that boundary
    SOURCE="$CHIP"
    if [ "$KIND" == "hottest-core" ]; then
      SOURCE="$CHIP (hottest core)"
    fi
    printf '%-16s | %s | %-3s | %4s | %s degrees C\n' "$SOURCE" "--" "ok" "3.$((SOCKET + 1))" "$TEMPERATURE"
  done < <(retrieve_CPU_temperatures_from_lm_sensors)
}

# Replace the processor entities of an ipmitool sdr output with the ones lm-sensors reports
# Usage : merge_lm_sensors_CPU_temperatures_into_temperature_data "$SDR_DATA"
#
# Only the CPU rows are replaced : whatever else the iDRAC does report -- most notably the inlet and
# exhaust temperatures, which lm-sensors has no equivalent for -- is kept exactly as it came. The
# fallback therefore fills the one hole the iDRAC leaves instead of blinding the controller to
# everything else it can still read.
#
# The iDRAC's own processor rows are dropped rather than kept alongside : the lm-sensors rows are
# appended after them, and retrieve_temperature_by_entity_id() stops at the first match, so any
# processor row the iDRAC still carries would shadow the reading meant to replace it. That is not a
# hypothetical : the fallback only engages once no processor entity was *readable*, which a socket the
# iDRAC reports for another CPU, or one that becomes readable again later, does not preclude.
#
# A socket the iDRAC lists as "Disabled" is not the case at issue, contrary to what one might expect :
# it carries no "degrees", so retrieve_sdr_temperature_data()'s own filter has already removed it long
# before this function sees the data. Dropping the whole entity rather than only the rows holding a
# reading is what makes the replacement hold whichever of the two it was
function merge_lm_sensors_CPU_temperatures_into_temperature_data() {
  local -r SDR_DATA="$1"

  if [ -n "$SDR_DATA" ]; then
    printf '%s\n' "$SDR_DATA" | awk -F'|' '
      { ENTITY_ID = $4; gsub(/^[[:space:]]+|[[:space:]]+$/, "", ENTITY_ID) }
      ENTITY_ID !~ /^3\.[0-9]+$/'
  fi

  build_CPU_temperature_sdr_lines_from_lm_sensors
}

# Decide where the CPU temperatures will be read from, and refuse to start on a request that cannot be
# honoured
# Usage : resolve_CPU_temperature_source "$CPU_TEMPERATURE_SOURCE" "$NETWORK_MODE"
# Sets : CPU_TEMPERATURE_SOURCE (normalized), CPU_TEMPERATURE_SOURCE_IN_USE and
#        CPU_TEMPERATURE_SOURCE_DESCRIPTION, the startup log line's provenance clause
#
# The iDRAC stays the source in every case where it can be one : it is the only one that describes the
# controlled server whatever the mode, it is the source every existing installation is running on, and
# it is the one the fan control commands go to anyway. lm-sensors is the answer to a single, narrow
# situation -- an iDRAC that drives the fans but reports no CPU temperature at all -- so it is engaged
# either by the user saying so, or by the iDRAC proving over several consecutive checks that it is in
# exactly that situation. It is never engaged just because one query came back empty.
#
# This function must be called as a statement, never through a command substitution : the exit inside
# print_error_and_exit would otherwise only leave the subshell and the container would keep running
function resolve_CPU_temperature_source() {
  local -r REQUESTED_SOURCE="$1"
  local -r IS_NETWORK_MODE="$2"

  CPU_TEMPERATURE_SOURCE=$(normalize_CPU_temperature_source "$REQUESTED_SOURCE")
  CPU_TEMPERATURE_SOURCE_IN_USE="ipmi"
  CPU_TEMPERATURE_SOURCE_DESCRIPTION=""

  case "$CPU_TEMPERATURE_SOURCE" in
    auto)
      if [ "$IS_NETWORK_MODE" == "true" ]; then
        # Said as a condition rather than as a refusal : whether the fallback is available cannot be
        # known here, the iDRAC not having been contacted yet at this point in the startup, and it now
        # depends on whether this container turns out to be running on the server IDRAC_HOST names
        CPU_TEMPERATURE_SOURCE_DESCRIPTION="iDRAC (IPMI), falling back to lm-sensors only if it reports no CPU temperature AND this container proves to be running on the server itself"
      else
        CPU_TEMPERATURE_SOURCE_DESCRIPTION="iDRAC (IPMI), falling back to lm-sensors if it turns out to report no CPU temperature at all"
      fi
      ;;
    ipmi)
      CPU_TEMPERATURE_SOURCE_DESCRIPTION="iDRAC (IPMI), as requested"
      ;;
    lm-sensors)
      # Refused rather than quietly downgraded to IPMI : the user asked for a specific source, and a
      # container that silently supervises the wrong CPUs is the failure this whole parameter exists
      # to make impossible
      if [ "$IS_NETWORK_MODE" == "true" ]; then
        print_configuration_error_and_exit "CPU_TEMPERATURE_SOURCE" "$REQUESTED_SOURCE" "a source that can describe the controlled server. lm-sensors reads the CPUs of the machine this container runs on, and asking for it outright in network mode says those readings describe the controlled server without anything having checked that they do. Leave CPU_TEMPERATURE_SOURCE to its default \"auto\" instead : it reads the iDRAC, and falls back on lm-sensors only if the iDRAC reports no CPU temperature at all and this container is found to be running on the very server IDRAC_HOST names, which is checked rather than assumed. Setting IDRAC_HOST to \"local\" also works where the container runs on that server"
      fi

      # Checked now rather than discovered in the monitoring loop : with no reading at all, every cycle
      # would hand the fans back to Dell's profile forever, which looks exactly like a container doing
      # its job and is the hardest possible way to find out that a kernel module is missing
      if ! is_lm_sensors_reporting_CPU_temperatures; then
        print_configuration_error_and_exit "CPU_TEMPERATURE_SOURCE" "$REQUESTED_SOURCE" "a source that actually reports something : no CPU temperature could be read from lm-sensors. Check that your Docker host exposes them through /sys (the \"coretemp\" kernel module) and that \"sensors\" reports a \"coretemp-\" chip with at least one temperature under it. Note that only Intel CPUs are supported here: AMD's \"k10temp\" driver reports \"Tctl\", which is not the physical temperature the iDRAC reports"
      fi

      CPU_TEMPERATURE_SOURCE_IN_USE="lm-sensors"
      CPU_TEMPERATURE_SOURCE_DESCRIPTION="lm-sensors, as requested (the iDRAC is still the one driving the fans)"
      ;;
    *)
      # Left in place, an unrecognized value would silently mean "auto" : the user would believe one
      # source is being read while another one is
      print_configuration_error_and_exit "CPU_TEMPERATURE_SOURCE" "$REQUESTED_SOURCE" "exactly \"auto\", \"ipmi\" or \"lm-sensors\""
      ;;
  esac
}

# The comparable form of a serial number, whatever the firmware that printed it padded it with
# Usage : canonicalise_serial_number "$RAW_SERIAL_NUMBER"
# Returns : 0 having printed the canonical form, which is empty when nothing identifying was left
#
# The two sides of the same-machine check come from a kernel file and from a fixed-width FRU field, and
# neither is a clean string. Whitespace removed and case folded is what the two readers each did inline ;
# what neither did is the reason this now exists in one place. The R510 of issue #378 reports
# "..CN1374XXXXXXXX." for the very board its iDRAC calls "CN1374XXXXXXXX" -- same board, same serial
# number, three padding characters, and a comparison that refused. On the only real machine this feature
# has ever run on, and the one it was built for (issue #479).
#
# Only the ENDS are trimmed. A separator inside a serial number is part of it, and two identifiers that
# differ in the middle have to go on differing.
#
# Trimming before the usability rules rather than after is what makes this safe as well as correct.
# "0000000" is one character repeated and is refused ; "..0000000." is not, so the shape rule walked
# straight past it, and two unrelated Dell boxes padding an unfilled field the same way compared EQUAL --
# which is the whole failure issue #465 exists to prevent. Trimmed first it is "0000000", which that rule
# does catch
function canonicalise_serial_number() {
  local SERIAL_NUMBER="${1//[[:space:]]/}"
  SERIAL_NUMBER="${SERIAL_NUMBER^^}"

  # The leading run of non-alphanumerics, then the trailing one. "${VAR%%[[:alnum:]]*}" is everything
  # before the first alphanumeric, which is exactly the prefix to remove ; "${VAR##*[[:alnum:]]}" is
  # everything after the last. A value carrying no alphanumeric at all leaves nothing, and
  # is_this_serial_number_usable refuses it on emptiness rather than on shape
  SERIAL_NUMBER="${SERIAL_NUMBER#"${SERIAL_NUMBER%%[[:alnum:]]*}"}"
  SERIAL_NUMBER="${SERIAL_NUMBER%"${SERIAL_NUMBER##*[[:alnum:]]}"}"

  printf '%s' "$SERIAL_NUMBER"
}

# Whether a serial number is an identifier at all, as opposed to a field nobody filled in
# Usage : is_this_serial_number_usable "$SERIAL_NUMBER"
# Returns : 0 if it can be compared, 1 if it must be treated as unreadable
#
# The whole safety of the same-machine check rests here rather than on the comparison itself. Two
# unrelated machines whose DMI both reads "To Be Filled By O.E.M." compare EQUAL, and an equal comparison
# is what allows the host's CPU temperatures to answer for a server reached over the network. So a value
# that is not an identifier has to be rejected before it is ever compared, not after (issue #465)
function is_this_serial_number_usable() {
  # Canonicalised here as well as by the two readers. Everything below describes the identifier rather
  # than the padding a firmware wrapped it in, so a caller reaching this function directly has to get the
  # verdict the readers would get -- and the length rule in particular has to measure the identifier,
  # not three characters of padding around a two-character stub (issue #479)
  local SERIAL_NUMBER
  SERIAL_NUMBER=$(canonicalise_serial_number "$1")

  [ -n "$SERIAL_NUMBER" ] || return 1
  [ "${#SERIAL_NUMBER}" -ge "$MINIMUM_USABLE_SERIAL_NUMBER_LENGTH" ] || return 1

  # Each entry goes through the canonicaliser too, so that the list stays written the way a human reads
  # these fields while being compared the way the machine reads them. Both sides or neither : trimming
  # only the value is what made "To Be Filled By O.E.M." stop matching "tobefilledbyo.e.m." the moment
  # its trailing full stop was taken off one side of the comparison alone
  local PLACEHOLDER CANONICAL_PLACEHOLDER
  for PLACEHOLDER in "${UNUSABLE_SERIAL_NUMBERS[@]}"; do
    CANONICAL_PLACEHOLDER=$(canonicalise_serial_number "$PLACEHOLDER")
    [ "$SERIAL_NUMBER" == "$CANONICAL_PLACEHOLDER" ] && return 1
  done

  # A curated list can only ever chase values someone has already seen, and its own near neighbours walk
  # straight through it : ten zeros against the eight listed, eight X against the seven, a row of dots
  # against nothing at all. Each one is two unrelated machines being called the same server. These two
  # shape rules catch the family rather than the instance (issue #469).
  #
  # One character repeated is not an identifier
  local FIRST_CHARACTER="${SERIAL_NUMBER:0:1}"
  local REPEATED
  printf -v REPEATED '%*s' "${#SERIAL_NUMBER}" ''
  REPEATED="${REPEATED// /$FIRST_CHARACTER}"
  [ "$SERIAL_NUMBER" == "$REPEATED" ] && return 1

  # Nor is anything carrying no letter and no digit. Nothing reaches this that could fail it -- the
  # canonicaliser leaves an alphanumeric at each end or leaves nothing at all -- so it stands as the
  # statement of the rule rather than as the only thing enforcing it
  [[ "$SERIAL_NUMBER" == *[[:alnum:]]* ]] || return 1

  return 0
}

# The serial number the machine running this container reports about itself
# Usage : retrieve_host_serial_number
# Returns : 0 having printed it, 1 having printed nothing
#
# Prints nothing on every way this can fail, and they are all ordinary : /sys not mounted into the
# container, product_serial readable by root alone on most distributions, a DMI table with the field
# left empty. Each of them means "not proven", which the caller turns into today's refusal
function retrieve_host_serial_number() {
  local -r DMI_PATH="$1"

  [ -r "$DMI_PATH" ] || return 1

  local RAW_SERIAL_NUMBER
  RAW_SERIAL_NUMBER=$(cat "$DMI_PATH" 2>/dev/null)

  # Whitespace, case and end padding all handled in the one place the other side goes through too : the
  # two normalisations diverging is what would put a serial number on one side of the comparison in a
  # shape the other can never take
  local SERIAL_NUMBER
  SERIAL_NUMBER=$(canonicalise_serial_number "$RAW_SERIAL_NUMBER")

  is_this_serial_number_usable "$SERIAL_NUMBER" || return 1

  printf '%s' "$SERIAL_NUMBER"
}

# The serial number the controlled server's iDRAC reports over IPMI
# Usage : retrieve_controlled_server_serial_number
# Returns : 0 having printed it, 1 having printed nothing
#
# Read from the FRU section get_Dell_server_model() already retrieved, so this costs no extra round trip
# -- and so that it describes the same device the model came from, the builtin FRU device rather than a
# power supply that fills these very same fields with its own
function retrieve_controlled_server_serial_number() {
  [ -n "${FRU_SERVER_SECTION:-}" ] || return 1

  local -r FRU_FIELD="$1"

  local RAW_SERIAL_NUMBER
  RAW_SERIAL_NUMBER=$(printf '%s\n' "$FRU_SERVER_SECTION" | grep "$FRU_FIELD" | awk -F ':' '{print $2; exit}')

  # Through the same canonicaliser as the host side, for the same reason
  local SERIAL_NUMBER
  SERIAL_NUMBER=$(canonicalise_serial_number "$RAW_SERIAL_NUMBER")

  is_this_serial_number_usable "$SERIAL_NUMBER" || return 1

  printf '%s' "$SERIAL_NUMBER"
}

# Whether this container is PROVABLY running on the very server whose iDRAC it is addressing
# Usage : is_this_container_running_on_the_controlled_server
# Returns : 0 only when both serial numbers were read, are identifiers, and are equal. 1 otherwise
#
# Network mode does not mean "another machine" -- it means "an iDRAC reached over the network", and
# issue #378's reporter pointed his at the very box the container was running on. But the container had
# no way to tell, so it assumed the worst, which is the right assumption to make blind : lm-sensors reads
# the machine the container runs on, and reading the wrong machine's CPUs to drive a server's fans leaves
# that server heating up while the fans sit low. This function is what replaces the assumption with an
# answer.
#
# ANYTHING other than a positive match is "not proven", and "not proven" keeps the old refusal exactly as
# it was -- not a warning, not a guess, not a degraded mode. There are five ways to reach it and all five
# are ordinary, so this must never be read as "the machines differ" : it says only that they were not
# shown to be the same.
#
# Both sides are canonicalised as they are read -- all whitespace removed, folded to upper case -- because
# one comes from a kernel file and the other from a fixed-length FRU field a BMC pads. Folding cannot
# invent a match between two real service tags ; not folding can only lose a true one, and losing one
# costs nothing but the refusal that was there before.
#
# Settled once. Neither serial number changes while the container runs, and the answer is read on a path
# that would otherwise re-derive it on every check
function is_this_container_running_on_the_controlled_server() {
  # Held in an ARRAY, for the same reason and by the same mechanism as HOST_DMI_SERIAL_PATHS above : bash
  # cannot export one, so "docker run -e ..." cannot reach it.
  #
  # As a plain scalar this memo was a way to reach a "proven" verdict without either serial number being
  # read at all -- the whole check turned off from the command line, three lines below the comment
  # explaining why the paths themselves could not be. Reproduced, and the reason issue #469 exists
  if [ ${#SAME_MACHINE_VERDICT[@]} -gt 0 ]; then
    "${SAME_MACHINE_VERDICT[0]}"
    return
  fi

  SAME_MACHINE_VERDICT=(false)
  # The reason no pair answered, refined by the loop below as soon as one of them gets further. This is
  # what stands when not one host-side file could be read, which is the commonest outcome by far
  SAME_MACHINE_VERDICT_REASON="the machine running this container does not report a usable serial number of its own (${HOST_DMI_SERIAL_PATHS[0]} is typically readable by root alone, and is absent altogether when /sys is not mounted into the container)"

  # Each pair on its own, never crossed. A pair where either side is missing or unusable is skipped
  # rather than compared against the other pair's value : that crossing is what made this refuse the one
  # real machine it has ever run on (issue #469)
  local INDEX HOST_SERIAL_NUMBER CONTROLLED_SERVER_SERIAL_NUMBER
  for INDEX in "${!HOST_DMI_SERIAL_PATHS[@]}"; do
    HOST_SERIAL_NUMBER=$(retrieve_host_serial_number "${HOST_DMI_SERIAL_PATHS[INDEX]}")
    [ -n "$HOST_SERIAL_NUMBER" ] || continue

    CONTROLLED_SERVER_SERIAL_NUMBER=$(retrieve_controlled_server_serial_number "${CONTROLLED_SERVER_SERIAL_FRU_FIELDS[INDEX]}")
    if [ -z "$CONTROLLED_SERVER_SERIAL_NUMBER" ]; then
      # The host answered and the iDRAC did not, which is a different thing from neither answering and
      # is what the R510 of issue #378 does : it reports no "Product Serial" in its FRU at all. Saying
      # "neither reports one" there would send its owner looking at the wrong side
      SAME_MACHINE_VERDICT_REASON="the machine running this container reports ${CONTROLLED_SERVER_SERIAL_FRU_FIELDS[INDEX]} $HOST_SERIAL_NUMBER, but this iDRAC reports no ${CONTROLLED_SERVER_SERIAL_FRU_FIELDS[INDEX]} for the server it manages"
      continue
    fi

    if [ "$HOST_SERIAL_NUMBER" == "$CONTROLLED_SERVER_SERIAL_NUMBER" ]; then
      SAME_MACHINE_VERDICT=(true)
      SAME_MACHINE_VERDICT_REASON="both report ${CONTROLLED_SERVER_SERIAL_FRU_FIELDS[INDEX]} $HOST_SERIAL_NUMBER"
      return 0
    fi

    # Read on both sides and different. That is an answer rather than a gap, so it is what the refusal
    # names -- but a later pair may still match, so the search carries on
    SAME_MACHINE_VERDICT_REASON="the machine running this container reports ${CONTROLLED_SERVER_SERIAL_FRU_FIELDS[INDEX]} $HOST_SERIAL_NUMBER while this iDRAC reports $CONTROLLED_SERVER_SERIAL_NUMBER for the server it manages"
  done

  return 1
}

# Switch the controller over to reading its CPUs from lm-sensors, if that is allowed and possible
# Usage : engage_lm_sensors_CPU_temperature_fallback
# Returns : 0 (true) if the source was switched, 1 if it was not and the caller must give up on the
#           iDRAC's own verdict
#
# Called on the single check that found the iDRAC answering and reporting no readable CPU temperature
# sensor. One such check is enough to conclude, and that is not this function's claim to make : it is
# the reason the caller exits rather than retries, an iDRAC exposing no processor entity doing so on
# every check rather than on that one. Waiting for several agreeing checks would therefore only delay
# a container that is about to stop
function engage_lm_sensors_CPU_temperature_fallback() {
  # Only the automatic mode ever switches on its own : "ipmi" is the user asking for no surprise, and
  # "lm-sensors" has already been resolved at startup
  if [ "$CPU_TEMPERATURE_SOURCE" != "auto" ] || [ "$CPU_TEMPERATURE_SOURCE_IN_USE" != "ipmi" ]; then
    return 1
  fi

  # In network mode lm-sensors describes the machine running the container, which is not the controlled
  # server -- unless it provably is. Issue #378's reporter pointed IDRAC_HOST at the very box the
  # container was running on, and the blanket refusal cost him the only CPU reading his iDRAC 6 leaves
  # him. Anything short of a proven match keeps that refusal exactly as it was (issue #465)
  if [ "$NETWORK_MODE" == "true" ] && ! is_this_container_running_on_the_controlled_server; then
    return 1
  fi

  # Nothing to switch to : the caller reports the iDRAC's verdict, which is what it did before this
  # fallback existed
  if ! is_lm_sensors_reporting_CPU_temperatures; then
    return 1
  fi

  CPU_TEMPERATURE_SOURCE_IN_USE="lm-sensors"
  local TIMESTAMP
  set_log_timestamp TIMESTAMP

  # In network mode the switch rests on a proof rather than on the mode, so the proof is named. A reader
  # has to be able to check that the container matched the right two machines -- "it decided they were
  # the same" is not something to take on trust when what follows is which CPUs drive the fans
  local PROVENANCE=""
  if [ "$NETWORK_MODE" == "true" ]; then
    PROVENANCE=" This container is running on that very server, so its own chips describe the right CPUs : ${SAME_MACHINE_VERDICT_REASON}."
  fi

  printf "%19s  The iDRAC reports no readable CPU temperature sensor, reading the CPUs from lm-sensors instead. Fan control keeps going through the iDRAC.%s\n" "$TIMESTAMP" "$PROVENANCE"
  return 0
}

# Extract the temperature reading carried by a single ipmitool sdr line
# Usage : extract_temperature_from_sdr_line "$SDR_LINE"
# Returns : the temperature in degrees Celsius, or an empty string if that line carries no reading
#
# An sdr line looks like "Temp             | 09h | ok  |  3.1 | 45 degrees C", the reading being its
# 5th pipe-delimited column. Isolating that column first keeps the other ones (most notably the
# sensor's hexadecimal ID) from contributing digits of their own.
#
# The value is matched on its "degrees" suffix rather than on a fixed two-digit width, so that its
# width stops mattering : "100 degrees C" used to be truncated to 10°C, and "9 degrees C" used to
# match nothing at all, which callers cannot tell apart from a missing sensor
#
# The sign is part of the match : "\d+" alone silently returned sub-zero readings as their absolute
# value, turning a -40°C CPU sensor (what a disconnected sensor reports on some iDRACs) into a 40°C
# one hot enough to trip the overheating branch, and making the sub-zero inlet temperatures this
# container is expected to react to indistinguishable from mild ones
function extract_temperature_from_sdr_line() {
  local -r SDR_LINE="$1"

  # The sign is written as a character class rather than as a bare "-?" so the pattern doesn't start
  # with a dash, which grep would otherwise try to parse as one of its own options
  echo "$SDR_LINE" | cut -d'|' -f5 | grep -Po '[-]?\d+(?=[[:space:]]*degrees)'
}

# Convert a temperature reading into a plain base 10 integer, usable in arithmetic and comparisons
# Usage : normalize_decimal_value "$VALUE"
# Returns : the value as a base 10 integer
#
# Readings reach us as text and carry two traps that have to be defused together. A leading zero makes
# bash read the value as octal, where "09" is not a valid number, which is what the "10#" prefix is
# for. But "10#" cannot itself accept a sign : "10#-5" is an "invalid integer constant" and aborts the
# arithmetic. The sign is therefore split off, the digits forced to base 10, and the sign re-applied
function normalize_decimal_value() {
  local VALUE="$1"
  local SIGN=1

  if [[ "$VALUE" == -* ]]; then
    SIGN=-1
    VALUE="${VALUE#-}"
  fi

  echo $((SIGN * 10#$VALUE))
}

# Extract a single temperature reading from ipmitool sdr output, located by its IPMI entity ID
# Usage : retrieve_temperature_by_entity_id "$SDR_DATA" $ENTITY_ID
# Returns : the temperature in degrees Celsius, or an empty string if that entity has no reading
#
# The entity ID is the 4th pipe-delimited column of an sdr line. Entity 3 is the processor, so 3.1 is
# CPU 1, 3.2 is CPU 2, and so on.
#
# Locating a CPU by its entity rather than by counting values makes the parsing independent from the
# sensors' hexadecimal IDs, from the order iDRAC returns them in, and therefore from the server
# generation. Counting used to require per-generation offsets because the digits were extracted from
# the whole line: a sensor whose hexadecimal ID happens to be two digits (e.g. "09h" on an R930, or
# every CPU sensor on some generations) contributed a second, bogus value per line, shifting
# everything (see https://github.com/tigerblue77/Dell_iDRAC_fan_controller_Docker/issues/91)
function retrieve_temperature_by_entity_id() {
  local -r SDR_DATA="$1"
  local -r ENTITY_ID="$2"

  # The entity ID is trimmed through a copy rather than in place, so that the line is printed
  # untouched : assigning to a field makes awk rebuild the whole record with OFS (a space) as its
  # separator, which would strip the pipe delimiters the extraction relies on
  local -r SDR_LINE=$(echo "$SDR_DATA" | awk -F'|' -v entity="$ENTITY_ID" '
    { entity_id = $4; gsub(/^[[:space:]]+|[[:space:]]+$/, "", entity_id) }
    entity_id == entity { print; exit }')

  extract_temperature_from_sdr_line "$SDR_LINE"
}

# Extract the name of the sensor a reading comes from, located by its IPMI entity ID
# Usage : retrieve_sensor_name_by_entity_id "$SDR_DATA" $ENTITY_ID
# Returns : the sensor's name, or an empty string if that entity is not in the data
#
# The name is the 1st pipe-delimited column. On a real iDRAC it is the uninformative "Temp" every CPU
# shares, which is why the entity is what identifies a CPU everywhere else. It becomes worth reading
# when the readings come from lm-sensors, where that column carries the hwmon chip each CPU was read
# from and is the only thing that can tell the user which one their column shows
function retrieve_sensor_name_by_entity_id() {
  local -r SDR_DATA="$1"
  local -r ENTITY_ID="$2"

  printf '%s\n' "$SDR_DATA" | awk -F'|' -v ENTITY="$ENTITY_ID" '
    {
      SENSOR_ENTITY_ID = $4
      SENSOR_NAME = $1
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", SENSOR_ENTITY_ID)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", SENSOR_NAME)
    }
    SENSOR_ENTITY_ID == ENTITY { print SENSOR_NAME; exit }'
}

# Extract a single temperature reading from ipmitool sdr output, located by its sensor name
# Usage : retrieve_temperature_by_sensor_name "$SDR_DATA" "$SENSOR_NAME"
# Returns : the temperature in degrees Celsius, or an empty string if no such sensor has a reading
#
# Inlet and exhaust are both reported as entity 7.1 on Dell servers, so their name is the only thing
# telling them apart and they cannot use retrieve_temperature_by_entity_id()
function retrieve_temperature_by_sensor_name() {
  local -r SDR_DATA="$1"
  local -r SENSOR_NAME="$2"

  # The name is matched at the start of the line, the sensor name being the first pipe-delimited column.
  # Matching it anywhere would let "PSU1 Inlet Temp" and "PSU2 Inlet Temp" -- which most servers with
  # redundant power supplies report -- answer for "Inlet Temp", and the last of them would win, so the
  # intake column showed a power supply's own intake instead of the chassis air intake (issue #231).
  # tail -1 is kept for the genuinely unexpected case of two sensors sharing the same leading name
  local -r SDR_LINE=$(echo "$SDR_DATA" | grep -E "^[[:space:]]*$SENSOR_NAME" | tail -1)

  extract_temperature_from_sdr_line "$SDR_LINE"
}

# Read the raw temperature sensors data from ipmitool
# Usage : retrieve_sdr_temperature_data
# Returns : the "sdr type temperature" lines holding an actual reading
#
# stderr is discarded here: this is a read-only diagnostic call (it never changes fan behavior) and some
# iDRAC/BMC firmwares print a harmless protocol warning on every call even though the reading succeeds
function retrieve_sdr_temperature_data() {
  ipmitool -I $IDRAC_LOGIN_STRING sdr type temperature 2>/dev/null | grep degrees
}

# Read the temperature sensors data the controller supervises, from whichever source is in use
# Usage : retrieve_temperature_data
# Returns : "sdr type temperature" shaped lines holding an actual reading
#
# This is the single place the two sources meet. Everything above and below it -- detection, per-entity
# reads, the table, the overheating check -- sees the same shape either way
function retrieve_temperature_data() {
  if [ "${CPU_TEMPERATURE_SOURCE_IN_USE:-ipmi}" == "lm-sensors" ]; then
    merge_lm_sensors_CPU_temperatures_into_temperature_data "$(retrieve_sdr_temperature_data)"
  else
    retrieve_sdr_temperature_data
  fi
}

# Detect the CPU temperature sensors the server exposes
# Usage : detect_CPU_temperature_sensors "$SDR_DATA"
# Returns : populates the DETECTED_CPU_ENTITY_IDS and DETECTED_CPU_LABELS global arrays, index-aligned,
#           in socket order
#
# Entity 3 is "Processor" (IPMI v2.0 table 43-13), so the sockets are exposed as 3.1, 3.2, ... Every
# processor entity actually carrying a reading is enumerated, rather than probing 3.1, 3.2, ... in order
# and stopping at the first gap, because none of what that probing assumed holds :
# - IPMI only requires entity instances to be unique, not contiguous nor 1-based (section 39.1)
# - iDRAC returns them out of order (an R930 lists 3.4 before 3.1, see issue #91)
# - Dell keeps the SDR row of an unreadable or depopulated socket and reports it "Disabled" instead of
#   omitting it, so the set of *readable* CPUs is legitimately sparse
# No upper bound is applied either : the entity instance is a 7-bit field, and a CPU dropped for being
# past an arbitrary limit would be a heat source nobody watches
function detect_CPU_temperature_sensors() {
  local -r SDR_DATA="$1"

  # The entity is matched on the trimmed 4th column, anchored, so that "13.1" or "30.1" can't be taken
  # for a processor and "3.10" can't be truncated to "3.1". Instances are deduplicated, as two sensors
  # sharing an entity would otherwise get two columns both showing the first one
  # (retrieve_temperature_by_entity_id() stops at the first match), and sorted on the instance number
  # alone, a lexicographic sort putting 3.10 between 3.1 and 3.2
  local -a CPU_ENTITY_INSTANCES
  mapfile -t CPU_ENTITY_INSTANCES < <(printf '%s\n' "$SDR_DATA" | awk -F'|' '
    { gsub(/^[[:space:]]+|[[:space:]]+$/, "", $4) }
    $4 ~ /^3\.[0-9]+$/ && $5 ~ /[0-9]+[[:space:]]*degrees/ {
      split($4, ENTITY, ".")
      if (!(ENTITY[2] in SEEN)) {
        SEEN[ENTITY[2]] = 1
        print ENTITY[2] + 0
      }
    }' | sort -n)

  set_detected_CPU_temperature_sensors "${CPU_ENTITY_INSTANCES[@]}"
}

# Fills the DETECTED_CPU_* arrays from a list of entity instances, expected sorted
# Usage : set_detected_CPU_temperature_sensors 1 2 3 4
function set_detected_CPU_temperature_sensors() {
  local -r -a CPU_ENTITY_INSTANCES=("$@")

  # CPUs are numbered 1, 2, 3... in the order their entities come, rather than after the entity instance
  # they are read from. Every Dell dump this repository has seen numbers its processor entities 1..N,
  # matching the sockets -- see the comment above retrieve_temperature_by_entity_id() -- so on that
  # hardware the two schemes agree, and the counter is preferred for what it guarantees when they would
  # not : it is defined for every possible instance set, including a sparse one, whereas "CPU <instance>"
  # has no sensible output on an empty one ; and it keeps a real Dell's columns at
  # MINIMUM_CPU_COLUMN_CONTENT_WIDTH, which a two-digit instance would widen for every CPU at once.
  # The entity each column maps to is logged at startup and on every set change, which is what makes an
  # unusual numbering diagnosable without putting it in the table.
  # /!\ IPMI only requires entity instances to be unique (section 39.1), so a BMC numbering them from 0
  # or sparsely would be within spec -- but no Dell server has been observed doing it, and this comment
  # used to present that possibility as if it had been. If you ever see one, the "ipmitool sdr elist all"
  # output is worth attaching to https://github.com/tigerblue77/Dell_iDRAC_fan_controller_Docker/issues
  DETECTED_CPU_ENTITY_IDS=()
  DETECTED_CPU_LABELS=()
  local CPU_ENTITY_INSTANCE
  local CPU_NUMBER=1
  for CPU_ENTITY_INSTANCE in "${CPU_ENTITY_INSTANCES[@]}"; do
    DETECTED_CPU_ENTITY_IDS+=("3.$CPU_ENTITY_INSTANCE")
    DETECTED_CPU_LABELS+=("CPU $CPU_NUMBER")
    ((CPU_NUMBER++))
  done
}

# Set to true when the target server has just been powered back on. A CPU can only be added or removed
# with the server switched off, so that transition is the only moment one may legitimately leave the
# monitored set : while the server keeps running, a sensor going quiet is a fault, not a missing socket
IS_CPU_REMOVAL_ALLOWED=false

# The readable set seen while a removal is allowed, and how many consecutive readings have agreed on it.
# A socket can still be slow to become readable during POST, so a smaller set has to be confirmed by
# CPU_REMOVAL_CONFIRMING_READINGS identical readings before CPUs are dropped from the table
PENDING_CPU_REMOVAL_SIGNATURE=""
PENDING_CPU_REMOVAL_READINGS=0

# Runs the detection again on already-fetched sensor data and reports whether the monitored set changed.
# Usage : refresh_CPU_temperature_sensors "$SDR_DATA"
# Returns : 0 (true) if the set changed, the DETECTED_CPU_* arrays then describing the new one
#
# A CPU showing up is adopted immediately : the server may have been powered off precisely to add one,
# and keeping the previous set would leave it both invisible in the table and, far worse, never compared
# to the temperature threshold.
#
# A CPU disappearing is only acted upon after a power cycle, and only once CPU_REMOVAL_CONFIRMING_READINGS
# readings have agreed on it. Dell reports a socket being POSTed and a socket that has been removed in exactly the same way, so
# they cannot be told apart from a single reading -- but a CPU cannot physically leave a running server,
# so a sensor that goes quiet while it keeps running is a fault, and its column stays, reading "-", which
# fails safe to the Dell default profile. Dropping it there would silently stop watching a CPU that is
# still installed
function refresh_CPU_temperature_sensors() {
  local -r SDR_DATA="$1"
  local -r -a PREVIOUS_CPU_ENTITY_IDS=("${DETECTED_CPU_ENTITY_IDS[@]}")

  detect_CPU_temperature_sensors "$SDR_DATA"
  local -r -a READABLE_CPU_ENTITY_IDS=("${DETECTED_CPU_ENTITY_IDS[@]}")

  # Entity IDs hold no space, so the padded-join membership test is unambiguous
  local -a MISSING_CPU_ENTITY_IDS=()
  local CPU_ENTITY_ID
  for CPU_ENTITY_ID in "${PREVIOUS_CPU_ENTITY_IDS[@]}"; do
    if [[ " ${READABLE_CPU_ENTITY_IDS[*]} " != *" $CPU_ENTITY_ID "* ]]; then
      MISSING_CPU_ENTITY_IDS+=("$CPU_ENTITY_ID")
    fi
  done

  # Every CPU going silent at once is an IPMI or host problem, not every socket being unplugged together,
  # so it never confirms anything
  local IS_REMOVAL_CONFIRMED=false
  if (( ${#MISSING_CPU_ENTITY_IDS[@]} > 0 )) && (( ${#READABLE_CPU_ENTITY_IDS[@]} > 0 )) && $IS_CPU_REMOVAL_ALLOWED; then
    if [ "${READABLE_CPU_ENTITY_IDS[*]}" == "$PENDING_CPU_REMOVAL_SIGNATURE" ]; then
      ((PENDING_CPU_REMOVAL_READINGS++))
    else
      # A different set restarts the count : only readings that agree with each other confirm anything
      PENDING_CPU_REMOVAL_SIGNATURE="${READABLE_CPU_ENTITY_IDS[*]}"
      PENDING_CPU_REMOVAL_READINGS=1
    fi
    if (( PENDING_CPU_REMOVAL_READINGS >= CPU_REMOVAL_CONFIRMING_READINGS )); then
      IS_REMOVAL_CONFIRMED=true
    fi
  else
    PENDING_CPU_REMOVAL_SIGNATURE=""
    PENDING_CPU_REMOVAL_READINGS=0
  fi

  # The new set is everything readable, plus the known CPUs keeping their column for now.
  # detect_CPU_temperature_sensors() has already overwritten the arrays by now, hence the rebuild
  local -a CPU_ENTITY_INSTANCES=()
  for CPU_ENTITY_ID in "${READABLE_CPU_ENTITY_IDS[@]}"; do
    CPU_ENTITY_INSTANCES+=("${CPU_ENTITY_ID#3.}")
  done
  if ! $IS_REMOVAL_CONFIRMED; then
    for CPU_ENTITY_ID in "${MISSING_CPU_ENTITY_IDS[@]}"; do
      CPU_ENTITY_INSTANCES+=("${CPU_ENTITY_ID#3.}")
    done
  fi

  # Guarded because printf with a format but no argument still prints it once : sorting an empty set
  # would hand back one empty line, which becomes a phantom "CPU 1" reading entity "3." and never
  # holding a temperature. Reachable in monitoring only mode, the one mode a CPU-less server reaches
  if (( ${#CPU_ENTITY_INSTANCES[@]} > 0 )); then
    mapfile -t CPU_ENTITY_INSTANCES < <(printf '%s\n' "${CPU_ENTITY_INSTANCES[@]}" | sort -n)
  fi
  set_detected_CPU_temperature_sensors "${CPU_ENTITY_INSTANCES[@]}"

  # The window closes as soon as it has been used, or as soon as the server has come back with every CPU
  # it had, there being nothing left to remove
  if $IS_REMOVAL_CONFIRMED || (( ${#MISSING_CPU_ENTITY_IDS[@]} == 0 )); then
    IS_CPU_REMOVAL_ALLOWED=false
  fi

  [ "${DETECTED_CPU_ENTITY_IDS[*]}" != "${PREVIOUS_CPU_ENTITY_IDS[*]}" ]
}

# Describes the detected CPU temperature sensors, along with the IPMI entities they are read from : that
# is what the README asks users to correlate with their own "ipmitool sdr type temperature" output
# Usage : format_detected_CPU_temperature_sensors
#
# When the readings come from lm-sensors, the entities are the controller's own numbering rather than
# something the iDRAC ever reported, so naming them would send the user looking for rows that do not
# exist in their "ipmitool sdr type temperature" output. The hwmon chips are named instead, which is
# how "sensors" itself names them and therefore what can be correlated
function format_detected_CPU_temperature_sensors() {
  # Only monitoring only mode reaches this : every other mode refuses to start on a server reporting no
  # CPU at all. It states a fact rather than a failure, that mode having nothing to do with CPUs
  if (( ${#DETECTED_CPU_ENTITY_IDS[@]} == 0 )); then
    printf 'No CPU temperature sensor detected, only the chassis temperatures will be monitored'
    return
  fi

  local -r NUMBER_OF_SENSORS=${#DETECTED_CPU_ENTITY_IDS[@]}
  local SOURCES=("${DETECTED_CPU_ENTITY_IDS[@]}")
  local SINGULAR_LABEL="entity"
  local PLURAL_LABEL="entities"

  if [ "${CPU_TEMPERATURE_SOURCE_IN_USE:-ipmi}" == "lm-sensors" ]; then
    SINGULAR_LABEL="lm-sensors chip"
    PLURAL_LABEL="lm-sensors chips"

    local INDEX CHIP
    for INDEX in "${!DETECTED_CPU_ENTITY_IDS[@]}"; do
      CHIP=$(retrieve_sensor_name_by_entity_id "$SDR_TEMPERATURE_DATA" "${DETECTED_CPU_ENTITY_IDS[INDEX]}")
      # A CPU whose chip went silent keeps its column until it is confirmed gone, and the data no
      # longer holds a row to read its name from : the entity it is still being looked up by is what
      # is left to name it
      SOURCES[INDEX]="${CHIP:-${DETECTED_CPU_ENTITY_IDS[INDEX]}}"
    done
  fi

  if (( NUMBER_OF_SENSORS == 1 )); then
    printf '1 CPU temperature sensor detected (%s %s)' "$SINGULAR_LABEL" "${SOURCES[0]}"
    return
  fi

  # Enumerated rather than joined with a bare space. An entity ID carries none, but a chip standing in
  # for a package sensor it does not have is named "coretemp-isa-0000 (hottest core)" -- two of those
  # joined by a space read as one run-on string, and a mixed pair leaves the suffix looking like it
  # belongs to the whole list rather than to the one chip it qualifies (issue #378)
  local JOINED_SOURCES
  JOINED_SOURCES=$(join_with_and "${SOURCES[@]}")
  printf '%d CPU temperature sensors detected (%s %s)' "$NUMBER_OF_SENSORS" "$PLURAL_LABEL" "$JOINED_SOURCES"
}

# Warns when more CPU temperature sensors are detected than any Dell server has sockets.
# Usage : warn_if_unexpected_number_of_CPUs
#
# Nothing is ever dropped : every detected CPU stays monitored whatever its number, because dropping a
# column would mean silently not watching a heat source. This only reports a count the hardware cannot
# produce, which necessarily means the sensors were mis-parsed
function warn_if_unexpected_number_of_CPUs() {
  if (( ${#DETECTED_CPU_ENTITY_IDS[@]} <= MAXIMUM_NUMBER_OF_CPUS_IN_A_DELL_SERVER )); then
    return
  fi

  print_warning "${#DETECTED_CPU_ENTITY_IDS[@]} CPU temperature sensors is more than any Dell server has sockets. All of them will be monitored, but please open an issue at https://github.com/tigerblue77/Dell_iDRAC_fan_controller_Docker/issues with your server model and the output of the \"ipmitool sdr type temperature\" command"
}

# The widest content a CPU column must hold : a reading renders as "NNN°C" (5 columns), which every label
# up to "CPU 9" fits into. A tenth column would be labelled "CPU 10" and push everything on its right by
# one, so the width follows the labels. No Dell server has ten sockets, so this only ever triggers on a
# mis-parse -- the same one the startup warning reports -- but a broken table is a poor way to find out
# Usage : compute_CPU_column_content_width "CPU 1" "CPU 2" ...
function compute_CPU_column_content_width() {
  local WIDTH=$MINIMUM_CPU_COLUMN_CONTENT_WIDTH
  local CPU_LABEL

  for CPU_LABEL in "$@"; do
    if (( ${#CPU_LABEL} > WIDTH )); then
      WIDTH=${#CPU_LABEL}
    fi
  done

  printf '%s' "$WIDTH"
}

# Retrieve temperature sensors data using ipmitool
# Usage : retrieve_temperatures ["$SDR_DATA"]
#
# The sensor data can be handed over by a caller that has just read it, so that detecting the CPUs and
# taking their first readings cost a single IPMI round-trip and describe the very same instant
function retrieve_temperatures() {
  if (( $# > 1 )); then
    print_error "Illegal number of parameters. Usage: retrieve_temperatures [\"\$SDR_DATA\"]"
    return 1
  fi

  # Kept in a global so that refresh_CPU_temperature_sensors() can look for a newly readable CPU in the
  # very same data, without spending another IPMI round-trip on it
  if (( $# == 1 )); then
    SDR_TEMPERATURE_DATA="$1"
  else
    SDR_TEMPERATURE_DATA=$(retrieve_temperature_data)
  fi
  local -r DATA="$SDR_TEMPERATURE_DATA"

  # Parse every CPU detected at startup, each one being located by its IPMI entity ID.
  # DETECTED_CPU_TEMPERATURES holds the raw readings, indexed by CPU number minus one, and is what
  # is_any_CPU_overheating() evaluates : a reading left empty by a transient IPMI glitch must reach it
  # untouched so it can fail safe on it.
  # CPUS_TEMPERATURES is the display string, in which an unreadable reading falls back to the "-"
  # placeholder so that it still takes up its column when the line is printed : it is split to build the
  # display array, so an empty value would be dropped and shift every following column to the left
  DETECTED_CPU_TEMPERATURES=()
  CPUS_TEMPERATURES=""
  local ENTITY_ID CPU_TEMPERATURE
  for ENTITY_ID in "${DETECTED_CPU_ENTITY_IDS[@]}"; do
    CPU_TEMPERATURE=$(retrieve_temperature_by_entity_id "$DATA" "$ENTITY_ID")
    DETECTED_CPU_TEMPERATURES+=("$CPU_TEMPERATURE")

    if [ -n "$CPUS_TEMPERATURES" ]; then
      CPUS_TEMPERATURES+=";"
    fi
    CPUS_TEMPERATURES+="${CPU_TEMPERATURE:--}"
  done

  # Parse inlet temperature data, the sensor being located by its name
  INLET_TEMPERATURE=$(retrieve_temperature_by_sensor_name "$DATA" "Inlet")

  # 11th generation servers (iDRAC6 : R610, R710, R510, T610...) call that very sensor "Ambient Temp".
  # "Inlet Temp" only appears from the 12th generation on, so on every 11G server -- all of which the
  # catalogue lists as supported -- the intake column showed the "-" placeholder for a sensor that was
  # answering perfectly well under a name nobody asked it for.
  #
  # Deliberately not paired with a "Planar" fallback for the exhaust, although 11G reports one on the
  # same entity 7.1 : "Planar Temp" is the system board's own temperature, not the air leaving the
  # chassis. Putting it in the exhaust column would fill it with a number the heading does not describe,
  # which is worse than leaving it empty. 11G has no exhaust sensor, and "-" is the honest answer
  if [ -z "$INLET_TEMPERATURE" ]; then
    INLET_TEMPERATURE=$(retrieve_temperature_by_sensor_name "$DATA" "Ambient")
  fi

  # Parse exhaust temperature data, the sensor being located by its name like the inlet one.
  # It is read on every cycle rather than once, an empty value meaning "nothing on this cycle" rather
  # than "no such sensor" : the presence flag this used to consult was decided from a single pre-loop
  # reading and only ever set to false, so one partial SDR response -- or chassis sensors not yet
  # initialised while the CPU entities already were -- dropped the column for the container's lifetime
  # even though the sensor answered a second later. The display layer already renders an unreadable
  # value as the "-" placeholder, so a server that genuinely has no exhaust sensor still shows the
  # same column it did before, on every line
  EXHAUST_TEMPERATURE=$(retrieve_temperature_by_sensor_name "$DATA" "Exhaust")
}

# Report the target server's power state
# Returns : 0 if it is powered on, 1 if it is powered off, 2 if the iDRAC could not be reached
#
# Only meaningful in network mode: in local mode the container runs on the target server itself,
# so it cannot be observed powered off while the container is running
#
# The three outcomes used to be two. stderr and the exit code were both discarded and the verdict came
# from a substring, so a failed call produced empty output, didn't contain "is on", and was reported as
# a powered-off chassis -- indistinguishable from the real thing. A dropped session, rotated
# credentials, an iDRAC reboot and a LAN flap all landed in the same branch, and the caller skipped the
# cycle without reading temperatures or applying any profile, leaving the fans frozen at the user's
# static speed on a running, loaded server while the log called it benign
function get_server_power_state() {
  local POWER_STATUS
  POWER_STATUS=$(ipmitool -I $IDRAC_LOGIN_STRING chassis power status 2>&1)
  # shellcheck disable=SC2181  # $? here is the command substitution above, already run; there is no direct command left to negate
  if [ $? -ne 0 ]; then
    IPMI_UNREACHABLE_REASON="$POWER_STATUS"
    return 2
  fi

  [[ "$POWER_STATUS" == *"is on"* ]]
}

# Ask the server to apply Dell's default cooling response to third-party PCIe cards.
# In monitoring only mode, this is a no-op.
#
# Returns the server's own verdict : 0 if it took the command, non-zero if it refused it, and leaves
# what ipmitool said in THIRD_PARTY_PCIE_CARD_COOLING_RESPONSE_STDERR for
# does_the_server_lack_this_command() to read.
#
# stderr is captured rather than printed : on a server that doesn't have this Dell OEM command it fails
# the exact same way on every single cycle forever, and this setting is a non-safety-critical cosmetic
# cooling response rather than core CPU fan control, so surfacing it every cycle would just recreate the
# original log-spam problem for no benefit. It is read, not shown
function enable_third_party_PCIe_card_Dell_default_cooling_response() {
  if "$MONITORING_ONLY_MODE"; then
    return 0
  fi
  # We could check the current cooling response before applying but it's not very useful so let's skip the test and apply directly
  THIRD_PARTY_PCIE_CARD_COOLING_RESPONSE_STDERR=$(ipmitool -I $IDRAC_LOGIN_STRING raw 0x30 0xce 0x00 0x16 0x05 0x00 0x00 0x00 0x05 0x00 0x00 0x00 0x00 2>&1 >/dev/null)
}

# Ask the server to stop applying Dell's default cooling response to third-party PCIe cards.
# In monitoring only mode, this is a no-op.
# Returns the server's own verdict, exactly like its enable_ counterpart above
function disable_third_party_PCIe_card_Dell_default_cooling_response() {
  if "$MONITORING_ONLY_MODE"; then
    return 0
  fi
  # We could check the current cooling response before applying but it's not very useful so let's skip the test and apply directly
  THIRD_PARTY_PCIE_CARD_COOLING_RESPONSE_STDERR=$(ipmitool -I $IDRAC_LOGIN_STRING raw 0x30 0xce 0x00 0x16 0x05 0x00 0x00 0x00 0x05 0x00 0x01 0x00 0x00 2>&1 >/dev/null)
}

# Returns :
# - 0 if third-party PCIe card Dell default cooling response is currently DISABLED
# - 1 if third-party PCIe card Dell default cooling response is currently ENABLED
# - 2 if the current status returned by ipmitool command output is unexpected
# function is_third_party_PCIe_card_Dell_default_cooling_response_disabled() {
#   THIRD_PARTY_PCIE_CARD_COOLING_RESPONSE=$(ipmitool -I $IDRAC_LOGIN_STRING raw 0x30 0xce 0x01 0x16 0x05 0x00 0x00 0x00)

#   if [ "$THIRD_PARTY_PCIE_CARD_COOLING_RESPONSE" == "16 05 00 00 00 05 00 01 00 00" ]; then
#     return 0
#   elif [ "$THIRD_PARTY_PCIE_CARD_COOLING_RESPONSE" == "16 05 00 00 00 05 00 00 00 00" ]; then
#     return 1
#   else
#     print_error "Unexpected output: $THIRD_PARTY_PCIE_CARD_COOLING_RESPONSE"
#     return 2
#   fi
# }

# Whether the given ipmitool stderr says the BMC itself answered and does not have the command, as
# opposed to ipmitool never having reached it.
# Usage : does_the_server_lack_this_command "$THIRD_PARTY_PCIE_CARD_COOLING_RESPONSE_STDERR"
#
# ipmitool exits non-zero for both, which is exactly why the text is needed. A BMC that answered reports
# an IPMI completion code :
#   Unable to send RAW command (channel=0x0 netfn=0x30 lun=0x0 cmd=0xce rsp=0xc1): Invalid command
# while one that was never reached produces no completion code at all :
#   Error: Unable to establish IPMI v2 / RMCP+ session
#
# Only the two codes that mean "this command is not there" count : 0xc1 (invalid command) and 0xd5 (not
# supported in present state). Every other answer -- 0xc0 node busy, a timeout, an unreachable host, a
# message this function does not recognize -- is deliberately NOT a verdict, so the command keeps being
# retried rather than a conclusion being drawn from something that was never understood
function does_the_server_lack_this_command() {
  local -r IPMITOOL_STDERR="$1"

  [[ "$IPMITOOL_STDERR" == *"rsp=0xc1"* || "$IPMITOOL_STDERR" == *"rsp=0xd5"* ]]
}

# Whether the given ipmitool stderr says the BMC itself answered and refused the command for want of
# privilege, rather than not having it at all.
# Usage : does_the_command_need_a_higher_privilege_level "$THIRD_PARTY_PCIE_CARD_COOLING_RESPONSE_STDERR"
#
# 0xd4 is "insufficient privilege level" : the command is there and this account may not run it. It is
# deliberately kept out of does_the_server_lack_this_command() above, because concluding "not supported
# by this server" from it would send a user to look at their hardware for something that lives in their
# iDRAC account -- the same shape of wrong diagnosis #195 set out to remove, on a different input.
#
# It is a verdict all the same, and a permanent one for this run : the credentials this container was
# given do not change while it runs, so neither will the answer. Concluded once and never retried,
# where a 0xc0 node busy or an unreachable host keep being sent the command on every cycle
function does_the_command_need_a_higher_privilege_level() {
  local -r IPMITOOL_STDERR="$1"

  [[ "$IPMITOOL_STDERR" == *"rsp=0xd4"* ]]
}

# Whether the given ipmitool stderr says the BMC itself answered, ran far enough to read the command's
# arguments, and rejected one of them.
# Usage : does_the_server_reject_this_data_field "$IPMITOOL_STDERR"
#
# 0xcc is "invalid data field in request" : the command is there and the account may run it, so the BMC
# got as far as reading its data bytes and refused one of them. That is the opposite verdict from the
# two predicates above, and it is deliberately kept out of both : concluding "this server has no fan
# control" from it would stop the controller sending a command the server does have, over an argument
# it could have been sent differently.
#
# What it does NOT say is which byte. That has to come from the hardware, and on the one server it has
# been reported from -- an R510 whose iDRAC6 answers 0xcc to the broadcast fan selector 0xff and takes
# the very same command with a single fan's ID (issue #378) -- it is the selector
function does_the_server_reject_this_data_field() {
  local -r IPMITOOL_STDERR="$1"

  [[ "$IPMITOOL_STDERR" == *"rsp=0xcc"* ]]
}

# Read one Redfish resource from the iDRAC and print what it answered.
# Usage : redfish_get "<resource path>"
# Prints : the HTTP status code on its own first line, then the response body
# Returns : 0 if the request could be attempted at all, 1 if it could not
#
# Redfish is HTTPS, a transport this container has never needed before, so three things are stated here
# rather than left to be discovered.
#
# It only exists in NETWORK mode. In local mode the controller reaches the BMC through /dev/ipmi0 and is
# given no iDRAC address and no credentials at all -- IDRAC_USERNAME and IDRAC_PASSWORD are documented as
# unused there -- so there is nothing to address an HTTPS request to. That is a property of the mode
# rather than a failure, which is why callers check it up front instead of discovering it as a timeout.
#
# Certificate verification is off, and that is a decision rather than a shortcut. An iDRAC ships a
# self-signed certificate from the factory and the overwhelming majority are never replaced, so verifying
# would fail on nearly every server this runs against. The request carries the credentials the IPMI
# session already carries, to the host it already talks to, on the same management network : it is the
# same trust decision, taken once more over a different transport. Turning verification on would not make
# those servers safer, it would make the feature unavailable on them.
#
# The password travels in the environment rather than in the argument list, for the reason
# set_iDRAC_login_string() passes ipmitool -E instead of -P : anything in argv is readable in ps
function redfish_request() {
  local -r HTTP_METHOD="$1"
  local -r RESOURCE_PATH="$2"
  local -r REQUEST_BODY="${3:-}"
  local TIMEOUT_IN_SECONDS="${4:-$REDFISH_REQUEST_TIMEOUT_IN_SECONDS}"

  if [ "$IDRAC_HOST" == "local" ]; then
    return 1
  fi

  # The figure above is what ONE request may take, and the monitoring errand makes up to four of them --
  # the probe's two URIs, then the write path's read and its PATCH. Multiplied out that was up to forty
  # seconds inside a cycle whose CHECK_INTERVAL defaults to five, with nothing reading temperatures
  # meanwhile : the gap between two runs of is_any_CPU_overheating() went from one interval to nine, on
  # fans sitting at the static speed the user asked for. So the budget belongs to the ERRAND, and each
  # request is given what is left of it (#430).
  #
  # A healthy iDRAC answers in well under a second and never notices this ; one that is slow but working
  # still fits its four requests inside the budget ; only one that hangs is cut short -- which is the
  # right thing to do with it, since the whole errand is attempted again on the next cycle anyway.
  #
  # Never less than a second, because a timeout of zero is not "no time left" to HTTP::Tiny, it is no
  # timeout at all. So the true bound is the budget plus a second for each request still to be made, and
  # a request is always made rather than skipped : skipping is how the legacy URI would stop being tried
  # at all on a server whose conformant one hangs
  if [ -n "${REDFISH_ERRAND_DEADLINE_IN_SECONDS:-}" ]; then
    local REMAINING_IN_SECONDS=$(( REDFISH_ERRAND_DEADLINE_IN_SECONDS - SECONDS ))

    # What is left is read off the errand's start in microseconds wherever the shell has them, and
    # rounded up. SECONDS ticks over on wall-clock boundaries, so an errand opened a millisecond before
    # one gave its first request a second it had never spent -- the flaw that moved
    # has_the_redfish_errand_spent_real_time() off SECONDS. It stays the fallback without EPOCHREALTIME
    local NOW_IN_MICROSECONDS=""
    if [ -n "${REDFISH_ERRAND_STARTED_AT_MICROSECONDS:-}" ]; then
      NOW_IN_MICROSECONDS=$(now_in_microseconds)
    fi
    if [ -n "$NOW_IN_MICROSECONDS" ]; then
      local -r SPENT_IN_MICROSECONDS=$(( NOW_IN_MICROSECONDS - REDFISH_ERRAND_STARTED_AT_MICROSECONDS ))
      local -r LEFT_IN_MICROSECONDS=$(( REDFISH_REQUEST_TIMEOUT_IN_SECONDS * 1000000 - SPENT_IN_MICROSECONDS ))
      REMAINING_IN_SECONDS=$(( (LEFT_IN_MICROSECONDS + 999999) / 1000000 ))
    fi

    if [ "$REMAINING_IN_SECONDS" -lt 1 ]; then
      REMAINING_IN_SECONDS=1
    fi

    if [ "$REMAINING_IN_SECONDS" -lt "$TIMEOUT_IN_SECONDS" ]; then
      TIMEOUT_IN_SECONDS="$REMAINING_IN_SECONDS"
    fi
  fi

  REDFISH_REQUEST_BODY="$REQUEST_BODY" perl - "https://${IDRAC_HOST}${RESOURCE_PATH}" "$IDRAC_USERNAME" "$HTTP_METHOD" "$TIMEOUT_IN_SECONDS" <<'PERL_SCRIPT'
use strict;
use warnings;
use HTTP::Tiny;
use MIME::Base64 qw(encode_base64);

my ($url, $username, $method, $timeout) = @ARGV;
my $password = defined $ENV{'IPMI_PASSWORD'} ? $ENV{'IPMI_PASSWORD'} : '';
my $body     = defined $ENV{'REDFISH_REQUEST_BODY'} ? $ENV{'REDFISH_REQUEST_BODY'} : '';
my $credentials = encode_base64("$username:$password", '');

my %options = (headers => { 'Authorization' => "Basic $credentials" });
if (length $body) {
  $options{'content'} = $body;
  $options{'headers'}{'Content-Type'} = 'application/json';
}

# HTTP::Tiny reports anything that stopped the request from completing -- an unreachable host, a refused
# connection, a TLS failure -- as status 599, which is how an iDRAC that never answered stays
# distinguishable from one that answered 401 or 404
my $response = HTTP::Tiny->new(timeout => $timeout, verify_SSL => 0)
  ->request($method, $url, \%options);

print $response->{status}, "\n";
print $response->{content} if defined $response->{content};
PERL_SCRIPT
}

# Read one Redfish resource. See redfish_request() above.
# Usage : redfish_get "<resource path>" ["<timeout>"]
function redfish_get() {
  redfish_request "GET" "$1" "" "${2:-}"
}

# Change Redfish attributes. See redfish_request() above.
# Usage : redfish_patch "<resource path>" "<json body>" ["<timeout>"]
#
# This is the only place in this container that writes anything over anything other than IPMI, and it is
# reached only for the third-party PCIe card cooling response : never for a fan speed, never for a
# thermal profile, and never for a minimum fan speed, none of which Redfish could make this container's
# job possible anyway (issue #360)
function redfish_patch() {
  redfish_request "PATCH" "$1" "$2" "${3:-}"
}

# Whether this server exposes the third-party PCIe card cooling response over Redfish, asked of a server
# whose BMC has just answered that it does not have the IPMI command for it.
# Usage : does_this_server_expose_the_cooling_response_over_redfish
# Returns : 0 if the per-slot control was found, 1 otherwise, and
#           REDFISH_COOLING_RESPONSE_SLOT_COUNT, how many slots carry it
#
# TWO URIs, because neither reaches every iDRAC on its own. That is measured rather than assumed
# (issue #360) : the conformant one does not exist before iDRAC 9 5.x, where it answers 404 with
# Base.1.2.ResourceMissingAtURI -- the resource is absent, it is not a refusal, which would be 401 or
# 403 -- while the legacy one is documented as removed on iDRAC 10. The conformant path is therefore
# tried first and the legacy one only after a 404. Trying them the other way round would work on every
# machine reported so far and stop working on the newest hardware Dell sells.
#
# WHAT IS LOOKED FOR is the PCIeSlotLFM.<n>.LFMMode instances, and deliberately not the
# ThermalSettings.1.PCIeSlotLFMSupport flag that appears to exist for exactly this question. That flag
# reads "Not Supported" on a T550 whose 42 slot instances are populated and one of which is actively
# configured, and "Supported" on machines with fewer. The instances are evidence ; the flag is not, and
# believing it would switch this off on servers that support it perfectly well
function does_this_server_expose_the_cooling_response_over_redfish() {
  local -r TIMEOUT_IN_SECONDS="${1:-$REDFISH_REQUEST_TIMEOUT_IN_SECONDS}"

  REDFISH_COOLING_RESPONSE_SLOT_COUNT=0
  REDFISH_ATTRIBUTES_URI=""
  REDFISH_THIRD_PARTY_SLOTS=""
  # Empty means the request could not be made at all -- local mode, or no client to make it with --
  # which is a different thing from an iDRAC that answered something
  REDFISH_LAST_PROBE_STATUS=""

  local REDFISH_ANSWER
  local REDFISH_STATUS

  REDFISH_ANSWER=$(redfish_get "$REDFISH_CONFORMANT_ATTRIBUTES_URI" "$TIMEOUT_IN_SECONDS") || return 1
  REDFISH_STATUS=$(printf '%s\n' "$REDFISH_ANSWER" | head -n 1)
  REDFISH_LAST_PROBE_STATUS="$REDFISH_STATUS"
  REDFISH_ATTRIBUTES_URI="$REDFISH_CONFORMANT_ATTRIBUTES_URI"

  if [ "$REDFISH_STATUS" == "404" ]; then
    REDFISH_ANSWER=$(redfish_get "$REDFISH_LEGACY_ATTRIBUTES_URI" "$TIMEOUT_IN_SECONDS") || return 1
    REDFISH_STATUS=$(printf '%s\n' "$REDFISH_ANSWER" | head -n 1)
    REDFISH_LAST_PROBE_STATUS="$REDFISH_STATUS"
    REDFISH_ATTRIBUTES_URI="$REDFISH_LEGACY_ATTRIBUTES_URI"
  fi

  if [ "$REDFISH_STATUS" != "200" ]; then
    REDFISH_ATTRIBUTES_URI=""
    return 1
  fi

  REDFISH_COOLING_RESPONSE_SLOT_COUNT=$(printf '%s\n' "$REDFISH_ANSWER" | grep -o '"PCIeSlotLFM\.[0-9]\+\.LFMMode"' | wc -l)

  # The slots that actually hold a third-party card are the only ones this parameter is about, and the
  # only ones worth writing to. A slot answering "No" holds a Dell card, whose airflow Dell has real data
  # for ; one answering "N/A" is empty. Writing to either would change a setting nobody asked about, on a
  # slot where the cooling response was never the problem
  # The slot number is taken with sed rather than by grepping digits out of the matched attribute name :
  # "3rdPartyCard" begins with a digit of its own, so "PCIeSlotLFM.6.3rdPartyCard" yields 6 AND 3 to any
  # pattern that simply collects numbers. That reads as twice the slots there are, half of them wrong,
  # and would have written the setting to slots holding somebody else's card
  #
  # The pattern reaches the attribute name from anywhere in the field rather than from the start of it :
  # anchoring at ^ with [^"]* cannot cross the quote that opens the enclosing "Attributes" key, so the
  # field carrying the document's FIRST attribute never matched and that slot was silently left out of
  # every write. Dell orders these documents alphabetically, which puts PCIeSlotLFM before
  # ThermalSettings, so the slot being dropped was the first PCIe slot of a real answer rather than an
  # edge case. The digit-collection trap the paragraph above describes is kept away by naming the
  # attribute in the pattern, which the anchor was never what did
  #
  # The colon tolerates whitespace around it because nothing in HTTP or JSON promises a minified body,
  # and getting this wrong is invisible : the slot COUNT below matches the bare key and would still say
  # the server has the setting, so a pretty-printed answer produced a server that has the setting and no
  # slot to apply it to -- settled, once, for the life of the container
  REDFISH_THIRD_PARTY_SLOTS=$(printf '%s\n' "$REDFISH_ANSWER" | tr ',' '\n' \
    | sed -n 's/.*"PCIeSlotLFM\.\([0-9]\+\)\.3rdPartyCard"[[:space:]]*:[[:space:]]*"Yes".*/\1/p' \
    | sort -n -u | tr '\n' ' ')

  [ "$REDFISH_COOLING_RESPONSE_SLOT_COUNT" -gt 0 ]
}

# Read the LFM mode one PCIe slot is currently in.
# Usage : read_the_lfm_mode_of_slot "$REDFISH_BODY" "$SLOT_NUMBER"
function read_the_lfm_mode_of_slot() {
  local -r REDFISH_BODY="$1"
  local -r SLOT_NUMBER="$2"

  # Whitespace around the colon is tolerated for the same reason as in the slot list above, and it
  # matters more here : a mode read as empty never equals the wanted one, so every slot would be written
  # on every cycle, which is the configuration job queue this function exists to spare
  printf '%s\n' "$REDFISH_BODY" | tr ',' '\n' \
    | grep -o "\"PCIeSlotLFM\.${SLOT_NUMBER}\.LFMMode\"[[:space:]]*:[[:space:]]*\"[^\"]*\"" \
    | head -n 1 | sed 's/.*"\([^"]*\)"$/\1/'
}

# Put the third-party PCIe card cooling response into the wanted state over Redfish, on the slots that
# hold such a card.
# Usage : set_the_cooling_response_over_redfish "Disabled"|"Automatic"
# Returns : 0 if every slot that needed changing was changed, 1 otherwise, and
#           REDFISH_SLOTS_WRITTEN, how many were
#
# "Automatic" is Dell's default and is what "enabled" means here : the iDRAC decides that slot's airflow
# for itself, which is exactly the behaviour DISABLE_THIRD_PARTY_PCIE_CARD_DELL_DEFAULT_COOLING_RESPONSE
# exists to switch off. Restoring it is therefore applying Dell's default rather than putting back
# whatever was there before -- the same thing enable_third_party_PCIe_card_Dell_default_cooling_response()
# does over IPMI, so KEEP_THIRD_PARTY_PCIE_CARD_COOLING_RESPONSE_STATE_ON_EXIT keeps one meaning on both
# transports. It also means no per-slot state has to be carried anywhere, which is what lets the
# supervisor hand this back on a path where it remembers nothing.
#
# WRITTEN ONCE AND ONLY WHERE NEEDED, unlike the IPMI command that is re-sent every cycle. A Redfish
# PATCH is not a free stateless command : each one creates a configuration job on the iDRAC, so
# re-sending it every CHECK_INTERVAL would fill that queue for no gain. The slots already in the wanted
# state are skipped, and a human who changes one back is not fought over it every five seconds
function plan_the_cooling_response_write() {
  local -r WANTED_LFM_MODE="$1"
  local -r TIMEOUT_IN_SECONDS="${2:-$REDFISH_REQUEST_TIMEOUT_IN_SECONDS}"

  REDFISH_SLOTS_WRITTEN=0
  REDFISH_ATTRIBUTES_TO_WRITE=""

  if [ -z "$REDFISH_ATTRIBUTES_URI" ] || [ -z "$REDFISH_THIRD_PARTY_SLOTS" ]; then
    return 0
  fi

  # This errand is two requests, and until #413 only the second one ever recorded its answer. A read
  # refused here left REDFISH_LAST_WRITE_STATUS holding nothing, so the caller's verdict test saw an
  # empty status and retried a 401 that will read the same way for ever, and the message it printed
  # after the last attempt ended "The last answer was HTTP ." with nothing in it. Both halves record
  # what they got, and which half it was, so that what is concluded and what is said are the same thing
  REDFISH_LAST_WRITE_STATUS=""
  REDFISH_LAST_ERRAND_STAGE="reading the setting back"

  local REDFISH_ANSWER
  REDFISH_ANSWER=$(redfish_get "$REDFISH_ATTRIBUTES_URI" "$TIMEOUT_IN_SECONDS") || return 1

  local READ_STATUS
  READ_STATUS=$(printf '%s\n' "$REDFISH_ANSWER" | head -n 1)
  REDFISH_LAST_WRITE_STATUS="$READ_STATUS"
  if [ "$READ_STATUS" != "200" ]; then
    return 1
  fi

  local SLOT
  for SLOT in $REDFISH_THIRD_PARTY_SLOTS; do
    if [ "$(read_the_lfm_mode_of_slot "$REDFISH_ANSWER" "$SLOT")" == "$WANTED_LFM_MODE" ]; then
      continue
    fi
    [ -n "$REDFISH_ATTRIBUTES_TO_WRITE" ] && REDFISH_ATTRIBUTES_TO_WRITE+=","
    REDFISH_ATTRIBUTES_TO_WRITE+="\"PCIeSlotLFM.${SLOT}.LFMMode\":\"${WANTED_LFM_MODE}\""
    REDFISH_SLOTS_WRITTEN=$((REDFISH_SLOTS_WRITTEN + 1))
  done
}

# Send the write plan_the_cooling_response_write() prepared, if it prepared one.
# Usage : send_the_cooling_response_write ["<timeout>"]
# Returns : 0 when the iDRAC took it, or when there was nothing to send
#           REDFISH_LAST_WRITE_STATUS, what it answered
#
# Every slot in one PATCH rather than one request each : the iDRAC applies the whole Attributes object
# in a single configuration job, which is both faster and one job instead of N on a server that may
# have forty of them
function send_the_cooling_response_write() {
  local -r TIMEOUT_IN_SECONDS="${1:-$REDFISH_REQUEST_TIMEOUT_IN_SECONDS}"

  if [ -z "$REDFISH_ATTRIBUTES_TO_WRITE" ]; then
    return 0
  fi

  REDFISH_LAST_ERRAND_STAGE="writing it"
  REDFISH_LAST_WRITE_STATUS=$(redfish_patch "$REDFISH_ATTRIBUTES_URI" "{\"Attributes\":{${REDFISH_ATTRIBUTES_TO_WRITE}}}" "$TIMEOUT_IN_SECONDS" | head -n 1)

  case "$REDFISH_LAST_WRITE_STATUS" in
    200|202|204) return 0 ;;
    *) REDFISH_SLOTS_WRITTEN=0 ; return 1 ;;
  esac
}

# Both halves in one go, which is what the two exit paths want : graceful_exit() and supervisor.sh have
# one moment to put Dell's default back and no next cycle to continue in.
# Usage : set_the_cooling_response_over_redfish "<wanted LFM mode>" ["<timeout>"]
function set_the_cooling_response_over_redfish() {
  local -r WANTED_LFM_MODE="$1"
  local -r TIMEOUT_IN_SECONDS="${2:-$REDFISH_REQUEST_TIMEOUT_IN_SECONDS}"

  plan_the_cooling_response_write "$WANTED_LFM_MODE" "$TIMEOUT_IN_SECONDS" || return 1
  send_the_cooling_response_write "$TIMEOUT_IN_SECONDS"
}

# Whether an answer to a Redfish write settles the question for the life of this container, as opposed
# to describing a moment this iDRAC was having.
# Usage : is_this_redfish_answer_a_verdict "$REDFISH_LAST_WRITE_STATUS"
#
# Only the answers about the REQUEST, the RESOURCE or the CREDENTIALS count, none of which changes while
# the container runs : 400 a body this iDRAC will reject identically every time, 401 and 403 an account
# whose rights are what they are, 404 a resource that is not there -- and both URIs have already been
# tried by then -- and 405 a method this resource does not take.
#
# Everything else is a moment rather than a verdict -- 409 a configuration job already running, 500 a
# busy iDRAC, 503 a full job queue, 599 a request that never completed at all because something between
# here and the BMC was down. AND SO IS ANY ANSWER NOT LISTED HERE, deliberately : concluding from a code
# nobody here has seen would be drawing a permanent conclusion from something that was never understood,
# which is the mistake does_the_server_lack_this_command() is written to avoid on the IPMI side (#376)
function is_this_redfish_answer_a_verdict() {
  local -r WRITE_STATUS="$1"

  case "$WRITE_STATUS" in
    400|401|403|404|405) return 0 ;;
    *) return 1 ;;
  esac
}

# Try to put the third-party PCIe card cooling response into the wanted state over Redfish, count the
# attempt, and decide whether there is any point in another one.
# Usage : apply_the_cooling_response_over_redfish "<wanted LFM mode>" "<Enabled|Disabled>"
# Returns : THIRD_PARTY_PCIE_CARD_DELL_DEFAULT_COOLING_RESPONSE_STATUS, what the table says
#           REDFISH_COOLING_RESPONSE_SETTLED, whether this stops being attempted
#           REDFISH_ATTEMPTS, how many have been made
#
# Called on the cycle the IPMI verdict is reached and, while nothing has settled it, on later cycles --
# which is what spaces the attempts a CHECK_INTERVAL apart instead of looping here and starving the
# temperature reading this container still does correctly on these servers
function apply_the_cooling_response_over_redfish() {
  local -r WANTED_LFM_MODE="$1"
  local -r REQUESTED_STATE="$2"

  # Reading the slots back and writing them are two requests, and on an iDRAC that answers slowly they
  # are two cycles : the plan is kept and the PATCH goes out on the next one. It is one CHECK_INTERVAL
  # stale by then, which costs nothing here -- this is a write made once to assert a configured state,
  # not a reading acted upon (#444)
  if ! "${IS_THE_REDFISH_WRITE_PLANNED:-false}"; then
    if ! plan_the_cooling_response_write "$WANTED_LFM_MODE"; then
      REDFISH_ATTEMPTS=$(( ${REDFISH_ATTEMPTS:-0} + 1 ))
      conclude_the_refused_redfish_write
      return 1
    fi

    IS_THE_REDFISH_WRITE_PLANNED=true

    if [ -n "$REDFISH_ATTRIBUTES_TO_WRITE" ] && has_the_redfish_errand_spent_real_time; then
      THIRD_PARTY_PCIE_CARD_DELL_DEFAULT_COOLING_RESPONSE_STATUS="$REDFISH_SLOW_ANSWER_STATUS"
      return 1
    fi
  fi

  if send_the_cooling_response_write; then
    REDFISH_COOLING_RESPONSE_SETTLED=true
    THIRD_PARTY_PCIE_CARD_DELL_DEFAULT_COOLING_RESPONSE_STATUS="$REQUESTED_STATE over Redfish"
    print_warning "This server does not have the IPMI command for the third-party PCIe card cooling response, so it is being set over Redfish instead.
 Dell moved it at the 14th generation, from one command covering the whole server to one attribute per PCIe slot. This iDRAC exposes it on $REDFISH_COOLING_RESPONSE_SLOT_COUNT slots, of which $(printf '%s' "$REDFISH_THIRD_PARTY_SLOTS" | wc -w) hold a third-party card : $REDFISH_THIRD_PARTY_SLOTS.
 Those are the only ones written to, and $REDFISH_SLOTS_WRITTEN of them needed changing. A slot holding a Dell card or no card at all is left alone, its airflow being something Dell has real data for.
 Written once rather than on every cycle : a Redfish write creates a configuration job on the iDRAC, so re-sending it every CHECK_INTERVAL would fill that queue for nothing"
    return 0
  fi

  REDFISH_ATTEMPTS=$(( ${REDFISH_ATTEMPTS:-0} + 1 ))
  conclude_the_refused_redfish_write
  return 1
}

# What to say, and whether to keep trying, when a half of the write came back refused. Shared by both
# halves so that a read refused and a write refused are concluded from the same rule -- the split of #444
# is about when each request is made, never about what its answer means.
# Usage : conclude_the_refused_redfish_write
function conclude_the_refused_redfish_write() {
  # An answer about the request or the credentials will not read differently on the next cycle, so
  # trying again would only make the same wrong request twice more
  if is_this_redfish_answer_a_verdict "$REDFISH_LAST_WRITE_STATUS"; then
    REDFISH_COOLING_RESPONSE_SETTLED=true
    THIRD_PARTY_PCIE_CARD_DELL_DEFAULT_COOLING_RESPONSE_STATUS="Redfish refused this change (see the log)"
    print_error "This server exposes the third-party PCIe card cooling response over Redfish, but answered HTTP $REDFISH_LAST_WRITE_STATUS while $REDFISH_LAST_ERRAND_STAGE. That answer is about this request or these credentials rather than about a moment the iDRAC was having, so it will not read differently on the next cycle and is not retried. $REDFISH_MANUAL_INSTRUCTIONS"
    return 1
  fi

  if [ "$REDFISH_ATTEMPTS" -lt "$MAXIMUM_REDFISH_ATTEMPTS" ]; then
    THIRD_PARTY_PCIE_CARD_DELL_DEFAULT_COOLING_RESPONSE_STATUS="Redfish refused this change, retrying"
    return 1
  fi

  # The span between the first attempt and this one, which is what the reader needs : "three times" says
  # nothing without the interval they were spread over, and CHECK_INTERVAL ranges from seconds to minutes
  REDFISH_COOLING_RESPONSE_SETTLED=true
  local -r REFUSED_OVER_SECONDS=$(( (REDFISH_ATTEMPTS - 1) * ${CHECK_INTERVAL_IN_SECONDS:-0} ))
  THIRD_PARTY_PCIE_CARD_DELL_DEFAULT_COOLING_RESPONSE_STATUS="Redfish refused this change (see the log)"
  print_error "This server exposes the third-party PCIe card cooling response over Redfish, but the change could not be made in $REDFISH_ATTEMPTS attempts, spread over about $REFUSED_OVER_SECONDS seconds. The last of them answered HTTP $REDFISH_LAST_WRITE_STATUS while $REDFISH_LAST_ERRAND_STAGE. Answers like that one describe a moment rather than a decision -- a busy iDRAC, a full configuration job queue, a request that never completed -- so they were retried rather than concluded from, and $MAXIMUM_REDFISH_ATTEMPTS attempts is where that stops. $REDFISH_MANUAL_INSTRUCTIONS"
  return 1
}

# The whole Redfish errand for the cooling response : find out whether the server has the setting, then
# put it into the wanted state. One entry point, so that the cycle the IPMI verdict is reached and every
# retry after it take exactly the same path.
# Usage : attempt_the_redfish_cooling_response "<wanted LFM mode>" "<Enabled|Disabled>"
#
# THE PROBE FAILING IS NOT AN ANSWER ABOUT THE SERVER. It was treated as one, and that put back the
# exact falsehood #374 was written to remove : an iDRAC whose HTTPS stack did not answer at that second
# -- reachable over IPMI, merely busy or briefly unreachable -- had its server reported as not having a
# setting it has, for the life of the container. So the same split the write uses applies here : an
# answer about the resource or the credentials settles it, a moment is tried again (#376)
function attempt_the_redfish_cooling_response() {
  # One budget for the whole errand, opened here and closed at the end whatever happened, so that no
  # later caller inherits a deadline that has nothing to do with it : graceful_exit() and supervisor.sh
  # reach set_the_cooling_response_over_redfish() on their own, with the short per-request timeout #414
  # sized against the deadline that kills them, and must keep it
  REDFISH_ERRAND_DEADLINE_IN_SECONDS=$(( SECONDS + REDFISH_REQUEST_TIMEOUT_IN_SECONDS ))
  REDFISH_ERRAND_STARTED_AT_MICROSECONDS=$(now_in_microseconds)

  local ERRAND_EXIT_CODE=0
  run_the_redfish_cooling_response_errand "$@" || ERRAND_EXIT_CODE=$?

  REDFISH_ERRAND_DEADLINE_IN_SECONDS=""

  return "$ERRAND_EXIT_CODE"
}

# The errand itself. Called only by attempt_the_redfish_cooling_response() above, which is what gives it
# its time budget -- and what makes sure the budget is closed again however this returns.
# Usage : run_the_redfish_cooling_response_errand "<wanted LFM mode>" "<Enabled|Disabled>"
#
# Not called in a subshell, and never to be : every global it sets -- the column's status, whether the
# question is settled, how many attempts have been made -- would be lost at that boundary
# The clock in microseconds, as one integer.
# Usage : NOW=$(now_in_microseconds)
# Returns : nothing at all where the shell has no EPOCHREALTIME, which callers must treat as "unknown"
#           rather than as zero
#
# EPOCHREALTIME is "seconds.microseconds" and its separator follows the LOCALE -- a comma under fr_FR,
# a dot under C -- so whichever it is gets removed rather than assumed, which leaves the whole reading
# in microseconds with no arithmetic on a decimal string
function now_in_microseconds() {
  local -r CLOCK="${EPOCHREALTIME:-}"

  [ -n "$CLOCK" ] || return 1

  printf '%s' "${CLOCK/[.,]/}"
}

# Whether this cycle's errand has already spent time a reader would notice.
# Usage : has_the_redfish_errand_spent_real_time
#
# The monitoring loop starts its CHECK_INTERVAL timer before a cycle's work and waits on it after, so a
# cycle costs max(CHECK_INTERVAL, the work) rather than the interval plus the work -- which is what makes
# CHECK_INTERVAL the period between two temperature readings rather than a pause added to however long
# one took. The gap between two runs of is_any_CPU_overheating() IS that cycle, and that check is the
# only thing that takes fans off the user's static speed when a CPU climbs.
#
# So the errand's steps stop here rather than running the next request in the same cycle. An iDRAC
# answering in milliseconds never trips it and the whole errand still happens at once, exactly as before ;
# one taking a second or more gets one request per cycle, which is the shape that keeps the rhythm (#444).
#
# Measured in MICROSECONDS, and that is the whole point rather than precision for its own sake. Written
# against SECONDS first, this asked whether the shell's whole-second counter had changed -- which it does
# whenever an errand straddles a second boundary, however fast it was. A healthy iDRAC answering in
# milliseconds was therefore split across cycles roughly whenever the boundary fell inside it : green
# here, red on the runner, and wrong in production for no gain. The case that caught it is
# test_a_healthy_idrac_still_does_the_whole_errand_in_one_cycle()
function has_the_redfish_errand_spent_real_time() {
  [ -n "${REDFISH_ERRAND_STARTED_AT_MICROSECONDS:-}" ] || return 1

  local NOW_IN_MICROSECONDS
  NOW_IN_MICROSECONDS=$(now_in_microseconds)

  # A shell without EPOCHREALTIME cannot answer this, and the safe answer is "no time spent" : the errand
  # then runs in one cycle, which is what it did before any of this
  [ -n "$NOW_IN_MICROSECONDS" ] || return 1

  [ $(( NOW_IN_MICROSECONDS - REDFISH_ERRAND_STARTED_AT_MICROSECONDS )) -ge "$REDFISH_ERRAND_STEP_PAUSE_IN_MICROSECONDS" ]
}

function run_the_redfish_cooling_response_errand() {
  local -r WANTED_LFM_MODE="$1"
  local -r REQUESTED_STATE="$2"

  # Asked once. A server that has already said where its attributes are, and which of its slots hold a
  # third-party card, is not asked again on the retries : that answer does not change while the container
  # runs, and re-asking spent a request per cycle on a question that had been answered
  if [ -n "$REDFISH_ATTRIBUTES_URI" ] || does_this_server_expose_the_cooling_response_over_redfish "$REDFISH_REQUEST_TIMEOUT_IN_SECONDS"; then
    IS_THE_COOLING_RESPONSE_DRIVEN_OVER_REDFISH=true

    if [ -z "$REDFISH_THIRD_PARTY_SLOTS" ]; then
      # The server has the setting and nothing to apply it to. Saying that is worth more than either
      # alternative : "not supported" would be false about the machine, and reporting it applied would be
      # false about what was done
      REDFISH_COOLING_RESPONSE_SETTLED=true
      THIRD_PARTY_PCIE_CARD_DELL_DEFAULT_COOLING_RESPONSE_STATUS="No third-party PCIe card to apply it to"
      print_warning "This server does not have the IPMI command for the third-party PCIe card cooling response, but it does have the setting, on $REDFISH_COOLING_RESPONSE_SLOT_COUNT PCIe slots over Redfish.
 None of them currently holds a third-party card, so there is nothing to apply DISABLE_THIRD_PARTY_PCIE_CARD_DELL_DEFAULT_COOLING_RESPONSE to. Dell's own airflow data covers the cards that are there.
 Nothing else changes : temperatures keep being read and logged every cycle"
      return 0
    fi

    if "$MONITORING_ONLY_MODE"; then
      REDFISH_COOLING_RESPONSE_SETTLED=true
      THIRD_PARTY_PCIE_CARD_DELL_DEFAULT_COOLING_RESPONSE_STATUS="Redfish (not applied: monitoring only mode)"
      return 0
    fi

    # The asking took long enough to be worth a cycle of its own. The writing waits for the next one
    # rather than being added to a cycle that has already run past its interval
    if ! "${IS_THE_REDFISH_WRITE_PLANNED:-false}" && has_the_redfish_errand_spent_real_time; then
      THIRD_PARTY_PCIE_CARD_DELL_DEFAULT_COOLING_RESPONSE_STATUS="$REDFISH_SLOW_ANSWER_STATUS"
      return 1
    fi

    apply_the_cooling_response_over_redfish "$WANTED_LFM_MODE" "$REQUESTED_STATE"
    return $?
  fi

  REDFISH_ATTEMPTS=$(( ${REDFISH_ATTEMPTS:-0} + 1 ))

  # Nothing was asked, because the request could not be made at all. There are two reasons for that and
  # they need different things from the reader, so they are told apart rather than both being called
  # local mode : redfish_request() returns without asking in local mode, and it also returns without an
  # answer when the HTTPS client it runs is not there or will not start. Saying "set IDRAC_HOST,
  # IDRAC_USERNAME and IDRAC_PASSWORD" to somebody who has set all three sends them to check
  # configuration that is correct, while the real cause goes unnamed (#429)
  if [ -z "$REDFISH_LAST_PROBE_STATUS" ]; then
    REDFISH_COOLING_RESPONSE_SETTLED=true
    if [ "$IDRAC_HOST" == "local" ]; then
      # In local mode the controller reaches the BMC through /dev/ipmi0 and is given no iDRAC address and
      # no credentials, so this says what is true -- the transport is missing -- rather than blaming a
      # server that may well have the setting
      THIRD_PARTY_PCIE_CARD_DELL_DEFAULT_COOLING_RESPONSE_STATUS="Not over IPMI (Redfish needs network mode)"

      # What switching modes would cost, said before it is suggested rather than discovered afterwards.
      #
      # "Nothing else changes" was printed unconditionally, and on a server whose CPUs are read from
      # lm-sensors it is false : in network mode that fallback is kept only where this container can be
      # SHOWN to be running on the server IDRAC_HOST names (issue #465), and where it cannot -- most often
      # because /sys/class/dmi/id/product_serial is unreadable from inside the container -- there would be
      # no CPU temperature at all and it would refuse to start. The reporter of issue #378 read this
      # warning, followed it, and lost the only mode his R510 runs in
      local WHAT_ELSE_CHANGES=" Nothing else changes : temperatures keep being read and logged every cycle"
      if [ "${CPU_TEMPERATURE_SOURCE_IN_USE:-ipmi}" == "lm-sensors" ]; then
        WHAT_ELSE_CHANGES=" Something else would change on this server, and it is the more important of the two : its iDRAC reports no readable CPU temperature, so the CPUs are being read from lm-sensors instead -- and in network mode that reading is kept only if this container can be SHOWN to be running on the very server IDRAC_HOST names, by its service tag matching the one the iDRAC reports. Where it cannot be shown -- most often because /sys/class/dmi/id/product_serial is not readable from inside the container -- this container would have no CPU temperature at all and would refuse to start. Local mode needs no such proof, and is the safer choice for this server ; leaving this parameter without effect is the cheaper of the two prices"
      fi

      # And what switching modes could WIN, which is the half #467 and #468 left behind. This line is
      # reached because the BMC refused "raw 0x30 0xce", and that refusal has two opposite causes it does
      # not tell apart : a server NEWER than the 13th generation, where Dell moved the setting to a
      # per-slot Redfish attribute, and a server OLDER than the ones that ever had it, where there is
      # nothing to reach over any transport. Saying only the first sends the second's owner to a mode
      # that has nothing for them -- which is what the R510 of issue #378 was told, twice, while its
      # iDRAC 6 has no Redfish at all. #173 deliberately retired guessing the generation from the model
      # name, so the container genuinely does not know which case this is : it must name both rather than
      # assert one, and REDFISH_MANUAL_INSTRUCTIONS has said the honest version on the network path all
      # along (issue #481)
      print_warning "This server refused the IPMI command for the third-party PCIe card cooling response. Two different things look like that from local mode, and the refusal does not say which. Dell moved this setting at the 14th generation to a per-slot attribute reachable over Redfish, which is HTTPS and therefore needs an iDRAC address and credentials -- and local mode has neither, reaching the BMC through /dev/ipmi0 instead. But a server older than the generations that ever had the setting refuses the very same command in the very same way, and on one of those there is nothing for network mode to reach either. Set IDRAC_HOST, IDRAC_USERNAME and IDRAC_PASSWORD to run this container in network mode if you want DISABLE_THIRD_PARTY_PCIE_CARD_DELL_DEFAULT_COOLING_RESPONSE to have an effect on a 14th generation server or newer ; on an older one the switch changes nothing here.$WHAT_ELSE_CHANGES"
      return 1
    fi

    # Addressed, credentialed, and still nothing was asked : the client did not run. The image installs
    # perl and libio-socket-ssl-perl for exactly this, so inside it this means a stripped or half-built
    # image ; run from a plain checkout, it means the host has no perl or no IO::Socket::SSL. Either way
    # it is about this machine rather than about the server, and no cycle will clear it
    THIRD_PARTY_PCIE_CARD_DELL_DEFAULT_COOLING_RESPONSE_STATUS="Not over IPMI (no HTTPS client to ask with)"
    print_error "This server does not have the IPMI command for the third-party PCIe card cooling response, and the Redfish request that would have replaced it could not be made at all : the HTTPS client did not run. That is perl with IO::Socket::SSL, which the image installs -- so in the published image this means a stripped or half-built one, and outside it, a host missing either. The iDRAC was never asked, so this says nothing about whether the server has the setting. $REDFISH_MANUAL_INSTRUCTIONS"
    return 1
  fi

  # Read, understood, and the answer is no : the attribute document is there and carries no per-slot
  # control at all. That is the one case where naming the server is the honest thing to do
  if [ "$REDFISH_LAST_PROBE_STATUS" == "200" ] || [ "$REDFISH_LAST_PROBE_STATUS" == "404" ]; then
    REDFISH_COOLING_RESPONSE_SETTLED=true
    THIRD_PARTY_PCIE_CARD_DELL_DEFAULT_COOLING_RESPONSE_STATUS="Not supported by this server"
    return 1
  fi

  if is_this_redfish_answer_a_verdict "$REDFISH_LAST_PROBE_STATUS"; then
    REDFISH_COOLING_RESPONSE_SETTLED=true
    THIRD_PARTY_PCIE_CARD_DELL_DEFAULT_COOLING_RESPONSE_STATUS="Redfish refused to answer (see the log)"
    print_error "This server does not have the IPMI command for the third-party PCIe card cooling response, and its Redfish interface answered HTTP $REDFISH_LAST_PROBE_STATUS when asked whether it has the setting instead. That answer is about these credentials or this request rather than about a moment the iDRAC was having, so it will not read differently on the next cycle and is not retried. Whether this server has the setting is therefore unknown rather than answered : check that IDRAC_USERNAME may read the iDRAC attributes. $REDFISH_MANUAL_INSTRUCTIONS"
    return 1
  fi

  if [ "$REDFISH_ATTEMPTS" -lt "$MAXIMUM_REDFISH_ATTEMPTS" ]; then
    THIRD_PARTY_PCIE_CARD_DELL_DEFAULT_COOLING_RESPONSE_STATUS="Cannot reach Redfish yet, retrying"
    return 1
  fi

  REDFISH_COOLING_RESPONSE_SETTLED=true
  local -r UNREACHED_OVER_SECONDS=$(( (REDFISH_ATTEMPTS - 1) * ${CHECK_INTERVAL_IN_SECONDS:-0} ))
  THIRD_PARTY_PCIE_CARD_DELL_DEFAULT_COOLING_RESPONSE_STATUS="Redfish could not be reached (see the log)"
  print_error "This server does not have the IPMI command for the third-party PCIe card cooling response, and its Redfish interface could not be reached to find out whether it has the setting instead : $REDFISH_ATTEMPTS attempts, i.e. over about $UNREACHED_OVER_SECONDS seconds, the last answering HTTP $REDFISH_LAST_PROBE_STATUS. This says nothing about the server, only about reaching it, so it is deliberately NOT reported as a server without the setting. $REDFISH_MANUAL_INSTRUCTIONS"
  return 1
}

# Whether this server has been seen to refuse fan control outright, in which case the controller stops
# sending it. The fan control profile functions at the top of this file are the ones that stop on it ;
# graceful_exit() and fan_control_comment_clause() only read it to word what they report.
# Usage : has_the_server_refused_fan_control
#
# The default matters, and the supervisor is why. functions.sh is also sourced by the healthcheck, which
# sends no fan control command at all, by the test harness, and by supervisor.sh, which sends exactly one
# -- the hand-back of apply_Dell_default_fan_control_profile(), on the path issues #188 and #249 exist
# for -- from a process that never watched a single answer and therefore never reached a verdict. Left
# undefined there, the guard would read empty and the safety net would skip the one command it exists to
# send. Nowhere the verdict was never made can be a place where it was made against the server
function has_the_server_refused_fan_control() {
  ! "${IS_FAN_CONTROL_SUPPORTED:-true}"
}

# Read a refused fan control command and, if the server itself refused it, record that it is not worth
# sending again and say so once.
# Usage : note_that_the_server_refuses_fan_control "$IPMITOOL_STDERR"
# Returns : IS_FAN_CONTROL_SUPPORTED, and 0 if the verdict was reached on this call
#
# Two conditions, and the second is the one that keeps this safe. A refusal only settles anything while
# nothing has ever been accepted : once a fan control command has landed, the fans are the controller's
# and a later refusal is a failure to give them back rather than a server that never let them go. Giving
# up there would leave them pinned at the user's speed with nobody raising them, which is the accident
# this whole container exists to avoid
function note_that_the_server_refuses_fan_control() {
  local -r IPMITOOL_STDERR="$1"

  if "${HAS_FAN_CONTROL_EVER_BEEN_ACCEPTED:-false}"; then
    return 1
  fi

  if ! does_the_server_lack_this_command "$IPMITOOL_STDERR" && ! does_the_command_need_a_higher_privilege_level "$IPMITOOL_STDERR"; then
    return 1
  fi

  IS_FAN_CONTROL_SUPPORTED=false

  print_warning "This server refused fan control, so the container will stop asking and keep reading temperatures instead.
 Its fans are not left in an unknown state : the command that was refused is the one that takes them away from Dell's own dynamic fan control profile, so they never left it.
 Two things answer like this, and the completion code does not say which. Dell removed these commands from the 14th generation on -- an iDRAC 9 refuses them from firmware 3.34.34.34 onwards, and an iDRAC 10 has never had them -- and an iDRAC also refuses them to an account that is not an Administrator. This iDRAC reports firmware version ${IDRAC_FIRMWARE_VERSION:-unknown}.
 If your iDRAC is one that used to accept them, check the privilege level of IDRAC_USERNAME before concluding that the firmware is the reason. The README's \"iDRAC version\" section covers both.
 Nothing else changes : temperatures keep being read and logged every cycle, as MONITORING_ONLY_MODE would"
}

# Whether the server has already been told about the broadcast fan selector it rejects, so that it is
# explained the once rather than on every cycle for a settled server.
#
# Set by note_that_the_server_rejects_the_broadcast_fan_selector() below, and cleared in
# apply_user_fan_control_profile() on the one answer that ends the episode it describes : a broadcast
# command that lands. The explanation names a state -- fans taken, speed refused both ways, fans handed
# back to Dell -- and a server that accepts 0xff is no longer in it, so a later return to that state is
# explained again rather than reported as a bare completion code (issues #397 and #425). Once per
# episode, never once per check : reaching the clear means the server's answer CHANGED
HAS_THE_BROADCAST_FAN_SELECTOR_REJECTION_BEEN_REPORTED=false

# Read a refused fan speed command and, if the server refused it over its data bytes, explain the one
# thing that answers like this and say it once.
# Usage : note_that_the_server_rejects_the_broadcast_fan_selector "$IPMITOOL_STDERR" ["$DECIMAL_FAN_SPEED"]
# Returns : 0 if this call is the one that explained it
#
# This deliberately reaches NO verdict and stops nothing being sent. It is the counterpart of
# note_that_the_server_refuses_fan_control() for the other completion code, and the difference between
# the two is the whole point : 0xc1, 0xd4 and 0xd5 are a server saying the command is not its to run,
# while 0xcc is a server that has the command, ran it, and refused an argument. Giving up on the second
# would stop the controller sending a command the server does have.
#
# What it says instead is the state the fans are actually in, which is the part a raw ipmitool line
# repeated every 60 seconds does not. Only the second of the two commands failed here : the first one
# has already taken the fans away from Dell's own dynamic fan control profile, and the speed that was
# supposed to follow it never landed. The fans are therefore on neither profile -- not Dell's, and not
# the user's -- which is exactly the shape of "too low with nobody raising them" reported in issue #378
#
# /!\ Reached only once set_the_fan_speed_on_each_fan_individually() has ALSO failed. A server that
# refuses the broadcast selector and accepts its fans one at a time never gets here -- it is handled,
# not reported -- so this message describes a server that refused the speed both ways, and must not
# suggest that addressing the fans individually is still worth trying
function note_that_the_server_rejects_the_broadcast_fan_selector() {
  local -r IPMITOOL_STDERR="$1"
  local -r TARGET_DECIMAL_FAN_SPEED="${2:-$DECIMAL_FAN_SPEED}"

  if ! does_the_server_reject_this_data_field "$IPMITOOL_STDERR"; then
    return 1
  fi

  if "$HAS_THE_BROADCAST_FAN_SELECTOR_REJECTION_BEEN_REPORTED"; then
    return 1
  fi

  HAS_THE_BROADCAST_FAN_SELECTOR_REJECTION_BEEN_REPORTED=true

  print_warning "This server took the command that puts its fans under manual control, then refused the one that sets their speed, over one of its arguments rather than over the command itself (completion code 0xcc, \"invalid data field in request\").
 Its fans have therefore been handed back to Dell's own dynamic fan control profile, which is the only state this container can both reach and describe : they had already left it when the command that takes them landed, and the speed of $TARGET_DECIMAL_FAN_SPEED% meant to replace it never arrived, so they were running at a duty nothing here can read back (issue #389).
 Both ways of asking were refused. The speed is normally addressed to every fan at once with the selector 0xff, and an 11th generation iDRAC6 refuses that while accepting the very same command addressed to one fan at a time (issue #378) -- so the fans were then asked individually, walking upwards from 0x00, and this server refused that too. The selector is therefore not what stands in the way here.
 This container cannot make this server quieter, and will keep saying so rather than appearing to. Setting MONITORING_ONLY_MODE=true stops it trying at all and keeps the temperatures logged, which is the same outcome with a quieter log.
 If your server answers this, the output of \"ipmitool -I lanplus -H <iDRAC IP address> -U <iDRAC username> -P <iDRAC password> sdr type fan\" on issue #378 would help work out what it wants instead"
}

# Prepare traps in case of container exit
function graceful_exit() {
  # Run once, whatever arrives afterwards. Bash runs a trap handler again on every signal it catches, so
  # a second stop request landing WHILE this one is being honoured re-enters it : the IPMI commands go
  # out twice and the log says the container stopped twice. The commands are idempotent and the log line
  # is not, which is the distinction supervisor.sh already draws about applying the profile twice.
  #
  # Not hypothetical : a second Ctrl-C does it, and supervisor.sh asks twice on purpose, the first
  # request being the one that is sometimes swallowed (#188, #249, #443). The handler survives that
  # loss, which is why asking again works and why this guard is what makes it safe
  if "${HAS_THE_GRACEFUL_EXIT_STARTED:-false}"; then
    return 0
  fi
  HAS_THE_GRACEFUL_EXIT_STARTED=true

  if "$MONITORING_ONLY_MODE"; then
    print_warning_and_exit "Container stopped (monitoring only mode, no fan control profile was ever applied)"
  fi

  apply_Dell_default_fan_control_profile

  # Reset third-party PCIe card cooling response to Dell default depending on the user's choice at
  # startup. This is deliberately NOT gated on whether the server was seen to accept the command
  # earlier : the controller gives up on a command refused several cycles in a row, and if it gave up
  # for the wrong reason — an iDRAC that was being reset, a network outage — skipping the reset here
  # would leave the server on the user's setting for good. One refused command on the way out costs
  # nothing; a setting left behind on a server nothing is monitoring any more does
  if ! "$KEEP_THIRD_PARTY_PCIE_CARD_COOLING_RESPONSE_STATE_ON_EXIT"; then
    # Over whichever transport it was driven. On a 14th generation server the IPMI command below is the
    # one the BMC answered "invalid command" to on the first cycle, so sending it again would undo
    # nothing : what has to be put back is the per-slot Redfish attribute this container wrote. The
    # short timeout is the point -- this runs after the fans are already safe, but still inside Docker's
    # ten second stop grace period, and a container killed for taking too long to stop would be worse
    # than a cooling response left as the user set it
    if "${IS_THE_COOLING_RESPONSE_DRIVEN_OVER_REDFISH:-false}"; then
      set_the_cooling_response_over_redfish "Automatic" "$REDFISH_EXIT_REQUEST_TIMEOUT_IN_SECONDS" \
        || print_error "Could not hand the third-party PCIe card cooling response back to Dell's default over Redfish. $REDFISH_MANUAL_INSTRUCTIONS"
    else
      enable_third_party_PCIe_card_Dell_default_cooling_response
    fi
  fi

  # Nothing was handed back on a server that never let anything be taken, and saying otherwise would be
  # the same lie as naming a profile the server is not running. The verdict itself only holds while no
  # fan control command has ever been accepted, so there is no state left behind for this line to hide
  if has_the_server_refused_fan_control; then
    print_warning_and_exit "Container stopped (this server refused fan control, so no profile was ever applied and its fans never left Dell's own dynamic fan control profile)"
  fi

  print_warning_and_exit "Container stopped, Dell default dynamic fan control profile applied for safety"
}

# Helps debugging when people are posting their output
function get_Dell_server_model() {
  local IPMI_FRU_content
  # FRU stands for "Field Replaceable Unit". Capture stderr too so a failed IPMI connection can be reported instead of silently discarded
  IPMI_FRU_content=$(ipmitool -I $IDRAC_LOGIN_STRING fru 2>&1)
  local -r ipmitool_exit_code=$?

  # The server is the builtin FRU device (ID 0). "ipmitool fru" describes every FRU device on the bus,
  # and all the others are parts rather than the server : a populated power supply fills these very same
  # fields with its own manufacturer and its own product name.
  #
  # Reading the whole inventory and taking the first match (issue #319) is right only as long as the
  # builtin device fills the field itself. When it does not, the first match silently comes from
  # whichever device is listed next, so a server declaring no manufacturer of its own gets identified by
  # its power supply's brand -- and a non-Dell server carrying a Dell branded power supply then passes
  # the caller's "is this a Dell?" test, which exists to keep Dell's raw commands away from hardware
  # that is not Dell. Narrowing the search to the builtin device's own section closes that.
  #
  # An inventory that labels no builtin device is read whole, exactly as before, rather than not at all
  # Deliberately NOT local : is_this_container_running_on_the_controlled_server() reads the serial number
  # out of this very section afterwards, rather than spending a second "ipmitool fru" round trip on the
  # same answer -- and reading it from here is what makes it describe the builtin FRU device, the same one
  # the model came from, instead of a power supply that fills these fields with its own (issue #465)
  FRU_SERVER_SECTION=$(echo "$IPMI_FRU_content" | awk '
    /^FRU Device Description/ { inside = ($0 ~ /Builtin FRU Device/); next }
    inside')
  if [ -z "$FRU_SERVER_SECTION" ]; then
    FRU_SERVER_SECTION="$IPMI_FRU_content"
  fi

  # First match only within that section too : one device cannot sensibly report the field twice, but a
  # whole-inventory fallback above would otherwise bring the parts back in
  # Trimmed as it is read. A FRU field is fixed length and BMCs pad it, so an untrimmed value carries
  # its padding into every message that prints it -- issue #378's R510 reported "PowerEdge R510   " and
  # its refusal read "...from DELL PowerEdge R510 , and every PowerEdge...". awk does the trimming so
  # that this stays one command substitution per statement
  SERVER_MANUFACTURER=$(echo "$FRU_SERVER_SECTION" | grep "Product Manufacturer" | awk -F ': ' '{gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit}')
  SERVER_MODEL=$(echo "$FRU_SERVER_SECTION" | grep "Product Name" | awk -F ': ' '{gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit}')

  # Check if SERVER_MANUFACTURER is empty, if yes, assign value based on "Board Mfg"
  if [ -z "$SERVER_MANUFACTURER" ]; then
    SERVER_MANUFACTURER=$(echo "$FRU_SERVER_SECTION" | tr -s ' ' | grep "Board Mfg :" | awk -F ': ' '{gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit}')
  fi

  # Check if SERVER_MODEL is empty, if yes, assign value based on "Board Product"
  if [ -z "$SERVER_MODEL" ]; then
    SERVER_MODEL=$(echo "$FRU_SERVER_SECTION" | tr -s ' ' | grep "Board Product :" | awk -F ': ' '{gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit}')
  fi

  # Whether the server could be identified is the reliable signal here, not ipmitool's
  # exit code : "ipmitool fru" walks every FRU device and returns non-zero as soon as a
  # single one of them fails to read, which is the normal state of healthy hardware.
  # An unpopulated drive backplane or PSU bay answers "Device not present (Timeout)"
  # while the builtin FRU device (ID 0) still returns the manufacturer and the model, so
  # exiting on the exit code alone refused to start on servers that were perfectly fine.
  # The FRU walk is a property of the inventory and not of the transport, so "-I open"
  # and "-I lanplus" were refused alike.
  #
  # The failure #103 asked to catch is total rather than partial, so gating on the
  # identification keeps catching it : a session that cannot be opened returns no
  # inventory at all, both fields above stay empty and the error below still fires
  if [ -n "$SERVER_MANUFACTURER" ] || [ -n "$SERVER_MODEL" ]; then
    return 0
  fi

  # Only mention the exit code when there is one to report : an inventory that came back
  # empty from a call that succeeded is not a failed call, and "exited with code 0" inside
  # a connection error would contradict itself
  local IPMITOOL_REPORT="ipmitool said: $IPMI_FRU_content"
  if [ $ipmitool_exit_code -ne 0 ]; then
    IPMITOOL_REPORT="ipmitool exited with code $ipmitool_exit_code and said: $IPMI_FRU_content"
  fi

  # Local mode never sends a username nor a password -- it talks to the Docker host's own
  # BMC through the exposed IPMI device -- so naming those two parameters there would send
  # the user to correct something the connection does not even use
  if [[ "$IDRAC_HOST" == "local" ]]; then
    print_configuration_error_and_exit "IDRAC_HOST" "$IDRAC_HOST" \
      "an IPMI device the host's own BMC answers on. Nothing could be read from it, so the server could not be identified. IDRAC_USERNAME and IDRAC_PASSWORD are not used in local mode, so they are not what to check here. $IPMITOOL_REPORT" \
      "Check that the device exposed with \"--device=\" is your server's IPMI device and that its
kernel modules (\"ipmi_devintf\", \"ipmi_si\") are loaded on the Docker host, then start the
container again. Alternatively, set IDRAC_HOST to your iDRAC's address to use network mode instead." \
      "false"
  fi

  # The one refusal a restart can genuinely clear, and the only one that must not claim otherwise : a
  # BMC that was resetting, an iDRAC still booting or a network that was down all answer on the next
  # attempt without anybody correcting anything, and the restart policy is what carries that user
  # through. It is also the escalation MAXIMUM_IPMI_UNREACHABLE_DURATION relies on once the loop is
  # running, and the README already tells its readers to run under a restart policy because of it
  print_configuration_error_and_exit "IDRAC_HOST / IDRAC_USERNAME / IDRAC_PASSWORD" "$IDRAC_HOST" "credentials that can open an IPMI session. $IPMITOOL_REPORT" "" "false"
}

# Read the firmware version the iDRAC reports about itself, for the startup log.
# Usage : get_iDRAC_firmware_version
# Returns : IDRAC_FIRMWARE_VERSION, or "unknown" when the iDRAC reported none
#
# Also helps debugging when people are posting their output : the firmware version is the first thing
# asked for on every report about fan control not being applied, and it was the one thing about the
# server this container never printed.
#
# "ipmitool mc info" reports two numbers where Dell's own firmware bundles carry four -- an iDRAC 9 on
# 6.10.30.00 answers "6.10" -- and that is a property of IPMI rather than of Dell : the Get Device ID
# response spends one byte on the major version and one on the minor one, and leaves the rest to a
# vendor-specific auxiliary field this does not try to decode. Two numbers are enough for what this is
# for, which is a log line a human reads, and the exact build is one "racadm getversion" away for
# anyone who needs it.
#
# /!\ What it is NOT for is deciding whether this server accepts fan control. Nothing here compares the
# version against 3.34.34.34, because the numbering restarted at 1.x with the iDRAC 10 of the 17th
# generation : every comparison that reads "below 3.34.34.34, so the commands are there" calls the
# newest hardware Dell makes the oldest. The controller settles that question the way it settles every
# other one, by sending the command and reading the answer
function get_iDRAC_firmware_version() {
  local IPMI_MC_INFO
  # stderr is discarded : this is a read-only diagnostic call, some iDRAC firmwares print a harmless
  # protocol warning on every call, and a version that could not be read is reported as unknown rather
  # than turned into an error. Nothing the controller does depends on it
  IPMI_MC_INFO=$(ipmitool -I $IDRAC_LOGIN_STRING mc info 2>/dev/null)

  IDRAC_FIRMWARE_VERSION=$(echo "$IPMI_MC_INFO" | grep -m 1 "Firmware Revision" | awk -F ':' '{print $2}' | tr -d '[:space:]')

  if [ -z "$IDRAC_FIRMWARE_VERSION" ]; then
    IDRAC_FIRMWARE_VERSION="unknown"
  fi
}

# Settle the width of the "Active fan speed profile" column, which the header and the rows both lay
# themselves out from. It depends only on MONITORING_ONLY_MODE, fixed for the container's lifetime, so it
# is resolved once at startup rather than per row -- and, coming from one place, the header and the rows
# cannot end up reserving different widths for the same column, which is the defect this exists to close
# Usage : resolve_fan_control_profile_column_width
# Returns : TABLE_FAN_CONTROL_PROFILE_COLUMN_WIDTH
function resolve_fan_control_profile_column_width() {
  if "$MONITORING_ONLY_MODE"; then
    TABLE_FAN_CONTROL_PROFILE_COLUMN_WIDTH=$MONITORING_ONLY_MODE_FAN_CONTROL_PROFILE_COLUMN_WIDTH
  else
    TABLE_FAN_CONTROL_PROFILE_COLUMN_WIDTH=$FAN_CONTROL_PROFILE_COLUMN_WIDTH
  fi
}

# Centre a column heading in a column of the given width, the odd character going to the left, which is the
# convention the "Temperatures" banner already follows. Written into a named variable like
# set_log_timestamp() does, rather than echoed, so that no subshell is paid for a string this short.
#
# Centred rather than right-aligned : the values below are right-aligned, but the monitoring only mode
# profile column is 71 characters wide, and a heading flush against its right edge would drift away from
# the heading on its left. This is also what the table has always displayed
# Usage : center_column_heading HEADING_VARIABLE "Heading" $COLUMN_WIDTH
function center_column_heading() {
  local -r TARGET_VARIABLE_NAME="$1"
  local -r HEADING="$2"
  local -r COLUMN_WIDTH="$3"

  local -r LEFT_PADDING_WIDTH=$(( (COLUMN_WIDTH - ${#HEADING} + 1) / 2 ))
  local -r RIGHT_PADDING_WIDTH=$(( COLUMN_WIDTH - ${#HEADING} - LEFT_PADDING_WIDTH ))

  printf -v "$TARGET_VARIABLE_NAME" '%*s%s%*s' "$LEFT_PADDING_WIDTH" '' "$HEADING" "$RIGHT_PADDING_WIDTH" ''
}

# Builds the two header lines of the temperatures table, sized for the CPUs actually detected
# Usage : build_header $CPU_COLUMN_CONTENT_WIDTH ["CPU 1" "CPU 2" ...]
#
# No label at all is a valid table : monitoring only mode runs on a server exposing no processor
# entity, and its inlet and exhaust are still worth logging. The banner then spans "Inlet  Exhaust",
# which is the width of its own title, so it comes out with no dashes on either side rather than
# mis-sized
function build_header() {
  if (( $# < 1 )); then
    print_error "build_header() requires a column content width"
    return 1
  fi

  # The one width that does not arrive as an argument : the rows read it too, and threading it through the
  # seven parameters print_temperature_array_line() already takes would be worse than naming it once. Left
  # unresolved it would pad to nothing and misalign every row silently, so it is refused here instead --
  # this runs once, at startup, and the caller turns a refusal into a container that stops
  if [ -z "$TABLE_FAN_CONTROL_PROFILE_COLUMN_WIDTH" ]; then
    print_error "build_header() needs the fan control profile column width, resolve_fan_control_profile_column_width() has not run"
    return 1
  fi

  # Prefixed with LOCAL_ like in print_temperature_array_line() : the caller stores this width in a
  # readonly global of the obvious name, and a local shadowing it would be refused by bash
  local -r LOCAL_CPU_COLUMN_CONTENT_WIDTH="$1"
  shift
  local -r -a CPU_LABELS=("$@")

  # The banner spans the whole temperatures section, from the "I" of "Inlet" to the "t" of "Exhaust" :
  # "Inlet" (5) and its trailing space, then one column per CPU (its content plus a space on each side),
  # then the space preceding "Exhaust" (7). Hence the fixed 5 + 1 + 1 + 7 = 14
  local -r TITLE=" Temperatures "
  local -r BANNER_WIDTH=$(( ${#CPU_LABELS[@]} * (LOCAL_CPU_COLUMN_CONTENT_WIDTH + 2) + 14 ))
  local -r NUMBER_OF_LEFT_DASHES=$(( (BANNER_WIDTH - ${#TITLE} + 1) / 2 ))
  local -r NUMBER_OF_RIGHT_DASHES=$(( BANNER_WIDTH - ${#TITLE} - NUMBER_OF_LEFT_DASHES ))

  local LEFT_DASHES RIGHT_DASHES
  printf -v LEFT_DASHES '%*s' "$NUMBER_OF_LEFT_DASHES" ''
  printf -v RIGHT_DASHES '%*s' "$NUMBER_OF_RIGHT_DASHES" ''

  # 21 leading spaces : the date column (19) plus the two spaces separating it from the inlet column
  local header
  printf -v header '%21s' ''
  header+="${LEFT_DASHES// /-}${TITLE}${RIGHT_DASHES// /-}"$'\n'
  header+='    Date & time      Inlet '

  # Each CPU label is right-aligned in the shared column width, so that a label wider than a reading
  # widens every column consistently instead of shifting the ones on its right
  local CPU_LABEL
  for CPU_LABEL in "${CPU_LABELS[@]}"; do
    header+=$(printf ' %*s ' "$LOCAL_CPU_COLUMN_CONTENT_WIDTH" "$CPU_LABEL")
  done

  # Padded to the very widths the rows print into, so that a heading keeps sitting above its own values
  # instead of the rows overflowing a header that reserved less
  local FAN_CONTROL_PROFILE_HEADING COOLING_RESPONSE_HEADING
  center_column_heading FAN_CONTROL_PROFILE_HEADING 'Active fan speed profile' "$TABLE_FAN_CONTROL_PROFILE_COLUMN_WIDTH"
  center_column_heading COOLING_RESPONSE_HEADING 'Third-party PCIe card Dell default cooling response' "$COOLING_RESPONSE_COLUMN_WIDTH"

  header+=" Exhaust  ${FAN_CONTROL_PROFILE_HEADING}  ${COOLING_RESPONSE_HEADING}  Comment"
  printf "%s" "$header"
}

function print_temperature_array_line() {
  local -r LOCAL_CPU_COLUMN_CONTENT_WIDTH="$1"
  local -r LOCAL_INLET_TEMPERATURE="$2"
  local -r LOCAL_CPUS_TEMPERATURES="$3"
  local -r LOCAL_EXHAUST_TEMPERATURE="$4"
  local -r LOCAL_CURRENT_FAN_CONTROL_PROFILE="$5"
  local -r LOCAL_THIRD_PARTY_PCIE_CARD_DELL_DEFAULT_COOLING_RESPONSE_STATUS="$6"
  local -r LOCAL_COMMENT="$7"

  # Creating an array from the string
  local -r CPUs_temperatures_array=(${LOCAL_CPUS_TEMPERATURES//;/ })
  # Declared like its neighbours : functions.sh is sourced into the entry point, so a loop counter left
  # undeclared here lands in the container's main shell, and this function runs on every cycle
  local temperature

  local TIMESTAMP FORMATTED_TEMPERATURE
  set_log_timestamp TIMESTAMP
  FORMATTED_TEMPERATURE=$(format_temperature_for_display "$LOCAL_INLET_TEMPERATURE")
  printf "%19s  %s°C " "$TIMESTAMP" "$FORMATTED_TEMPERATURE"
  # Itération sur les températures dans le tableau.
  # Only the number is padded, never the assembled "NNN°C" string : the container runs in the POSIX
  # locale (the Dockerfile sets no LANG), where "°" is two bytes, so printf-padding the whole cell would
  # count it as two columns and shift the table by one character per CPU
  for temperature in "${CPUs_temperatures_array[@]}"; do
    printf " %s°C " "$(format_temperature_for_display "$temperature" "$((LOCAL_CPU_COLUMN_CONTENT_WIDTH - 2))")"
  done

  # Exhaust goes through the same formatter as the other three temperature columns, so that a reading
  # that failed on this cycle shows the "-" placeholder rather than an empty column reading as "°C"
  printf " %5s°C  %*s  %*s  %s\n" "$(format_temperature_for_display "$LOCAL_EXHAUST_TEMPERATURE")" "$TABLE_FAN_CONTROL_PROFILE_COLUMN_WIDTH" "$LOCAL_CURRENT_FAN_CONTROL_PROFILE" "$COOLING_RESPONSE_COLUMN_WIDTH" "$LOCAL_THIRD_PARTY_PCIE_CARD_DELL_DEFAULT_COOLING_RESPONSE_STATUS" "$LOCAL_COMMENT"
}

# Stamp the current local time into the named variable, in the format every logged line starts with.
# Usage : set_log_timestamp TIMESTAMP
#
# bash's own strftime rather than $(date ...). A command substitution expanded alongside another one in
# the same statement is what lets a SIGTERM delivered at that instant leave bash's parser mid-expansion:
# the trap command string is then parsed with that state still open, fails, and graceful_exit never runs,
# leaving the fans on the user's static speed (issue #188). It also saves a fork per logged line
function set_log_timestamp() {
  printf -v "$1" '%(%d-%m-%Y %T)T' -1
}

# Formats a temperature reading as a right-aligned decimal number of the given width (3 by default).
# Falls back to "-" instead of letting printf %d crash when the reading is empty, a placeholder ("-"),
# or has a leading zero that would otherwise be misinterpreted as an invalid octal number (e.g. "09").
# Sub-zero readings are values in their own right, not invalid ones, so they keep their sign
# Usage : format_temperature_for_display "$VALUE" [$WIDTH]
function format_temperature_for_display() {
  local -r VALUE="$1"
  local -r WIDTH="${2:-3}"
  if is_temperature_reading_valid "$VALUE"; then
    printf '%*d' "$WIDTH" "$(normalize_decimal_value "$VALUE")"
  else
    printf '%*s' "$WIDTH" "-"
  fi
}

# Returns 0 (true) if the given temperature reading is usable, i.e. an integer.
# A missing sensor, a transient IPMI parsing glitch or an "ns"/"Disabled" sensor all yield something
# that isn't.
#
# A sub-zero reading is a value in its own right rather than an unusable one : Dell rates the PowerEdge
# line down to -5°C, so an unheated room produces one in normal operation
function is_temperature_reading_valid() {
  [[ "$1" =~ ^-?[0-9]+$ ]]
}

# Checks whether any of the detected CPUs needs the Dell default fan control profile.
# Returns 0 (true) if at least one does, and fills OVERHEATING_CPUS_AND_TEMPERATURES with the
# "label temperature" pairs build_fan_control_fallback_comment() expects, so the log line can tell the
# user which CPU triggered the switch and whether it was too hot or simply unreadable.
#
# Every detected CPU is evaluated, not just the first two : on a 4-socket server (R930, R830...) CPU 3
# and CPU 4 used to be read by nobody, so they could cross the threshold while the controller happily
# kept the user's low fan speed running.
#
# Like the per-CPU checks it replaces, it deliberately returns true both when a CPU is genuinely too hot
# and when its reading is unusable, so an unverifiable temperature still falls back to Dell's profile
# instead of crashing (bash's "-gt" throws "unary operator expected" on empty/non-numeric input) or
# silently running the low user fan speed on unverified data. The same goes for an unusable threshold,
# the comparison having two operands and only one of them having been guarded until now
function is_any_CPU_overheating() {
  OVERHEATING_CPUS_AND_TEMPERATURES=()

  # The threshold is the comparison's other operand, and "-gt" fails the same way on either side : on a
  # value it cannot parse the test returns non-zero, which reads as "not overheating" -- the one answer
  # that leaves a hot CPU running on the user's low static fan speed. It is therefore checked like the
  # readings are, and normalized once here rather than per CPU, an empty result meaning "unusable".
  # Dell_iDRAC_fan_controller.sh resolves and validates the threshold before the monitoring loop starts
  # and then makes it readonly, so this is not reachable from the container : it is what keeps the answer
  # safe on its own terms instead of by depending on a check living in another file (see issue #218)
  local NORMALIZED_CPU_TEMPERATURE_THRESHOLD=""
  if is_temperature_reading_valid "$CPU_TEMPERATURE_THRESHOLD"; then
    NORMALIZED_CPU_TEMPERATURE_THRESHOLD=$(normalize_decimal_value "$CPU_TEMPERATURE_THRESHOLD")
  fi

  local INDEX CPU_TEMPERATURE
  for INDEX in "${!DETECTED_CPU_TEMPERATURES[@]}"; do
    CPU_TEMPERATURE="${DETECTED_CPU_TEMPERATURES[INDEX]}"
    if [ -z "$NORMALIZED_CPU_TEMPERATURE_THRESHOLD" ] || ! is_temperature_reading_valid "$CPU_TEMPERATURE" || [ "$(normalize_decimal_value "$CPU_TEMPERATURE")" -gt "$NORMALIZED_CPU_TEMPERATURE_THRESHOLD" ]; then
      # The label is taken from the table's own labels rather than rebuilt here, so that the CPU named
      # in the comment is always the one whose column shows the reading that triggered it. It falls back
      # to the position rather than to an empty string, so that a comment naming no CPU at all can never
      # be the thing a user has to diagnose an overheat with
      OVERHEATING_CPUS_AND_TEMPERATURES+=("${DETECTED_CPU_LABELS[INDEX]:-CPU $((INDEX + 1))}" "$CPU_TEMPERATURE")
    fi
  done

  # Not being able to read a single CPU means nothing can be verified, so fail safe rather than trust
  # the absence of data. Reached on every cycle in monitoring only mode on a server reporting no CPU at
  # all -- where it costs nothing, that mode driving no fan -- and by a caller getting here before any
  # detection ran. Every other mode refuses to start on such a server rather than arrive here
  if (( ${#DETECTED_CPU_TEMPERATURES[@]} == 0 )); then
    return 0
  fi

  (( ${#OVERHEATING_CPUS_AND_TEMPERATURES[@]} > 0 ))
}

# Whether what is_any_CPU_overheating() just flagged can be waited out rather than acted on at once : every
# CPU it flagged was flagged for a reading that could not be used, none for being too hot, the threshold
# itself is usable, and at least one CPU was read. Reads OVERHEATING_CPUS_AND_TEMPERATURES, which
# is_any_CPU_overheating() fills, and DETECTED_CPU_TEMPERATURES, so it is only meaningful right after it.
#
# A server on which no CPU at all can be read is never waited out : there is nothing left to say the
# machine is fine, which is the only thing the wait relies on (issue #569)
# Usage : are_the_flagged_CPUs_only_unreadable
# Returns : 0 if the flagged CPUs can be waited for, 1 if the fans must go back to Dell now
function are_the_flagged_CPUs_only_unreadable() {
  is_temperature_reading_valid "$CPU_TEMPERATURE_THRESHOLD" || return 1
  (( ${#OVERHEATING_CPUS_AND_TEMPERATURES[@]} > 0 )) || return 1

  local INDEX
  for ((INDEX = 1; INDEX < ${#OVERHEATING_CPUS_AND_TEMPERATURES[@]}; INDEX += 2)); do
    if is_temperature_reading_valid "${OVERHEATING_CPUS_AND_TEMPERATURES[INDEX]}"; then
      return 1
    fi
  done

  local CPU_TEMPERATURE
  for CPU_TEMPERATURE in "${DETECTED_CPU_TEMPERATURES[@]}"; do
    if is_temperature_reading_valid "$CPU_TEMPERATURE"; then
      return 0
    fi
  done
  return 1
}

# Whether the wait for an unreadable CPU, begun at STARTED_AT, is over at NOW. Both are values of bash's
# SECONDS, which counts from the shell's start and does not move with the wall clock, so an NTP step
# during the wait can neither cut it short nor stretch it. Taken as arguments rather than read here, so
# that a test can say what time it is
# Usage : has_the_unreadable_CPU_grace_period_ended $NOW $STARTED_AT
# Returns : 0 once UNREADABLE_CPU_GRACE_PERIOD_IN_SECONDS have passed, 1 before
function has_the_unreadable_CPU_grace_period_ended() {
  local -r NOW="$1"
  local -r STARTED_AT="$2"

  (( NOW - STARTED_AT >= UNREADABLE_CPU_GRACE_PERIOD_IN_SECONDS ))
}

# The comment of the cycle on which a wait for an unreadable CPU begins.
# Usage : build_unreadable_CPU_grace_comment "$LABEL" "$TEMPERATURE" ["$LABEL" "$TEMPERATURE"...]
# (the pairs is_any_CPU_overheating() collects in OVERHEATING_CPUS_AND_TEMPERATURES)
function build_unreadable_CPU_grace_comment() {
  local -a LABELS=()
  while (( $# >= 2 )); do
    LABELS+=("$1")
    shift 2
  done

  local ENUMERATION
  ENUMERATION=$(join_with_and "${LABELS[@]}")
  local SUBJECT="$ENUMERATION temperature could not be read"
  if (( ${#LABELS[@]} > 1 )); then
    SUBJECT="$ENUMERATION temperatures could not be read"
  fi

  echo "$SUBJECT, fan speed kept and the reading retried every ${UNREADABLE_CPU_RETRY_INTERVAL_IN_SECONDS}s, Dell default dynamic fan control profile applied if it is still unreadable after ${UNREADABLE_CPU_GRACE_PERIOD_IN_SECONDS}s"
}

# The highest reading among every detected CPU, whichever position it is at and however many CPUs the
# server has -- unlike the two-CPU-only design this feature was first proposed with, this
# reduces over the whole DETECTED_CPU_TEMPERATURES array, the same one is_any_CPU_overheating() reads,
# so a 4-socket server (R930, R830...) is driven by its hottest CPU and not only its first one.
# An unreadable or non-numeric reading is skipped rather than treated as the hottest : is_any_CPU_overheating()
# already falls back to Dell's default profile the moment one CPU can't be read, so this is never asked
# to decide a ramp speed off a value it could not trust in the first place -- it only has to pick the
# highest among the ones that remain
# Usage : hottest_detected_CPU_temperature
# Returns : the highest reading, or empty if none of the detected CPUs has a readable one
function hottest_detected_CPU_temperature() {
  local HOTTEST=""
  local CPU_TEMPERATURE NORMALIZED_CPU_TEMPERATURE
  for CPU_TEMPERATURE in "${DETECTED_CPU_TEMPERATURES[@]}"; do
    is_temperature_reading_valid "$CPU_TEMPERATURE" || continue
    NORMALIZED_CPU_TEMPERATURE=$(normalize_decimal_value "$CPU_TEMPERATURE")
    if [ -z "$HOTTEST" ] || [ "$NORMALIZED_CPU_TEMPERATURE" -gt "$HOTTEST" ]; then
      HOTTEST=$NORMALIZED_CPU_TEMPERATURE
    fi
  done
  echo "$HOTTEST"
}

# Computes the fan speed (%) the ramp applies below CPU_TEMPERATURE_THRESHOLD when LINE_INTERPOLATION_ENABLED
# is true, ramping linearly from DECIMAL_FAN_SPEED at CPU_TEMPERATURE_THRESHOLD_TO_START_LINE_INTERPOLATION up to
# DECIMAL_HIGH_FAN_SPEED at CPU_TEMPERATURE_THRESHOLD -- the shape #44 asked for : a step between the
# user's usual speed and Dell's own fallback, instead of jumping straight from one to the other.
#
# Multiplies before it divides (FAN_SPEED_RANGE * TEMPERATURE_OFFSET / TEMPERATURE_RANGE), the one
# arithmetic mistake that silently zeroes bash's integer division the other way round, and echoes rather
# than returns : "return" hands back an exit CODE, capped at 255 and wrapping past it, which is not what
# a caller capturing this with $(...) as a fan speed is asking for.
# Usage : compute_interpolated_fan_speed $CURRENT_CPU_TEMPERATURE
# Returns : the fan speed (%) to apply this cycle
function compute_interpolated_fan_speed() {
  local -r CURRENT_CPU_TEMPERATURE="$1"

  # Fails safe to the base fan speed on a reading this function cannot trust, the same way
  # is_any_CPU_overheating() does for the overheat decision -- reached only if a caller asks this
  # function directly, hottest_detected_CPU_temperature() already having skipped such a reading
  if ! is_temperature_reading_valid "$CURRENT_CPU_TEMPERATURE"; then
    echo "$DECIMAL_FAN_SPEED"
    return
  fi

  local -r NORMALIZED_CPU_TEMPERATURE=$(normalize_decimal_value "$CURRENT_CPU_TEMPERATURE")

  # Below the start point, or at/above the threshold : the two ends of the ramp, clamped rather than
  # left to the arithmetic below. The caller only ever reaches this function once is_any_CPU_overheating()
  # has already said every CPU is at or under CPU_TEMPERATURE_THRESHOLD, so the upper clamp is not
  # expected to fire in practice -- but a function this safety-relevant is right on its own terms, not
  # only by construction of the one place that currently calls it
  if [ "$NORMALIZED_CPU_TEMPERATURE" -le "$CPU_TEMPERATURE_THRESHOLD_TO_START_LINE_INTERPOLATION" ]; then
    echo "$DECIMAL_FAN_SPEED"
    return
  fi
  if [ "$NORMALIZED_CPU_TEMPERATURE" -ge "$CPU_TEMPERATURE_THRESHOLD" ]; then
    echo "$DECIMAL_HIGH_FAN_SPEED"
    return
  fi

  local -r TEMPERATURE_RANGE=$((CPU_TEMPERATURE_THRESHOLD - CPU_TEMPERATURE_THRESHOLD_TO_START_LINE_INTERPOLATION))
  local -r FAN_SPEED_RANGE=$((DECIMAL_HIGH_FAN_SPEED - DECIMAL_FAN_SPEED))
  local -r TEMPERATURE_OFFSET=$((NORMALIZED_CPU_TEMPERATURE - CPU_TEMPERATURE_THRESHOLD_TO_START_LINE_INTERPOLATION))

  echo $((DECIMAL_FAN_SPEED + FAN_SPEED_RANGE * TEMPERATURE_OFFSET / TEMPERATURE_RANGE))
}

# Prints, once at startup, the fan speed this container applies against the hottest detected CPU
# temperature, for the values actually configured -- the whole control law and not only its ramp, so
# that it reads the same way whether HIGH_FAN_SPEED turned the ramp on or not :
#
#   - one row at or below the point where FAN_SPEED stops applying : the start of the ramp when it is
#     on, CPU_TEMPERATURE_THRESHOLD itself when it is off ;
#   - with the ramp on, up to nine more rows climbing to CPU_TEMPERATURE_THRESHOLD, each at the speed
#     compute_interpolated_fan_speed() returns for it ;
#   - one row above CPU_TEMPERATURE_THRESHOLD, where is_any_CPU_overheating() hands the fans back to
#     Dell. It carries no bar : that speed is Dell's to choose, and drawing one would invent it.
#
# The ramp's temperatures are each rounded from the exact fraction of the range they stand for, rather
# than stepped by a whole-degree increment rounded down once : that increment, on a 30-55°C range, went
# 30, 32 ... 46 and then jumped to 55, drawing the last segment twice as steep as the ramp really is.
# Capped at one row per degree, so a one-degree range prints its two ends rather than ten copies.
#
# Coloured the same way 7Adrian's fork colours it : green below 80% of the ramp, yellow up to 90%, red
# on the last tenth before CPU_TEMPERATURE_THRESHOLD and on the row past it. With the ramp off there is
# no range to take a fraction of, so the row below the threshold is green and the one above it red.
#
# The temperature column is padded by hand, a one-character prefix ("<=" printed as "≤", ">" or a space)
# in front of a fixed-width number : printf pads by bytes, and "≤" and "°" are several bytes each in
# UTF-8, so a width given to %s would misalign every row that carries one.
#
# The colours are named CHART_COLOR_* rather than COLOR_* : tests/run_tests.sh declares the latter
# readonly in the shell every case runs in, and a "local -r" of a readonly global fails.
#
# Reads the same readonly globals compute_interpolated_fan_speed() does : by the time this is called
# they are the resolved values. Whether the ramp is on is passed rather than read, an unset global
# expanding to a command that succeeds.
# Usage : print_fan_speed_chart "$LINE_INTERPOLATION_ENABLED"
function print_fan_speed_chart() {
  local -r IS_THE_RAMP_ON="$1"
  local -r CHART_WIDTH=50
  # Worded so that it does not read as a line of the temperatures table : "°C" followed by "fan control
  # profile" is what tests/lib/harness.sh, and anyone grepping the log, take for a monitoring cycle
  local -r DELL_DEFAULT_LABEL="handed back to Dell's default profile"
  local -r CHART_COLOR_GREEN=$'\e[32m'
  local -r CHART_COLOR_YELLOW=$'\e[33m'
  local -r CHART_COLOR_RED=$'\e[31m'
  local -r CHART_COLOR_RESET=$'\e[0m'

  echo "Fan speed by hottest CPU temperature:"
  printf "%7s | %4s | %s\n" "Temp" "Fan" "Speed"
  local SEPARATOR
  printf -v SEPARATOR '%*s' $((7 + 3 + 4 + 3 + CHART_WIDTH + 1)) ''
  echo "${SEPARATOR// /=}"

  if [ "$IS_THE_RAMP_ON" == "true" ]; then
    local -r TEMPERATURE_RANGE=$((CPU_TEMPERATURE_THRESHOLD - CPU_TEMPERATURE_THRESHOLD_TO_START_LINE_INTERPOLATION))
    local -r SAMPLE_COUNT=$((TEMPERATURE_RANGE + 1 < 10 ? TEMPERATURE_RANGE + 1 : 10))
    local -r GREEN_CEILING=$((CPU_TEMPERATURE_THRESHOLD_TO_START_LINE_INTERPOLATION + TEMPERATURE_RANGE * 80 / 100))
    local -r YELLOW_CEILING=$((CPU_TEMPERATURE_THRESHOLD_TO_START_LINE_INTERPOLATION + TEMPERATURE_RANGE * 90 / 100))

    print_fan_speed_chart_row "≤" "$CPU_TEMPERATURE_THRESHOLD_TO_START_LINE_INTERPOLATION" "$DECIMAL_FAN_SPEED" "$CHART_COLOR_GREEN" "$CHART_WIDTH"

    local INDEX SAMPLE_CPU_TEMPERATURE SAMPLE_FAN_SPEED COLOR
    for ((INDEX = 1; INDEX < SAMPLE_COUNT; INDEX++)); do
      # Rounded to the nearest degree, half up : the last index lands exactly on the threshold
      SAMPLE_CPU_TEMPERATURE=$((CPU_TEMPERATURE_THRESHOLD_TO_START_LINE_INTERPOLATION + (2 * INDEX * TEMPERATURE_RANGE + SAMPLE_COUNT - 1) / (2 * (SAMPLE_COUNT - 1))))
      SAMPLE_FAN_SPEED=$(compute_interpolated_fan_speed "$SAMPLE_CPU_TEMPERATURE")

      if ((SAMPLE_CPU_TEMPERATURE < GREEN_CEILING)); then
        COLOR=$CHART_COLOR_GREEN
      elif ((SAMPLE_CPU_TEMPERATURE < YELLOW_CEILING)); then
        COLOR=$CHART_COLOR_YELLOW
      else
        COLOR=$CHART_COLOR_RED
      fi

      print_fan_speed_chart_row " " "$SAMPLE_CPU_TEMPERATURE" "$SAMPLE_FAN_SPEED" "$COLOR" "$CHART_WIDTH"
    done
  else
    print_fan_speed_chart_row "≤" "$CPU_TEMPERATURE_THRESHOLD" "$DECIMAL_FAN_SPEED" "$CHART_COLOR_GREEN" "$CHART_WIDTH"
  fi

  printf ">%4d°C | %4s | %s%s%s\n" "$CPU_TEMPERATURE_THRESHOLD" "Dell" "$CHART_COLOR_RED" "$DELL_DEFAULT_LABEL" "$CHART_COLOR_RESET"
  echo
}

# One row of print_fan_speed_chart() : a temperature, the fan speed applied at it, and a bar that long.
# Usage : print_fan_speed_chart_row "$ONE_CHARACTER_PREFIX" "$TEMPERATURE" "$DECIMAL_FAN_SPEED" "$COLOR" "$CHART_WIDTH"
function print_fan_speed_chart_row() {
  local -r PREFIX="$1"
  local -r TEMPERATURE="$2"
  local -r SPEED="$3"
  local -r COLOR="$4"
  local -r CHART_WIDTH="$5"
  local -r CHART_COLOR_RESET=$'\e[0m'
  local -r BAR_LENGTH=$((SPEED * CHART_WIDTH / 100))

  # printf -v writes straight into the variable rather than through a forked subshell
  local BAR="" EMPTY
  if ((BAR_LENGTH > 0)); then
    printf -v BAR '%*s' "$BAR_LENGTH" ''
    BAR=${BAR// /█}
  fi
  printf -v EMPTY '%*s' $((CHART_WIDTH - BAR_LENGTH)) ''

  printf "%s%4d°C | %3d%% | %s%s%s%s|\n" "$PREFIX" "$TEMPERATURE" "$SPEED" "$COLOR" "$BAR" "$EMPTY" "$CHART_COLOR_RESET"
}

# Join the given items into an enumeration : "CPU 1", "CPU 1 and CPU 2", "CPU 1, CPU 2 and CPU 3"...
# Usage : join_with_and $ITEM...
function join_with_and() {
  local result=""
  local i

  for (( i = 1; i <= $#; i++ )); do
    if (( i == 1 )); then
      result="${!i}"
    elif (( i == $# )); then
      result+=" and ${!i}"
    else
      result+=", ${!i}"
    fi
  done

  echo "$result"
}

# The clause a comment ends on, naming what the controller did about the fans.
# Usage : fan_control_comment_clause "$WHAT_THE_CONTROLLER_ASKED_FOR"
#
# The comment column explains a profile change, and on a server that refused fan control there is none
# to explain : the fans have been Dell's own since before the container started and no command of its
# own reached them. The reason the profile would have changed is still worth printing -- a hot CPU is
# news whoever drives the fans -- so only the half of the sentence that names an applied profile is
# replaced, rather than the whole comment being dropped
function fan_control_comment_clause() {
  local -r APPLIED_CLAUSE="$1"

  if has_the_server_refused_fan_control; then
    echo "and this server refused fan control, so its fans stay Dell's own to drive"
    return
  fi

  # The profile column names Dell's profile on the cycles where the speed was refused and the fans were
  # handed back (issue #389), so the comment cannot name the user's : one row would then say the fans are
  # on both. CLAUDE.md is explicit that the table never names a profile the fans are not running, and a
  # comment is part of the table.
  # Read from what this cycle did, not from a verdict about the server : a refused speed deliberately
  # settles nothing, the fans being the controller's by then and only the command that takes them able
  # to say whether this server hands them over at all
  if "${WERE_THE_FANS_HANDED_BACK_THIS_CYCLE:-false}"; then
    echo "and this server refused the speed command, so its fans were handed back to Dell's own profile"
    return
  fi

  echo "$APPLIED_CLAUSE"
}

# Build the comment explaining why the Dell default fan control profile was applied.
# Usage : build_fan_control_fallback_comment $CPU_NAME $CPU_TEMPERATURE [$CPU_NAME $CPU_TEMPERATURE]...
#
# is_any_CPU_overheating() deliberately reports both a CPU that is genuinely too hot and one whose
# reading is unusable, so an unverifiable temperature still falls back to Dell's profile.
# The comment has to tell the two apart : reporting "temperature is too high" on a reading that was
# never obtained sends the user chasing a cooling problem instead of the sensor problem they have
function build_fan_control_fallback_comment() {
  local -a too_hot=()
  local -a unreadable=()
  local -a reasons=()

  while (( $# >= 2 )); do
    if is_temperature_reading_valid "$2"; then
      too_hot+=("$1")
    else
      unreadable+=("$1")
    fi
    shift 2
  done

  if (( ${#too_hot[@]} == 1 )); then
    reasons+=("${too_hot[0]} temperature is too high")
  elif (( ${#too_hot[@]} > 1 )); then
    reasons+=("$(join_with_and "${too_hot[@]}") temperatures are too high")
  fi

  if (( ${#unreadable[@]} == 1 )); then
    reasons+=("${unreadable[0]} temperature could not be read")
  elif (( ${#unreadable[@]} > 1 )); then
    reasons+=("$(join_with_and "${unreadable[@]}") temperatures could not be read")
  fi

  local FAN_CONTROL_CLAUSE
  FAN_CONTROL_CLAUSE=$(fan_control_comment_clause "Dell default dynamic fan control profile applied for safety")

  echo "$(join_with_and "${reasons[@]}"), $FAN_CONTROL_CLAUSE"
}

# Stop the container on an invalid configuration parameter, with everything needed to fix it
# Usage : print_configuration_error_and_exit "$PARAMETER_NAME" "$VALUE" "$EXPECTED" ["$WHERE_TO_FIX_IT" ["$RESTARTING_WOULD_MEET_THE_SAME_REFUSAL"]]
#
# Refusing to start is the point : a malformed parameter fails silently once the container is running,
# so the only outcome that can't be mistaken for normal operation is not running at all. But refusing
# to start is only useful if the reason survives a "docker logs" scroll, hence the block form rather
# than one line among the startup output -- the user has to be able to see, without reading the source,
# which parameter is wrong, what it currently is, what is accepted, and where to change it
#
# The closing sentence is overridable because not every configuration mistake is made in the same
# place : almost all of them are environment variables, but exposing the host's IPMI device is a
# "--device" argument, and sending that user to "-e" would be worse than saying nothing. It defaults
# to the environment variable wording, which is what every parameter validator wants
#
# The last argument says whether the very same refusal is what the next start would meet. It is true
# of everything decided from a value's own content -- the value is read identically on every start --
# and the block says so, because a restart policy otherwise turns one refusal into an unbroken run of
# them : that is what issue #326 was reported as, a container seen flapping rather than a mistake seen
# in a variable, by a user with no way to tell a permanent refusal from a transient failure worth
# waiting out. It defaults to true because every parameter validator is that case. It is false for the
# refusals that come from asking hardware, an iDRAC that did not answer this time being able to answer
# the next : telling that user restarting will not help would be worse than saying nothing, the
# restart policy being exactly what recovers them
function print_configuration_error_and_exit() {
  local -r PARAMETER_NAME="$1"
  local -r VALUE="$2"
  local -r EXPECTED="$3"
  local -r WHERE_TO_FIX_IT="${4:-Fix it in the \"-e\" arguments of your \"docker run\" command, or in the \"environment\"
section of your docker-compose.yml, then start the container again.}"
  local -r RESTARTING_WOULD_MEET_THE_SAME_REFUSAL="${5:-true}"

  # Assembled whole, then written once. The block is a unit -- half of it is worse than none, the
  # parameter being named without what is accepted, or what is accepted without where to fix it -- and
  # printing it piecemeal made it interruptible : a SIGTERM landing between two of the printfs cut it
  # off mid-block, and the tail went through a pipeline, i.e. a subshell, which is exactly where a
  # signal is most likely to land. The test suite reproduced it by design, awaiting the first line and
  # stopping the controller as soon as it appeared. Docker sends the same signal to the same process
  local BLOCK PIECE
  printf -v BLOCK "\n/!\\ Error /!\\ Invalid configuration, the container will not start.\n\n"
  printf -v PIECE "  Parameter : %s\n" "$PARAMETER_NAME"
  BLOCK+="$PIECE"
  printf -v PIECE "  Value     : \"%s\"\n" "$VALUE"
  BLOCK+="$PIECE"
  printf -v PIECE "  Expected  : %s\n\n" "$EXPECTED"
  BLOCK+="$PIECE"
  # No exit status could carry this instead : "always" and "unless-stopped" restart on the policy
  # rather than on the code, and those are the two the README's own examples recommend. Saying it is
  # therefore the only thing that can spare the user the wait
  if [ "$RESTARTING_WOULD_MEET_THE_SAME_REFUSAL" == "true" ]; then
    printf -v PIECE "  Restarting will not help : this is read the same way on every start, so a container under\n  an \"always\", \"unless-stopped\" or \"on-failure\" restart policy stops here again on every\n  attempt, until the configuration itself is corrected.\n\n"
    BLOCK+="$PIECE"
  fi

  # Indented line by line so a closing sentence written across several lines keeps the block's margin.
  # Fed by a here-string rather than a pipe, a pipeline being the subshell this used to lose
  local LINE
  while IFS= read -r LINE; do
    printf -v PIECE "  %s\n" "$LINE"
    BLOCK+="$PIECE"
  done <<< "$WHERE_TO_FIX_IT"

  printf "%s\n" "$BLOCK" >&2

  exit 1
}

# Each of these terminates its own line. print_error() and print_warning() used not to, which was
# deliberate only for the " Exiting." suffix of their _and_exit() variants : every standalone call left
# the message unterminated, so it fused with the next thing printed. The realistic case is an iDRAC
# rejecting the fan speed command, which errors on every cycle and prefixes every table row with ~180
# characters, moving the timestamp out of column 1 and breaking any log parser keyed on it. The exit
# variants print their line in full rather than depend on that omission, and keep their exact wording
function print_error() {
  local -r ERROR_MESSAGE="$1"
  printf "/!\ Error /!\ %s.\n" "$ERROR_MESSAGE" >&2
}

function print_error_and_exit() {
  local -r ERROR_MESSAGE="$1"
  printf "/!\ Error /!\ %s. Exiting.\n" "$ERROR_MESSAGE" >&2
  exit 1
}

function print_warning() {
  local -r WARNING_MESSAGE="$1"
  printf "/!\ Warning /!\ %s.\n" "$WARNING_MESSAGE"
}

function print_warning_and_exit() {
  local -r WARNING_MESSAGE="$1"
  printf "/!\ Warning /!\ %s. Exiting.\n" "$WARNING_MESSAGE"
  exit 0
}

# Record that the monitoring loop completed a cycle.
#
# Called on every path that finishes one, the skipped ones included : a server legitimately powered off
# and an iDRAC briefly unreachable are both a container doing its job, and marking those unhealthy
# would restart a container that is working correctly (issue #440).
#
# A failure to write is reported once and never again. It costs the supervision this file adds, not the
# monitoring, so it is a warning rather than a reason to stop -- and saying it every cycle would be the
# log spam this project removes everywhere else
# Usage : note_that_this_cycle_completed
function note_that_this_cycle_completed() {
  # The stderr redirection comes FIRST : bash applies them left to right, so putting it
  # after the one that fails lets bash print its own "No such file or directory" before
  # anything has silenced it
  if : 2> /dev/null > "$HEARTBEAT_FILE"; then
    return 0
  fi

  if ! "$HAS_THE_HEARTBEAT_FAILURE_BEEN_REPORTED"; then
    HAS_THE_HEARTBEAT_FAILURE_BEEN_REPORTED=true
    print_warning "Could not write $HEARTBEAT_FILE, so the healthcheck cannot tell a wedged controller from a running one. Fan control and temperature monitoring are unaffected"
  fi

  return 1
}

# Whether the monitoring loop is still reporting that it completes its cycles.
#
# Returns 0 when it is, or when there is nothing to conclude from : the file does not exist before the
# first cycle, and the loop that waits for a powered-off server to come back can run for hours by
# design before that first cycle happens. Treating "absent" as a fault would restart exactly the
# container that pre-loop was written to keep alive, so absence is deliberately not a verdict.
#
# Returns 1 only on a record that exists and has stopped moving, which no running loop produces
# Usage : is_the_monitoring_loop_still_reporting "$CHECK_INTERVAL"
function is_the_monitoring_loop_still_reporting() {
  local -r CONFIGURED_CHECK_INTERVAL="$1"

  [ -f "$HEARTBEAT_FILE" ] || return 0

  local LAST_COMPLETED_CYCLE
  LAST_COMPLETED_CYCLE=$(stat -c %Y "$HEARTBEAT_FILE" 2> /dev/null)
  # An unreadable timestamp says nothing about the loop, so it is not turned into a verdict either
  [[ "$LAST_COMPLETED_CYCLE" =~ ^[0-9]+$ ]] || return 0

  local NOW
  printf -v NOW '%(%s)T' -1

  local CHECK_INTERVAL_IN_SECONDS
  CHECK_INTERVAL_IN_SECONDS=$(convert_duration_to_seconds "$CONFIGURED_CHECK_INTERVAL")
  [[ "$CHECK_INTERVAL_IN_SECONDS" =~ ^[0-9]+$ ]] || CHECK_INTERVAL_IN_SECONDS=0

  local DEADLINE=$((CHECK_INTERVAL_IN_SECONDS * HEARTBEAT_STALENESS_FACTOR))
  if [ "$DEADLINE" -lt "$MINIMUM_HEARTBEAT_STALENESS_IN_SECONDS" ]; then
    DEADLINE=$MINIMUM_HEARTBEAT_STALENESS_IN_SECONDS
  fi

  [ $((NOW - LAST_COMPLETED_CYCLE)) -le "$DEADLINE" ]
}
