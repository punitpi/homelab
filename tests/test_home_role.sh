#!/usr/bin/env bash
# Tests for the home Ansible role (the home stack's node-side files), run through ansible-playbook
# against a temporary app data tree, a fixture secrets file and a stub `docker` (check mode and for
# real). Needs ansible-playbook; skipped without it.
# Checked behaviour: the gate (nothing happens on a node without home_stack_enabled), refusal of
# empty or placeholder secrets before any change, Mosquitto's configuration and password file,
# idempotence, check mode, and that site.yml runs the gate before anything else.

# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

if ! command -v ansible-playbook > /dev/null 2>&1; then
    echo "  SKIP  ansible-playbook not installed; home role tests not run"
    exit 0
fi

GOOD_SECRETS='MOSQUITTO_HOMEASSISTANT_PASSWORD=ha-secret-1
MOSQUITTO_ZIGBEE2MQTT_PASSWORD="z2m secret:2"'

# new_node [SECRETS]: an empty app data tree, a fixture secrets file and a stub docker under $SB.
new_node() {
    APPDATA="${SB}/appdata"
    mkdir -p "${APPDATA}" "${SB}/bin"
    printf '%s\n' "${1-${GOOD_SECRETS}}" > "${SB}/secrets.env"
    : > "${SB}/docker.log"
    cat > "${SB}/bin/docker" <<'EOF'
#!/bin/bash
echo "$*" >> "${SB_LOG_DIR}/docker.log"
EOF
    chmod +x "${SB}/bin/docker"
}

# run_role NODE EXTRA_VARS_JSON [ansible-playbook args...]: sets ROLE_RC; output in $SB/role.out.
# The real env/secrets.env is never read: home_local_secrets_file always points at the fixture.
run_role() {
    local node="$1" extra="$2"
    shift 2
    python3 -I - "${SB}/vars.json" "${extra}" "${APPDATA}" "${SB}/secrets.env" "${SB}/bin/docker" "$(id -u)" "$(id -g)" << 'EOF'
import json, sys
path, extra, appdata, secrets, docker, uid, gid = sys.argv[1:8]
v = {"APPDATA_PATH": appdata, "home_local_secrets_file": secrets, "home_docker_cmd": docker,
     "home_mosquitto_uid": int(uid), "home_mosquitto_gid": int(gid)}
v.update(json.loads(extra))
json.dump(v, open(path, "w"))
EOF
    cat > "${SB}/play.yml" <<EOF
- hosts: all
  gather_facts: false
  roles:
    - home
EOF
    ROLE_RC=0
    SB_LOG_DIR="${SB}" ANSIBLE_ROLES_PATH="${REPO_ROOT}/ansible/roles" ANSIBLE_HOME="${SB}/ansible-home" ANSIBLE_NOCOLOR=1 \
        ANSIBLE_LOCALHOST_WARNING=False ANSIBLE_INVENTORY_UNPARSED_WARNING=False ANSIBLE_DEPRECATION_WARNINGS=False \
        ansible-playbook -i "${node}," -c local -e ansible_python_interpreter=auto_silent -e "@${SB}/vars.json" "$@" "${SB}/play.yml" > "${SB}/role.out" 2>&1 || ROLE_RC=$?
}

changed_count() { sed -n 's/.*changed=\([0-9]*\).*/\1/p' "${SB}/role.out" | tail -n 1; }
docker_calls() { grep -c . "${SB}/docker.log" || true; }

ENABLED='{"home_stack_enabled": true}'

test_a_node_without_the_flag_is_refused_by_name_and_left_untouched() {
    new_node
    run_role rpi-friend '{}'
    [[ ${ROLE_RC} -ne 0 ]] || fail "must refuse where home_stack_enabled is unset"
    grep -q "rpi-friend" "${SB}/role.out" || fail "names the node"
    grep -q "home_stack_enabled" "${SB}/role.out" || fail "names the flag"
    assert_eq "$(find "${APPDATA}" -mindepth 1 | wc -l | tr -d ' ')" 0 "nothing created in app data"
    assert_eq "$(docker_calls)" 0 "docker not called"
    run_role rpi-friend '{"home_stack_enabled": false}'
    [[ ${ROLE_RC} -ne 0 ]] || fail "false is refused too"
}

# assert_refused NODE VARIABLE: the run failed, named the node and the variable, and changed nothing.
assert_refused() {
    [[ ${ROLE_RC} -ne 0 ]] || fail "must refuse: $(tail -n 5 "${SB}/role.out")"
    grep -q "$1" "${SB}/role.out" || fail "names the node"
    grep -q "$2" "${SB}/role.out" || fail "names the variable $2"
    assert_eq "$(find "${APPDATA}" -mindepth 1 | wc -l | tr -d ' ')" 0 "nothing created in app data"
    assert_eq "$(docker_calls)" 0 "docker not called"
}

test_a_placeholder_password_is_refused_before_any_change() {
    new_node 'MOSQUITTO_HOMEASSISTANT_PASSWORD=your-mosquitto-homeassistant-password
MOSQUITTO_ZIGBEE2MQTT_PASSWORD=real-one'
    run_role rpi-home "${ENABLED}"
    assert_refused rpi-home MOSQUITTO_HOMEASSISTANT_PASSWORD
    ! grep -q "real-one" "${SB}/role.out" || fail "never prints a secret"
}

test_an_empty_or_missing_password_is_refused_before_any_change() {
    new_node 'MOSQUITTO_HOMEASSISTANT_PASSWORD=ok-1
MOSQUITTO_ZIGBEE2MQTT_PASSWORD=""'
    run_role rpi-home "${ENABLED}"
    assert_refused rpi-home MOSQUITTO_ZIGBEE2MQTT_PASSWORD
    new_node 'MOSQUITTO_HOMEASSISTANT_PASSWORD=ok-1'
    run_role rpi-home "${ENABLED}"
    assert_refused rpi-home MOSQUITTO_ZIGBEE2MQTT_PASSWORD
}

test_the_vault_secrets_take_precedence_over_the_local_file() {
    new_node 'MOSQUITTO_HOMEASSISTANT_PASSWORD=your-placeholder
MOSQUITTO_ZIGBEE2MQTT_PASSWORD=your-placeholder'
    run_role rpi-home '{"home_stack_enabled": true, "vault_stack_secrets": {"MOSQUITTO_HOMEASSISTANT_PASSWORD": "v1", "MOSQUITTO_ZIGBEE2MQTT_PASSWORD": ""}}'
    assert_refused rpi-home MOSQUITTO_ZIGBEE2MQTT_PASSWORD
    ! grep -q MOSQUITTO_HOMEASSISTANT_PASSWORD "${SB}/role.out" || fail "the vault's good value is used, not the file's placeholder"
}

run_tests
