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

test_the_example_secrets_file_declares_every_home_secret_as_a_refused_placeholder() {
    new_node "$(cat "${REPO_ROOT}/env/secrets.example.env")"
    grep -q '^MOSQUITTO_HOMEASSISTANT_PASSWORD=your-' "${SB}/secrets.env" || fail "Home Assistant's placeholder is in the example"
    grep -q '^MOSQUITTO_ZIGBEE2MQTT_PASSWORD=your-' "${SB}/secrets.env" || fail "Zigbee2MQTT's placeholder is in the example"
    run_role rpi-home "${ENABLED}"
    assert_refused rpi-home 'MOSQUITTO_HOMEASSISTANT_PASSWORD, MOSQUITTO_ZIGBEE2MQTT_PASSWORD'
}

test_vault_values_written_as_unsafe_like_the_docs_say_are_used_verbatim() {
    new_node ''
    cat > "${SB}/vault.yml" <<'EOF'
vault_stack_secrets:
  MOSQUITTO_HOMEASSISTANT_PASSWORD: !unsafe 'a{{b}}$c%d'
  MOSQUITTO_ZIGBEE2MQTT_PASSWORD: !unsafe '{% raw %}z'
EOF
    run_role rpi-home "${ENABLED}" -e "@${SB}/vault.yml"
    assert_eq "${ROLE_RC}" 0 "role succeeds: $(tail -n 5 "${SB}/role.out")"
    # shellcheck disable=SC2016 # the password deliberately contains a literal $
    verifies homeassistant 'a{{b}}$c%d' || fail "a template-like value is hashed as written"
    verifies zigbee2mqtt '{% raw %}z' || fail "and so is the other"
}

test_the_vault_secrets_take_precedence_over_the_local_file() {
    new_node 'MOSQUITTO_HOMEASSISTANT_PASSWORD=your-placeholder
MOSQUITTO_ZIGBEE2MQTT_PASSWORD=your-placeholder'
    run_role rpi-home '{"home_stack_enabled": true, "vault_stack_secrets": {"MOSQUITTO_HOMEASSISTANT_PASSWORD": "v1", "MOSQUITTO_ZIGBEE2MQTT_PASSWORD": ""}}'
    assert_refused rpi-home MOSQUITTO_ZIGBEE2MQTT_PASSWORD
    ! grep -q MOSQUITTO_HOMEASSISTANT_PASSWORD "${SB}/role.out" || fail "the vault's good value is used, not the file's placeholder"
}

# A line from Mosquitto's own test suite (plugins/password-file/test.pwfile at 2.1.4): the password
# is "password", hashed by Mosquitto itself ($7$ = PBKDF2-SHA512, 1000 iterations). Renamed user.
# shellcheck disable=SC2016 # the $ signs are the hash format's literal field separators
UPSTREAM_LINE='homeassistant:$7$1000$h0tqVxBwkB9rKAXukTtffzdbBQtNy1q5FBTDwSW4hucfjpqunBbxW10NVnRk7Cfh0lQndnOv2+k4wJavgz1JNw==$02ujkUXlKkJGFzlQHNjUgXwG3XRB1mr3vs8NX5teGCJGbN4hdgSpHNHuj47j8r5SHXsO7GeHpmkpPNhLraVVcQ=='

# verifies USER PASSWORD: true if the password file has USER with a $7$ hash of PASSWORD, checked
# the way Mosquitto's libcommon/password_common.c does (PBKDF2-HMAC-SHA512, base64 salt and hash).
verifies() {
    python3 -I - "${APPDATA}/mosquitto/config/passwd" "$1" "$2" << 'EOF'
import base64, hashlib, sys
path, user, pw = sys.argv[1:4]
for line in open(path):
    name, _, enc = line.rstrip("\n").partition(":")
    if name != user:
        continue
    _, kind, iters, salt, digest = enc.split("$")
    ok = kind == "7" and hashlib.pbkdf2_hmac("sha512", pw.encode(), base64.b64decode(salt), int(iters), 64) == base64.b64decode(digest)
    sys.exit(0 if ok else 1)
sys.exit(1)
EOF
}

