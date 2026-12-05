#!/usr/bin/env bash
# shellcheck disable=SC2034 # BACKUP_RC and RESTORE_RC are set here and read by the test files that source this library
# Shared helpers for the shell test harness (sourced by tests/test_*.sh).
#
# The seam: run the real backup and restore scripts end to end against a
# throwaway local-directory rclone remote, with temporary stand-ins for the
# stacks, appdata, database dump and environment locations. No network, no
# Backblaze account and no Docker are needed.
#
# Tests assert on external behaviour only: which folders exist on the remote,
# which files a restore leaves on disk, and exit codes. Not on log wording.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPTS_DIR="${REPO_ROOT}/scripts"
REMOTE_NAME="localtest-crypt" # ends in -crypt so the scripts take their production path
REMOTE_ROOT_DIR="rpi-homelab-backup"

# --- Assertions (each one aborts the calling test, which runs in a subshell) ---

fail() {
    echo "    FAIL: $*" >&2
    exit 1
}

assert_eq() { # actual expected message
    [[ "$1" == "$2" ]] || fail "$3 (expected '$2', got '$1')"
}

assert_file() { # path message
    [[ -f "$1" ]] || fail "${2:-expected file}: $1"
}

assert_no_path() { # path message
    [[ ! -e "$1" ]] || fail "${2:-expected path to be absent}: $1"
}

assert_same_tree() { # dir_a dir_b message [diff args...]
    local a="$1" b="$2" msg="$3"
    shift 3
    diff -r "$@" "$a" "$b" > /dev/null || fail "${msg}: ${a} and ${b} differ"
}

# --- Sandbox ---

# Creates $SB with an rclone config whose crypt-named remote is a plain local
# directory, a stub `docker` so no test can touch a real engine, and a stand-in
# for the database dump script.
new_sandbox() {
    SB="$(mktemp -d "${TMPDIR:-/tmp}/homelab-test.XXXXXX")"
    trap 'rm -rf "${SB}"' EXIT
    mkdir -p "${SB}/remote/${REMOTE_ROOT_DIR}" "${SB}/bin"
    printf '[%s]\ntype = alias\nremote = %s/remote\n' "${REMOTE_NAME}" "${SB}" > "${SB}/rclone.conf"
    # Stand-in for the Linode object storage mirror: remote "s3" is a plain directory.
    mkdir -p "${SB}/mirror"
    printf '[s3]\ntype = alias\nremote = %s/mirror\n' "${SB}" >> "${SB}/rclone.conf"
    printf '#!/bin/sh\nexit 0\n' > "${SB}/bin/docker"
    cat > "${SB}/bin/db_dump_stub.sh" <<'EOF'
#!/bin/bash
mkdir -p "${DB_DUMP_PATH}"
echo "-- fake dump from ${NODE_NAME}" | gzip -n > "${DB_DUMP_PATH}/postgres-dump-20260101-000000.sql.gz"
EOF
    chmod +x "${SB}/bin/docker" "${SB}/bin/db_dump_stub.sh"
    REMOTE_DIR="${SB}/remote/${REMOTE_ROOT_DIR}"
}

# install_docker_recorder: replaces the stub `docker` with one that logs every call's
# arguments to $SB/docker.log and, for psql calls, saves stdin to $SB/psql.sql and the
# BOOTSTRAP_PW environment variable to $SB/psql.pw.
install_docker_recorder() {
    cat > "${SB}/bin/docker" <<'EOF2'
#!/bin/bash
echo "$*" >> "${SB_LOG_DIR}/docker.log"
case "$*" in
    *psql*)
        cat >> "${SB_LOG_DIR}/psql.sql"
        printf '%s' "${BOOTSTRAP_PW:-}" > "${SB_LOG_DIR}/psql.pw"
        ;;
esac
exit 0
EOF2
    chmod +x "${SB}/bin/docker"
}

# make_node NAME: stacks, appdata, db dump dir and env files for a fake node.
make_node() {
    local name="$1" root="${SB}/nodes/$1"
    mkdir -p "${root}/stacks/base" "${root}/stacks/apps" "${root}/stacks/env" "${root}/appdata" "${root}/db_dumps"
    cat > "${root}/stacks/env/common.env" <<EOF
# fake node environment
NODE_NAME=${name}
STACKS_PATH=${root}/stacks
APPDATA_PATH=${root}/appdata
DB_DUMP_PATH=${root}/db_dumps
MEDIA_PATH=${root}/media
POSTGRES_USER=postgres
RCLONE_REMOTE_NAME=${REMOTE_NAME}
EOF
    echo "FAKE_SECRET=not-a-real-secret" > "${root}/stacks/env/secrets.env"
    echo "services: {}" > "${root}/stacks/base/compose.yml"
    echo "services: {}" > "${root}/stacks/apps/compose.yml"
    echo "${root}"
}

# fill_node ROOT: some appdata, including a cache directory the backup excludes.
fill_node() {
    local root="$1"
    mkdir -p "${root}/appdata/paperless/data" "${root}/appdata/mealie" "${root}/appdata/mealie/cache"
    echo "document one" > "${root}/appdata/paperless/data/doc1.txt"
    echo "recipe" > "${root}/appdata/mealie/recipes.json"
    echo "should not be backed up" > "${root}/appdata/mealie/cache/tmp.bin"
}

