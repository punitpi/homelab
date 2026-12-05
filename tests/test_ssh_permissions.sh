#!/usr/bin/env bash
# Tests for the proposed Claude Code ssh permission rules (issue #12, docs/agents/ssh-permissions.md).
# Nothing here reads or changes a real settings file: the checker classifies sample commands
# against docs/agents/ssh-permissions.proposed.json using a model of the documented matching rules.

# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CHECKER="${SCRIPTS_DIR}/ssh_permissions.py"
PROPOSED="${REPO_ROOT}/docs/agents/ssh-permissions.proposed.json"
CORPUS="${REPO_ROOT}/tests/ssh_permissions_corpus.tsv"

test_sample_commands_are_allowed_or_prompted_as_expected() {
    command -v python3 > /dev/null || fail "python3 is required"
    python3 "${CHECKER}" check -c "${CORPUS}" || fail "a sample command is classified differently than the corpus says"
}

test_the_proposed_file_is_what_the_generator_produces() {
    local generated="${SB}/generated.json"
    python3 "${CHECKER}" generate > "${generated}"
    diff -u "${PROPOSED}" "${generated}" > /dev/null || fail "regenerate: python3 scripts/ssh_permissions.py generate > docs/agents/ssh-permissions.proposed.json"
}

test_no_allow_rule_is_broader_than_the_canonical_ssh_form() {
    python3 - "${PROPOSED}" << 'EOF' || fail "an allow rule is not anchored to the canonical ssh prefix and a known host"
import json, sys
perm = json.load(open(sys.argv[1]))["permissions"]
hosts = ("merry", "ub-friend-blue")
ok = tuple(f"Bash(ssh -o BatchMode=yes homelab@{h} " for h in hosts)
bad = [r for r in perm["allow"] if not r.startswith(ok)]
assert perm["allow"], "no allow rules"
assert not bad, bad
# a star right after the host would let options or other commands in before the remote command
assert not [r for r in perm["allow"] if "homelab@*" in r or "@merry *" in r or "@ub-friend-blue *" in r]
assert all(r.startswith("Bash(ssh ") for r in perm["ask"]), "guards must be ssh-only"
EOF
}

test_the_only_wildcards_in_allow_rules_are_trailing_stars_on_read_only_subcommands() {
    python3 - "${PROPOSED}" << 'EOF' || fail "an allow rule has a wildcard outside the reviewed list"
import json, re, sys
perm = json.load(open(sys.argv[1]))["permissions"]
reviewed = {  # remote command prefixes that may end in " *" (args after the subcommand)
    "docker ps", "docker images", "docker logs", "docker stats --no-stream", "df", "free", "uname",
    "systemctl status", "systemctl is-active", "systemctl is-enabled", "systemctl list-timers",
    "journalctl -u", "journalctl -n", "journalctl --since", "journalctl --no-pager",
}
for rule in perm["allow"]:
    remote = re.match(r'Bash\(ssh -o BatchMode=yes homelab@[\w-]+ (.*)\)$', rule).group(1)
    if "*" not in remote:
        continue
    m = re.fullmatch(r'"(.*) \*"', remote)
    assert m and m.group(1) in reviewed and "*" not in m.group(1), rule
# no rule may involve rclone with a wildcard, docker inspect, curl, a script path or bash -s
for rule in perm["allow"]:
    assert not ("rclone" in rule and "*" in rule), rule
    assert not any(w in rule for w in ("inspect", "curl", "bash -s", "/opt/backups", "<")), rule
EOF
}

test_unrelated_settings_keys_are_kept() {
    grep -q '"outputStyle": "default"' "${PROPOSED}" || fail "outputStyle must stay as in the live file"
}

run_tests