test_an_enabled_node_gets_a_closed_mosquitto_configuration() {
    new_node
    run_role rpi-home "${ENABLED}"
    assert_eq "${ROLE_RC}" 0 "role succeeds: $(tail -n 5 "${SB}/role.out")"
    local conf="${APPDATA}/mosquitto/config/mosquitto.conf"
    assert_file "${conf}" "the broker configuration is written"
    grep -qx 'allow_anonymous false' "${conf}" || fail "anonymous access is off"
    grep -qx 'password_file /mosquitto/config/passwd' "${conf}" || fail "the password file is used"
    grep -qx 'listener 1883' "${conf}" || fail "one listener on 1883 (inside the container; compose publishes it on loopback)"
    assert_eq "$(grep -c '^listener' "${conf}")" 1 "no other listener (the image's default dashboard listener is gone)"
    grep -qx 'persistence true' "${conf}" || fail "persistence is on"
    grep -qx 'persistence_location /mosquitto/data/' "${conf}" || fail "persisted in the data directory"
    [[ -d "${APPDATA}/mosquitto/data" ]] || fail "the data directory exists"
}

test_the_password_file_holds_exactly_the_two_users_with_their_vault_passwords() {
    new_node
    run_role rpi-home "${ENABLED}"
    assert_eq "${ROLE_RC}" 0 "role succeeds: $(tail -n 5 "${SB}/role.out")"
    local pw="${APPDATA}/mosquitto/config/passwd"
    assert_eq "$(cut -d: -f1 "${pw}" | tr '\n' ' ')" "homeassistant zigbee2mqtt " "exactly the two users"
    verifies homeassistant ha-secret-1 || fail "Home Assistant's password verifies"
    verifies zigbee2mqtt 'z2m secret:2' || fail "Zigbee2MQTT's password verifies (quotes dropped, colon kept)"
    ! verifies zigbee2mqtt ha-secret-1 || fail "and a wrong one does not"
    assert_eq "$(stat -f %Lp "${pw}" 2> /dev/null || stat -c %a "${pw}")" 600 "readable by the broker's user only"
    ! grep -q "ha-secret-1" "${SB}/role.out" || fail "never prints a secret"
}

test_a_line_that_still_verifies_is_kept_and_other_users_are_removed() {
    new_node 'MOSQUITTO_HOMEASSISTANT_PASSWORD=password
MOSQUITTO_ZIGBEE2MQTT_PASSWORD=z2m'
    mkdir -p "${APPDATA}/mosquitto/config"
    printf '%s\n%s\n' "${UPSTREAM_LINE}" "${UPSTREAM_LINE/homeassistant:/intruder:}" >"${APPDATA}/mosquitto/config/passwd"
    run_role rpi-home "${ENABLED}"
    assert_eq "${ROLE_RC}" 0 "role succeeds: $(tail -n 5 "${SB}/role.out")"
    assert_eq "$(grep '^homeassistant:' "${APPDATA}/mosquitto/config/passwd")" "${UPSTREAM_LINE}" "a hash Mosquitto wrote is recognised and kept byte for byte"
    ! grep -q '^intruder:' "${APPDATA}/mosquitto/config/passwd" || fail "a user this repo does not declare is removed"
    verifies zigbee2mqtt z2m || fail "the missing user is added"
}

test_a_second_run_reports_no_change_and_restarts_nothing() {
    new_node
    run_role rpi-home "${ENABLED}"
    assert_eq "$(cat "${SB}/docker.log")" "restart mosquitto" "the first run restarts the broker once"
    local before
    before="$(tree_hash "${APPDATA}")"
    run_role rpi-home "${ENABLED}"
    assert_eq "${ROLE_RC}" 0 "second run succeeds: $(tail -n 5 "${SB}/role.out")"
    assert_eq "$(changed_count)" 0 "second run reports no change"
    assert_eq "$(tree_hash "${APPDATA}")" "${before}" "the password file is not rehashed"
    assert_eq "$(docker_calls)" 1 "no second restart"
}

