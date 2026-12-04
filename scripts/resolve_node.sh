#!/usr/bin/env bash
# The one place that turns an inventory node name into an SSH address, for Makefile recipes.
#
#   resolve_node.sh [NAME]            print NAME's address (ansible_host); default: the active node
#   resolve_node.sh --name [NAME]     print the resolved node name (validated), default: the active node
#   resolve_node.sh --group GROUP     print the address of every member of an inventory group
#
# NAME is the inventory node name (e.g. rpi-home), matched exactly: "rpi-home" never matches
# "rpi-home-2", and node names need not start with "rpi-". The default is the node in
# .active-node. Fails (non-zero, message on stderr, nothing on stdout) for an unknown node, a
# node with no ansible_host, a missing active-node file, or an unknown group.
#
# Environment (for tests): INVENTORY (default inventory/hosts.ini), ACTIVE_NODE_FILE (default .active-node).
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
INVENTORY="${INVENTORY:-inventory/hosts.ini}"
ACTIVE_NODE_FILE="${ACTIVE_NODE_FILE:-.active-node}"

die() {
    echo "ERROR: $*" >&2
    exit 1
}

[[ -f "${INVENTORY}" ]] || die "inventory ${INVENTORY} not found"

# inventory_hosts [GROUP]: "group<TAB>name<TAB>address" for every host line (address may be empty).
# Comments (# and ;) are dropped; [group:vars] and [group:children] sections are skipped.
inventory_hosts() {
    awk '
        { sub(/[ \t]*[#;].*$/, ""); gsub(/^[ \t]+|[ \t]+$/, "") }
        /^$/ { next }
        /^\[/ {
            group = $0; gsub(/[\[\]]/, "", group)
            skip = (group ~ /:/)
            next
        }
        skip { next }
        {
            n = split($0, f, /[ \t]+/)
            addr = ""
            for (i = 2; i <= n; i++) if (f[i] ~ /^ansible_host=/) addr = substr(f[i], 14)
            print group "\t" f[1] "\t" addr
        }
    ' "${INVENTORY}"
}

active_node() {
    [[ -f "${ACTIVE_NODE_FILE}" ]] || die "no node given and ${ACTIVE_NODE_FILE} does not exist: pass a node name (HOST= or target=), or create ${ACTIVE_NODE_FILE}"
    local name
    name="$(tr -d '[:space:]' < "${ACTIVE_NODE_FILE}")"
    [[ -n "${name}" ]] || die "${ACTIVE_NODE_FILE} is empty"
    echo "${name}"
}

# address_of NAME: the address from whichever entry for NAME has one.
address_of() {
    local name="$1" found=0 addr=""
    local n a
    while IFS=$'\t' read -r _ n a; do
        [[ "${n}" == "${name}" ]] || continue
        found=1
        [[ -z "${a}" ]] || { addr="${a}"; break; }
    done < <(inventory_hosts)
    [[ ${found} -eq 1 ]] || die "unknown node '${name}' in ${INVENTORY}. Use the inventory node name (e.g. rpi-home), not the OS hostname."
    [[ -n "${addr}" ]] || die "node '${name}' in ${INVENTORY} has no ansible_host address"
    echo "${addr}"
}

mode=address
case "${1:-}" in
    --name)
        mode=name
        shift
        ;;
    --group)
        group="${2:-}"
        [[ -n "${group}" ]] || die "--group needs a group name"
        out="$(inventory_hosts | awk -F'\t' -v g="${group}" '$1 == g && $3 != "" {print $3}')"
        [[ -n "${out}" ]] || die "no hosts with an address in group '${group}' in ${INVENTORY}"
        echo "${out}"
        exit 0
        ;;
esac

name="${1:-}"
[[ -n "${name}" ]] || name="$(active_node)"
addr="$(address_of "${name}")"
if [[ "${mode}" == name ]]; then echo "${name}"; else echo "${addr}"; fi
