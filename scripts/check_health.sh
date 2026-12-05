#!/bin/bash
# Runs ON a node (piped over ssh by `make check-health`): one health report for every stack
# deployed there (base, apps where enabled, and any other, such as home).
#
# The set of services is derived from the compose files deployed on the node
# (${STACKS_PATH}/<stack>/compose.yml), so adding a service to a compose file is all it takes
# for it to be checked. For each service it checks:
#   - the container: running, and healthy when the image reports health
#   - each published port: an HTTP answer for a routed service, a TCP connect otherwise
#   - each Traefik router hostname (Host(`...`) label), through this node's Traefik, to tell
#     "the app is down" from "the app is up but Traefik is not routing to it"
# A service with network_mode: host publishes nothing to derive from, so it declares its probe
# in labels only this check reads: homelab.health.port (HTTP when a host is declared, TCP
# otherwise) and optionally homelab.health.host (a hostname such as ha.${DOMAIN}, probed
# through Traefik). Without homelab.health.port it is listed as unchecked, never skipped.
# A service that is still starting is retried, so slow Pi boots are not reported as DOWN.
# Every failure is named with its endpoint and likely causes. Exit status: 0 healthy, 1 a
# service failed, 2 the check could not run. See docs/HEALTH-CHECKS.md.
#
#   check_health.sh          check every service
#   check_health.sh --list   print the derived services and endpoints, probe nothing
#
# Tunables: CHECK_RETRIES (default 6) and CHECK_DELAY seconds between tries (default 5);
# STACKS_PATH (default /opt/stacks); APPS_ENABLED and DOMAIN override what is read from
# ${STACKS_PATH}/env/local.env and ${STACKS_PATH}/<stack>/.env.

set -u

STACKS_PATH="${STACKS_PATH:-/opt/stacks}"
RETRIES="${CHECK_RETRIES:-6}"
DELAY="${CHECK_DELAY:-5}"
DOLLAR='$'
DOMAIN_REF="${DOLLAR}{DOMAIN}" # how compose files write the domain in a router rule

