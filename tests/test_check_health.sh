#!/usr/bin/env bash
# Tests for scripts/check_health.sh: one health check, derived from the compose files, that
# reports base and apps for a node. No Docker, network or running services are needed: the
# check reads a fixture stacks directory, and `docker` and `curl` are stand-ins that answer
# from files in the sandbox. TCP ports are real local sockets.

# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

URL_MEALIE_DIRECT="http://localhost:19925/"
URL_MEALIE_PROXY="https://mealie.example.test/"
URL_TRAEFIK_DIRECT="http://localhost:18080/"
URL_TRAEFIK_PROXY="https://traefik.example.test/"

# --- Fixture ---

# start_listener: a local TCP listener that lives at most a minute; sets LISTEN_PORT.
start_listener() {
    python3 -I -c '
import signal, socket
signal.alarm(60)
s = socket.socket()
s.bind(("127.0.0.1", 0))
s.listen(5)
print(s.getsockname()[1], flush=True)
while True:
    s.accept()
' > "${SB}/listener.port" &
    for _ in $(seq 1 50); do
        [[ -s "${SB}/listener.port" ]] && break
        sleep 0.1
    done
    LISTEN_PORT="$(cat "${SB}/listener.port")"
}

# closed_port: a local port nothing listens on; sets CLOSED_PORT.
closed_port() {
    CLOSED_PORT="$(python3 -I -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
}

write_base_compose() { # database-and-cache port
    cat > "${SB}/stacks/base/compose.yml" <<EOF
services:
  traefik:
    image: traefik:v3.6
    container_name: traefik
    ports:
      - "0.0.0.0:18080:80"
    labels:
      - "traefik.enable=true"
      - "traefik.http.routers.traefik-dashboard.rule=Host(\`traefik.\${DOMAIN}\`)"
  postgres:
    image: postgres:16-alpine
    container_name: postgres-base
    ports:
      - "127.0.0.1:$1:5432"
  redis:
    image: redis:7-alpine
    container_name: redis-base
    ports:
      - "127.0.0.1:$1:6379"
networks:
  traefik:
    external: true
EOF
}

write_apps_compose() {
    cat > "${SB}/stacks/apps/compose.yml" <<'EOF'
services:
  mealie:
    image: ghcr.io/example/mealie:latest
    container_name: mealie
    ports:
      - "0.0.0.0:19925:9000"
    labels:
      - "traefik.enable=true"
      - "traefik.http.routers.mealie.rule=Host(`mealie.${DOMAIN}`)"
      - "traefik.http.services.mealie.loadbalancer.server.port=9000"
  worker:
    image: example/worker
    container_name: worker
EOF
}

# setup_node [apps-enabled]: a healthy fixture node with the base stack, and the apps stack
# when APPS_ENABLED is set to true in the node's local.env.
setup_node() {
    mkdir -p "${SB}/stacks/base" "${SB}/stacks/apps" "${SB}/stacks/env" "${SB}/containers" "${SB}/responses"
    start_listener
    write_base_compose "${LISTEN_PORT}"
    write_apps_compose
    echo "APPS_ENABLED=${1:-true}" > "${SB}/stacks/env/local.env"
    install_stubs
    local c
    for c in traefik postgres-base redis-base mealie worker; do set_container "${c}" running/healthy; done
    respond "${URL_MEALIE_DIRECT}" 200:0
    respond "${URL_MEALIE_PROXY}" 200:0
    respond "${URL_TRAEFIK_DIRECT}" 301:0
    respond "${URL_TRAEFIK_PROXY}" 302:0
}

install_stubs() {
    cat > "${SB}/bin/docker" <<'EOF'
#!/bin/bash
# Stand-in: only `docker inspect -f FORMAT NAME`; prints the state recorded for NAME.
name="${*: -1}"
f="${SB_LOG_DIR}/containers/${name}"
[[ -f "${f}" ]] || exit 1
cat "${f}"
EOF
    cat > "${SB}/bin/curl" <<'EOF'
#!/bin/bash
# Stand-in: answers by URL (the last argument) from ${SB_LOG_DIR}/responses/<url>, one
# "CODE:EXITCODE" line per call; the last line repeats. An unknown URL refuses the connection.
url="${*: -1}"
echo "${url}" >> "${SB_LOG_DIR}/curl.log"
f="${SB_LOG_DIR}/responses/$(printf '%s' "${url}" | tr -c 'A-Za-z0-9' '_')"
[[ -f "${f}" ]] || { printf '000'; exit 7; }
n="$(cat "${f}.n" 2> /dev/null || echo 0)"
n=$((n + 1))
echo "${n}" > "${f}.n"
line="$(sed -n "${n}p" "${f}")"
[[ -n "${line}" ]] || line="$(tail -n 1 "${f}")"
printf '%s' "${line%%:*}"
exit "${line##*:}"
EOF
    chmod +x "${SB}/bin/docker" "${SB}/bin/curl"
}

