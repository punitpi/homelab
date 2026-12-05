#!/usr/bin/env bash
# Tests for scripts/backup_preflight.sh: read-only listing of node folders and the
# newest backup age per node, a warning when it is stale, failure when unreadable.

# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# run_preflight [args...]: sets PREFLIGHT_RC, output in $SB/preflight.out
run_preflight() {
    PREFLIGHT_RC=0
    env RCLONE_CONFIG="${SB}/rclone.conf" RCLONE_REMOTE_NAME="${REMOTE_NAME}" \
        bash "${SCRIPTS_DIR}/backup_preflight.sh" "$@" > "${SB}/preflight.out" 2>&1 || PREFLIGHT_RC=$?
}

mentions() { grep -q -- "$1" "${SB}/preflight.out"; }

test_lists_every_node_with_newest_backup_age() {
    add_remote_backup rpi-a "$(hours_ago_stamp 30)"
    add_remote_backup rpi-a "$(hours_ago_stamp 2)"
    add_remote_backup rpi-b "$(hours_ago_stamp 5)"
    run_preflight
    assert_eq "${PREFLIGHT_RC}" 0 "fresh backups exit 0"
    mentions "rpi-a" || fail "lists rpi-a"
    mentions "rpi-b" || fail "lists rpi-b"
    mentions "$(hours_ago_stamp 2 | cut -d_ -f1)" || fail "shows the newest backup of rpi-a, not an older one"
}

test_warns_loudly_when_newest_backup_is_older_than_threshold() {
    add_remote_backup rpi-a "$(hours_ago_stamp 60)"
    add_remote_backup rpi-b "$(hours_ago_stamp 3)"
    run_preflight
    mentions "WARNING.*rpi-a" || fail "warns about the stale node"
    ! mentions "WARNING.*rpi-b" || fail "must not warn about the fresh node"
}

test_threshold_is_configurable() {
    add_remote_backup rpi-a "$(hours_ago_stamp 10)"
    run_preflight --max-age-hours 6
    mentions "WARNING.*rpi-a" || fail "10 hours old is stale against a 6 hour threshold"
    run_preflight --max-age-hours 12
    ! mentions "WARNING" || fail "10 hours old is fresh against a 12 hour threshold"
}

test_with_media_sets_do_not_count_as_the_newest_backup() {
    add_remote_backup rpi-a "$(hours_ago_stamp 60)"
    mkdir -p "${REMOTE_DIR}/rpi-a/with-media_$(hours_ago_stamp 1)/appdata"
    run_preflight
    mentions "WARNING.*rpi-a" || fail "a recent with-media set must not hide a stale normal backup"
}

test_a_node_with_no_backups_is_reported() {
    mkdir -p "${REMOTE_DIR}/rpi-empty"
    run_preflight
    mentions "WARNING.*rpi-empty" || fail "warns that a node folder has no backups"
}

test_only_the_named_node_is_checked() {
    add_remote_backup rpi-a "$(hours_ago_stamp 2)"
    add_remote_backup rpi-b "$(hours_ago_stamp 2)"
    run_preflight rpi-a
    mentions "^rpi-a " || fail "checks the named node"
    ! mentions "^rpi-b " || fail "does not report other nodes"
}

test_fails_when_the_remote_cannot_be_read() {
    printf '' > "${SB}/rclone.conf" # remote no longer defined
    run_preflight
    [[ ${PREFLIGHT_RC} -ne 0 ]] || fail "unreadable remote must exit non-zero"
}

test_fails_for_an_unknown_node() {
    add_remote_backup rpi-a "$(hours_ago_stamp 2)"
    run_preflight rpi-nope
    [[ ${PREFLIGHT_RC} -ne 0 ]] || fail "unknown node must exit non-zero"
}

test_is_read_only() {
    add_remote_backup rpi-a "$(hours_ago_stamp 2)"
    local before after
    before="$(cd "${SB}/remote" && find . | sort | xargs ls -ld | awk '{print $NF, $5}' | cksum)"
    run_preflight
    after="$(cd "${SB}/remote" && find . | sort | xargs ls -ld | awk '{print $NF, $5}' | cksum)"
    assert_eq "${after}" "${before}" "remote contents are unchanged"
}