# Reads one compose file and prints one tab-separated record per service:
#   svc STACK SERVICE CONTAINER PORTS HOSTS PROBE (PORTS: ip:port,...  HOSTS: names,...  "-" if none;
#                                                  PROBE: derived, declared or unchecked)
#   warn MESSAGE                                  (something it could not read)
# Understands what these files use: list or map labels, short or long port syntax. Only labels
# of services with traefik.enable=true yield hostnames (Traefik runs with exposedbydefault=false).
# A service with network_mode: host has no published ports to derive from (Docker discards
# them), so its probe comes from its own labels instead: homelab.health.port (probed directly)
# and, optionally, homelab.health.host (probed through Traefik). PROBE is "declared" when the
# port label is there and "unchecked" when it is not.
# POSIX awk only: the nodes have mawk or gawk.
read -r -d '' PARSER <<'AWK'
function unq(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); if (s ~ /^".*"$/ || s ~ /^\047.*\047$/) s = substr(s, 2, length(s) - 2); return s }
function addport(ip, host,    k) {
    if (host !~ /^[0-9]+$/) { warn = warn sprintf("warn\t%s/%s: cannot read published port \"%s\"; it is not checked\n", stack, name, host); return }
    ports = (ports == "" ? "" : ports ",") ip ":" host
}
function shortport(item,    n, f) {
    sub(/\/[a-z]+$/, "", item)
    n = split(item, f, ":")
    if (n == 1) return
    if (n == 2) addport("0.0.0.0", f[1])
    else addport(f[1], f[2])
}
function flushlong() {
    if (lp_pub != "") addport(lp_ip == "" ? "0.0.0.0" : lp_ip, lp_pub)
    lp_pub = ""; lp_ip = ""
}
function label(key, val,    s, inner, h) {
    if (key == "traefik.enable") { enabled = (val == "true"); return }
    if (key == "homelab.health.port") { hport = val; return }
    if (key == "homelab.health.host") { hhost = val; return }
    if (key ~ /^traefik\.http\.routers\.[^.]+\.rule$/) {
        s = val
        while (match(s, /Host\([^)]*\)/)) {
            inner = substr(s, RSTART + 5, RLENGTH - 6)
            s = substr(s, RSTART + RLENGTH)
            while (match(inner, /`[^`]*`/)) {
                h = substr(inner, RSTART + 1, RLENGTH - 2)
                inner = substr(inner, RSTART + RLENGTH)
                hosts = (hosts == "" ? "" : hosts ",") h
            }
        }
    }
}
function flush(    probe) {
    if (name == "") return
    flushlong()
    probe = "derived"
    if (!enabled) hosts = ""
    if (netmode == "host") {
        ports = ""
        if (hport != "") addport("127.0.0.1", hport)
        probe = (ports == "" ? "unchecked" : "declared")
        if (hhost != "") hosts = hhost
    } else if (hport != "" || hhost != "") {
        warn = warn sprintf("warn\t%s/%s: homelab.health.* labels are read only for network_mode: host services; they are ignored here\n", stack, name)
    }
    printf "%s", warn
    printf "svc\t%s\t%s\t%s\t%s\t%s\t%s\n", stack, name, (cname == "" ? stack "-" name "-1" : cname), (ports == "" ? "-" : ports), (hosts != "" ? hosts : "-"), probe
    name = ""
}
{
    line = $0; sub(/\r$/, "", line)
    if (line ~ /^[ \t]*(#.*)?$/) next
    t = line; sub(/^[ \t]+/, "", t)
    ind = length(line) - length(t)
    if (ind == 0) { flush(); insvc = (t ~ /^services:/); next }
    if (!insvc) next
    if (ind == 2 && t ~ /^[A-Za-z0-9._-]+:[ \t]*$/) {
        flush(); name = t; sub(/:.*$/, "", name)
        cname = ""; ports = ""; hosts = ""; enabled = 0; warn = ""; sect = ""; lp_pub = ""; lp_ip = ""
        netmode = ""; hport = ""; hhost = ""
        next
    }
    if (name == "") next
    if (ind == 4 && t !~ /^-/ && t ~ /^[A-Za-z_][A-Za-z0-9_.-]*:/) {
        flushlong()
        sect = t; sub(/:.*$/, "", sect)
        if (sect == "container_name") { cname = t; sub(/^[^:]*:/, "", cname); cname = unq(cname) }
        else if (sect == "network_mode") { netmode = t; sub(/^[^:]*:/, "", netmode); netmode = unq(netmode) }
        next
    }
    if (sect == "ports") {
        if (t ~ /^-/) {
            flushlong()
            item = t; sub(/^-[ \t]*/, "", item)
            if (item ~ /^[A-Za-z_]+:/) { t = item } else { shortport(unq(item)); next }
        }
        if (t ~ /^published:/) { v = t; sub(/^published:/, "", v); lp_pub = unq(v) }
        else if (t ~ /^host_ip:/) { v = t; sub(/^host_ip:/, "", v); lp_ip = unq(v) }
    } else if (sect == "labels") {
        item = t; sub(/^-[ \t]*/, "", item); item = unq(item)
        if (item ~ /^[^=: ]+=/) { k = item; sub(/=.*$/, "", k); v = item; sub(/^[^=]*=/, "", v); label(k, unq(v)) }
        else if (item ~ /^[^=: ]+:/) { k = item; sub(/:.*$/, "", k); v = item; sub(/^[^:]*:[ \t]*/, "", v); label(k, unq(v)) }
    }
}
END { flush() }
AWK

# --- Which stacks and values apply to this node ---

# env_value FILE KEY: the value of one KEY=value line (quotes and CR dropped); empty if absent.
# Reads only that line, the same way the compose-deploy role reads DOMAIN.
env_value() {
    local v
    v="$(grep -s "^$2=" "$1" | tail -n 1 | cut -d= -f2-)"
    v="${v%$'\r'}"
    v="${v#[\"\']}"
    v="${v%[\"\']}"
    printf '%s' "${v}"
}

apps_enabled() {
    local v="${APPS_ENABLED:-}"
    [[ -n "${v}" ]] || v="$(env_value "${STACKS_PATH}/env/local.env" APPS_ENABLED)"
    [[ "${v}" == true || "${v}" == True || "${v}" == TRUE ]]
}

domain_for() { # stack
    local v="${DOMAIN:-}"
    [[ -n "${v}" ]] || v="$(env_value "${STACKS_PATH}/$1/.env" DOMAIN)"
    printf '%s' "${v}"
}

# --- Probes (everything external goes through docker and curl, which tests replace) ---

container_state() { # name -> "running", "running/healthy", "exited", ... or "missing"
    docker inspect -f '{{.State.Status}}{{if .State.Health}}/{{.State.Health.Status}}{{end}}' "$1" 2> /dev/null || echo missing
}

# probe_http URL [curl args...] -> sets CODE and CURL_RC
probe_http() {
    local url="$1"
    shift
    CODE="$(curl -4 -s -o /dev/null -w '%{http_code}' "$@" "${url}" 2> /dev/null)"
    CURL_RC=$?
    [[ -n "${CODE}" ]] || CODE=000
}

probe_tcp() { (exec 3<> "/dev/tcp/127.0.0.1/$1") 2> /dev/null; }

# An answer that means the service is up: success, a redirect, or a login wall.
http_up() { case "$1" in 2?? | 3?? | 401 | 403) return 0 ;; *) return 1 ;; esac; }

# --- One service ---

PROBLEMS=()
NOTES=()
UNCHECKED=()
ANY_FAILED=0

add_problem() { # service endpoint what cause
    PROBLEMS+=("$(printf '%s\t%s\t%s\t%s' "$1" "$2" "$3" "$4")")
}

check_service() { # stack service container ports hosts probe
    local stack="$1" service="$2" container="$3" ports="$4" hosts="$5" probe="$6"
    local port="" domain host="" proxy_url="" direct_url="" try
    local state direct_res proxy_res pending failed
    local -a found=()

    [[ "${ports}" == - ]] || { port="${ports%%,*}"; port="${port##*:}"; }
    if [[ "${hosts}" != - ]]; then
        host="${hosts%%,*}"
        domain="$(domain_for "${stack}")"
        if [[ "${host}" == *"${DOMAIN_REF}"* && -n "${domain}" ]]; then
            host="${host//"${DOMAIN_REF}"/${domain}}"
        fi
        if [[ "${host}" == *'$'* ]]; then
            NOTES+=("${service}: cannot resolve ${host} (DOMAIN is not set in the environment or ${STACKS_PATH}/${stack}/.env); the Traefik route is not checked")
            host=""
        fi
    fi
    [[ -z "${host}" ]] || proxy_url="https://${host}/"
    # A routed service is an HTTP app; anything else with a port (a database) gets a TCP connect.
    if [[ -n "${port}" && "${hosts}" != - ]]; then direct_url="http://localhost:${port}/"; fi

    # Where Traefik's route comes from decides what to check when it fails: container labels and
    # the traefik network for a derived service; a file route to the host for a host-networked one.
    local route_404="Otherwise check the container is on the traefik network and the router labels (docker logs --tail 50 traefik)"
    local route_5xx="wrong loadbalancer.server.port label, the container is not on the traefik network, or the app is still starting"
    if [[ "${probe}" != derived ]]; then
        route_404="Otherwise check the Traefik file route for ${host} is deployed on this node: a host-networked service has no labels Traefik can read (docker logs --tail 50 traefik)"
        route_5xx="the file route's backend address or port is wrong, the firewall does not let the traefik network reach port ${port:-?} on the host, or the app is still starting"
    fi

    for ((try = 1; try <= RETRIES; try++)); do
        pending=0
        failed=0
        found=()
        direct_res="-"
        proxy_res="-"
        state="$(container_state "${container}")"

        case "${state}" in
            missing)
                failed=1
                found+=("${container}|container ${container} not found|Not deployed, or removed. Deploy the ${stack} stack (make deploy-${stack}), or on the node: cd ${STACKS_PATH}/${stack} && docker compose up -d")
                ;;
            created*)
                failed=1
                found+=("${container}|container ${container} was created but never started|Compose created it and then stopped. On the node: cd ${STACKS_PATH}/${stack} && docker compose up -d")
                ;;
            exited* | dead*)
                failed=1
                found+=("${container}|container ${container} is ${state}|It stopped or crashed. Read the end of its log: docker logs --tail 50 ${container}")
                ;;
            paused*)
                failed=1
                found+=("${container}|container ${container} is paused|Resume it: docker unpause ${container}")
                ;;
            restarting*)
                pending=1
                found+=("${container}|container ${container} keeps restarting|It crashes on start. Read its log: docker logs --tail 50 ${container}")
                ;;
            */unhealthy)
                failed=1
                found+=("${container}|container ${container} is unhealthy|Its own health check fails. See docker inspect --format '{{json .State.Health}}' ${container} and docker logs --tail 50 ${container}")
                ;;
            */starting)
                pending=1
                found+=("${container}|container ${container} is still starting|Its health check has not passed yet after ${RETRIES} tries; give it time, then docker logs --tail 50 ${container}")
                ;;
        esac

        # Probe only a container that exists and runs: a stopped one has nothing to wait for.
        if [[ "${failed}" -eq 0 ]]; then
            if [[ -n "${port}" ]]; then
                if [[ -n "${direct_url}" ]]; then
                    probe_http "${direct_url}" --max-time 5
                    direct_res="${CODE}"
                    if [[ "${CODE}" == 000 ]]; then
                        pending=1
                        direct_res="no answer"
                        found+=("${direct_url%/}|no answer on port ${port}|Nothing is listening although the container runs: it is still starting, has crashed inside, or the published port in the compose file is wrong. docker logs --tail 50 ${container}")
                    elif ! http_up "${CODE}"; then
                        failed=1
                        found+=("${direct_url%/}|unexpected HTTP ${CODE}|The app answers but with an error. docker logs --tail 50 ${container}")
                    fi
                elif probe_tcp "${port}"; then
                    direct_res="open"
                else
                    pending=1
                    direct_res="refused"
                    found+=("127.0.0.1:${port}|nothing accepts connections on port ${port}|The service is still starting, has crashed, or the published port in the compose file is wrong. docker logs --tail 50 ${container}")
                fi
            fi
            if [[ -n "${proxy_url}" ]]; then
                probe_http "${proxy_url}" --max-time 8 --resolve "${host}:443:127.0.0.1"
                proxy_res="${CODE}"
                if [[ "${CURL_RC}" -ne 0 ]]; then
                    pending=1
                    proxy_res="rc ${CURL_RC}"
                    case "${CURL_RC}" in
                        35 | 51 | 58 | 60 | 77 | 83) found+=("${proxy_url%/}|TLS problem (curl exit ${CURL_RC})|Traefik has no valid certificate for ${host}: it may still be requesting one, the Cloudflare token or ACME email may be wrong, or the certificate expired. docker logs --tail 50 traefik") ;;
                        7) found+=("${proxy_url%/}|connection refused on port 443|Traefik is not listening on 443: is the traefik container running? make check-health lists it") ;;
                        *) found+=("${proxy_url%/}|no answer (curl exit ${CURL_RC})|Traefik did not answer on this node. docker logs --tail 50 traefik") ;;
                    esac
                elif [[ "${CODE}" == 404 ]]; then
                    pending=1
                    found+=("${proxy_url%/}|HTTP 404 from Traefik|Traefik has no router for ${host}. If every hostname returns 404, Traefik is too old for this Docker Engine (needs v3.6 or newer: see CLAUDE.md). ${route_404}")
                elif [[ "${CODE}" == 502 || "${CODE}" == 503 || "${CODE}" == 504 ]]; then
                    pending=1
                    found+=("${proxy_url%/}|HTTP ${CODE} from Traefik|Traefik matched the router but cannot reach the app: ${route_5xx}")
                elif ! http_up "${CODE}"; then
                    failed=1
                    found+=("${proxy_url%/}|unexpected HTTP ${CODE}|The app answers through Traefik but with an error. docker logs --tail 50 ${container}")
                fi
            fi
        fi

        [[ "${pending}" -eq 1 && "${failed}" -eq 0 && "${try}" -lt "${RETRIES}" ]] || break
        sleep "${DELAY}"
    done

    local f endpoint what cause result=OK
    if [[ "${pending}" -eq 1 || "${failed}" -eq 1 ]]; then
        result=FAIL
        ANY_FAILED=1
        for f in "${found[@]}"; do
            IFS='|' read -r endpoint what cause <<< "${f}"
            add_problem "${service}" "${endpoint}" "${what}" "${cause}"
        done
    fi
    [[ "${direct_res}" == - || -z "${port}" ]] || direct_res=":${port} ${direct_res}"
    if [[ "${probe}" == unchecked ]]; then
        direct_res="unchecked"
        UNCHECKED+=("${service}: host networking and no homelab.health.port label, so only its container is checked. Declare its port (and hostname, if Traefik routes it): see docs/HEALTH-CHECKS.md")
    fi
    printf '%-6s %-16s %-24s %-18s %-14s %s\n' "${stack}" "${service}" "${state}" "${direct_res}" "${proxy_res}" "${result}"
}

# --- Main ---

list_stacks() { # base first, then the others; apps only where enabled
    local f s others=()
    [[ -f "${STACKS_PATH}/base/compose.yml" ]] && echo base
    for f in "${STACKS_PATH}"/*/compose.yml; do
        [[ -f "${f}" ]] || continue
        s="$(basename "$(dirname "${f}")")"
        [[ "${s}" == base ]] && continue
        others+=("${s}")
    done
    # An empty array expands to nothing; this form is safe on every bash version.
    [[ ${#others[@]} -eq 0 ]] || printf '%s\n' "${others[@]}"
}

main() {
    local mode=check
    [[ "${1:-}" == --list ]] && mode=list
    command -v docker > /dev/null 2>&1 || [[ "${mode}" == list ]] || {
        echo "ERROR: docker is not installed here; run this on a node (make check-health)." >&2
        return 2
    }

    local stack skipped=() rows=() records kind a b c d e f
    while IFS= read -r stack; do
        if [[ "${stack}" == apps ]] && ! apps_enabled; then
            skipped+=("apps")
            continue
        fi
        records="$(awk -v stack="${stack}" "${PARSER}" "${STACKS_PATH}/${stack}/compose.yml")"
        while IFS=$'\t' read -r kind a b c d e f; do
            case "${kind}" in
                svc) rows+=("$(printf '%s\t%s\t%s\t%s\t%s\t%s' "${a}" "${b}" "${c}" "${d}" "${e}" "${f}")") ;;
                warn) echo "WARNING: ${a}" >&2 ;;
            esac
        done <<< "${records}"
    done < <(list_stacks)

    if [[ ${#rows[@]} -eq 0 ]]; then
        echo "ERROR: no services found: no ${STACKS_PATH}/<stack>/compose.yml with services in it." >&2
        return 2
    fi

    local row
    if [[ "${mode}" == list ]]; then
        printf '%-6s %-16s %-24s %-28s %s\n' stack service container ports hostnames
        for row in "${rows[@]}"; do
            IFS=$'\t' read -r a b c d e f <<< "${row}"
            [[ "${f}" != unchecked ]] || d=unchecked
            printf '%-6s %-16s %-24s %-28s %s\n' "${a}" "${b}" "${c}" "${d}" "${e}"
        done
        return 0
    fi

    printf '%-6s %-16s %-24s %-18s %-14s %s\n' Stack Service Container Direct Traefik Result
    printf '%-6s %-16s %-24s %-18s %-14s %s\n' ----- ------- --------- ------ ------- ------
    for row in "${rows[@]}"; do
        IFS=$'\t' read -r a b c d e f <<< "${row}"
        check_service "${a}" "${b}" "${c}" "${d}" "${e}" "${f}"
    done

    echo
    [[ ${#skipped[@]} -eq 0 ]] || echo "Skipped: the apps stack (APPS_ENABLED is not true on this node: it runs the base stack only)."
    local note
    for note in ${NOTES[@]+"${NOTES[@]}"}; do echo "Note: ${note}"; done
    if [[ ${#UNCHECKED[@]} -gt 0 ]]; then
        echo "Unchecked (reported, not failed):"
        for note in "${UNCHECKED[@]}"; do echo "  ${note}"; done
    fi

    if [[ ${ANY_FAILED} -eq 1 ]]; then
        echo
        echo "Problems:"
        local p svc endpoint what cause
        for p in "${PROBLEMS[@]}"; do
            IFS=$'\t' read -r svc endpoint what cause <<< "${p}"
            echo "  ${svc}: ${endpoint}: ${what}"
            echo "      likely cause: ${cause}"
        done
        return 1
    fi
    echo "All ${#rows[@]} services healthy."
}

main "$@"
