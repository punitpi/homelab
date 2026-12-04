#!/usr/bin/env bash
# Retention tests: run the real backup script (which prunes after a successful upload)
# against a remote seeded with backup sets of known ages, then check which survive.
# Expected survivors are worked out by hand from the policy, not recomputed by the code:
#   keep the newest successful set always; the newest N (RETENTION_MIN_KEEP, default 3);
#   one per day for the last 7 days, one per week for the 4 weeks after that, one per
#   month for the 6 months after that; anything marked .protected.

# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# survivors NODE: the dated folders left on the remote, one per line, oldest first.
survivors() { backup_folders "$1" | sort; }
has() { survivors "$1" | grep -qx -- "$2"; } # NODE STAMP

test_policy_keeps_daily_weekly_and_monthly_generations() {
    local node d1_old d1_new d3 d10 d30 d100 d300
    node="$(make_node rpi-a)"
    fill_node "${node}"
    d1_old="$(days_ago_stamp 1 06)"; d1_new="$(days_ago_stamp 1 18)"
    d3="$(days_ago_stamp 3 12)"; d10="$(days_ago_stamp 10 12)"; d30="$(days_ago_stamp 30 12)"
    d100="$(days_ago_stamp 100 12)"; d300="$(days_ago_stamp 300 12)"
    for s in "${d1_old}" "${d1_new}" "${d3}" "${d10}" "${d30}" "${d100}" "${d300}"; do
        add_remote_backup rpi-a "${s}" 100 verified
    done

    # MIN_KEEP=1 so the generation rules are tested on their own (the default of 3 would
    # also keep the older same-day set simply for being among the newest three).
    SCRIPT_ENV_EXTRA="RETENTION_MIN_KEEP=1" run_backup "${node}"
    assert_eq "${BACKUP_RC}" 0 "backup exits 0"
    has rpi-a "${d1_new}" || fail "newest set of a day is kept"
    ! has rpi-a "${d1_old}" || fail "second set of the same day is pruned"
    has rpi-a "${d3}" || fail "a set inside the daily window is kept"
    has rpi-a "${d10}" || fail "a set in the weekly window is kept"
    has rpi-a "${d30}" || fail "a set in the weekly window is kept"
    has rpi-a "${d100}" || fail "a set in the monthly window is kept"
    ! has rpi-a "${d300}" || fail "a set older than every window is pruned"
    assert_eq "$(survivors rpi-a | wc -l | tr -d ' ')" 6 "new backup plus the five kept sets"
}

test_the_newest_successful_backup_always_survives() {
    local node
    node="$(make_node rpi-a)"
    fill_node "${node}"
    add_remote_backup rpi-a "$(days_ago_stamp 1 12)" 100 verified
    add_remote_backup rpi-a "$(days_ago_stamp 3 12)" 100 verified

    # Every window and the minimum count set to zero: only the newest-success rule is left.
    SCRIPT_ENV_EXTRA="RETENTION_MIN_KEEP=0 RETENTION_DAILY_DAYS=0 RETENTION_WEEKLY_WEEKS=0 RETENTION_MONTHLY_MONTHS=0" run_backup "${node}"
    assert_eq "${BACKUP_RC}" 0 "backup exits 0"
    assert_eq "$(survivors rpi-a | wc -l | tr -d ' ')" 1 "only the newest successful backup is left"
    assert_eq "$(json_field "${node}/last-backup.json" backup)" "$(survivors rpi-a)" "and it is the one just made"
}

test_the_newest_n_successful_backups_are_kept_whatever_their_age() {
    local node d300 d301 d302 d303
    node="$(make_node rpi-a)"
    fill_node "${node}"
    d300="$(days_ago_stamp 300 12)"; d301="$(days_ago_stamp 301 12)"; d302="$(days_ago_stamp 302 12)"; d303="$(days_ago_stamp 303 12)"
    for s in "${d300}" "${d301}" "${d302}" "${d303}"; do add_remote_backup rpi-a "${s}" 100 verified; done

    run_backup "${node}" # default RETENTION_MIN_KEEP=3: the new set plus the two newest others
    has rpi-a "${d300}" || fail "second newest is kept"
    has rpi-a "${d301}" || fail "third newest is kept"
    ! has rpi-a "${d302}" || fail "fourth newest, outside every window, is pruned"
    ! has rpi-a "${d303}" || fail "fifth newest, outside every window, is pruned"
}

test_a_protected_backup_is_never_pruned() {
    local node d300 d301
    node="$(make_node rpi-a)"
    fill_node "${node}"
    d300="$(days_ago_stamp 300 12)"; d301="$(days_ago_stamp 301 12)"
    add_remote_backup rpi-a "${d300}" 100 verified
    add_remote_backup rpi-a "${d301}" 100 verified
    protect_remote_backup rpi-a "${d301}"

    SCRIPT_ENV_EXTRA="RETENTION_MIN_KEEP=1" run_backup "${node}"
    has rpi-a "${d301}" || fail "the protected set survives although it is outside every window"
    ! has rpi-a "${d300}" || fail "the unprotected set beside it is pruned"
}

