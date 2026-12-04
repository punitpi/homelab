#!/usr/bin/env bash
# End-to-end tests for scripts/backup_now.sh and scripts/restore_latest.sh against a
# local stand-in for the remote. See tests/lib.sh for the seam.

# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

test_round_trip_restores_appdata_and_db_dumps() {
    local src dst
    src="$(make_node rpi-a)"
    fill_node "${src}"
    dst="$(make_node rpi-b)"

    run_backup "${src}"
    assert_eq "${BACKUP_RC}" 0 "backup exits 0"
    assert_eq "$(backup_folders rpi-a | wc -l | tr -d ' ')" 1 "one dated backup folder is created under the node name"

    # Restore onto a different, empty node, naming rpi-a as the source.
    run_restore "${dst}" rpi-a
    assert_eq "${RESTORE_RC}" 0 "restore exits 0"

    assert_same_tree "${src}/appdata" "${dst}/appdata" "restored appdata matches the original (cache excluded)" -x cache
    assert_no_path "${dst}/appdata/mealie/cache/tmp.bin" "excluded cache files are not backed up"
    assert_file "${dst}/db_dumps/postgres-dump-20260101-000000.sql.gz" "database dump is restored"
    assert_same_tree "${src}/db_dumps" "${dst}/db_dumps" "restored dumps match the original"
}

test_restore_leaves_the_deployed_stack_and_env_files_untouched() {
    local src dst before
    src="$(make_node rpi-a)"
    fill_node "${src}"
    echo "image: traefik:v3.0 # OLD, from the backup" > "${src}/stacks/base/compose.yml"
    echo "PAPERLESS_DB_PASSWORD=old-from-backup" > "${src}/stacks/env/local.env"
    dst="$(make_node rpi-b)"
    echo "image: traefik:v3.6 # CURRENT, deployed by the repo" > "${dst}/stacks/base/compose.yml"
    echo "PAPERLESS_DB_PASSWORD=current" > "${dst}/stacks/env/local.env"

    run_backup "${src}"
    before="$(tree_hash "${dst}/stacks")"
    run_restore "${dst}" rpi-a

    assert_eq "${RESTORE_RC}" 0 "restore exits 0"
    assert_eq "$(tree_hash "${dst}/stacks")" "${before}" "deployed stacks and env files are byte-identical after restore"
    assert_same_tree "${src}/appdata" "${dst}/appdata" "appdata is restored" -x cache
    assert_same_tree "${src}/db_dumps" "${dst}/db_dumps" "database dumps are restored"
}

test_restore_keeps_the_backups_stack_files_aside_for_reference() {
    local src dst
    src="$(make_node rpi-a)"
    fill_node "${src}"
    echo "PAPERLESS_DB_PASSWORD=old-from-backup" > "${src}/stacks/env/local.env"
    dst="$(make_node rpi-b)"
    run_backup "${src}"
    run_restore "${dst}" rpi-a
    assert_file "${dst}/restored-reference/stacks/env/local.env" "the backup's env files are available for reference"
    assert_eq "$(cat "${dst}/restored-reference/stacks/env/local.env")" "PAPERLESS_DB_PASSWORD=old-from-backup" "reference copy matches the backup"
}

test_restore_states_the_node_and_backup_folder_it_uses() {
    local src dst
    src="$(make_node rpi-a)"
    fill_node "${src}"
    dst="$(make_node rpi-b)"
    run_backup "${src}"
    run_restore "${dst}" rpi-a
    grep -q "rpi-a" "${dst}/restore.out" || fail "output names the source node"
    grep -q "$(backup_folders rpi-a)" "${dst}/restore.out" || fail "output names the backup folder"
}

test_restore_with_no_backups_fails_before_stopping_or_changing_anything() {
    local dst before
    dst="$(make_node rpi-b)"
    fill_node "${dst}"
    install_docker_recorder
    before="$(tree_hash "${dst}/appdata")$(tree_hash "${dst}/stacks")"

    SB_LOG_DIR="${SB}" run_restore "${dst}" rpi-nobackups
    [[ ${RESTORE_RC} -ne 0 ]] || fail "restore must exit non-zero when the node has no backups"
    ! grep -q " down" "${SB}/docker.log" 2> /dev/null || fail "services must not be stopped when there is nothing to restore"
    assert_eq "$(tree_hash "${dst}/appdata")$(tree_hash "${dst}/stacks")" "${before}" "live data is untouched"
    assert_no_path "${dst}/restored-reference" "nothing is written when there is nothing to restore"
}

test_non_destructive_test_mode_still_works_and_leaves_live_data_alone() {
    local src dst before
    src="$(make_node rpi-a)"
    fill_node "${src}"
    dst="$(make_node rpi-b)"
    echo "live" > "${dst}/appdata/live.txt"
    run_backup "${src}"
    before="$(tree_hash "${dst}/appdata")$(tree_hash "${dst}/stacks")"

    run_restore "${dst}" rpi-a --test
    assert_eq "${RESTORE_RC}" 0 "test restore exits 0"
    assert_file "${dst}/restore-test/appdata/paperless/data/doc1.txt" "backup is restored into the scratch location"
    assert_eq "$(tree_hash "${dst}/appdata")$(tree_hash "${dst}/stacks")" "${before}" "test mode must not change live data or the deployed stack"
}

run_tests
