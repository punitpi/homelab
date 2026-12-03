#!/bin/bash
# Restore drill: proves a node's latest backup is usable, without touching live data.
#
# Restores the newest backup of a node into a scratch directory, checks that the expected
# content is there, reports the backup's age and size, and removes the scratch copy.
# Nothing under the live stacks, appdata or database dump paths is read for writing or
# changed. Run it monthly, or after any change to the backup scripts.
#
# Usage: restore_drill.sh [NODE_NAME]     (default: this node; use the inventory node name)
#
# Output contract (one item per line):
#   BACKUP <node> <folder> age_hours=<N> size_bytes=<N> files=<N>
#   PASS <check>   /   FAIL <check>
# Checks: "database dump" (a postgres-dump-*.sql.gz that passes gzip -t) and
# "appdata/<dir>" (non-empty) for each expected application data directory. Expected
# directories are those the node's deployed compose files mount from ${APPDATA_PATH}, or
# DRILL_APPDATA_DIRS (space separated) when set; if neither yields any, every top-level
# directory found in the backup's appdata is checked.
# Exit 0 only if the backup exists, is not empty and every check passes.
set -euo pipefail

export RCLONE_CONFIG="${RCLONE_CONFIG:-/home/homelab/.config/rclone/rclone.conf}"
STACKS_PATH="${STACKS_PATH:-/opt/stacks}"
DRILL_TMPDIR="${DRILL_TMPDIR:-/var/tmp}"

# shellcheck disable=SC2046 # intentional word splitting of KEY=VALUE pairs; replaced by the shared env loader in #14

export $(grep -v '^#' "${STACKS_PATH}/env/common.env" | xargs)
# shellcheck disable=SC2046 # intentional word splitting of KEY=VALUE pairs; replaced by the shared env loader in #14
export $(grep -v '^#' "${STACKS_PATH}/env/secrets.env" | xargs)
if [ -f "${STACKS_PATH}/env/local.env" ]; then
    # shellcheck disable=SC2046 # intentional word splitting of KEY=VALUE pairs; replaced by the shared env loader in #14
    export $(grep -v '^#' "${STACKS_PATH}/env/local.env" | xargs)
fi

SOURCE_NODE="${1:-${NODE_NAME:-$(hostname -s)}}"
RCLONE_REMOTE="${RCLONE_REMOTE_NAME:-b2-crypt}"
if [[ "${RCLONE_REMOTE}" == *"-crypt"* ]]; then
    B2_REMOTE="${RCLONE_REMOTE}:rpi-homelab-backup"
else
    B2_REMOTE="${RCLONE_REMOTE}:${B2_BUCKET}"
fi

SCRATCH=""
# shellcheck disable=SC2329 # runs through the EXIT trap below
cleanup() {
    # Only ever remove the directory this run created.
    if [[ -n "${SCRATCH}" && "${SCRATCH}" == "${DRILL_TMPDIR}"/restore-drill.* && -d "${SCRATCH}" ]]; then
        rm -rf -- "${SCRATCH}"
    fi
}
trap cleanup EXIT

die() {
    echo "ERROR: $*" >&2
    exit 1
}

stamp_to_epoch() { # YYYY-MM-DD_HH-MM-SS (node local time) -> epoch, GNU or BSD date
    local s="$1"
    date -d "${s:0:10} ${s:11:2}:${s:14:2}:${s:17:2}" +%s 2> /dev/null \
        || date -j -f "%Y-%m-%d_%H-%M-%S" "${s}" +%s
}

# --- Find the newest backup ---
LATEST="$(rclone lsd "${B2_REMOTE}/${SOURCE_NODE}" 2> /dev/null | awk '{print $NF}' \
    | grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2}$' | sort | tail -n 1 || true)"
[[ -n "${LATEST}" ]] || die "no backups found for node '${SOURCE_NODE}' under ${B2_REMOTE} (backups are keyed by the inventory node name)"
BACKUP_PATH="${B2_REMOTE}/${SOURCE_NODE}/${LATEST}"