set_container() { # name state[/health]
    printf '%s\n' "$2" > "${SB}/containers/$1"
}

respond() { # url CODE:EXITCODE...
    local url="$1" f
    shift
    f="${SB}/responses/$(printf '%s' "${url}" | tr -c 'A-Za-z0-9' '_')"
    printf '%s\n' "$@" > "${f}"
    rm -f "${f}.n"
}

curl_calls() { # url: how many times the check asked for it
    grep -cxF "$1" "${SB}/curl.log" 2> /dev/null || true
}

# run_check [args...]: sets CHECK_RC and CHECK_OUT (stdout and stderr together).
run_check() {
    CHECK_RC=0
    CHECK_OUT="$(
        env STACKS_PATH="${SB}/stacks" DOMAIN=example.test CHECK_RETRIES=3 CHECK_DELAY=0 \
            SB_LOG_DIR="${SB}" PATH="${SB}/bin:${PATH}" \
            bash "${SCRIPTS_DIR}/check_health.sh" "$@" 2>&1
    )" || CHECK_RC=$?
}

assert_out_has() { # text message
    grep -qF -- "$1" <<< "${CHECK_OUT}" || fail "$2: no '$1' in output:
${CHECK_OUT}"
}

assert_out_lacks() { # text message
    ! grep -qF -- "$1" <<< "${CHECK_OUT}" || fail "$2: unexpected '$1' in output:
${CHECK_OUT}"
}

# --- Tests ---

test_a_healthy_node_reports_base_and_apps_in_one_run() {
    setup_node
    run_check
    assert_eq "${CHECK_RC}" 0 "everything is up"
    local s
    for s in traefik postgres redis mealie worker; do assert_out_has "${s}" "service ${s} is reported"; done
}

test_a_service_added_to_a_compose_file_is_checked_with_no_other_edit() {
    setup_node
    cat >> "${SB}/stacks/apps/compose.yml" <<'EOF'
  newapp:
    image: example/newapp
    container_name: newapp-box
    ports:
      - "0.0.0.0:19999:80"
    labels:
      - "traefik.enable=true"
      - "traefik.http.routers.newapp.rule=Host(`new.${DOMAIN}`)"
EOF
    set_container newapp-box running/healthy
    respond "http://localhost:19999/" 200:0
    respond "https://new.example.test/" 200:0
    run_check
    assert_eq "${CHECK_RC}" 0 "the new service is up"
    assert_out_has "newapp" "the new service appears"
    assert_eq "$(curl_calls http://localhost:19999/)" 1 "its published port was probed"
    assert_eq "$(curl_calls https://new.example.test/)" 1 "its router hostname was probed"
}

test_a_removed_service_is_no_longer_checked() {
    setup_node
    write_base_compose "${LISTEN_PORT}"
    printf 'services:\n  worker:\n    container_name: worker\n' > "${SB}/stacks/apps/compose.yml"
    run_check
    assert_out_lacks "mealie" "mealie is gone from the compose file"
}

test_apps_are_skipped_on_a_node_that_does_not_run_them() {
    setup_node false
    rm -f "${SB}/containers/mealie"
    run_check
    assert_eq "${CHECK_RC}" 0 "a standby is healthy without its apps"
    assert_out_lacks "mealie" "apps are not checked"
    assert_out_has "postgres" "base is checked"
    assert_out_has "APPS_ENABLED" "the skip is explained"
}

test_apps_are_skipped_when_local_env_is_missing() {
    setup_node
    rm -f "${SB}/stacks/env/local.env"
    run_check
    assert_out_lacks "mealie" "no APPS_ENABLED means no apps"
}

