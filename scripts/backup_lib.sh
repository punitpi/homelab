#!/usr/bin/env bash
# shellcheck disable=SC2034 # the BACKUP_* constants are used by the scripts that source this module
# Shared backup-set module. Sourced (never executed) by backup_now.sh, restore_latest.sh,
# restore_drill.sh, backup_preflight.sh and db_dump.sh, so the backup layout and the
# environment loading are defined once and cannot drift apart.
#
# The layout (one backup set per run):
#   <remote>:rpi-homelab-backup/<node name>/<YYYY-MM-DD_HH-MM-SS>/{stacks,appdata,db_dumps}
#   <remote>:rpi-homelab-backup/<node name>/with-media_<YYYY-MM-DD_HH-MM-SS>/{...,media}
# The node name is the inventory node name (NODE_NAME), never the OS hostname.
# A set is "complete" when it holds backup-status.json (see docs/OPERATIONS.md).

BACKUP_ROOT_FOLDER="rpi-homelab-backup"
BACKUP_DIR_STACKS="stacks"
BACKUP_DIR_APPDATA="appdata"
BACKUP_DIR_DBDUMPS="db_dumps"
BACKUP_DIR_MEDIA="media"
BACKUP_WITH_MEDIA_PREFIX="with-media_"
# A dated, ordinary backup set. With-media sets deliberately do not match.
BACKUP_DATED_RE='^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2}$'

# load_env ENV_DIR: loads ENV_DIR/common.env, then secrets.env, then local.env into the
# environment. Later files win. common.env is required; secrets.env is expected (a warning
# if absent); local.env is optional.
#
# Files are parsed, never sourced or evaluated, so a value is only ever text:
#   KEY=value            (an optional leading "export " is accepted)
#   KEY="a value"        quotes removed; everything inside them is kept, including " # "
#   KEY='a value'
#   KEY=value # comment  an unquoted value ends at a space followed by '#'
#   KEY=pa#ss            a '#' with no space before it belongs to the value
# Blank lines, comment lines and lines that are not KEY=... are ignored; CRLF is tolerated.
load_env() {
    local dir="$1" name file line key value
    for name in common secrets local; do
        file="${dir}/${name}.env"
        if [[ ! -f "${file}" ]]; then
            case "${name}" in
                common)
                    echo "ERROR: ${file} not found; cannot tell which node or remote this is." >&2
                    return 1
                    ;;
                secrets) echo "WARNING: ${file} not found; continuing without it." >&2 ;;
            esac
            continue
        fi
        while IFS= read -r line || [[ -n "${line}" ]]; do
            line="${line%$'\r'}"
            line="${line#"${line%%[![:space:]]*}"}" # trim leading whitespace
            [[ -z "${line}" || "${line}" == \#* ]] && continue
            line="${line#export }"
            [[ "${line}" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || continue
            key="${BASH_REMATCH[1]}"
            value="${BASH_REMATCH[2]}"
            if [[ "${value}" =~ ^\"(.*)\"[[:space:]]*(#.*)?$ ]]; then
                value="${BASH_REMATCH[1]}"
            elif [[ "${value}" =~ ^\'(.*)\'[[:space:]]*(#.*)?$ ]]; then
                value="${BASH_REMATCH[1]}"
            else
                value="${value%%[[:space:]]#*}"
                value="${value%"${value##*[![:space:]]}"}" # trim trailing whitespace
            fi
            export "${key}=${value}"
        done < "${file}"
    done
}

# backup_node_name: the key backups are stored under.
backup_node_name() { echo "${NODE_NAME:-$(hostname -s)}"; }

# backup_remote_root: the remote path all backups live under. Crypt remotes already carry the
# bucket in their config; direct remotes need B2_BUCKET.
backup_remote_root() {
    local remote="${RCLONE_REMOTE_NAME:-b2-crypt}"
    if [[ "${remote}" == *"-crypt"* ]]; then
        echo "${remote}:${BACKUP_ROOT_FOLDER}"
    else
        echo "${remote}:${B2_BUCKET:?B2_BUCKET must be set for a non-crypt remote}"
    fi
}

# backup_node_base NODE: remote folder holding all of one node's backup sets.
backup_node_base() { echo "$(backup_remote_root)/$1"; }

# backup_set_name TIMESTAMP [with-media]: folder name of a new set.
backup_set_name() {
    if [[ "${2:-}" == with-media ]]; then echo "${BACKUP_WITH_MEDIA_PREFIX}$1"; else echo "$1"; fi
}

# backup_list_dated NODE_BASE: dated ordinary sets under a node folder, oldest first.
# Fails (non-zero) when the folder cannot be listed; prints nothing when it has no sets.
backup_list_dated() {
    local out
    out="$(rclone lsd "$1" 2> /dev/null)" || return 1
    awk '{print $NF}' <<< "${out}" | grep -E "${BACKUP_DATED_RE}" | sort || true
}

# backup_latest NODE_BASE: the newest dated set that is complete, or nothing. With-media sets
# never count. Complete means it holds backup-status.json (a run that died mid-upload leaves a
# newer set without one, and that must not be restored from or reported as fresh). While no set
# has a record yet (backups made before records existed) the newest dated set is used.
backup_latest() {
    local sets files set newest_recorded=""
    sets="$(backup_list_dated "$1")" || return 1
    [[ -n "${sets}" ]] || return 0
    files="$(rclone lsf -R --files-only --include '/*/backup-status.json' "$1" 2> /dev/null || true)"
    while read -r set; do
        [[ -n "${set}" ]] || continue
        if grep -qxF "${set}/backup-status.json" <<< "${files}"; then newest_recorded="${set}"; fi # ascending, so the last one wins
    done <<< "${sets}"
    if [[ -n "${newest_recorded}" ]]; then echo "${newest_recorded}"; else tail -n 1 <<< "${sets}"; fi
}

# backup_set_epoch NODE_BASE SET: when a set was completed, as epoch seconds. Prefers the UTC
# "finished" time in the set's status record, which does not depend on the timezone the folder
# name was stamped in (each node stamps in its own TZ, so another node's names cannot be read
# reliably). Sets without a record fall back to the folder name, read in this process's TZ.
backup_set_epoch() {
    local finished
    finished="$(rclone cat "$1/$2/backup-status.json" 2> /dev/null | sed -n 's/.*"finished": *"\([^"]*\)".*/\1/p' | head -n 1)"
    if [[ "${finished}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; then
        date -u -d "${finished}" +%s 2> /dev/null || date -j -u -f "%Y-%m-%dT%H:%M:%SZ" "${finished}" +%s
        return
    fi
    backup_stamp_to_epoch "$2"
}

# backup_stamp_to_epoch YYYY-MM-DD_HH-MM-SS (node local time) -> epoch seconds, GNU or BSD date.
backup_stamp_to_epoch() {
    local s="$1"
    date -d "${s:0:10} ${s:11:2}:${s:14:2}:${s:17:2}" +%s 2> /dev/null \
        || date -j -f "%Y-%m-%d_%H-%M-%S" "${s}" +%s
}
