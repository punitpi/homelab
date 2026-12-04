#!/usr/bin/env bash
# Tests for the backup layout rules shared by backup, restore and the mirror: node-name key,
# with-media naming, the mirror path, and mutually exclusive flags.

# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

test_the_mirror_is_keyed_by_the_node_name_not_the_os_hostname() {
    local node
    node="$(make_node rpi-a)"
    fill_node "${node}"
    SCRIPT_ENV_EXTRA="LINODE_BUCKET=mirror-bucket" run_backup "${node}" --copy-to-linode
    assert_eq "${BACKUP_RC}" 0 "backup with mirror succeeds"
    assert_eq "$(find "${SB}/mirror/mirror-bucket" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')" 1 "one node folder in the mirror"
    assert_file "${SB}/mirror/mirror-bucket/rpi-a/$(backup_folders rpi-a)/appdata/paperless/data/doc1.txt" "mirror is stored under <node name>/<timestamp>"
    assert_no_path "${SB}/mirror/mirror-bucket/$(hostname -s)" "not keyed by the OS hostname"
}

test_with_media_sets_are_named_apart_and_are_not_dated_backups() {
    local node
    node="$(make_node rpi-a)"
    fill_node "${node}"
    mkdir -p "${node}/media"
    echo "film" > "${node}/media/movie.txt"
    run_backup "${node}" --with-media
    assert_eq "${BACKUP_RC}" 0 "with-media backup succeeds"
    assert_eq "$(find "${REMOTE_DIR}/rpi-a" -mindepth 1 -maxdepth 1 -type d -name 'with-media_*' | wc -l | tr -d ' ')" 1 "a with-media_<timestamp> folder"
    assert_eq "$(backup_folders rpi-a | wc -l | tr -d ' ')" 0 "and no ordinary dated backup"
    assert_file "$(find "${REMOTE_DIR}/rpi-a" -mindepth 1 -maxdepth 1 -type d -name 'with-media_*')/media/movie.txt" "media is included"
}

test_restore_ignores_with_media_sets_when_choosing_the_latest() {
    local src dst
    src="$(make_node rpi-a)"
    fill_node "${src}"
    mkdir -p "${src}/media"
    echo "film" > "${src}/media/movie.txt"
    dst="$(make_node rpi-b)"
    run_backup "${src}"
    sleep 1
    run_backup "${src}" --with-media # newer than the ordinary one

    run_restore "${dst}" rpi-a
    assert_eq "${RESTORE_RC}" 0 "restore succeeds"
    grep -q "$(backup_folders rpi-a)" "${dst}/restore.out" || fail "the ordinary backup was chosen, not the newer with-media set"
}

test_with_media_and_copy_to_linode_together_are_rejected_before_anything_runs() {
    local node
    node="$(make_node rpi-a)"
    fill_node "${node}"
    SCRIPT_ENV_EXTRA="LINODE_BUCKET=mirror-bucket" run_backup "${node}" --with-media --copy-to-linode
    [[ ${BACKUP_RC} -ne 0 ]] || fail "the two exclusive flags together must fail"
    grep -q -- "--with-media" "${node}/backup.out" || fail "the error names the flags"
    assert_eq "$(find "${REMOTE_DIR}" -mindepth 1 | wc -l | tr -d ' ')" 0 "nothing was written to the remote"
    assert_eq "$(find "${SB}/mirror" -mindepth 1 | wc -l | tr -d ' ')" 0 "nothing was written to the mirror"
}

test_an_unknown_flag_is_rejected() {
    local node
    node="$(make_node rpi-a)"
    run_backup "${node}" --bogus
    [[ ${BACKUP_RC} -ne 0 ]] || fail "an unknown flag must fail"
    assert_eq "$(find "${REMOTE_DIR}" -mindepth 1 | wc -l | tr -d ' ')" 0 "nothing was written to the remote"
}

test_a_newer_partial_set_without_a_record_is_not_the_latest_backup() {
    local src dst complete partial
    src="$(make_node rpi-a)"
    fill_node "${src}"
    dst="$(make_node rpi-b)"
    run_backup "${src}"
    complete="$(backup_folders rpi-a)"
    sleep 1
    partial="$(date +%Y-%m-%d_%H-%M-%S)"
    add_remote_backup rpi-a "${partial}" 100 legacy # a run that died mid-upload: no backup-status.json

    run_restore "${dst}" rpi-a
    assert_eq "${RESTORE_RC}" 0 "restore succeeds"
    grep -q "${complete}" "${dst}/restore.out" || fail "restore uses the last complete set"
    ! grep -q "${partial}" "${dst}/restore.out" || fail "restore must not use the partial set"
}

run_tests