SIZE_JSON="$(rclone size --json "${BACKUP_PATH}")" || die "cannot read ${BACKUP_PATH}"
FILES="$(sed -n 's/.*"count":\([0-9]*\).*/\1/p' <<< "${SIZE_JSON}")"
BYTES="$(sed -n 's/.*"bytes":\([0-9]*\).*/\1/p' <<< "${SIZE_JSON}")"
AGE_HOURS=$((($(date +%s) - $(stamp_to_epoch "${LATEST}")) / 3600))
echo "BACKUP ${SOURCE_NODE} ${LATEST} age_hours=${AGE_HOURS} size_bytes=${BYTES:-0} files=${FILES:-0}"

[[ "${FILES:-0}" -gt 0 ]] || die "the newest backup (${LATEST}) is empty"

# --- Make sure the scratch space can hold it ---
mkdir -p "${DRILL_TMPDIR}"
AVAILABLE_KB="$(df -Pk "${DRILL_TMPDIR}" | awk 'NR==2 {print $4}')"
if [[ "${AVAILABLE_KB}" -lt $((BYTES / 1024 + 1024)) ]]; then
    die "not enough free space in ${DRILL_TMPDIR} (${AVAILABLE_KB} KB free, backup is ${BYTES} bytes); set DRILL_TMPDIR to a bigger disk"
fi

# --- Restore into scratch ---
SCRATCH="$(mktemp -d "${DRILL_TMPDIR}/restore-drill.XXXXXX")"
echo "Restoring ${BACKUP_PATH} into a scratch directory..."
rclone copy "${BACKUP_PATH}" "${SCRATCH}" --log-level ERROR || die "restore into scratch failed"

# --- Check expected content ---
STATUS=0
# shellcheck disable=SC2329 # invoked below; shellcheck cannot see the calls through "$@"
check() { # name, command...
    local name="$1"
    shift
    if "$@"; then echo "PASS ${name}"; else echo "FAIL ${name}"; STATUS=1; fi
}

# shellcheck disable=SC2329 # called indirectly through check()
has_valid_dump() {
    local f found=1
    for f in "${SCRATCH}"/db_dumps/postgres-dump-*.sql.gz; do
        [[ -s "${f}" ]] && gzip -t "${f}" 2> /dev/null && found=0
    done
    return "${found}"
}
# shellcheck disable=SC2329 # called indirectly through check()
dir_not_empty() { [[ -n "$(find "${SCRATCH}/appdata/$1" -type f -print -quit 2> /dev/null)" ]]; }

check "database dump" has_valid_dump

EXPECTED="${DRILL_APPDATA_DIRS:-}"
if [[ -z "${EXPECTED}" ]]; then
    EXPECTED="$(cat "${STACKS_PATH}"/*/compose.yml 2> /dev/null | grep -o 'APPDATA_PATH}/[A-Za-z0-9_.-]*' | sed 's#.*/##' | sort -u | tr '\n' ' ' || true)"
fi
if [[ -z "${EXPECTED// /}" ]]; then
    EXPECTED="$(find "${SCRATCH}/appdata" -mindepth 1 -maxdepth 1 -type d -exec basename {} \; 2> /dev/null | sort | tr '\n' ' ')"
fi
if [[ -z "${EXPECTED// /}" ]]; then
    echo "FAIL appdata (the backup contains no application data)"
    STATUS=1
fi
for dir in ${EXPECTED}; do
    check "appdata/${dir}" dir_not_empty "${dir}"
done

if [[ ${STATUS} -eq 0 ]]; then
    echo "DRILL PASSED: ${SOURCE_NODE} ${LATEST} restores cleanly (${AGE_HOURS}h old)."
else
    echo "DRILL FAILED: see FAIL lines above." >&2
fi
exit ${STATUS}
