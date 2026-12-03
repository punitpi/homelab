#!/bin/bash
set -euo pipefail

# Locations default to production; tests/ points them at a sandbox.
# Use homelab user's rclone config even when running as root
export RCLONE_CONFIG="${RCLONE_CONFIG:-/home/homelab/.config/rclone/rclone.conf}"
STACKS_PATH="${STACKS_PATH:-/opt/stacks}"
EXCLUDE_FILE="${EXCLUDE_FILE:-/opt/backups/rclone-excludes.txt}"
LOG_FILE="${LOG_FILE:-/var/log/backup.log}"
DB_DUMP_SCRIPT="${DB_DUMP_SCRIPT:-/opt/backups/db_dump.sh}"
STATUS_FILE="${STATUS_FILE:-/opt/backups/last-backup.json}"

# --- Status record ---
# Every run, successful or not, leaves a small JSON record at ${STATUS_FILE}; on success a
# copy is also stored inside the backup folder on the remote. "Successful backup" for
# retention and the freshness alert means a record with result=success. See docs/OPERATIONS.md.
RUN_STARTED="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
RUN_RESULT=failure
RUN_ERROR=""
RUN_BACKUP_FOLDER=""
RUN_SIZE_BYTES=0
RUN_OBJECT_COUNT=0
RUN_BASELINE=false
RUN_RESTORED_FROM=""
RUN_RETENTION=""
RESTORE_MARKER_FILE="${RESTORE_MARKER_FILE:-/opt/backups/restored-from.txt}"

json_escape() { printf '%s' "$1" | tr '\n\r\t' '   ' | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }

json_or_null() { if [[ -n "$1" ]]; then printf '"%s"' "$(json_escape "$1")"; else printf null; fi; }

write_status() { # path
    # Temp file made by mktemp (random name, mode 0600) in the destination's own directory,
    # then renamed into place. No predictable path is ever opened, so a symlink planted in
    # a directory the homelab user owns cannot redirect this root-run write.
    local tmp
    tmp="$(mktemp "$(dirname "$1")/.status.XXXXXX")" || return 1
    cat > "${tmp}" <<JSON
{
  "node": "$(json_escape "${NODE_NAME:-unknown}")",
  "result": "${RUN_RESULT}",
  "started": "${RUN_STARTED}",
  "finished": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "backup": "${RUN_BACKUP_FOLDER}",
  "size_bytes": ${RUN_SIZE_BYTES},
  "object_count": ${RUN_OBJECT_COUNT},
  "baseline": ${RUN_BASELINE},
  "restored_from": $(json_or_null "${RUN_RESTORED_FROM}"),
  "retention": $(json_or_null "${RUN_RETENTION}"),
  "error": $(json_or_null "${RUN_ERROR}")
}
JSON
    chmod 0644 "${tmp}"
    mv -f "${tmp}" "$1"
}

on_exit() {
    local rc=$?
    trap - EXIT
    [[ -z "${STATUS_TMP:-}" ]] || rm -f "${STATUS_TMP}"
    if [[ "${RUN_RESULT}" != success ]]; then
        RUN_ERROR="${RUN_ERROR:-exited with status ${rc} at line ${LAST_LINE:-?}}"
        write_status "${STATUS_FILE}" || echo "WARNING: could not write ${STATUS_FILE}" >&2
        echo "BACKUP FAILED: ${RUN_ERROR}" >&2
        [[ ${rc} -ne 0 ]] || rc=1
    elif [[ ${rc} -ne 0 ]]; then
        echo "WARNING: backup ${RUN_BACKUP_FOLDER} is complete, but a later step failed (exit ${rc}, line ${LAST_LINE:-?})." >&2
    fi
    exit "${rc}"
}
trap 'LAST_LINE=${LINENO}' ERR
trap on_exit EXIT

# Load environment variables (local.env last to override common.env)
# shellcheck disable=SC2046 # intentional word splitting of KEY=VALUE pairs; replaced by the shared env loader in #14
export $(grep -v '^#' "${STACKS_PATH}/env/common.env" | xargs)
# shellcheck disable=SC2046 # intentional word splitting of KEY=VALUE pairs; replaced by the shared env loader in #14
export $(grep -v '^#' "${STACKS_PATH}/env/secrets.env" | xargs)
if [ -f "${STACKS_PATH}/env/local.env" ]; then
    # shellcheck disable=SC2046 # intentional word splitting of KEY=VALUE pairs; replaced by the shared env loader in #14
    export $(grep -v '^#' "${STACKS_PATH}/env/local.env" | xargs)
fi

# --- Configuration ---
TIMESTAMP=$(date +%Y-%m-%d_%H-%M-%S)
# Use NODE_NAME from env (falls back to hostname if not set)
NODE_NAME="${NODE_NAME:-$(hostname -s)}"
# Use RCLONE_REMOTE_NAME from common.env (defaults to b2-crypt for encryption)
RCLONE_REMOTE="${RCLONE_REMOTE_NAME:-b2-crypt}"