test_the_apps_enabled_variable_overrides_local_env() {
    setup_node false
    CHECK_RC=0
    CHECK_OUT="$(env APPS_ENABLED=true STACKS_PATH="${SB}/stacks" DOMAIN=example.test CHECK_RETRIES=1 CHECK_DELAY=0 \
        SB_LOG_DIR="${SB}" PATH="${SB}/bin:${PATH}" bash "${SCRIPTS_DIR}/check_health.sh" 2>&1)" || CHECK_RC=$?
    assert_out_has "mealie" "the override turns the apps on"
}

test_a_service_that_is_slow_to_start_is_retried_until_it_answers() {
    setup_node
    respond "${URL_MEALIE_DIRECT}" 000:7 000:7 200:0
    run_check
    assert_eq "${CHECK_RC}" 0 "it came up within the retries"
    assert_eq "$(curl_calls "${URL_MEALIE_DIRECT}")" 3 "two refusals, then success"
}

test_a_service_that_never_answers_is_named_with_a_likely_cause() {
    setup_node
    respond "${URL_MEALIE_DIRECT}" 000:7
    run_check
    assert_eq "${CHECK_RC}" 1 "a dead service fails the run"
    assert_out_has "http://localhost:19925" "the failing endpoint is named"
    assert_out_has "mealie" "the failing service is named"
    assert_out_has "docker logs --tail 50 mealie" "the cause points at the container logs"
    assert_eq "$(curl_calls "${URL_MEALIE_DIRECT}")" 3 "it was retried the full count first"
}

test_a_missing_container_is_reported_without_retrying() {
    setup_node
    rm -f "${SB}/containers/mealie"
    run_check
    assert_eq "${CHECK_RC}" 1 "fails"
    assert_out_has "not found" "says the container does not exist"
    assert_out_has "docker compose up -d" "says how to start it"
    assert_eq "$(curl_calls "${URL_MEALIE_DIRECT}")" 0 "nothing to probe, so no retries"
}

test_a_container_that_was_created_but_never_started_is_reported() {
    setup_node
    set_container mealie created
    run_check
    assert_eq "${CHECK_RC}" 1 "fails"
    assert_out_has "never started" "explains Created state"
    assert_out_has "cd ${SB}/stacks/apps && docker compose up -d" "gives the stack's own command"
}

test_a_stopped_container_points_at_its_logs() {
    setup_node
    set_container mealie exited
    run_check
    assert_eq "${CHECK_RC}" 1 "fails"
    assert_out_has "docker logs --tail 50 mealie" "points at the logs"
}

test_an_unhealthy_container_is_a_failure() {
    setup_node
    set_container mealie running/unhealthy
    run_check
    assert_eq "${CHECK_RC}" 1 "fails"
    assert_out_has "health check" "says its own health check fails"
}

test_a_container_still_starting_is_waited_for_then_reported() {
    setup_node
    set_container mealie running/starting
    run_check
    assert_eq "${CHECK_RC}" 1 "never became healthy"
    assert_out_has "still starting" "says so"
}

test_a_container_with_no_health_check_of_its_own_is_judged_by_its_endpoint() {
    setup_node
    set_container mealie running
    run_check
    assert_eq "${CHECK_RC}" 0 "running plus an answering endpoint is healthy"
}

test_redirects_and_login_walls_count_as_up_but_a_server_error_does_not() {
    setup_node
    respond "${URL_MEALIE_DIRECT}" 302:0
    run_check
    assert_eq "${CHECK_RC}" 0 "302 is up"
    respond "${URL_MEALIE_DIRECT}" 401:0
    run_check
    assert_eq "${CHECK_RC}" 0 "401 is up"
    respond "${URL_MEALIE_DIRECT}" 500:0
    run_check
    assert_eq "${CHECK_RC}" 1 "500 is a failure"
    assert_out_has "500" "the status is shown"
    assert_eq "$(curl_calls "${URL_MEALIE_DIRECT}")" 3 "an answering app is probed once per run, never retried"
}