test_a_much_smaller_new_backup_prunes_nothing_and_says_so() {
    local node mode d300 d301
    for mode in verified legacy; do
        node="$(make_node "rpi-${mode}")"
        fill_node "${node}"
        d300="$(days_ago_stamp 300 12)"; d301="$(days_ago_stamp 301 12)"
        add_remote_backup "rpi-${mode}" "${d300}" 100000 "${mode}"
        add_remote_backup "rpi-${mode}" "${d301}" 100000 "${mode}"

        SCRIPT_ENV_EXTRA="RETENTION_MIN_KEEP=1" run_backup "${node}"
        assert_eq "${BACKUP_RC}" 0 "backup itself still succeeds (${mode} predecessor)"
        has "rpi-${mode}" "${d300}" || fail "nothing is pruned after a suspiciously small backup (${mode} predecessor)"
        has "rpi-${mode}" "${d301}" || fail "nothing is pruned after a suspiciously small backup (${mode} predecessor)"
        [[ "$(json_field "${node}/last-backup.json" retention)" == skipped* ]] || fail "the record says why pruning was skipped (${mode} predecessor)"
    done
}

test_an_incomplete_set_does_not_count_and_is_cleaned_up_after_the_grace_period() {
    local node d5 d3 d301
    node="$(make_node rpi-a)"
    fill_node "${node}"
    d5="$(days_ago_stamp 5 12)"; d3="$(days_ago_stamp 3 12)"; d301="$(days_ago_stamp 301 12)"
    add_remote_backup rpi-a "${d301}" 100 verified
    add_remote_backup rpi-a "${d5}" 100 verified
    add_remote_backup rpi-a "${d3}" 100 legacy # newer than the first record, but never completed

    # Keep only the newest two successful sets; windows off. If the incomplete set counted
    # as successful it would displace ${d5}.
    SCRIPT_ENV_EXTRA="RETENTION_MIN_KEEP=2 RETENTION_DAILY_DAYS=0 RETENTION_WEEKLY_WEEKS=0 RETENTION_MONTHLY_MONTHS=0" run_backup "${node}"
    has rpi-a "${d5}" || fail "the real second-newest backup is kept"
    ! has rpi-a "${d3}" || fail "an incomplete set is not counted and is pruned once past the grace period"
    ! has rpi-a "${d301}" || fail "an old set outside the policy is pruned"
}

test_a_recent_incomplete_set_is_left_alone_in_case_a_backup_is_still_running() {
    local node s
    node="$(make_node rpi-a)"
    fill_node "${node}"
    add_remote_backup rpi-a "$(days_ago_stamp 300 12)" 100 verified
    s="$(hours_ago_stamp 1)"
    add_remote_backup rpi-a "${s}" 100 legacy # no record yet: could be another run in progress

    run_backup "${node}"
    has rpi-a "${s}" || fail "a set younger than the grace period is not touched"
}

test_a_failed_backup_prunes_nothing() {
    local node d300
    node="$(make_node rpi-a)"
    fill_node "${node}"
    d300="$(days_ago_stamp 300 12)"
    add_remote_backup rpi-a "${d300}" 100 verified
    printf '#!/bin/bash\nexit 7\n' > "${SB}/bin/failing_dump.sh"
    chmod +x "${SB}/bin/failing_dump.sh"

    SCRIPT_ENV_EXTRA="DB_DUMP_SCRIPT=${SB}/bin/failing_dump.sh" run_backup "${node}"
    [[ ${BACKUP_RC} -ne 0 ]] || fail "backup fails"
    has rpi-a "${d300}" || fail "a failed run must not prune anything"
}

test_the_first_backup_after_a_restore_is_tagged_as_a_baseline_and_the_restored_set_is_protected() {
    local src dst restored
    src="$(make_node rpi-a)"
    fill_node "${src}"
    dst="$(make_node rpi-b)"
    run_backup "${src}"
    restored="$(backup_folders rpi-a)"

    run_restore "${dst}" rpi-a
    assert_eq "${RESTORE_RC}" 0 "restore exits 0"
    assert_file "${REMOTE_DIR}/rpi-a/${restored}/.protected" "the set that was restored from is protected"

    run_backup "${dst}"
    assert_eq "$(json_field "${dst}/last-backup.json" baseline)" True "first backup after the restore is a baseline"
    run_backup "${dst}"
    assert_eq "$(json_field "${dst}/last-backup.json" baseline)" False "the next one is ordinary history"
}

test_the_planner_alone_never_prunes_the_newest_successful_set() {
    local out
    # Three old successful sets, every window and the minimum count at zero: the policy alone
    # would prune all of them. The newest must still be kept (this rule is independent of the
    # backup script's own "never purge the set just made" guard).
    out="$(printf '%s\tyes\tno\n' 2025-01-03_12-00-00 2025-01-02_12-00-00 2025-01-01_12-00-00 \
        | RETENTION_MIN_KEEP=0 RETENTION_DAILY_DAYS=0 RETENTION_WEEKLY_WEEKS=0 RETENTION_MONTHLY_MONTHS=0 \
            python3 -I "${SCRIPTS_DIR}/backup_retention.py" --now 2026-12-03_12-00-00 --new 2025-01-03_12-00-00)"
    assert_eq "$(grep -c '^KEEP' <<< "${out}")" 1 "exactly one set is kept"
    grep -q $'^KEEP\t2025-01-03_12-00-00' <<< "${out}" || fail "the newest successful set is the one kept"
    assert_eq "$(grep -c '^PRUNE' <<< "${out}")" 2 "the two older sets are pruned"
}

run_tests
