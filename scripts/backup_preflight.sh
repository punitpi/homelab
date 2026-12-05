#!/bin/bash
# Read-only check of the backup remote: confirms it can be read and decrypted, lists the
# node folders, and shows each node's newest backup with its age. Warns loudly when the
# newest backup is older than the threshold. Safe to run at any time; it only lists.
#
# Usage: backup_preflight.sh [NODE_NAME] [--max-age-hours N]
#   NODE_NAME  check only this node (the inventory node name; default: every node folder)
#   --max-age-hours N  staleness threshold (default 26, matching the daily backup plus slack)
#
# Exit codes: 0 remote readable (stale backups only warn), 1 remote unreadable or
# undecryptable or node not found, 2 bad usage.
#
# Run it where the rclone config lives: on a node (make backup-preflight HOST=<node>) or
# on any machine that has the same rclone.conf.
set -uo pipefail

# shellcheck source=scripts/backup_lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/backup_lib.sh"

export RCLONE_CONFIG="${RCLONE_CONFIG:-/home/homelab/.config/rclone/rclone.conf}"
MAX_AGE_HOURS=26
ONLY_NODE=""

# On a node, load its environment: backup stamps are written in its TZ (Asia/Kolkata), and ages must
# be read in that same zone. Elsewhere (the management machine) there is no env dir and this is skipped.
STACKS_PATH="${STACKS_PATH:-/opt/stacks}"
if [[ -f "${STACKS_PATH}/env/common.env" ]]; then
    load_env "${STACKS_PATH}/env" 2> /dev/null || true
fi

while [[ $# -gt 0 ]]; do
    case "$1" in
        --max-age-hours)
            MAX_AGE_HOURS="${2:-}"
            shift 2 || true
            ;;
        -*)
            echo "Unknown option: $1" >&2
            exit 2
            ;;
        *)
            ONLY_NODE="$1"
            shift
            ;;
    esac
done
[[ "${MAX_AGE_HOURS}" =~ ^[0-9]+$ ]] || {
    echo "--max-age-hours needs a whole number" >&2
    exit 2
}

BACKUP_ROOT="$(backup_remote_root)"

list_dirs() { # remote path -> directory names, one per line; non-zero if rclone fails
    local out
    out="$(rclone lsd "$1" 2>&1)" || {
        echo "${out}" >&2
        return 1
    }
    # rclone prints decrypt problems as notices while still exiting 0; treat them as failure.
    if grep -qE "Failed to decrypt|bad PKCS#7|illegal base32|not a multiple of blocksize" <<< "${out}"; then
        echo "${out}" >&2
        return 2
    fi
    awk '{print $NF}' <<< "${out}"
}

echo "Backup remote: ${BACKUP_ROOT}"
NODES="$(list_dirs "${BACKUP_ROOT}")" || {
    echo "ERROR: cannot read or decrypt ${BACKUP_ROOT}. Check rclone.conf (B2 keys, crypt password and password2)." >&2
    exit 1
}
if [[ -z "${NODES}" ]]; then
    echo "ERROR: ${BACKUP_ROOT} lists no node folders. Wrong remote, wrong crypt password, or no backups yet." >&2
    exit 1
fi
# Folders starting with an underscore (for example _archive-2025) are manual archives, not nodes.
NODES="$(grep -v '^_' <<< "${NODES}" || true)"
echo "Remote readable and decrypts. Node folders: $(tr '\n' ' ' <<< "${NODES}")"

if [[ -n "${ONLY_NODE}" ]]; then
    grep -qx -- "${ONLY_NODE}" <<< "${NODES}" || {
        echo "ERROR: no backup folder for node '${ONLY_NODE}' on the remote. Backups are keyed by the inventory node name, not the OS hostname." >&2
        exit 1
    }
    NODES="${ONLY_NODE}"
fi

NOW="$(date +%s)"
STALE=0
printf '\n%-16s %-22s %s\n' NODE NEWEST-BACKUP AGE
while read -r node; do
    [[ -n "${node}" ]] || continue
    newest="$(backup_latest "${BACKUP_ROOT}/${node}" || true)"
    if [[ -z "${newest}" ]]; then
        printf '%-16s %-22s %s\n' "${node}" "-" "none"
        echo "WARNING: ${node} has no backups on the remote."
        STALE=1
        continue
    fi
    age_hours=$(((NOW - $(backup_set_epoch "${BACKUP_ROOT}/${node}" "${newest}")) / 3600))
    printf '%-16s %-22s %sh (%sd)\n' "${node}" "${newest}" "${age_hours}" $((age_hours / 24))
    if ((age_hours > MAX_AGE_HOURS)); then
        echo "WARNING: ${node} newest backup is ${age_hours}h old, older than the ${MAX_AGE_HOURS}h threshold."
        STALE=1
    fi
done <<< "${NODES}"

((STALE == 0)) && echo $'\nAll checked nodes have a recent backup.' || echo $'\nSome nodes need attention (see WARNING lines above).'
exit 0
