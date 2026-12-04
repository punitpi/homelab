#!/usr/bin/env bash
# Guards against the Nov 2025 silent backup stop. The cron jobs run as the unprivileged homelab
# user, and a shell redirect (>> /var/log/...) is opened by THAT shell, not by sudo. Once logrotate
# recreated the log as root, the redirect failed ("Permission denied") before sudo ever ran, every
# night, for a year. The backup script logs for itself as root, so the jobs must not redirect.

# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TASKS="${REPO_ROOT}/ansible/roles/backup-automation/tasks/main.yml"

test_backup_cron_jobs_do_not_redirect_into_log_files_as_the_unprivileged_user() {
    local jobs
    jobs="$(grep -E "^\s+job:" "${TASKS}")"
    [[ -n "${jobs}" ]] || fail "found no cron job lines to check"
    ! grep -qE '>>|[^-]>[^>]|2>&1' <<< "${jobs}" || fail "a cron job redirects output; the script logs itself as root:
${jobs}"
}

test_the_optional_backup_jobs_honour_their_enabled_flags() {
    # The task must use each job's own state, otherwise the optional mirror and media jobs are
    # always installed whatever BACKUP_MIRROR_ENABLED and BACKUP_WITH_MEDIA_ENABLED say.
    local cron_task
    cron_task="$(sed -n '/Create backup cron job/,/^- name: Remove all backup cron/p' "${TASKS}")"
    grep -qE "state: .*item\.state" <<< "${cron_task}" || fail "the cron task does not use item.state"
    ! grep -qE "^    state: present$" <<< "${cron_task}" || fail "the cron task hard-codes state: present"
}

test_the_backup_script_logs_for_itself() {
    # shellcheck disable=SC2016 # matching the literal text ${LOG_FILE} in the script, not expanding it
    grep -q 'tee -a "${LOG_FILE}"' "${SCRIPTS_DIR}/backup_now.sh" || fail "backup_now.sh must write its own log, since the cron job no longer redirects"
}

run_tests
