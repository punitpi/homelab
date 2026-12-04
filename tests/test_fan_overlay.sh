#!/usr/bin/env bash
# Script-level tests for scripts/fan_overlay.py: a fan profile plus the overlays a node ships
# in, boot-configuration line (or a validation error naming the node) out.
# Expected lines are worked out by hand from the overlay parameter syntax, not recomputed.

# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

HW_OS="pwm-fan,pwm-gpio-fan,gpio-fan,pwm"   # Raspberry Pi OS (merry)
UBUNTU="pwm-gpio-fan,gpio-fan,pwm"          # Ubuntu raspi (ub-friend-blue): no hardware-PWM fan overlay

# gen NODE AVAILABLE PROFILE_JSON: sets GEN_RC, GEN_OUT (stdout), GEN_ERR (stderr)
gen() {
    GEN_RC=0
    GEN_OUT="$(python3 -I "${SCRIPTS_DIR}/fan_overlay.py" --node "$1" --available "$2" --profile "$3" 2> "${SB}/gen.err")" || GEN_RC=$?
    GEN_ERR="$(cat "${SB}/gen.err")"
}

field() { python3 -I -c 'import json,sys; v=json.loads(sys.argv[1])[sys.argv[2]]; print(v if not isinstance(v,list) else "|".join(v))' "${GEN_OUT}" "$1"; }

test_speed_profile_uses_hardware_pwm_when_the_os_ships_it() {
    gen rpi-home "${HW_OS}" '{"mode":"speed","gpio_pin":18,"steps":[{"temp":50000,"hyst":5000,"speed":100},{"temp":60000,"hyst":5000,"speed":180}]}'
    assert_eq "${GEN_RC}" 0 "valid profile"
    assert_eq "$(field overlay)" pwm-fan "hardware-PWM overlay chosen"
    assert_eq "$(field line)" "dtoverlay=pwm-fan,fan_gpio_18,fan_temp0=50000,fan_temp0_hyst=5000,fan_temp0_speed=100,fan_temp1=60000,fan_temp1_hyst=5000,fan_temp1_speed=180" "overlay line"
}

test_speed_profile_falls_back_to_software_pwm_without_the_hardware_overlay() {
    gen rpi-friend "${UBUNTU}" '{"mode":"speed","gpio_pin":18,"steps":[{"temp":50000,"hyst":5000,"speed":100}]}'
    assert_eq "${GEN_RC}" 0 "valid profile"
    assert_eq "$(field overlay)" pwm-gpio-fan "software-PWM overlay chosen"
    assert_eq "$(field line)" "dtoverlay=pwm-gpio-fan,fan_gpio=18,fan_temp0=50000,fan_temp0_hyst=5000,fan_temp0_speed=100" "overlay line"
}

test_a_pin_without_hardware_pwm_uses_software_pwm_even_when_the_hardware_overlay_exists() {
    gen rpi-home "${HW_OS}" '{"mode":"speed","gpio_pin":17,"steps":[{"temp":50000,"hyst":5000,"speed":100}]}'
    assert_eq "${GEN_RC}" 0 "GPIO 17 has no hardware PWM, but the software overlay can drive it"
    assert_eq "$(field overlay)" pwm-gpio-fan "software-PWM overlay chosen"
    assert_eq "$(field line)" "dtoverlay=pwm-gpio-fan,fan_gpio=17,fan_temp0=50000,fan_temp0_hyst=5000,fan_temp0_speed=100" "overlay line"
}

test_onoff_profile_uses_the_gpio_fan_overlay() {
    gen rpi-home "${HW_OS}" '{"mode":"onoff","gpio_pin":17,"steps":[{"temp":55000,"hyst":5000}]}'
    assert_eq "${GEN_RC}" 0 "valid profile"
    assert_eq "$(field overlay)" gpio-fan "on/off overlay chosen"
    assert_eq "$(field line)" "dtoverlay=gpio-fan,gpiopin=17,temp=55000,hyst=5000" "overlay line"
}

