#!/usr/bin/env bash
# Tests for the shared environment loader in scripts/backup_lib.sh: one loader, documented
# order (common, secrets, local; later wins), tolerant of spaces, quotes and '#' in values.

# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# load_and_print DIR VAR...: loads DIR/{common,secrets,local}.env with the shared loader in a
# fresh shell and prints the named variables, one "NAME=value" per line.
load_and_print() {
    local dir="$1"
    shift
    LOADER_RC=0
    LOADER_OUT="$(
        # shellcheck disable=SC2016 # the script body is meant to be expanded by the inner shell, not this one
        STACKS_PATH="${dir}/.." env -i PATH="${PATH}" ENV_DIR="${dir}" bash -c '
            source "$1/backup_lib.sh"
            load_env "${ENV_DIR}" || exit $?
            shift
            for v in "$@"; do printf "%s=%s\n" "$v" "${!v-<unset>}"; done
        ' _ "${SCRIPTS_DIR}" "$@" 2> "${SB}/loader.err"
    )" || LOADER_RC=$?
}

write_env() { # dir name content
    mkdir -p "$1"
    printf '%s\n' "$3" > "$1/$2.env"
}

value() { grep "^$1=" <<< "${LOADER_OUT}" | head -n 1 | cut -d= -f2-; }

test_precedence_is_common_then_secrets_then_local() {
    local d="${SB}/env"
    write_env "${d}" common "A=from-common
B=from-common
C=from-common"
    write_env "${d}" secrets "B=from-secrets
C=from-secrets"
    write_env "${d}" local "C=from-local"
    load_and_print "${d}" A B C
    assert_eq "${LOADER_RC}" 0 "loads"
    assert_eq "$(value A)" from-common "only in common"
    assert_eq "$(value B)" from-secrets "secrets overrides common"
    assert_eq "$(value C)" from-local "local overrides secrets"
}

test_values_with_spaces_quotes_equals_and_hash_survive() {
    local d="${SB}/env"
    write_env "${d}" common "# a comment line

SPACES=hello big world
DQUOTED=\"double quoted value\"
SQUOTED='single quoted value'
HASH_IN_PASSWORD=pa#ss#word
HASH_IN_QUOTES=\"keep # this\"
EQUALS=a=b=c
TRAILING_COMMENT=value # a comment
EMPTY=
QUOTED_APOSTROPHE=\"it's fine\"
export EXPORTED=yes"
    write_env "${d}" secrets "X=1"
    load_and_print "${d}" SPACES DQUOTED SQUOTED HASH_IN_PASSWORD HASH_IN_QUOTES EQUALS TRAILING_COMMENT EMPTY QUOTED_APOSTROPHE EXPORTED
    assert_eq "${LOADER_RC}" 0 "loads"
    assert_eq "$(value SPACES)" "hello big world" "spaces"
    assert_eq "$(value DQUOTED)" "double quoted value" "double quotes removed"
    assert_eq "$(value SQUOTED)" "single quoted value" "single quotes removed"
    assert_eq "$(value HASH_IN_PASSWORD)" "pa#ss#word" "a # with no space before it is part of the value"
    assert_eq "$(value HASH_IN_QUOTES)" "keep # this" "a # inside quotes is part of the value"
    assert_eq "$(value EQUALS)" "a=b=c" "only the first = splits"
    assert_eq "$(value TRAILING_COMMENT)" "value" "a trailing ' # comment' is dropped"
    assert_eq "$(value EMPTY)" "" "empty value is set but empty"
    assert_eq "$(value QUOTED_APOSTROPHE)" "it's fine" "apostrophe inside double quotes"
    assert_eq "$(value EXPORTED)" "yes" "an 'export ' prefix is accepted"
}

test_a_value_is_never_executed_or_expanded() {
    local d="${SB}/env"
    write_env "${d}" common "DANGEROUS=\$(touch ${SB}/pwned) \`touch ${SB}/pwned2\` \$HOME"
    write_env "${d}" secrets "X=1"
    load_and_print "${d}" DANGEROUS
    assert_no_path "${SB}/pwned" "command substitution in a value is not run"
    assert_no_path "${SB}/pwned2" "backticks in a value are not run"
    assert_eq "$(value DANGEROUS)" "\$(touch ${SB}/pwned) \`touch ${SB}/pwned2\` \$HOME" "the text is kept literally"
}

test_local_env_is_optional_but_common_env_is_required() {
    local d="${SB}/env"
    write_env "${d}" common "A=1"
    write_env "${d}" secrets "B=2"
    load_and_print "${d}" A B
    assert_eq "${LOADER_RC}" 0 "no local.env is fine"
    assert_eq "$(value B)" 2 "secrets still loaded"

    rm "${d}/common.env"
    load_and_print "${d}" A
    [[ ${LOADER_RC} -ne 0 ]] || fail "a missing common.env must be an error, not a silent skip"
    grep -q "common.env" "${SB}/loader.err" || fail "the error names the missing file"
}

test_windows_line_endings_do_not_end_up_in_values() {
    local d="${SB}/env"
    mkdir -p "${d}"
    printf 'A=crlf-value\r\nB=\"quoted\"\r\n' > "${d}/common.env"
    echo "X=1" > "${d}/secrets.env"
    load_and_print "${d}" A B
    assert_eq "$(value A)" "crlf-value" "no carriage return in the value"
    assert_eq "$(value B)" "quoted" "no carriage return after quotes"
}

run_tests