test_a_rotated_password_changes_only_that_user() {
    new_node
    run_role rpi-home "${ENABLED}"
    local z2m_line
    z2m_line="$(grep '^zigbee2mqtt:' "${APPDATA}/mosquitto/config/passwd")"
    printf 'MOSQUITTO_HOMEASSISTANT_PASSWORD=rotated\nMOSQUITTO_ZIGBEE2MQTT_PASSWORD="z2m secret:2"\n' > "${SB}/secrets.env"
    run_role rpi-home "${ENABLED}"
    assert_eq "${ROLE_RC}" 0 "role succeeds"
    verifies homeassistant rotated || fail "the new password verifies"
    assert_eq "$(grep '^zigbee2mqtt:' "${APPDATA}/mosquitto/config/passwd")" "${z2m_line}" "the other user's line is untouched"
    assert_eq "$(docker_calls)" 2 "the broker is restarted to load it"
}

test_check_mode_changes_nothing() {
    new_node
    run_role rpi-home "${ENABLED}" --check --diff
    assert_eq "${ROLE_RC}" 0 "check mode succeeds: $(tail -n 5 "${SB}/role.out")"
    assert_eq "$(find "${APPDATA}" -mindepth 1 | wc -l | tr -d ' ')" 0 "nothing created"
    [[ "$(changed_count)" -gt 0 ]] || fail "check mode reports what would change"
    grep -qF 'allow_anonymous false' "${SB}/role.out" || fail "the diff shows the configuration"
    ! grep -q 'ha-secret-1' "${SB}/role.out" || fail "the diff never shows a secret"
    assert_eq "$(docker_calls)" 0 "docker not called"
    run_role rpi-home "${ENABLED}"
    local before
    before="$(tree_hash "${APPDATA}")"
    run_role rpi-home "${ENABLED}" --check --diff
    assert_eq "$(changed_count)" 0 "check mode after a real run reports no change"
    assert_eq "$(tree_hash "${APPDATA}")" "${before}" "and touches nothing"
}

# The real play (what `make deploy-home` runs): on a node without the flag the gate is the first
# thing that happens, so no other role (compose-deploy, or common writing env files) gets to run.
test_deploy_home_refuses_a_node_without_the_flag_before_any_other_task() {
    if ANSIBLE_HOME="${SB}/ansible-home" ansible-doc -t module community.docker.docker_compose_v2 2>&1 | grep -q 'was not found'; then
        # Same rule as scripts/ci_checks.sh: a missing tool is a SKIP locally and a failure in CI.
        [[ -z "${CI:-}" ]] || fail "community.docker is not installed; CI must install ansible/requirements.yml"
        echo "    SKIP: community.docker is not installed (ansible-galaxy collection install -r ansible/requirements.yml); site.yml cannot load" >&2
        return 0
    fi
    new_node
    printf '[rpi_nodes]\nrpi-friend\n' > "${SB}/hosts.ini"
    local rc=0
    ANSIBLE_HOME="${SB}/ansible-home" ANSIBLE_NOCOLOR=1 ANSIBLE_LOCALHOST_WARNING=False ANSIBLE_DEPRECATION_WARNINGS=False \
        ansible-playbook -i "${SB}/hosts.ini" -c local -e ansible_python_interpreter=auto_silent -e ansible_become=false \
        -e "APPDATA_PATH=${APPDATA}" -e "STACKS_PATH=${SB}/stacks" --tags home \
        "${REPO_ROOT}/ansible/site.yml" > "${SB}/role.out" 2>&1 || rc=$?
    [[ ${rc} -ne 0 ]] || fail "deploy-home must refuse: $(tail -n 5 "${SB}/role.out")"
    grep -q "rpi-friend: the home stack is not enabled" "${SB}/role.out" || fail "names the node: $(tail -n 5 "${SB}/role.out")"
    assert_eq "$(grep '^TASK \[' "${SB}/role.out" | grep -vc 'Gathering Facts')" 1 "the gate is the only task that ran (fact gathering reads only)"
    assert_no_path "${SB}/stacks" "no stack directory or home compose file created (check-health would report the home stack missing there)"
    assert_eq "$(find "${APPDATA}" -mindepth 1 | wc -l | tr -d ' ')" 0 "nothing created in app data"
}

run_tests