test_traefik_not_routing_a_host_that_answers_directly_names_traefik() {
    setup_node
    respond "${URL_MEALIE_PROXY}" 404:0
    run_check
    assert_eq "${CHECK_RC}" 1 "fails"
    assert_out_has "https://mealie.example.test" "the hostname endpoint is named"
    assert_out_has "Traefik" "the cause points at Traefik"
    assert_out_has "v3.6" "mentions the known old-Traefik cause"
    assert_eq "$(curl_calls "${URL_MEALIE_PROXY}")" 3 "a 404 right after start is retried"
}

test_a_router_that_comes_up_after_a_few_tries_passes() {
    setup_node
    respond "${URL_MEALIE_PROXY}" 404:0 502:0 200:0
    run_check
    assert_eq "${CHECK_RC}" 0 "Traefik picked the container up in time"
}

test_a_bad_gateway_points_at_the_backend_port() {
    setup_node
    respond "${URL_MEALIE_PROXY}" 502:0
    run_check
    assert_eq "${CHECK_RC}" 1 "fails"
    assert_out_has "loadbalancer.server.port" "502 points at the router's backend port"
}

test_a_tls_failure_through_traefik_points_at_the_certificate() {
    setup_node
    respond "${URL_MEALIE_PROXY}" 000:60
    run_check
    assert_eq "${CHECK_RC}" 1 "fails"
    assert_out_has "certificate" "says the certificate is the problem"
}

test_the_traefik_probe_is_skipped_with_a_note_when_the_domain_is_unknown() {
    setup_node
    CHECK_RC=0
    CHECK_OUT="$(env -u DOMAIN STACKS_PATH="${SB}/stacks" CHECK_RETRIES=1 CHECK_DELAY=0 \
        SB_LOG_DIR="${SB}" PATH="${SB}/bin:${PATH}" bash "${SCRIPTS_DIR}/check_health.sh" 2>&1)" || CHECK_RC=$?
    assert_eq "${CHECK_RC}" 0 "the direct checks still pass"
    assert_out_has "DOMAIN" "the skip is explained"
    assert_eq "$(curl_calls "${URL_MEALIE_PROXY}")" 0 "no proxy probe without a hostname"
}

test_the_domain_is_read_from_the_stacks_env_file_when_not_in_the_environment() {
    setup_node
    echo "DOMAIN=from-env-file.test" > "${SB}/stacks/apps/.env"
    echo "DOMAIN=from-env-file.test" > "${SB}/stacks/base/.env"
    respond "https://mealie.from-env-file.test/" 200:0
    respond "https://traefik.from-env-file.test/" 200:0
    CHECK_RC=0
    CHECK_OUT="$(env -u DOMAIN STACKS_PATH="${SB}/stacks" CHECK_RETRIES=1 CHECK_DELAY=0 \
        SB_LOG_DIR="${SB}" PATH="${SB}/bin:${PATH}" bash "${SCRIPTS_DIR}/check_health.sh" 2>&1)" || CHECK_RC=$?
    assert_eq "${CHECK_RC}" 0 "passes"
    assert_eq "$(curl_calls "https://mealie.from-env-file.test/")" 1 "the hostname used the .env DOMAIN"
}

test_a_database_is_checked_by_connecting_to_its_port() {
    setup_node
    run_check
    assert_eq "${CHECK_RC}" 0 "an open port is up"
    closed_port
    write_base_compose "${CLOSED_PORT}"
    run_check
    assert_eq "${CHECK_RC}" 1 "a closed port is down"
    assert_out_has "postgres-base" "the database is named"
    assert_out_has "${CLOSED_PORT}" "its port is named"
    assert_eq "$(curl_calls "http://localhost:${CLOSED_PORT}/")" 0 "a database is never probed with HTTP"
}

test_a_service_with_no_ports_is_judged_by_its_container_alone() {
    setup_node
    set_container worker exited
    run_check
    assert_eq "${CHECK_RC}" 1 "a stopped worker fails"
    assert_out_has "worker" "named"
}

test_a_service_without_container_name_uses_the_compose_default_name() {
    setup_node
    printf 'services:\n  quiet:\n    image: example/quiet\n' > "${SB}/stacks/apps/compose.yml"
    set_container apps-quiet-1 running
    run_check
    assert_eq "${CHECK_RC}" 0 "found under <stack>-<service>-1"
    run_check --list
    assert_out_has "apps-quiet-1" "the default name is shown in the derived inventory"
}

