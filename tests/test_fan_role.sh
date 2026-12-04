#!/usr/bin/env bash
# Tests for the fan-control Ansible role, run through ansible-playbook against a temporary
# boot configuration (check mode and for real). Needs ansible-playbook; skipped without it.
# Checked behaviour: what the boot file ends up containing, whether a run reports a change,
# check mode changing nothing, failures naming the node, and the reboot notice.

# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

if ! command -v ansible-playbook > /dev/null 2>&1; then
    echo "  SKIP  ansible-playbook not installed; fan role tests not run"
    exit 0
fi

ORIGINAL_CONFIG='# Pi config
arm_64bit=1
[pi4]
dtparam=audio=on
[all]
enable_uart=1'

# new_boot NODE_OVERLAYS...: a temp boot dir with config.txt and the named overlays; sets BOOT.
new_boot() {
    BOOT="${SB}/boot/firmware"
    mkdir -p "${BOOT}/overlays"
    printf '%s\n' "${ORIGINAL_CONFIG}" > "${BOOT}/config.txt"
    local o
    for o in "$@"; do : > "${BOOT}/overlays/${o}.dtbo"; done
}

# run_role NODE PROFILE_JSON_OR_EMPTY [ansible-playbook args...]: sets ROLE_RC; output in $SB/role.out
run_role() {
    local node="$1" profile="$2"
    shift 2
    local vars_file="${SB}/vars.json"
    if [[ -n "${profile}" ]]; then
        printf '{"fan_config_candidates":["%s/config.txt","%s/missing.txt"],"fan_profile":%s}' "${BOOT}" "${BOOT}" "${profile}" > "${vars_file}"
    else
        printf '{"fan_config_candidates":["%s/config.txt","%s/missing.txt"]}' "${BOOT}" "${BOOT}" > "${vars_file}"
    fi
    cat > "${SB}/play.yml" <<EOF
- hosts: all
  gather_facts: false
  roles:
    - fan-control
EOF
    ROLE_RC=0
    ANSIBLE_ROLES_PATH="${REPO_ROOT}/ansible/roles" ANSIBLE_HOME="${SB}/ansible-home" ANSIBLE_NOCOLOR=1 ANSIBLE_LOCALHOST_WARNING=False \
        ANSIBLE_INVENTORY_UNPARSED_WARNING=False ANSIBLE_DEPRECATION_WARNINGS=False \
        ansible-playbook -i "${node}," -c local -e ansible_python_interpreter=auto_silent -e "@${vars_file}" "$@" "${SB}/play.yml" > "${SB}/role.out" 2>&1 || ROLE_RC=$?
}

changed_count() { sed -n 's/.*changed=\([0-9]*\).*/\1/p' "${SB}/role.out" | tail -n 1; }

SPEED='{"mode":"speed","gpio_pin":18,"steps":[{"temp":50000,"hyst":5000,"speed":100},{"temp":60000,"hyst":5000,"speed":200}]}'
HW_LINE='dtoverlay=pwm-fan,fan_gpio_18,fan_temp0=50000,fan_temp0_hyst=5000,fan_temp0_speed=100,fan_temp1=60000,fan_temp1_hyst=5000,fan_temp1_speed=200'
SW_LINE='dtoverlay=pwm-gpio-fan,fan_gpio=18,fan_temp0=50000,fan_temp0_hyst=5000,fan_temp0_speed=100,fan_temp1=60000,fan_temp1_hyst=5000,fan_temp1_speed=200'

test_a_profile_adds_one_managed_block_and_leaves_the_rest_of_the_file_alone() {
    new_boot pwm-fan pwm-gpio-fan gpio-fan pwm
    run_role rpi-home "${SPEED}"
    assert_eq "${ROLE_RC}" 0 "role succeeds: $(tail -n 5 "${SB}/role.out")"
    grep -qxF "${HW_LINE}" "${BOOT}/config.txt" || fail "the overlay line is in the boot file"
    # Everything that was there is still there, in order, before the managed block.
    assert_eq "$(head -n 6 "${BOOT}/config.txt")" "${ORIGINAL_CONFIG}" "original content is untouched"
    assert_eq "$(grep -c 'ANSIBLE MANAGED BLOCK: fan-control' "${BOOT}/config.txt")" 2 "one delimited block (begin and end marker)"
}

test_each_node_gets_the_overlay_its_operating_system_ships() {
    new_boot pwm-gpio-fan gpio-fan pwm
    run_role rpi-friend "${SPEED}"
    assert_eq "${ROLE_RC}" 0 "role succeeds"
    grep -qxF "${SW_LINE}" "${BOOT}/config.txt" || fail "Ubuntu-style node falls back to software PWM"
}