# For crypt remotes (like b2-crypt), the bucket is already in the remote config
# For direct remotes (like b2), we need to append the bucket
if [[ "${RCLONE_REMOTE}" == *"-crypt"* ]]; then
    # Crypt remote - bucket already included in remote config
    # All backups go under rpi-homelab-backup/ subfolder for organization
    B2_REMOTE="${RCLONE_REMOTE}:rpi-homelab-backup"
else
    # Direct remote - append bucket name
    B2_REMOTE="${RCLONE_REMOTE}:${B2_BUCKET}"
fi

BACKUP_BASE_PATH="${B2_REMOTE}/${NODE_NAME}"
BACKUP_PATH="${BACKUP_BASE_PATH}/${TIMESTAMP}"

# Create exclude file
cat > "${EXCLUDE_FILE}" <<EOL
**/.cache/
**/cache/
**/tmp/
**/.Trash*/
**/lost+found/
EOL

# --- Log file ---
exec 1> >(tee -a "${LOG_FILE}")
exec 2>&1

echo "=========================================="
echo "Backup started at $(date)"
echo "Node: ${NODE_NAME} (hostname: $(hostname -s))"
echo "=========================================="

# --- Run DB Dump ---
echo "Running database dump script..."
"${DB_DUMP_SCRIPT}"

# --- Backup Sources ---
BACKUP_SOURCES=(
    "${STACKS_PATH}"
    "${APPDATA_PATH}"
    "${DB_DUMP_PATH}"
)

# --- Pre-move backup logic ---
# If the 'with-media' argument is passed, include media in the backup.
if [[ "${1:-}" == "--with-media" ]]; then
    echo "--- Running PRE-MOVE backup (including media) ---"
    BACKUP_SOURCES+=("${MEDIA_PATH}")
    BACKUP_PATH="${BACKUP_BASE_PATH}/with-media_${TIMESTAMP}"
else
    echo "--- Running POST-MOVE backup (important data only) ---"
fi

# --- Test B2 Connection ---
echo "Testing Backblaze B2 connection..."
if ! rclone lsd "${B2_REMOTE}" > /dev/null 2>&1; then
    echo "ERROR: Cannot connect to Backblaze B2. Check credentials in secrets.env"
    RUN_ERROR="cannot connect to ${B2_REMOTE}"
    exit 1
fi
echo "B2 connection successful."

# --- Run Rclone Backup ---
echo "Starting rclone backup to ${BACKUP_PATH}..."
for SOURCE in "${BACKUP_SOURCES[@]}"; do
    if [ -d "${SOURCE}" ]; then
        DEST_NAME=$(basename "${SOURCE}")
        echo "Backing up ${SOURCE} to ${BACKUP_PATH}/${DEST_NAME}..."
        rclone copy "${SOURCE}" "${BACKUP_PATH}/${DEST_NAME}" \
            --exclude-from="${EXCLUDE_FILE}" \
            --progress \
            --stats 30s \
            --transfers 4 \
            --checkers 8 \
            --buffer-size 32M \
            --b2-chunk-size 96M \
            --b2-upload-cutoff 200M \
            --log-level INFO
    else
        echo "WARNING: ${SOURCE} does not exist, skipping."
    fi
done

echo "Backup complete."

# --- Record what was written, then mark the backup folder complete ---
RUN_BACKUP_FOLDER="$(basename "${BACKUP_PATH}")"
# The first backup after a restore starts a new history: tag it so retention and humans can
# tell it from the continuity of the node's old backups.
if [[ -f "${RESTORE_MARKER_FILE}" ]]; then
    RUN_BASELINE=true
    RUN_RESTORED_FROM="$(head -n 1 "${RESTORE_MARKER_FILE}")"
fi
SIZE_JSON="$(rclone size --json "${BACKUP_PATH}")"
RUN_OBJECT_COUNT="$(sed -n 's/.*"count":\([0-9]*\).*/\1/p' <<< "${SIZE_JSON}")"
RUN_SIZE_BYTES="$(sed -n 's/.*"bytes":\([0-9]*\).*/\1/p' <<< "${SIZE_JSON}")"
RUN_OBJECT_COUNT="${RUN_OBJECT_COUNT:-0}"
RUN_SIZE_BYTES="${RUN_SIZE_BYTES:-0}"
RUN_RESULT=success
STATUS_TMP="$(mktemp)"
write_status "${STATUS_TMP}"
rclone copyto "${STATUS_TMP}" "${BACKUP_PATH}/backup-status.json" || {
    echo "ERROR: could not store the status record with the backup"
    RUN_RESULT=failure
    RUN_ERROR="backup uploaded but its status record could not be stored"
    exit 1
}
rm -f "${STATUS_TMP}"
# The backup set is complete from here on. A failure in a later step (retention, mirror)
# still exits non-zero and is logged, but does not turn this backup into a failed one.
write_status "${STATUS_FILE}"
rm -f "${RESTORE_MARKER_FILE}"

# --- Create Latest Symlink Marker ---
echo "Creating 'latest' marker..."
echo "${TIMESTAMP}" | rclone rcat "${BACKUP_BASE_PATH}/LATEST.txt"