test_map_style_labels_and_long_form_ports_are_understood() {
    setup_node
    cat > "${SB}/stacks/apps/compose.yml" <<'EOF'
services:
  fancy:
    image: example/fancy
    container_name: fancy
    ports:
      - target: 80
        published: 19777
        host_ip: 0.0.0.0
    labels:
      traefik.enable: "true"
      traefik.http.routers.fancy.rule: "Host(`fancy.${DOMAIN}`)"
EOF
    set_container fancy running
    respond "http://localhost:19777/" 200:0
    respond "https://fancy.example.test/" 200:0
    run_check
    assert_eq "${CHECK_RC}" 0 "up"
    assert_eq "$(curl_calls http://localhost:19777/)" 1 "the long-form published port was probed"
    assert_eq "$(curl_calls https://fancy.example.test/)" 1 "the map-style label was used"
}

test_a_router_without_traefik_enable_is_not_probed() {
    setup_node
    cat > "${SB}/stacks/apps/compose.yml" <<'EOF'
services:
  hidden:
    image: example/hidden
    container_name: hidden
    labels:
      - "traefik.http.routers.hidden.rule=Host(`hidden.${DOMAIN}`)"
EOF
    set_container hidden running
    run_check
    assert_eq "$(curl_calls https://hidden.example.test/)" 0 "exposedbydefault is false, so no route exists"
}

test_a_ports_entry_that_cannot_be_read_is_flagged_not_dropped() {
    setup_node
    cat > "${SB}/stacks/apps/compose.yml" <<'EOF'
services:
  odd:
    image: example/odd
    container_name: odd
    ports:
      - "${ODD_PORT}:80"
EOF
    set_container odd running
    run_check
    assert_out_has "odd" "the service is still listed"
    assert_out_has "WARNING" "the unreadable port is called out"
}

# --- Host-networked services: declared probe labels ---

URL_HA_DIRECT="http://localhost:18123/"
URL_HA_PROXY="https://ha.example.test/"

# setup_home_stack: a healthy node plus a home stack whose host-networked services declare
# their probes the way the real one does: Home Assistant a port and a hostname (routed by a
# Traefik file route, so no traefik labels), the Matter server a port only.
setup_home_stack() {
    setup_node
    mkdir -p "${SB}/stacks/home"
    cat > "${SB}/stacks/home/compose.yml" <<EOF
services:
  homeassistant:
    image: ghcr.io/home-assistant/home-assistant:2026.12.1
    container_name: homeassistant
    network_mode: host
    labels:
      - "homelab.health.port=18123"
      - "homelab.health.host=ha.\${DOMAIN}"
  matter-server:
    image: ghcr.io/matter-js/matterjs-server:1.6.1
    container_name: matter-server
    network_mode: "host"
    labels:
      homelab.health.port: "${LISTEN_PORT}"
EOF
    set_container homeassistant running
    set_container matter-server running
    respond "${URL_HA_DIRECT}" 200:0
    respond "${URL_HA_PROXY}" 200:0
}

test_a_host_networked_service_is_probed_on_its_declared_port() {
    setup_home_stack
    run_check
    assert_eq "${CHECK_RC}" 0 "everything is up"
    assert_eq "$(curl_calls "${URL_HA_DIRECT}")" 1 "the declared port is probed over HTTP (a hostname is declared)"
    respond "${URL_HA_DIRECT}" 000:7
    run_check
    assert_eq "${CHECK_RC}" 1 "a dead declared port fails the run"
    assert_out_has "homeassistant: http://localhost:18123" "the failing service and its declared port are named"
}

test_a_declared_port_without_a_hostname_gets_a_tcp_connect() {
    setup_home_stack
    run_check
    assert_eq "${CHECK_RC}" 0 "the Matter server's port accepts connections"
    assert_eq "$(curl_calls "http://localhost:${LISTEN_PORT}/")" 0 "no hostname declared, so never probed with HTTP"
    closed_port
    sed -i.bak "s/\"${LISTEN_PORT}\"/\"${CLOSED_PORT}\"/" "${SB}/stacks/home/compose.yml"
    run_check
    assert_eq "${CHECK_RC}" 1 "a closed declared port fails the run"
    assert_out_has "matter-server: 127.0.0.1:${CLOSED_PORT}" "the failing service and its port are named"
}

