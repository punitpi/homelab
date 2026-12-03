#!/usr/bin/env bash
# Runs every tests/test_*.sh. Needs only bash and rclone: no network, B2 account or Docker.
set -u
cd "$(dirname "${BASH_SOURCE[0]}")" || exit 1

command -v rclone > /dev/null || {
    echo "rclone is required to run the tests" >&2
    exit 2
}

status=0
for t in test_*.sh; do
    echo "== ${t}"
    bash "${t}" || status=1
done
[[ ${status} -eq 0 ]] && echo "ALL TESTS PASSED" || echo "TESTS FAILED"
exit "${status}"