# Environment shared by both scripts: everything they would otherwise take from
# /opt, /var/log or the homelab user's home.
_script_env() { # node_root
    local root="$1"
    echo "STACKS_PATH=${root}/stacks"
    echo "RCLONE_CONFIG=${SB}/rclone.conf"
    echo "EXCLUDE_FILE=${root}/rclone-excludes.txt"
    echo "LOG_FILE=${root}/backup.log"
    echo "DB_DUMP_SCRIPT=${SB}/bin/db_dump_stub.sh"
    echo "RESTORE_TEST_PATH=${root}/restore-test"
    echo "STATUS_FILE=${root}/last-backup.json"
    echo "RESTORE_REFERENCE_PATH=${root}/restored-reference"
    echo "RESTORE_MARKER_FILE=${root}/restored-from.txt"
    echo "DRILL_TMPDIR=${root}/scratch"
    # Per-test overrides, e.g. SCRIPT_ENV_EXTRA="DB_DUMP_SCRIPT=/path/to/failing.sh"
    # shellcheck disable=SC2086 # SCRIPT_ENV_EXTRA is a space separated list of KEY=VALUE words
    printf '%s\n' ${SCRIPT_ENV_EXTRA:-}
    echo "PATH=${SB}/bin:${PATH}"
}

# _in_script_env NODE_ROOT cmd...: runs cmd with the sandbox environment from _script_env.
_in_script_env() {
    local root="$1" line
    shift
    local -a vars=()
    while IFS= read -r line; do
        [[ -z "${line}" ]] || vars+=("${line}")
    done < <(_script_env "${root}")
    env "${vars[@]}" "$@"
}

# run_backup NODE_ROOT [args...]: sets BACKUP_RC (read by the test files that source this library).
run_backup() {
    local root="$1"
    shift
    BACKUP_RC=0
    _in_script_env "${root}" bash "${SCRIPTS_DIR}/backup_now.sh" "$@" > "${root}/backup.out" 2>&1 || BACKUP_RC=$?
}

# run_restore NODE_ROOT [args...]: answers the confirmation prompt with "yes". Sets RESTORE_RC.
run_restore() {
    local root="$1"
    shift
    RESTORE_RC=0
    echo yes | _in_script_env "${root}" bash "${SCRIPTS_DIR}/restore_latest.sh" "$@" > "${root}/restore.out" 2>&1 || RESTORE_RC=$?
}

# json_field FILE KEY: the value of a top-level key in a JSON file, as text (null for JSON null).
json_field() {
    python3 -I -c 'import json,sys; v=json.load(open(sys.argv[1]))[sys.argv[2]]; print("null" if v is None else v)' "$1" "$2"
}

# remote_backup_dir NODE_NAME: path of the single dated backup folder on the remote.
remote_backup_dir() {
    echo "${REMOTE_DIR}/$1/$(backup_folders "$1" | tail -n 1)"
}

# tree_hash DIR: one hash of every file's path and content under DIR (to prove nothing changed).
tree_hash() {
    (cd "$1" && find . -type f | sort | while read -r f; do printf '%s ' "$f"; cksum < "$f"; done | cksum)
}

# backup_folders NODE_NAME: dated folders (not with-media) on the remote, one per line.
backup_folders() {
    local d name
    for d in "${REMOTE_DIR}/$1"/*/; do
        [[ -d "${d}" ]] || continue
        name="$(basename "${d}")"
        [[ "${name}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2}$ ]] && echo "${name}"
    done
    return 0
}

# hours_ago_stamp N: a backup-folder timestamp (YYYY-MM-DD_HH-MM-SS, local time) N hours ago.
hours_ago_stamp() {
    date -v-"$1"H +%Y-%m-%d_%H-%M-%S 2> /dev/null || date -d "$1 hours ago" +%Y-%m-%d_%H-%M-%S
}

# days_ago_stamp N HH: a backup-folder timestamp on the calendar date N days ago at HH:00:00.
days_ago_stamp() {
    local d
    d="$(date -v-"$1"d +%Y-%m-%d 2> /dev/null || date -d "$1 days ago" +%Y-%m-%d)"
    echo "${d}_$2-00-00"
}

# utc_hours_ago N: an ISO-8601 UTC time N hours ago, as written in a status record.
utc_hours_ago() {
    date -u -v-"$1"H +%Y-%m-%dT%H:%M:%SZ 2> /dev/null || date -u -d "$1 hours ago" +%Y-%m-%dT%H:%M:%SZ
}

# add_remote_backup NODE_NAME STAMP [BYTES] [verified|legacy] [FINISHED_UTC]: a backup set folder
# on the remote holding BYTES bytes of data (default 100). "verified" also stores the status
# record that a completed run uploads (with FINISHED_UTC if given); "legacy" (default) is a set
# with no record.
add_remote_backup() {
    local dir="${REMOTE_DIR}/$1/$2" bytes="${3:-100}" finished="${5:-x}"
    mkdir -p "${dir}/appdata"
    head -c "${bytes}" /dev/zero | tr '\0' 'x' > "${dir}/appdata/data.bin"
    if [[ "${4:-legacy}" == verified ]]; then
        printf '{"node":"%s","result":"success","started":"x","finished":"%s","backup":"%s","size_bytes":%s,"object_count":1,"error":null}\n' \
            "$1" "${finished}" "$2" "${bytes}" > "${dir}/backup-status.json"
    fi
}

# protect_remote_backup NODE_NAME STAMP: marks a backup set as protected from pruning.
protect_remote_backup() {
    echo "pinned" > "${REMOTE_DIR}/$1/$2/.protected"
}

# --- Runner ---

# run_tests: runs every function named test_* in the calling file, each in its own
# subshell with a fresh sandbox. Exits non-zero if any fail.
run_tests() {
    local failed=0 passed=0 t
    for t in $(declare -F | awk '{print $3}' | grep '^test_'); do
        if (
            new_sandbox
            "$t"
        ); then
            echo "  ok    ${t}"
            passed=$((passed + 1))
        else
            echo "  FAIL  ${t}"
            failed=$((failed + 1))
        fi
    done
    echo "  ${passed} passed, ${failed} failed"
    [[ ${failed} -eq 0 ]]
}