test_a_declared_hostname_is_probed_through_traefik() {
    setup_home_stack
    run_check
    assert_eq "$(curl_calls "${URL_HA_PROXY}")" 1 "the declared hostname is probed though no traefik label exists"
    respond "${URL_HA_PROXY}" 404:0
    run_check
    assert_eq "${CHECK_RC}" 1 "a 404 through Traefik fails the run"
    assert_out_has "homeassistant: https://ha.example.test: HTTP 404 from Traefik" "the service, hostname and Traefik are named"
    assert_out_has "file route" "the cause fits a service routed by a Traefik file route, not labels"
    respond "${URL_HA_PROXY}" 502:0
    run_check
    assert_eq "${CHECK_RC}" 1 "a 502 through Traefik fails the run"
    assert_out_has "homeassistant: https://ha.example.test: HTTP 502 from Traefik" "the service, hostname and Traefik are named"
    assert_out_has "firewall" "the cause points at the host route and the firewall, not container networks"
}

test_a_host_networked_service_without_a_declaration_is_reported_as_unchecked() {
    setup_home_stack
    cat >> "${SB}/stacks/home/compose.yml" <<'EOF'
  zigbee2mqtt:
    image: ghcr.io/koenkk/zigbee2mqtt:2.14.4
    container_name: zigbee2mqtt
    network_mode: host
EOF
    set_container zigbee2mqtt running
    run_check
    assert_eq "${CHECK_RC}" 0 "an undeclared port is reported, not failed"
    assert_out_has "zigbee2mqtt: host networking and no homelab.health.port label" "the unchecked service is listed with what to add"
    run_check --list
    assert_out_has "unchecked" "the derived inventory shows it unchecked too"
    set_container zigbee2mqtt exited
    run_check
    assert_eq "${CHECK_RC}" 1 "its container is still checked"
    assert_out_has "docker logs --tail 50 zigbee2mqtt" "the stopped container is named"
}

test_probe_labels_on_a_service_with_published_ports_are_flagged_and_change_nothing() {
    setup_node
    cat >> "${SB}/stacks/apps/compose.yml" <<'EOF'
  bridged:
    image: example/bridged
    container_name: bridged
    ports:
      - "0.0.0.0:19998:80"
    labels:
      - "homelab.health.port=19997"
EOF
    set_container bridged running
    run_check
    assert_out_has "WARNING: apps/bridged: homelab.health.* labels are read only for network_mode: host" "the ignored label is called out"
    assert_out_has ":19998" "the published port is still the probe"
}

test_list_prints_the_derived_services_without_probing_anything() {
    setup_node
    run_check --list
    assert_eq "${CHECK_RC}" 0 "list succeeds"
    assert_out_has "mealie" "services are listed"
    assert_out_has "19925" "with their ports"
    assert_out_has "mealie.\${DOMAIN}" "and their router hostnames"
    assert_no_path "${SB}/curl.log" "nothing was probed"
}

test_the_real_compose_files_yield_every_service_and_published_port() {
    mkdir -p "${SB}/stacks/env"
    cp -R "${REPO_ROOT}/stacks/base" "${REPO_ROOT}/stacks/apps" "${SB}/stacks/"
    echo "APPS_ENABLED=true" > "${SB}/stacks/env/local.env"
    install_stubs
    run_check --list
    assert_eq "${CHECK_RC}" 0 "the real files parse"
    local s
    for s in traefik postgres-base redis-base mealie wallos sterling-pdf searxng code-server open-webui audiobookshelf n8n homarr paperless-ngx; do
        assert_out_has "${s}" "real service ${s}"
    done
    local p
    for p in 9925 8282 8082 8083 8443 8084 13378 5678 7575 8000 5432 6379; do
        assert_out_has ":${p}" "real published port ${p}"
    done
    assert_eq "$(grep -c '^base \|^apps ' <<< "${CHECK_OUT}")" 13 "exactly the 13 services, no more or less"
}

test_it_fails_clearly_when_there_are_no_compose_files() {
    mkdir -p "${SB}/stacks"
    install_stubs
    run_check
    assert_eq "${CHECK_RC}" 2 "a usage error, not a pass"
    assert_out_has "compose.yml" "says what is missing"
}

run_tests
