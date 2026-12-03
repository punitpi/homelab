#!/usr/bin/env bash
# Tests for the status record that backup_now.sh writes, and its exit codes.

# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ISO_UTC='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'

test_successful_run_writes_a_success_record() {
    local node status dir files bytes
    node="$(make_node rpi-a)"
    fill_node "${node}"
    status="${node}/last-backup.json"

    run_backup "${node}"
    assert_eq "${BACKUP_RC}" 0 "backup exits 0"
    assert_file "${status}" "status record is written"

    assert_eq "$(json_field "${status}" result)" success "result"
    assert_eq "$(json_field "${status}" node)" rpi-a "node name is the inventory node name"
    [[ "$(json_field "${status}" started)" =~ ${ISO_UTC} ]] || fail "started is an ISO-8601 UTC timestamp"
    [[ "$(json_field "${status}" finished)" =~ ${ISO_UTC} ]] || fail "finished is an ISO-8601 UTC timestamp"
    [[ "$(json_field "${status}" finished)" > "$(json_field "${status}" started)" || "$(json_field "${status}" finished)" == "$(json_field "${status}" started)" ]] \
        || fail "finished is not before started"
    assert_eq "$(json_field "${status}" backup)" "$(backup_folders rpi-a)" "record names the backup folder it describes"

    # Independent source of truth: count and size what is actually on the remote.
    dir="$(remote_backup_dir rpi-a)"
    files="$(find "${dir}" -type f ! -name backup-status.json | wc -l | tr -d ' ')"
    bytes="$(find "${dir}" -type f ! -name backup-status.json -exec cat {} + | wc -c | tr -d ' ')"
    assert_eq "$(json_field "${status}" object_count)" "${files}" "object_count matches the backup on the remote"
    assert_eq "$(json_field "${status}" size_bytes)" "${bytes}" "size_bytes matches the backup on the remote"

    # The same record is stored with the backup so retention can tell a complete set.
    assert_file "${dir}/backup-status.json" "record is uploaded into the backup folder"
    assert_eq "$(json_field "${dir}/backup-status.json" result)" success "uploaded record says success"
}

test_unreachable_remote_writes_a_failure_record_and_exits_non_zero() {
    local node status
    node="$(make_node rpi-a)"
    fill_node "${node}"
    status="${node}/last-backup.json"
    printf '' > "${SB}/rclone.conf" # remote not defined: cannot be reached

    run_backup "${node}"
    [[ ${BACKUP_RC} -ne 0 ]] || fail "backup must exit non-zero when the remote is unreachable"
    assert_file "${status}" "a failure still writes a status record"
    assert_eq "$(json_field "${status}" result)" failure "result"
    assert_eq "$(json_field "${status}" node)" rpi-a "node name"
    [[ -n "$(json_field "${status}" error)" && "$(json_field "${status}" error)" != null ]] || fail "failure record explains why"
    assert_eq "$(backup_folders rpi-a | wc -l | tr -d ' ')" 0 "no backup folder is left on the remote"
}

test_a_failing_step_is_not_swallowed() {
    local node status
    node="$(make_node rpi-a)"
    fill_node "${node}"
    status="${node}/last-backup.json"
    printf '#!/bin/bash\nexit 7\n' > "${SB}/bin/failing_dump.sh"
    chmod +x "${SB}/bin/failing_dump.sh"

    SCRIPT_ENV_EXTRA="DB_DUMP_SCRIPT=${SB}/bin/failing_dump.sh" run_backup "${node}"
    [[ ${BACKUP_RC} -ne 0 ]] || fail "a failing database dump must fail the backup"
    assert_eq "$(json_field "${status}" result)" failure "result"
}

test_a_later_success_replaces_an_earlier_failure_record() {
    local node status
    node="$(make_node rpi-a)"
    fill_node "${node}"
    status="${node}/last-backup.json"
    cp "${SB}/rclone.conf" "${SB}/rclone.conf.good"
    printf '' > "${SB}/rclone.conf"
    run_backup "${node}"
    assert_eq "$(json_field "${status}" result)" failure "first run fails"

    cp "${SB}/rclone.conf.good" "${SB}/rclone.conf"
    run_backup "${node}"
    assert_eq "${BACKUP_RC}" 0 "second run succeeds"
    assert_eq "$(json_field "${status}" result)" success "status now reports success"
}

test_a_failure_after_the_upload_still_exits_non_zero_but_the_backup_stays_successful() {
    local node status
    node="$(make_node rpi-a)"
    fill_node "${node}"
    status="${node}/last-backup.json"

    # No LINODE_BUCKET is configured, so the mirror step fails after the backup is complete.
    run_backup "${node}" --copy-to-linode
    [[ ${BACKUP_RC} -ne 0 ]] || fail "a failing later step must still exit non-zero"
    assert_eq "$(json_field "${status}" result)" success "the completed backup is still recorded as a success"
    assert_file "$(remote_backup_dir rpi-a)/backup-status.json" "the backup folder is marked complete"
}

run_tests
