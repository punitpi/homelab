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

json_escape() { printf '%s' "$1" | tr '\n\r\t' '   ' | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }

write_status() { # path
    local error_json=null
    [[ -n "${RUN_ERROR}" ]] && error_json="\"$(json_escape "${RUN_ERROR}")\""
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
  "error": ${error_json}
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
export $(grep -v '^#' "${STACKS_PATH}/env/common.env" | xargs)
export $(grep -v '^#' "${STACKS_PATH}/env/secrets.env" | xargs)
if [ -f "${STACKS_PATH}/env/local.env" ]; then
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
cat > ${EXCLUDE_FILE} <<EOL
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

# --- Create Latest Symlink Marker ---
echo "Creating 'latest' marker..."
echo "${TIMESTAMP}" | rclone rcat "${BACKUP_BASE_PATH}/LATEST.txt"

# --- List Recent Backups ---
echo "Recent backups:"
rclone lsd "${BACKUP_BASE_PATH}" | tail -5

# --- Cleanup Old Backups ---
# Keep last 7 daily, 4 weekly, 6 monthly backups
echo "Cleaning up old backups (keeping last 7 backups)..."
BACKUP_COUNT=$(rclone lsd "${BACKUP_BASE_PATH}" | grep -v "with-media" | wc -l)
if [ ${BACKUP_COUNT} -gt 7 ]; then
    rclone lsd "${BACKUP_BASE_PATH}" | grep -v "with-media" | head -n $((BACKUP_COUNT - 7)) | awk '{print $NF}' | while read OLD_BACKUP; do
        echo "Deleting old backup: ${OLD_BACKUP}"
        rclone purge "${BACKUP_BASE_PATH}/${OLD_BACKUP}"
    done
fi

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
