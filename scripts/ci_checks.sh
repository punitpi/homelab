#!/usr/bin/env bash
# The repo's guardrail: the same checks run in three places, so what passes locally passes in CI.
#   - the git pre-commit hook   (enable with: make install-hooks)
#   - make check
#   - GitHub Actions            (.github/workflows/checks.yml)
#
# Checks (names for --only):
#   lint-shell   (name: shellcheck) every shell script in scripts/, tests/ and .githooks/
#   ansible      playbook syntax check and ansible-lint over ansible/
#   validate     scripts/validate_setup.sh in CI mode: files, every compose variable declared
#                (against env/secrets.example.env, no secrets needed), each stack renders, syntax
#   tests        the shell test harness (make test)
#
# A missing tool is reported as SKIP locally, and fails the run when CI is set (GitHub sets it),
# so CI can never silently check less than you think.
# Usage: scripts/ci_checks.sh [--only shellcheck|ansible|validate|tests]
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1

ONLY=""
if [[ "${1:-}" == "--only" ]]; then ONLY="${2:-}"; fi

declare -a RESULTS=()
FAILED=0

record() { # name status
    RESULTS+=("$1|$2")
    [[ "$2" == PASS || "$2" == SKIP* ]] || FAILED=1
}

# need NAME TOOL...: true if every tool exists; otherwise records SKIP locally, FAIL in CI.
need() {
    local name="$1" tool
    shift
    for tool in "$@"; do
        if ! command -v "${tool}" > /dev/null 2>&1; then
            echo "  ${tool} is not installed (see ci/requirements.txt)"
            if [[ -n "${CI:-}" ]]; then record "${name}" "FAIL (missing ${tool})"; else record "${name}" "SKIP (missing ${tool})"; fi
            return 1
        fi
    done
}

run_check() { # name function
    [[ -z "${ONLY}" || "${ONLY}" == "$1" ]] || return 0
    echo "== $1"
    local before=${#RESULTS[@]}
    "$2" || { record "$1" FAIL; return 0; }
    # A check that already recorded a SKIP or FAIL (missing tool) must not also record PASS.
    [[ ${#RESULTS[@]} -gt ${before} ]] || record "$1" PASS
}

check_shellcheck() {
    need shellcheck shellcheck || return 0
    local files=(scripts/*.sh tests/*.sh .githooks/pre-commit)
    shellcheck -x "${files[@]}"
}

check_ansible() {
    need ansible ansible-playbook ansible-lint || return 0
    ansible-playbook -i inventory/hosts.ini ansible/site.yml --syntax-check > /dev/null || return 1
    ansible-lint --nocolor ansible
}

check_validate() {
    need validate docker || return 0
    # validate_setup.sh reads secrets.env locally; in CI mode it checks against the example template.
    VALIDATION_MODE=ci ./scripts/validate_setup.sh
}

check_tests() {
    need tests rclone || return 0
    bash tests/run.sh
}

run_check shellcheck check_shellcheck
run_check ansible check_ansible
run_check validate check_validate
run_check tests check_tests

echo
echo "== Summary"
for r in "${RESULTS[@]}"; do printf '  %-12s %s\n' "${r%%|*}" "${r##*|}"; done
if [[ ${FAILED} -ne 0 ]]; then
    echo "Checks failed."
    exit 1
fi
echo "Checks passed (SKIP means a tool is missing locally; CI installs it and runs that check)."