test_a_newer_partial_set_does_not_hide_a_stale_complete_backup() {
    add_remote_backup rpi-a "$(hours_ago_stamp 40)" 100 verified
    add_remote_backup rpi-a "$(hours_ago_stamp 1)" 100 legacy # died mid-upload: no record
    run_preflight
    mentions "WARNING.*rpi-a" || fail "the newest COMPLETE backup is 40h old, so warn"
}

# stamp_in_zone ZONE HOURS: a backup-folder timestamp written on a clock set to ZONE, HOURS ago.
stamp_in_zone() {
    TZ="$1" date -v-"$2"H +%Y-%m-%d_%H-%M-%S 2> /dev/null || TZ="$1" date -d "$2 hours ago" +%Y-%m-%d_%H-%M-%S
}

test_ages_are_read_in_the_timezone_the_backups_were_stamped_in() {
    # Backups are stamped in TZ from common.env (Asia/Kolkata); this process runs in UTC, 5.5 hours
    # behind. Read in the wrong zone, a 30 hour old backup looks about 24 hours old and is not flagged.
    local node
    node="$(make_node rpi-a)"
    echo "TZ=Asia/Kolkata" >> "${node}/stacks/env/common.env" # as on the real nodes
    add_remote_backup rpi-a "$(stamp_in_zone Asia/Kolkata 30)" 100 verified
    add_remote_backup rpi-b "$(stamp_in_zone Asia/Kolkata 20)" 100 verified
    PREFLIGHT_RC=0
    env TZ=UTC STACKS_PATH="${node}/stacks" RCLONE_CONFIG="${SB}/rclone.conf" \
        bash "${SCRIPTS_DIR}/backup_preflight.sh" > "${SB}/preflight.out" 2>&1 || PREFLIGHT_RC=$?
    mentions "WARNING.*rpi-a" || fail "30 hours old in the node's own timezone is stale"
    ! mentions "WARNING.*rpi-b" || fail "20 hours old in the node's own timezone is fresh"
}

test_archive_folders_are_not_reported_as_nodes() {
    add_remote_backup rpi-a "$(hours_ago_stamp 2)" 100 verified
    mkdir -p "${REMOTE_DIR}/_archive-2025/rpi-home/2025-11-03_10-30-25"
    run_preflight
    ! mentions "_archive-2025" || fail "an underscore-prefixed folder is an archive, not a node"
    mentions "^rpi-a " || fail "real nodes are still listed"
}

test_ages_come_from_the_records_utc_time_whatever_zone_the_folder_name_was_stamped_in() {
    # Two nodes stamp their folders in different zones (Kolkata, Vienna). The reader runs in a third
    # (New York) with no node environment. Folder names read in the wrong zone would be hours off;
    # the record's UTC "finished" time is exact.
    add_remote_backup rpi-india "$(stamp_in_zone Asia/Kolkata 30)" 100 verified "$(utc_hours_ago 30)"
    add_remote_backup rpi-austria "$(stamp_in_zone Europe/Vienna 20)" 100 verified "$(utc_hours_ago 20)"
    PREFLIGHT_RC=0
    env TZ=America/New_York STACKS_PATH="${SB}/no-such-dir" RCLONE_CONFIG="${SB}/rclone.conf" RCLONE_REMOTE_NAME="${REMOTE_NAME}" \
        bash "${SCRIPTS_DIR}/backup_preflight.sh" > "${SB}/preflight.out" 2>&1 || PREFLIGHT_RC=$?
    mentions "WARNING.*rpi-india" || fail "30 hours old by the record is stale"
    ! mentions "WARNING.*rpi-austria" || fail "20 hours old by the record is fresh"
    mentions "^rpi-austria .* 20h" || fail "the age is the real one: $(grep '^rpi-austria' "${SB}/preflight.out")"
}

run_tests
