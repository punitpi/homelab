#!/usr/bin/env bash
# Tests for scripts/resolve_node.sh: the single place that turns an inventory node name
# (or the active node) into an SSH address.

# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

write_inventory() {
    cat > "${SB}/hosts.ini" <<'EOF'
# Homelab Inventory
[rpi_nodes]
rpi-home-2 ansible_host=other-host   # listed first on purpose: "rpi-home" is a prefix of it
rpi-home ansible_host=merry # trailing comment
rpi-friend ansible_host=ub-friend-blue

[heavy]
austria ansible_host=100.1.2.3

[cloud_nodes]
; cloud-node ansible_host=100.9.9.9
# commented-out ansible_host=nope

[primary]
rpi-home

[standby]
rpi-friend

[broken]
ghost

[all:vars]
ansible_user=homelab
EOF
}

# resolve [args...]: sets RESOLVE_RC, RESOLVE_OUT (stdout), RESOLVE_ERR (stderr)
resolve() {
    RESOLVE_RC=0
    RESOLVE_OUT="$(INVENTORY="${SB}/hosts.ini" ACTIVE_NODE_FILE="${SB}/active-node" bash "${SCRIPTS_DIR}/resolve_node.sh" "$@" 2> "${SB}/resolve.err")" || RESOLVE_RC=$?
    RESOLVE_ERR="$(cat "${SB}/resolve.err")"
}

test_resolves_an_exact_name_to_its_address() {
    write_inventory
    resolve rpi-friend
    assert_eq "${RESOLVE_RC}" 0 "resolves"
    assert_eq "${RESOLVE_OUT}" ub-friend-blue "the address and nothing else"
}

test_a_name_that_is_a_prefix_of_another_resolves_to_itself() {
    write_inventory
    resolve rpi-home
    assert_eq "${RESOLVE_OUT}" merry "rpi-home, not rpi-home-2 (listed first)"
    resolve rpi-home-2
    assert_eq "${RESOLVE_OUT}" other-host "and the longer name resolves to its own address"
}

test_a_node_named_without_the_rpi_prefix_resolves() {
    write_inventory
    resolve austria
    assert_eq "${RESOLVE_OUT}" 100.1.2.3 "any node name works"
}

test_a_node_listed_in_several_groups_uses_the_entry_that_has_an_address() {
    write_inventory # rpi-home is also a bare entry under [primary]
    resolve rpi-home
    assert_eq "${RESOLVE_RC}" 0 "resolves"
    assert_eq "${RESOLVE_OUT}" merry "address comes from the entry that has one"
}

test_defaults_to_the_active_node() {
    write_inventory
    printf '  rpi-friend \n' > "${SB}/active-node"
    resolve
    assert_eq "${RESOLVE_RC}" 0 "resolves"
    assert_eq "${RESOLVE_OUT}" ub-friend-blue "whitespace around the active node name is ignored"
    resolve --name
    assert_eq "${RESOLVE_OUT}" rpi-friend "--name prints the inventory name, defaulting to the active node"
    resolve --name rpi-home
    assert_eq "${RESOLVE_OUT}" rpi-home "an explicit name wins over the active node"
}

test_without_a_name_or_an_active_node_file_it_fails_clearly() {
    write_inventory
    resolve
    [[ ${RESOLVE_RC} -ne 0 ]] || fail "must fail"
    assert_eq "${RESOLVE_OUT}" "" "prints no address"
    grep -q "active-node" <<< "${RESOLVE_ERR}" || fail "the error says to name a node or create .active-node"
}

test_an_unknown_node_fails_and_names_it() {
    write_inventory
    resolve rpi-nope
    [[ ${RESOLVE_RC} -ne 0 ]] || fail "must fail"
    assert_eq "${RESOLVE_OUT}" "" "prints no address"
    grep -q "rpi-nope" <<< "${RESOLVE_ERR}" || fail "the error names the unknown node"
}

test_a_partial_name_is_not_a_match() {
    write_inventory
    resolve rpi
    [[ ${RESOLVE_RC} -ne 0 ]] || fail "'rpi' is a prefix, not a node"
    resolve home
    [[ ${RESOLVE_RC} -ne 0 ]] || fail "a suffix is not a node either"
}

test_an_entry_without_an_address_fails_clearly() {
    write_inventory
    resolve ghost
    [[ ${RESOLVE_RC} -ne 0 ]] || fail "must fail"
    assert_eq "${RESOLVE_OUT}" "" "prints no address"
    grep -q "ghost" <<< "${RESOLVE_ERR}" || fail "the error names the node"
    grep -qi "address" <<< "${RESOLVE_ERR}" || fail "the error says it has no address"
}

test_commented_out_entries_are_ignored() {
    write_inventory
    resolve cloud-node
    [[ ${RESOLVE_RC} -ne 0 ]] || fail "a ';' commented host is not a node"
}

test_a_group_lists_the_addresses_of_its_members_whatever_they_are_called() {
    write_inventory
    resolve --group rpi_nodes
    assert_eq "${RESOLVE_RC}" 0 "resolves"
    assert_eq "$(sort <<< "${RESOLVE_OUT}" | tr '\n' ' ')" "merry other-host ub-friend-blue " "every member of the group"
    resolve --group heavy
    assert_eq "${RESOLVE_OUT}" 100.1.2.3 "a group of nodes not named rpi-*"
    resolve --group nope
    [[ ${RESOLVE_RC} -ne 0 ]] || fail "an unknown group fails"
}

test_the_makefile_no_longer_parses_the_inventory_itself() {
    ! grep -nE "(grep|awk).*inventory/hosts\.ini" "${REPO_ROOT}/Makefile" || fail "recipes must call scripts/resolve_node.sh instead"
    ! grep -nE 'cat \.active-node' "${REPO_ROOT}/Makefile" || fail "active-node defaulting belongs to the helper"
}

run_tests