test_onoff_takes_exactly_one_threshold() {
    gen rpi-home "${HW_OS}" '{"mode":"onoff","gpio_pin":17,"steps":[{"temp":55000,"hyst":5000},{"temp":65000,"hyst":5000}]}'
    [[ ${GEN_RC} -ne 0 ]] || fail "two steps cannot be expressed by gpio-fan"
    grep -q "rpi-home" <<< "${GEN_ERR}" || fail "the error names the node"
}

test_defaults_alone_give_a_safe_three_step_curve() {
    gen rpi-home "${HW_OS}" '{"mode":"speed","gpio_pin":18}'
    assert_eq "${GEN_RC}" 0 "a profile with only mode and pin is valid"
    assert_eq "$(field line)" "dtoverlay=pwm-fan,fan_gpio_18,fan_temp0=50000,fan_temp0_hyst=5000,fan_temp0_speed=90,fan_temp1=60000,fan_temp1_hyst=5000,fan_temp1_speed=150,fan_temp2=70000,fan_temp2_hyst=5000,fan_temp2_speed=255" "default curve: 50C/60C/70C"
}

test_one_step_and_four_steps_are_accepted_and_five_is_not() {
    gen rpi-home "${HW_OS}" '{"mode":"speed","gpio_pin":18,"steps":[{"temp":60000,"hyst":2000,"speed":200}]}'
    assert_eq "${GEN_RC}" 0 "one step"
    gen rpi-home "${HW_OS}" '{"mode":"speed","gpio_pin":18,"steps":[{"temp":40000,"hyst":2000,"speed":50},{"temp":50000,"hyst":2000,"speed":100},{"temp":60000,"hyst":2000,"speed":150},{"temp":70000,"hyst":2000,"speed":255}]}'
    assert_eq "${GEN_RC}" 0 "four steps"
    grep -q "fan_temp3=70000,fan_temp3_hyst=2000,fan_temp3_speed=255" <<< "$(field line)" || fail "the fourth step is written"
    gen rpi-home "${HW_OS}" '{"mode":"speed","gpio_pin":18,"steps":[{"temp":40000,"hyst":1000,"speed":50},{"temp":50000,"hyst":1000,"speed":100},{"temp":60000,"hyst":1000,"speed":150},{"temp":70000,"hyst":1000,"speed":200},{"temp":80000,"hyst":1000,"speed":255}]}'
    [[ ${GEN_RC} -ne 0 ]] || fail "the overlays take at most four steps"
}

test_a_pin_the_only_available_overlay_cannot_use_is_rejected() {
    gen rpi-home "pwm-fan,gpio-fan" '{"mode":"speed","gpio_pin":17,"steps":[{"temp":50000,"hyst":5000,"speed":100}]}'
    [[ ${GEN_RC} -ne 0 ]] || fail "GPIO 17 has no hardware PWM and no software overlay is available"
    grep -q "rpi-home" <<< "${GEN_ERR}" || fail "names the node"
    grep -q "17" <<< "${GEN_ERR}" || fail "names the pin"
}

test_a_speed_profile_with_no_usable_overlay_names_the_node_and_the_missing_overlay() {
    gen rpi-friend "gpio-fan,pwm" '{"mode":"speed","gpio_pin":18,"steps":[{"temp":50000,"hyst":5000,"speed":100}]}'
    [[ ${GEN_RC} -ne 0 ]] || fail "must refuse rather than reboot into a silent no-op"
    grep -q "rpi-friend" <<< "${GEN_ERR}" || fail "names the node"
    grep -q "pwm-fan" <<< "${GEN_ERR}" || fail "names the missing overlay"
    grep -q "pwm-gpio-fan" <<< "${GEN_ERR}" || fail "names the other missing overlay"
}

