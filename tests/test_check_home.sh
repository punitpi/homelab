#!/usr/bin/env bash
# Tests for scripts/check_home.sh, the read-only home stack report. It runs against a temporary
# stacks directory, a stub `docker` and a real TCP listener on an ephemeral loopback port.
# Checked behaviour: whether the stack is reported enabled, each Mosquitto line and flag, and
# that it never changes anything.

# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# new_node [enabled|disabled]: fake stacks dir and a docker stub under $SB. The stub answers
# `inspect` from $SB/state.txt and `port` from $SB/port.txt.
new_node() {
    mkdir -p "${SB}/stacks/base" "${SB}/stacks/env"
    echo "services: {}" > "${SB}/stacks/base/compose.yml"
    if [[ "${1:-enabled}" == enabled ]]; then
        mkdir -p "${SB}/stacks/home"
        cp "${REPO_ROOT}/stacks/home/compose.yml" "${SB}/stacks/home/compose.yml"
    fi
    echo running > "${SB}/state.txt"
    echo "127.0.0.1:1883" > "${SB}/port.txt"
    cat > "${SB}/bin/docker" <<EOF
#!/bin/bash
echo "\$*" >> "${SB}/docker.log"
case "\$1" in
    inspect) [[ -s "${SB}/state.txt" ]] && cat "${SB}/state.txt" || { echo "Error: No such object: \$*" >&2; exit 1; } ;;
    port) cat "${SB}/port.txt" ;;
    *) echo "unexpected docker call: \$*" >&2; exit 2 ;;
esac
EOF
    chmod +x "${SB}/bin/docker"
}

# listen: a TCP listener on 127.0.0.1 on a free port; sets MQTT_PORT. Stopped when the test ends.
listen() {
    python3 -I -c '
import socket, sys
s = socket.socket()
s.bind(("127.0.0.1", 0))
s.listen(8)
print(s.getsockname()[1], flush=True)
while True:
    c, _ = s.accept()
    c.close()
' > "${SB}/listener.port" &
    LISTENER_PID=$!
    trap 'kill "${LISTENER_PID}" 2> /dev/null; rm -rf "${SB}"' EXIT
    local i
    for i in $(seq 1 50); do
        [[ -s "${SB}/listener.port" ]] && break
        sleep 0.1
    done
    MQTT_PORT="$(cat "${SB}/listener.port")"
    [[ -n "${MQTT_PORT}" ]] || fail "test listener did not start"
}

# free_port: a loopback port nothing listens on; sets MQTT_PORT.
free_port() {
    MQTT_PORT="$(python3 -I -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
}

# run_check: output in $SB/check.out, status in CHECK_RC.
run_check() {
    CHECK_RC=0
    STACKS_PATH="${SB}/stacks" HOME_MQTT_PORT="${MQTT_PORT:-1883}" PATH="${SB}/bin:${PATH}" \
        bash "${SCRIPTS_DIR}/check_home.sh" > "${SB}/check.out" 2>&1 || CHECK_RC=$?
}

has() { grep -qE "$1" "${SB}/check.out" || fail "expected a line matching '$1' in: $(cat "${SB}/check.out")"; }
lacks() { ! grep -qE "$1" "${SB}/check.out" || fail "did not expect a line matching '$1' in: $(cat "${SB}/check.out")"; }

test_a_node_without_the_home_stack_says_so_and_checks_nothing_else() {
    new_node disabled
    run_check
    assert_eq "${CHECK_RC}" 0 "exits 0"
    has '^home stack: not enabled'
    lacks 'mosquitto'
    assert_no_path "${SB}/docker.log" "docker not called"
}

test_a_healthy_broker_is_reported_accepting_on_loopback() {
    new_node
    listen
    run_check
    assert_eq "${CHECK_RC}" 0 "exits 0"
    has '^home stack: enabled'
    has '^mosquitto container: running'
    has "^mosquitto: accepting TCP on 127.0.0.1:${MQTT_PORT}"
    has '^mosquitto published on: 127.0.0.1:1883'
    lacks '^(DOWN|EXPOSED)'
}

test_a_broker_that_does_not_answer_is_flagged() {
    new_node
    : > "${SB}/state.txt"
    free_port
    run_check
    has '^mosquitto container: missing'
    has "^DOWN: mosquitto: nothing accepts TCP on 127.0.0.1:${MQTT_PORT}"
}

test_a_port_published_beyond_loopback_is_flagged() {
    new_node
    printf '0.0.0.0:1883\n[::]:1883\n' > "${SB}/port.txt"
    listen
    run_check
    has '^EXPOSED: mosquitto is published on 0.0.0.0:1883'
    has '^EXPOSED: mosquitto is published on \[::\]:1883'
}

test_the_check_changes_nothing() {
    new_node
    free_port
    local before
    before="$(tree_hash "${SB}/stacks")"
    run_check
    assert_eq "$(tree_hash "${SB}/stacks")" "${before}" "no file changed"
    ! grep -qvE '^(inspect|port) ' "${SB}/docker.log" || fail "only read-only docker calls: $(cat "${SB}/docker.log")"
}

# The real compose file, read by the health check's own parser (the one that decides what
# check-health probes): Mosquitto publishes on loopback only, on its own bridge, at a pinned tag.
test_the_real_home_stack_publishes_mosquitto_on_loopback_only() {
    mkdir -p "${SB}/stacks/home"
    cp "${REPO_ROOT}/stacks/home/compose.yml" "${SB}/stacks/home/"
    local list
    list="$(STACKS_PATH="${SB}/stacks" bash "${SCRIPTS_DIR}/check_health.sh" --list)" || fail "the real file parses"
    assert_eq "$(awk '$1 == "home" && $2 == "mosquitto" {print $4}' <<< "${list}")" "127.0.0.1:1883" "one published port, on 127.0.0.1"
    assert_eq "$(awk '$1 == "home" && $4 != "-" && $4 !~ /^127\.0\.0\.1:[0-9]+(,127\.0\.0\.1:[0-9]+)*$/' <<< "${list}")" "" "no home stack port is published beyond loopback"
    local block
    block="$(awk '/^  mosquitto:/ {on = 1; next} /^  [a-z]/ {on = 0} on' "${REPO_ROOT}/stacks/home/compose.yml")"
    ! grep -q 'network_mode' <<< "${block}" || fail "Mosquitto is not on host networking (that would listen on every address)"
    grep -qx '    image: eclipse-mosquitto:2.1.4-alpine' <<< "${block}" || fail "the image is pinned to 2.1.4-alpine"
    grep -qF '/mosquitto/config:ro' <<< "${block}" || fail "the configuration is mounted read-only"
}

run_tests
