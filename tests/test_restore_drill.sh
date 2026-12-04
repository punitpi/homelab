#!/usr/bin/env bash
# Tests for scripts/restore_drill.sh: restore the latest backup to a scratch location, check
# expected content, report age and size, clean up, never touch live data.
# Output contract tested: "BACKUP <node> <folder> age_hours=N size_bytes=N files=N",
# "PASS <check>" and "FAIL <check>" lines, exit 0 only when every check passes.

# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# run_drill NODE_ROOT SOURCE_NODE: sets DRILL_RC; output in NODE_ROOT/drill.out
run_drill() {
    local root="$1"
    shift
    mkdir -p "${root}/scratch"
    DRILL_RC=0
    _in_script_env "${root}" bash "${SCRIPTS_DIR}/restore_drill.sh" "$@" > "${root}/drill.out" 2>&1 || DRILL_RC=$?
}

drill_out() { cat "$1/drill.out"; }

# A node whose deployed compose files expect these appdata directories.
expect_appdata() { # node_root dir...
    local root="$1" d
    shift
    : > "${root}/stacks/apps/compose.yml"
    for d in "$@"; do echo "      - \${APPDATA_PATH}/${d}:/data" >> "${root}/stacks/apps/compose.yml"; done
}

test_a_good_backup_passes_and_reports_age_and_size() {
    local src dst dir files bytes
    src="$(make_node rpi-a)"
    fill_node "${src}"
    dst="$(make_node rpi-b)"
    expect_appdata "${dst}" paperless mealie
    run_backup "${src}"

    run_drill "${dst}" rpi-a
    assert_eq "${DRILL_RC}" 0 "drill passes on a good backup"
    grep -q "^PASS database dump" "${dst}/drill.out" || fail "database dump check passes"
    grep -q "^PASS appdata/paperless" "${dst}/drill.out" || fail "paperless directory check passes"
    grep -q "^PASS appdata/mealie" "${dst}/drill.out" || fail "mealie directory check passes"

    dir="$(remote_backup_dir rpi-a)"
    files="$(find "${dir}" -type f | wc -l | tr -d ' ')"
    bytes="$(find "${dir}" -type f -exec cat {} + | wc -c | tr -d ' ')"
    grep -q "^BACKUP rpi-a $(backup_folders rpi-a) age_hours=0 size_bytes=${bytes} files=${files}\$" "${dst}/drill.out" \
        || fail "reports folder, age and the real size and file count: $(grep '^BACKUP' "${dst}/drill.out")"
}

test_the_drill_never_touches_live_data_and_cleans_up() {
    local src dst before
    src="$(make_node rpi-a)"
    fill_node "${src}"
    dst="$(make_node rpi-b)"
    echo "live data" > "${dst}/appdata/live.txt"
    expect_appdata "${dst}" paperless
    run_backup "${src}"
    before="$(tree_hash "${dst}/appdata")$(tree_hash "${dst}/stacks")$(tree_hash "${dst}/db_dumps")"

    run_drill "${dst}" rpi-a
    assert_eq "$(tree_hash "${dst}/appdata")$(tree_hash "${dst}/stacks")$(tree_hash "${dst}/db_dumps")" "${before}" "live appdata, stacks and dumps are unchanged"
    assert_eq "$(find "${dst}/scratch" -mindepth 1 | wc -l | tr -d ' ')" 0 "the scratch restore is removed afterwards"
}

test_fails_clearly_when_the_node_has_no_backup() {
    local dst
    dst="$(make_node rpi-b)"
    run_drill "${dst}" rpi-nothing
    [[ ${DRILL_RC} -ne 0 ]] || fail "no backup must fail the drill"
    assert_eq "$(find "${dst}/scratch" -mindepth 1 | wc -l | tr -d ' ')" 0 "nothing is left behind"
}

test_fails_on_an_empty_backup() {
    local dst
    dst="$(make_node rpi-b)"
    mkdir -p "${REMOTE_DIR}/rpi-a/$(hours_ago_stamp 1)" # a folder with nothing in it
    run_drill "${dst}" rpi-a
    [[ ${DRILL_RC} -ne 0 ]] || fail "an empty backup must fail the drill"
}

test_fails_when_the_backup_has_no_database_dump() {
    local src dst
    src="$(make_node rpi-a)"
    fill_node "${src}"
    dst="$(make_node rpi-b)"
    printf '#!/bin/bash\nexit 0\n' > "${SB}/bin/no_dump.sh" # a dump step that produces nothing
    chmod +x "${SB}/bin/no_dump.sh"
    SCRIPT_ENV_EXTRA="DB_DUMP_SCRIPT=${SB}/bin/no_dump.sh" run_backup "${src}"
    assert_eq "${BACKUP_RC}" 0 "the backup itself succeeds"

    run_drill "${dst}" rpi-a
    [[ ${DRILL_RC} -ne 0 ]] || fail "a backup without a database dump must fail the drill"
    grep -q "^FAIL database dump" "${dst}/drill.out" || fail "the failing check is named"
}

test_fails_when_an_expected_appdata_directory_is_missing_from_the_backup() {
    local src dst
    src="$(make_node rpi-a)"
    fill_node "${src}"
    dst="$(make_node rpi-b)"
    expect_appdata "${dst}" paperless never-backed-up
    run_backup "${src}"

    run_drill "${dst}" rpi-a
    [[ ${DRILL_RC} -ne 0 ]] || fail "a missing expected directory must fail the drill"
    grep -q "^PASS appdata/paperless" "${dst}/drill.out" || fail "the directory that is there still passes"
    grep -q "^FAIL appdata/never-backed-up" "${dst}/drill.out" || fail "the missing directory is named"
}

test_reports_the_age_of_an_old_backup() {
    local dst
    dst="$(make_node rpi-b)"
    add_remote_backup rpi-a "$(hours_ago_stamp 30)" 100 legacy
    run_drill "${dst}" rpi-a
    grep -q "age_hours=30 " "${dst}/drill.out" || fail "age is reported: $(grep '^BACKUP' "${dst}/drill.out")"
}

test_fails_when_the_newest_database_dump_is_corrupt_even_if_an_older_one_is_fine() {
    local src dst
    src="$(make_node rpi-a)"
    fill_node "${src}"
    dst="$(make_node rpi-b)"
    cat > "${SB}/bin/two_dumps.sh" <<'EOF'
#!/bin/bash
mkdir -p "${DB_DUMP_PATH}"
echo "-- old" | gzip -n > "${DB_DUMP_PATH}/postgres-dump-20260101-000000.sql.gz"
echo "this is not gzip" > "${DB_DUMP_PATH}/postgres-dump-20260102-000000.sql.gz"
EOF
    chmod +x "${SB}/bin/two_dumps.sh"
    SCRIPT_ENV_EXTRA="DB_DUMP_SCRIPT=${SB}/bin/two_dumps.sh" run_backup "${src}"

    run_drill "${dst}" rpi-a
    [[ ${DRILL_RC} -ne 0 ]] || fail "a corrupt newest dump must fail the drill"
    grep -q "^FAIL database dump" "${dst}/drill.out" || fail "the dump check is the one that fails"
}

run_tests
