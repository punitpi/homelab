#!/usr/bin/env bash
# Read-only home stack check, run ON a node (make check-home pipes it over ssh). Changes nothing
# and needs no privileges (the homelab user can run docker). Reports whether the home stack is
# enabled here and, if so, one section per service. Flags (each on its own line, starting with
# the word):
#   DOWN     a service does not answer where it should
#   EXPOSED  a port that must stay on loopback is published on another address
#
# "Enabled" is read from the node itself: the home stack's compose file is present, which only
# `make deploy-home` puts there, and only on a node with home_stack_enabled in the inventory. The
# inventory flag itself is not visible from the node.
# Overrides (for the tests): STACKS_PATH, HOME_MQTT_PORT.
set -u

STACKS_PATH="${STACKS_PATH:-/opt/stacks}"
mqtt_port="${HOME_MQTT_PORT:-1883}"

echo "node: $(hostname -s)"
if [[ ! -f "${STACKS_PATH}/home/compose.yml" ]]; then
    echo "home stack: not enabled on this node (no ${STACKS_PATH}/home/compose.yml); nothing else to check"
    exit 0
fi
echo "home stack: enabled (${STACKS_PATH}/home/compose.yml present)"

# container_state NAME: running, exited, ... or missing.
container_state() {
    docker inspect -f '{{.State.Status}}' "$1" 2> /dev/null || echo missing
}

# accepts_tcp PORT: true if something accepts a TCP connection on 127.0.0.1:PORT.
accepts_tcp() { (exec 3<> "/dev/tcp/127.0.0.1/$1") 2> /dev/null; }

# --- Mosquitto ---
echo "mosquitto container: $(container_state mosquitto)"
if accepts_tcp "${mqtt_port}"; then
    echo "mosquitto: accepting TCP on 127.0.0.1:${mqtt_port}"
else
    echo "DOWN: mosquitto: nothing accepts TCP on 127.0.0.1:${mqtt_port}. Is the container running? docker logs --tail 50 mosquitto"
fi
published="$(docker port mosquitto 1883/tcp 2> /dev/null || true)"
if [[ -n "${published}" ]]; then
    echo "mosquitto published on: $(tr '\n' ' ' <<< "${published}" | sed 's/ $//')"
    while IFS= read -r addr; do
        [[ -z "${addr}" || "${addr}" == 127.0.0.1:* ]] && continue
        echo "EXPOSED: mosquitto is published on ${addr}; it must be 127.0.0.1 only (stacks/home/compose.yml)"
    done <<< "${published}"
fi
exit 0
