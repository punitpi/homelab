#!/usr/bin/env bash
# Tests for scripts/db_bootstrap.sh with a recording stand-in for `docker`.
# Covers what can be observed without a Postgres server: which calls are made, that an
# empty or missing password is refused before anything is sent, and that the password
# reaches psql through the environment and never through a command line.

# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# run_bootstrap ENV_FILE_CONTENT: writes the node's merged base .env and runs the script.
run_bootstrap() {
    local node
    node="$(make_node rpi-a)"
    mkdir -p "${node}/stacks/base"
    printf '%s\n' "$1" > "${node}/stacks/base/.env"
    install_docker_recorder
    BOOTSTRAP_RC=0
    SB_LOG_DIR="${SB}" env STACKS_PATH="${node}/stacks" PATH="${SB}/bin:${PATH}" SB_LOG_DIR="${SB}" \
        bash "${SCRIPTS_DIR}/db_bootstrap.sh" > "${SB}/bootstrap.out" 2>&1 || BOOTSTRAP_RC=$?
}

sent_to_psql() { [[ -s "${SB}/psql.sql" ]]; }

test_creates_role_and_database_and_passes_password_via_environment() {
    local pw="p@ss #w'rd\"\$x"
    run_bootstrap "POSTGRES_USER=postgres
POSTGRES_DB=postgres
PAPERLESS_DB_PASSWORD=${pw}"
    assert_eq "${BOOTSTRAP_RC}" 0 "bootstrap succeeds with a password set"
    sent_to_psql || fail "expected SQL to be sent to psql"
    grep -q "CREATE ROLE" "${SB}/psql.sql" || fail "SQL creates the role"
    grep -q "CREATE DATABASE" "${SB}/psql.sql" || fail "SQL creates the database"
    assert_eq "$(cat "${SB}/psql.pw")" "${pw}" "password reaches psql intact through the environment"
    ! grep -qF -- "${pw}" "${SB}/docker.log" || fail "password must not appear on any command line"
    ! grep -qF -- "${pw}" "${SB}/psql.sql" || fail "password must not be written into the SQL text"
}

test_later_value_wins_in_merged_env() {
    run_bootstrap "PAPERLESS_DB_PASSWORD=from-common
PAPERLESS_DB_PASSWORD=from-secrets"
    assert_eq "${BOOTSTRAP_RC}" 0 "bootstrap succeeds"
    assert_eq "$(cat "${SB}/psql.pw")" "from-secrets" "the last definition in the merged env is used"
}

test_empty_password_aborts_without_touching_postgres() {
    run_bootstrap "PAPERLESS_DB_PASSWORD="
    [[ ${BOOTSTRAP_RC} -ne 0 ]] || fail "empty password must abort"
    ! sent_to_psql || fail "no SQL may be sent when the password is empty"
}

test_missing_password_aborts_without_touching_postgres() {
    run_bootstrap "POSTGRES_USER=postgres"
    [[ ${BOOTSTRAP_RC} -ne 0 ]] || fail "missing password must abort"
    ! sent_to_psql || fail "no SQL may be sent when the password is missing"
}

test_placeholder_password_aborts() {
    run_bootstrap "PAPERLESS_DB_PASSWORD=your-paperless-db-password"
    [[ ${BOOTSTRAP_RC} -ne 0 ]] || fail "the example placeholder must abort"
    ! sent_to_psql || fail "no SQL may be sent for a placeholder password"
}

run_tests
