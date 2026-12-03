#!/bin/bash
set -euo pipefail

# Locations default to production; tests/ points them at a sandbox.
# Use homelab user's rclone config even when running as root
export RCLONE_CONFIG="${RCLONE_CONFIG:-/home/homelab/.config/rclone/rclone.conf}"
STACKS_PATH="${STACKS_PATH:-/opt/stacks}"
RESTORE_TEST_PATH="${RESTORE_TEST_PATH:-/tmp/rclone_restore_test}"
# The backup's own copy of the stack and env files is kept here for reference only.
RESTORE_REFERENCE_PATH="${RESTORE_REFERENCE_PATH:-/opt/backups/restored-reference}"
# Left for the next backup, which tags itself as the post-rebuild baseline and removes it.
RESTORE_MARKER_FILE="${RESTORE_MARKER_FILE:-/opt/backups/restored-from.txt}"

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
# Use NODE_NAME from env (falls back to hostname if not set)
CURRENT_NODE="${NODE_NAME:-$(hostname -s)}"
# Use RCLONE_REMOTE_NAME from common.env (defaults to b2-crypt for encryption)
RCLONE_REMOTE="${RCLONE_REMOTE_NAME:-b2-crypt}"

# For crypt remotes (like b2-crypt), the bucket is already in the remote config
# For direct remotes (like b2), we need to append the bucket
if [[ "${RCLONE_REMOTE}" == *"-crypt"* ]]; then
    # Crypt remote - bucket already included in remote config
    # All backups are under rpi-homelab-backup/ subfolder
    B2_REMOTE="${RCLONE_REMOTE}:rpi-homelab-backup"
else
    # Direct remote - append bucket name
    B2_REMOTE="${RCLONE_REMOTE}:${B2_BUCKET}"
fi

# Parse arguments - handle --test flag first
TEST_MODE=false
# Default to restoring from current node's own backups
RESTORE_SOURCE_HOST="${CURRENT_NODE}"

# Check if --test flag is present in any argument
for arg in "$@"; do
    if [[ "$arg" == "--test" ]]; then
        TEST_MODE=true
    elif [[ ! "$arg" == --* ]]; then
        # Not a flag, must be source node name
        RESTORE_SOURCE_HOST="$arg"
    fi
done

echo "=========================================="
echo "Restore process started at $(date)"
echo "=========================================="

# --- Find the backup first, before anything is stopped or written ---
# Only dated backup sets count (with-media sets are kept apart); the newest sorts last.
LATEST_BACKUP=$(rclone lsd "${B2_REMOTE}/${RESTORE_SOURCE_HOST}" 2>/dev/null \
    | awk '{print $NF}' | grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2}$' | sort | tail -n 1 || true)

if [ -z "${LATEST_BACKUP}" ]; then
    echo "ERROR: No backups found for node '${RESTORE_SOURCE_HOST}' under ${B2_REMOTE}."
    echo "Backups are keyed by the inventory node name (e.g. rpi-home), not the OS hostname."
    echo "Nothing was stopped or changed."
    exit 1
fi

BACKUP_PATH="${B2_REMOTE}/${RESTORE_SOURCE_HOST}/${LATEST_BACKUP}"
echo "Restoring onto node:  ${CURRENT_NODE}"
echo "Source node:          ${RESTORE_SOURCE_HOST}"
echo "Source backup folder: ${LATEST_BACKUP}"

# --- Test Mode ---
if [[ "$TEST_MODE" == "true" ]]; then
    echo "--- Running NON-DESTRUCTIVE test restore ---"
    TEST_PATH="${RESTORE_TEST_PATH}"
    mkdir -p "${TEST_PATH}"
    echo "Restoring to temporary directory: ${TEST_PATH}"

    rclone copy "${BACKUP_PATH}" "${TEST_PATH}" \
        --progress \
        --log-level INFO

    echo "Test restore complete. Check the contents of ${TEST_PATH}"
    echo "To clean up, run: rm -rf ${TEST_PATH}"
    exit 0
fi

# --- Destructive Restore ---
# Restores application data and database dumps only. The deployed compose files and env
# files in ${STACKS_PATH} are owned by the repo and Ansible and are never overwritten
# (restoring them once downgraded Traefik and dropped a database password).
echo "WARNING: This will restore application data and database dumps and may overwrite existing files!"
echo "Deployed stack and env files in ${STACKS_PATH} will NOT be touched."
read -r -p "Are you sure you want to continue? (yes/no): " CONFIRM

if [ "${CONFIRM}" != "yes" ]; then
    echo "Restore cancelled."
    exit 0
fi

# --- Stop Services ---
echo "Stopping Docker stacks to prevent data corruption..."
docker compose -f "${STACKS_PATH}/apps/compose.yml" down 2>/dev/null || echo "Apps stack not running."
docker compose -f "${STACKS_PATH}/base/compose.yml" down 2>/dev/null || echo "Base stack not running."
echo "Services stopped."

# --- Keep the backup's stack and env files aside, for reference only ---
if rclone lsd "${BACKUP_PATH}/stacks" > /dev/null 2>&1; then
    echo "Saving the backup's stack and env files for reference in ${RESTORE_REFERENCE_PATH}/stacks (not deployed)..."
    mkdir -p "${RESTORE_REFERENCE_PATH}/stacks"
    chmod 700 "${RESTORE_REFERENCE_PATH}" "${RESTORE_REFERENCE_PATH}/stacks"
    rclone copy "${BACKUP_PATH}/stacks" "${RESTORE_REFERENCE_PATH}/stacks" \
        --progress \
        --log-level INFO
fi

# --- Restore Application Data ---
if rclone lsd "${BACKUP_PATH}/appdata" > /dev/null 2>&1; then
    echo "Restoring ${APPDATA_PATH}..."
    rclone copy "${BACKUP_PATH}/appdata" "${APPDATA_PATH}" \
        --progress \
        --log-level INFO
else
    echo "WARNING: No appdata directory found in backup, skipping."
fi

# --- Restore Database Dumps ---
if rclone lsd "${BACKUP_PATH}/db_dumps" > /dev/null 2>&1; then
    echo "Restoring database dumps..."
    rclone copy "${BACKUP_PATH}/db_dumps" "${DB_DUMP_PATH}" \
        --progress \
        --log-level INFO
else
    echo "No database dumps found in backup (optional, skipping)."
fi

echo "Restore complete."

# --- Protect what was restored from; start a new history ---
# The set we restored from must survive retention (it is the recovery point in use), and the
# next backup on this node is tagged as a baseline.
echo "restored onto ${CURRENT_NODE} at $(date)" | rclone rcat "${BACKUP_PATH}/.protected" \
    || echo "WARNING: could not mark ${LATEST_BACKUP} as protected; do it by hand (docs/OPERATIONS.md)."
echo "${RESTORE_SOURCE_HOST}/${LATEST_BACKUP}" > "${RESTORE_MARKER_FILE}"

# --- Final Instructions ---
echo "=========================================="
echo "Restore process finished at $(date)"
echo "=========================================="
echo ""
echo "Next steps:"
echo "1. Redeploy from the repo (the stacks were not restored, so the repo stays the source of truth):"
echo "   make deploy-base"
echo "   make deploy-apps target=${CURRENT_NODE}"
echo "   (deploy-base also recreates the app database roles via db_bootstrap.sh)"
echo "2. If database dumps were restored, check ${DB_DUMP_PATH}"
echo "3. The backup's old stack and env files are in ${RESTORE_REFERENCE_PATH}/stacks if you need to look something up."
echo ""