test_a_second_run_reports_no_change() {
    new_boot pwm-fan pwm-gpio-fan gpio-fan pwm
    run_role rpi-home "${SPEED}"
    assert_eq "$(changed_count)" 1 "first run changes the file"
    run_role rpi-home "${SPEED}"
    assert_eq "${ROLE_RC}" 0 "second run succeeds"
    assert_eq "$(changed_count)" 0 "second run reports no change"
}

test_check_mode_shows_the_change_and_makes_none() {
    new_boot pwm-fan pwm-gpio-fan gpio-fan pwm
    local before
    before="$(tree_hash "${BOOT}")"
    run_role rpi-home "${SPEED}" --check --diff
    assert_eq "${ROLE_RC}" 0 "check mode succeeds"
    assert_eq "$(tree_hash "${BOOT}")" "${before}" "check mode leaves the boot dir untouched"
    grep -qF "${HW_LINE}" "${SB}/role.out" || fail "the diff shows the exact line that would be added"
    assert_eq "$(changed_count)" 1 "check mode reports that a change would happen"
}

test_a_node_without_a_profile_is_left_untouched() {
    new_boot pwm-fan
    local before
    before="$(tree_hash "${BOOT}")"
    run_role rpi-home ""
    assert_eq "${ROLE_RC}" 0 "succeeds"
    assert_eq "$(tree_hash "${BOOT}")" "${before}" "nothing changes"
    assert_eq "$(changed_count)" 0 "no change reported"
}

test_removing_the_profile_removes_exactly_what_the_role_added() {
    new_boot pwm-fan pwm-gpio-fan gpio-fan pwm
    local before
    before="$(tree_hash "${BOOT}")"
    run_role rpi-home "${SPEED}"
    [[ "$(tree_hash "${BOOT}")" != "${before}" ]] || fail "the profile changed the file"
    run_role rpi-home ""
    assert_eq "$(tree_hash "${BOOT}")" "${before}" "the boot dir is back to its original state"
}

test_an_invalid_profile_fails_naming_the_node_and_changes_nothing() {
    new_boot pwm-fan pwm-gpio-fan gpio-fan pwm
    local before
    before="$(tree_hash "${BOOT}")"
    run_role rpi-home '{"mode":"speed","gpio_pin":18,"steps":[{"temp":60000,"hyst":1000,"speed":100},{"temp":50000,"hyst":1000,"speed":200}]}'
    [[ ${ROLE_RC} -ne 0 ]] || fail "invalid thresholds must fail the run"
    grep -q "rpi-home" "${SB}/role.out" || fail "the failure names the node"
    grep -q "increasing" "${SB}/role.out" || fail "and the reason"
    assert_eq "$(tree_hash "${BOOT}")" "${before}" "nothing was changed"
}

test_a_node_with_no_usable_overlay_fails_instead_of_rebooting_into_a_no_op() {
    new_boot gpio-fan pwm
    run_role rpi-friend "${SPEED}"
    [[ ${ROLE_RC} -ne 0 ]] || fail "speed mode with no PWM fan overlay must fail"
    grep -q "rpi-friend" "${SB}/role.out" || fail "names the node"
    grep -q "pwm-fan" "${SB}/role.out" || fail "names the missing overlay"
}

test_a_missing_boot_configuration_file_fails_clearly() {
    new_boot pwm-fan
    mv "${BOOT}/config.txt" "${BOOT}/config.txt.gone"
    run_role rpi-home "${SPEED}"
    [[ ${ROLE_RC} -ne 0 ]] || fail "must fail"
    grep -q "rpi-home" "${SB}/role.out" || fail "names the node"
    grep -qi "boot configuration" "${SB}/role.out" || fail "says what is missing"
}

test_the_run_says_a_reboot_is_needed_only_when_something_changed() {
    new_boot pwm-fan pwm-gpio-fan gpio-fan pwm
    run_role rpi-home "${SPEED}"
    grep -q "REBOOT REQUIRED" "${SB}/role.out" || fail "a change says a reboot is required"
    grep -q "rpi-home" "${SB}/role.out" || fail "and names the node"
    run_role rpi-home "${SPEED}"
    ! grep -q "REBOOT REQUIRED" "${SB}/role.out" || fail "an unchanged run does not claim a pending reboot"
}

test_pre_existing_bak_overlay_files_are_left_alone() {
    new_boot pwm-fan pwm-gpio-fan gpio-fan pwm
    echo "old" > "${BOOT}/overlays/pwm-gpio-fan.dtbo.bak"
    run_role rpi-home "${SPEED}"
    assert_eq "${ROLE_RC}" 0 "succeeds"
    assert_eq "$(cat "${BOOT}/overlays/pwm-gpio-fan.dtbo.bak")" old "the .bak file is untouched"
}

run_tests