test_thresholds_must_increase() {
    gen rpi-home "${HW_OS}" '{"mode":"speed","gpio_pin":18,"steps":[{"temp":60000,"hyst":2000,"speed":100},{"temp":50000,"hyst":2000,"speed":200}]}'
    [[ ${GEN_RC} -ne 0 ]] || fail "out-of-order thresholds"
    grep -q "increas" <<< "${GEN_ERR}" || fail "the error says thresholds must increase"
    gen rpi-home "${HW_OS}" '{"mode":"speed","gpio_pin":18,"steps":[{"temp":50000,"hyst":2000,"speed":100},{"temp":50000,"hyst":2000,"speed":200}]}'
    [[ ${GEN_RC} -ne 0 ]] || fail "equal thresholds"
}

test_hysteresis_must_be_smaller_than_the_gap_to_the_previous_threshold() {
    gen rpi-home "${HW_OS}" '{"mode":"speed","gpio_pin":18,"steps":[{"temp":50000,"hyst":5000,"speed":100},{"temp":53000,"hyst":5000,"speed":200}]}'
    [[ ${GEN_RC} -ne 0 ]] || fail "hysteresis 5000 is not smaller than the 3000 gap"
    grep -q "hyst" <<< "${GEN_ERR}" || fail "the error mentions hysteresis"
    gen rpi-home "${HW_OS}" '{"mode":"speed","gpio_pin":18,"steps":[{"temp":50000,"hyst":5000,"speed":100},{"temp":56000,"hyst":5000,"speed":200}]}'
    assert_eq "${GEN_RC}" 0 "hysteresis 5000 is smaller than a 6000 gap"
}

test_speed_must_be_between_0_and_255() {
    gen rpi-home "${HW_OS}" '{"mode":"speed","gpio_pin":18,"steps":[{"temp":50000,"hyst":2000,"speed":256}]}'
    [[ ${GEN_RC} -ne 0 ]] || fail "256 is out of range"
    gen rpi-home "${HW_OS}" '{"mode":"speed","gpio_pin":18,"steps":[{"temp":50000,"hyst":2000,"speed":-1}]}'
    [[ ${GEN_RC} -ne 0 ]] || fail "-1 is out of range"
    gen rpi-home "${HW_OS}" '{"mode":"speed","gpio_pin":18,"steps":[{"temp":50000,"hyst":2000,"speed":0},{"temp":60000,"hyst":2000,"speed":255}]}'
    assert_eq "${GEN_RC}" 0 "0 and 255 are the allowed extremes"
}

test_missing_or_invalid_fields_are_rejected_with_the_node_name() {
    gen rpi-home "${HW_OS}" '{"mode":"speed"}'
    [[ ${GEN_RC} -ne 0 ]] || fail "a pin is required"
    grep -q "rpi-home" <<< "${GEN_ERR}" || fail "names the node"
    gen rpi-home "${HW_OS}" '{"mode":"turbo","gpio_pin":18}'
    [[ ${GEN_RC} -ne 0 ]] || fail "unknown mode"
    gen rpi-home "${HW_OS}" '{"mode":"speed","gpio_pin":99}'
    [[ ${GEN_RC} -ne 0 ]] || fail "GPIO 99 does not exist on the 40-pin header"
    gen rpi-home "${HW_OS}" 'not json'
    [[ ${GEN_RC} -ne 0 ]] || fail "unparseable profile"
}

test_a_pin_with_a_default_function_gets_a_warning_not_a_failure() {
    gen rpi-home "${HW_OS}" '{"mode":"speed","gpio_pin":12,"steps":[{"temp":50000,"hyst":5000,"speed":100}]}'
    assert_eq "${GEN_RC}" 0 "still valid"
    grep -qi "audio" <<< "$(field warnings)" || fail "GPIO 12 is the PWM audio pin: warn"
    gen rpi-home "${HW_OS}" '{"mode":"speed","gpio_pin":17,"steps":[{"temp":50000,"hyst":5000,"speed":100}]}'
    assert_eq "$(field warnings)" "" "no warning for a free pin"
}

run_tests
