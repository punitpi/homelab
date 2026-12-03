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

run_tests