# --- List Recent Backups ---
echo "Recent backups:"
rclone lsd "${BACKUP_BASE_PATH}" | tail -5

# --- Retention ---
# Decided by backup_retention.py (policy and rules documented there and in docs/OPERATIONS.md).
# Runs only now, after this backup has completed, so a failed run never prunes anything.
RETENTION_PLANNER="${RETENTION_PLANNER:-$(dirname "$0")/backup_retention.py}"

apply_retention() {
    local now folders files input="" f rec prot prev prev_size action why pruned=0 kept=0
    [[ -f "${RETENTION_PLANNER}" ]] || { RUN_RETENTION="error: ${RETENTION_PLANNER} not found, nothing pruned"; return 1; }
    now="$(date +%Y-%m-%d_%H-%M-%S)"
    folders="$(rclone lsd "${BACKUP_BASE_PATH}" | awk '{print $NF}' | grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2}$')" \
        || { RUN_RETENTION="error: could not list backups, nothing pruned"; return 1; }
    files="$(rclone lsf -R --files-only --include '/*/backup-status.json' --include '/*/.protected' "${BACKUP_BASE_PATH}")" \
        || { RUN_RETENTION="error: could not list backup records, nothing pruned"; return 1; }
    while read -r f; do
        [[ -n "${f}" ]] || continue
        rec=no
        prot=no
        grep -qxF "${f}/backup-status.json" <<< "${files}" && rec=yes
        grep -qxF "${f}/.protected" <<< "${files}" && prot=yes
        input+="${f}"$'\t'"${rec}"$'\t'"${prot}"$'\n'
    done <<< "${folders}"

    # Size of the previous successful set, for the "suspiciously small" check.
    prev="$(printf '%s' "${input}" | python3 -I "${RETENTION_PLANNER}" --now "${now}" --new "${RUN_BACKUP_FOLDER}" --previous)" \
        || { RUN_RETENTION="error: planner failed, nothing pruned"; return 1; }
    local size_args=()
    if [[ "${prev}" != "-" ]]; then
        prev_size="$(rclone cat "${BACKUP_BASE_PATH}/${prev}/backup-status.json" 2> /dev/null | sed -n 's/.*"size_bytes": *\([0-9]*\).*/\1/p')" || true
        if [[ -z "${prev_size}" ]]; then # older set without a record: measure it
            prev_size="$(rclone size --json "${BACKUP_BASE_PATH}/${prev}" 2> /dev/null | sed -n 's/.*"bytes":\([0-9]*\).*/\1/p')" || true
        fi
        [[ -z "${prev_size}" ]] || size_args=(--new-size "${RUN_SIZE_BYTES}" --previous-size "${prev_size}")
    fi

    local plan
    plan="$(printf '%s' "${input}" | python3 -I "${RETENTION_PLANNER}" --now "${now}" --new "${RUN_BACKUP_FOLDER}" "${size_args[@]}")" \
        || { RUN_RETENTION="error: planner failed, nothing pruned"; return 1; }

    while IFS=$'\t' read -r action f why; do
        case "${action}" in
            REFUSE)
                RUN_RETENTION="skipped: ${f}"
                echo "RETENTION SKIPPED: ${f}"
                return 0
                ;;
            PRUNE)
                [[ "${f}" != "${RUN_BACKUP_FOLDER}" ]] || continue # never the backup just made
                echo "Pruning ${f} (${why})"
                rclone purge "${BACKUP_BASE_PATH}/${f}" || { RUN_RETENTION="error: could not prune ${f}"; return 1; }
                pruned=$((pruned + 1))
                ;;
            KEEP) kept=$((kept + 1)) ;;
        esac
    done <<< "${plan}"
    RUN_RETENTION="ok: pruned ${pruned}, kept ${kept}"
}

echo "Applying retention..."
RETENTION_FAILED=false
if [[ "${RUN_BACKUP_FOLDER}" == with-media_* ]]; then
    RUN_RETENTION="skipped: with-media sets do not take part in retention"
elif ! apply_retention; then
    RETENTION_FAILED=true
    echo "ERROR: ${RUN_RETENTION}"
fi
echo "Retention: ${RUN_RETENTION}"
write_status "${STATUS_FILE}"

# --- Optional: Copy to Linode Mirror ---
if [[ "${1:-}" == "--copy-to-linode" ]]; then
    echo "--- Copying backup to Linode Object Storage ---"
    LINODE_REMOTE="s3:${LINODE_BUCKET}"

    echo "Syncing to Linode mirror..."
    rclone sync "${BACKUP_PATH}" "${LINODE_REMOTE}/${HOSTNAME}/${TIMESTAMP}" \
        --progress \
        --log-level INFO

    echo "Copy to Linode complete."
fi

echo "=========================================="
echo "Backup finished at $(date)"
echo "=========================================="
# The backup itself is complete and recorded; a retention problem still fails the run so cron shows it.
[[ "${RETENTION_FAILED}" == false ]] || exit 1
