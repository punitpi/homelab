#!/usr/bin/env python3
"""Source of truth and checker for the proposed Claude Code ssh permission rules (issue #12).

The rules govern what the AI assistant may run over ssh without asking. This script does not
touch any settings file. It does two things:

  generate            print the proposed settings JSON (docs/agents/ssh-permissions.proposed.json)
  check [-r FILE] CMD...        classify commands against a rules file (default: the proposal)
  check [-r FILE] -c CORPUS     same for a corpus: lines "ALLOW<TAB>cmd" or "PROMPT<TAB>cmd";
                                exit 1 if any command is classified differently

"ALLOW" means: runs without a permission prompt. "PROMPT" means: the user is asked.

The classifier is a MODEL of the documented Claude Code matching rules (see
docs/agents/ssh-permissions.md, "How matching works"), not the real engine. Where the
documentation was silent, the model follows what was observed on Claude Code 2.1.329 and errs
toward PROMPT. A model passing is evidence about the rule set, not proof; the doc lists what was
checked against the real engine.
"""
import argparse
import json
import re
import sys
from pathlib import Path

HOSTS = ["merry", "ub-friend-blue"]
# The one canonical form the allow rules recognise. Anything else falls through to a prompt.
PREFIX = "ssh -o BatchMode=yes homelab@{host}"

# Remote commands allowed without a prompt. The command text sits inside double quotes, so a
# rule ending in " *" needs the closing quote after the star. Modes:
#   exact  only the command as written          "docker version"
#   args   the command plus arguments           "docker logs *"
#   both   both of the above
# There are NO wildcards in the allow rules: every rule is exact text. A wildcard lets any
# shell metacharacter through (tested), and a guard denylist cannot list them all.
NODE_DIRS = ["rpi-home", "rpi-friend"]  # inventory node names: backups live in <remote>/<node>/
BACKUP_ROOT = "b2-crypt:rpi-homelab-backup/"
TAIL_COUNTS = [20, 50, 100, 200, 500]
JOURNAL_UNITS = ["docker", "ssh", "tailscaled", "cron"]
JOURNAL_COUNTS = [50, 100, 200]
# container_name values in stacks/base and stacks/apps
CONTAINERS = ["audiobookshelf", "code-server", "homarr", "mealie", "n8n", "open-webui", "paperless-ngx",
              "postgres-base", "redis-base", "searxng", "sterling-pdf", "traefik", "wallos"]
LOG_COUNTS = [50, 100, 200]

REMOTE_ALLOW = [
    ("docker ps", "exact"),
    ("docker ps -a", "exact"),
    ("docker ps --format 'table {{.Names}}\\t{{.Status}}'", "exact"),
    ("docker ps -a --format 'table {{.Names}}\\t{{.Status}}'", "exact"),
    ("docker images", "exact"),
    ("docker stats --no-stream", "exact"),
    ("docker system df", "exact"),
    ("docker volume ls", "exact"),
    ("docker network ls", "exact"),
    ("docker version", "exact"),
    ("rclone listremotes", "exact"),
    ("df", "exact"),
    ("df -h", "exact"),
    ("free", "exact"),
    ("free -h", "exact"),
    ("free -m", "exact"),
    ("uname -a", "exact"),
    ("uptime", "exact"),
    ("hostname", "exact"),
    ("date", "exact"),
    ("systemctl --failed", "exact"),
    ("systemctl list-timers", "exact"),
    ("cat /var/log/backup.log", "exact"),
]
for _unit in JOURNAL_UNITS:
    for _verb in ("status", "is-active", "is-enabled"):
        REMOTE_ALLOW.append((f"systemctl {_verb} {_unit}", "exact"))
# rclone listings: exact remote paths only (no flags, no other remote, no on-the-fly backend).
for _cmd in ("lsd", "size"):
    REMOTE_ALLOW.append((f"rclone {_cmd} {BACKUP_ROOT}", "exact"))
for _node in NODE_DIRS:
    for _cmd in ("lsd", "lsf", "size"):
        REMOTE_ALLOW.append((f"rclone {_cmd} {BACKUP_ROOT}{_node}/", "exact"))
# docker logs: a fixed count and one known container, no wildcard.
for _c in CONTAINERS:
    for _n in LOG_COUNTS:
        REMOTE_ALLOW.append((f"docker logs --tail {_n} {_c}", "exact"))
# journalctl: a fixed unit, count and shape, so no flag can be added. journalctl has many flags
# that read other files or machines (--file, --root, --image, --directory, --cursor-file,
# -M/--machine), so a flag denylist cannot be complete.
for _unit in JOURNAL_UNITS:
    for _n in JOURNAL_COUNTS:
        REMOTE_ALLOW.append((f"journalctl -u {_unit} -n {_n} --no-pager", "exact"))
# tail: a fixed count and one fixed file, so nothing can be inserted before the path.
for _log in ("backup.log", "auth.log"):
    for _n in TAIL_COUNTS:
        REMOTE_ALLOW.append((f"tail -n {_n} /var/log/{_log}", "exact"))

# Deliberately NOT allowed (they prompt): piping a local script into 'bash -s', and running
# /opt/backups/*.sh. The script text is not pinned by the rule and /opt/backups is owned by the
# homelab user, so either could be changed first. See docs/agents/ssh-permissions.md.

# Guards: ask rules, which win over allow rules. Each is a pattern for any ssh command.
# Why each exists is in docs/agents/ssh-permissions.md.
ASK_GUARDS = [
    # Shell metacharacters. A "*" in an allow rule matches them even inside the quotes (verified),
    # so any ssh command containing one prompts.
    "ssh *;*",
    "ssh *&*",
    "ssh *|*",
    "ssh *>*",
    "ssh *$*",
    "ssh *`*",
    # Privilege escalation, defence in depth (no allow rule starts with these).
    "ssh *sudo*",
    "ssh *doas*",
    # docker inspect prints container environment (DB passwords): never auto-allowed.
    "ssh *docker inspect*",
    # Secret-bearing and sensitive paths, and traversal out of /var/log.
    "ssh *.env*",
    "ssh *secret*",
    "ssh *rclone.conf*",
    "ssh *.ssh*",
    "ssh */etc/*",
    "ssh */proc/*",
    "ssh *..*",
    # Commands that never return, which would hang the session.
    "ssh * -f *",
    "ssh *--follow*",
    # Write- or state-changing flags on otherwise read-only commands, and pointing a command at
    # another host or another journal.
    "ssh *--log-file*",
]


def generate():
    allow = []
    for host in HOSTS:
        pre = PREFIX.format(host=host)
        for text, mode in REMOTE_ALLOW:
            if mode in ("exact", "both"):
                allow.append(f'{pre} "{text}"')
            if mode in ("args", "both"):
                allow.append(f'{pre} "{text} *"')
    return {
        "permissions": {
            "allow": [f"Bash({r})" for r in allow],
            "deny": [],
            "ask": [f"Bash({r})" for r in ASK_GUARDS],
        },
        "outputStyle": "default",
    }


# --- model of the matcher ----------------------------------------------------------------------

# Local commands the documentation lists as built-in read-only (only the ones likely to follow ssh).
LOCAL_READONLY = {"echo", "cat", "head", "tail", "grep", "wc", "ls", "sort", "uniq", "cut", "tr",
                  "pwd", "diff", "which", "stat", "du"}
WRAPPERS = re.compile(r"^(?:timeout \S+ |time |nice |nohup |stdbuf |command )")


def glob_match(pattern, text):
    rx = ".*".join(re.escape(p) for p in pattern.split("*"))
    if re.fullmatch(rx, text, re.S):
        return True
    # "cmd *" with a single, trailing star also matches the bare command (documented).
    return pattern.endswith(" *") and pattern.count("*") == 1 and text == pattern[:-2]


def split_compound(cmd):
    """Split on && || ; | |& & newline outside quotes. Returns (parts, flags)."""
    parts, cur = [], []
    quote = None
    flags = set()
    i = 0
    while i < len(cmd):
        c = cmd[i]
        if quote:
            cur.append(c)
            if c == quote:
                quote = None
            elif c == "\\" and quote == '"' and i + 1 < len(cmd):
                i += 1
                cur.append(cmd[i])
            elif c in ";\n":
                flags.add("separator-in-quotes")  # observed: prompts (Claude Code 2.1.329)
        elif c in "'\"":
            quote = c
            cur.append(c)
        elif c == "\\" and i + 1 < len(cmd):
            cur.append(c + cmd[i + 1])
            i += 1
        elif c in ";\n" or c == "|" or (c == "&" and not (cur and cur[-1] in "<>")):
            nxt = cmd[i + 1:i + 2]
            if (c == "|" and nxt in ("|", "&")) or (c == "&" and nxt == "&"):
                i += 1
            parts.append("".join(cur).strip())
            cur = []
        else:
            cur.append(c)
        i += 1
    if quote:
        flags.add("unterminated-quote")
    parts.append("".join(cur).strip())
    if any(p == "" for p in parts):
        flags.add("empty-subcommand")  # e.g. "cmd &&": documented as unparseable
    return [p for p in parts if p], flags


def unquoted_file_redirect(sub):
    """True if the subcommand redirects to a file outside quotes (the real engine checks the
    target against Edit rules; the model just prompts)."""
    quote = None
    for i, c in enumerate(sub):
        if quote:
            if c == quote:
                quote = None
        elif c in "'\"":
            quote = c
        elif c == ">":
            rest = sub[i + 1:].lstrip(">")
            if not (rest.startswith("&") or rest.lstrip().startswith("/dev/null")):
                return True
    return False


# Redirects the engine does not check: fd duplication and /dev/null. Observed (2.1.329): a trailing
# 2>&1 does not stop an allow rule from matching or fire the ">" guard.
HARMLESS_REDIRECT = re.compile(r"\s+\d*(?:>&\d+|>\s*/dev/null)\s*$")


def classify(cmd, allow, ask):
    """Return ("ALLOW"|"PROMPT", reason)."""
    parts, flags = split_compound(cmd)
    if flags & {"unterminated-quote", "empty-subcommand", "separator-in-quotes"}:
        # ask rules still get a say first, but the outcome is a prompt either way
        return "PROMPT", "unparseable or separator inside quotes: " + ",".join(sorted(flags))
    # Ask rules are matched per subcommand, after the split (observed: a "*&*" guard did not
    # fire on a local "&&" outside the quotes, so each side was judged on its own).
    parts = [HARMLESS_REDIRECT.sub("", p) for p in parts]
    for text in parts:
        for rule in ask:
            if glob_match(rule, WRAPPERS.sub("", text)):
                return "PROMPT", f"ask rule Bash({rule})"
    for sub in parts:
        stripped = WRAPPERS.sub("", sub)
        if unquoted_file_redirect(stripped):
            return "PROMPT", f"local file redirect in: {sub}"
        if re.match(r"^\w+=", stripped):
            return "PROMPT", f"leading variable assignment in: {sub}"
        if any(glob_match(r, stripped) for r in allow):
            continue
        if stripped.split(" ", 1)[0] in LOCAL_READONLY:
            continue
        return "PROMPT", f"no allow rule matches: {sub}"
    return "ALLOW", "every subcommand matched an allow rule or is read-only"


def load_rules(path):
    data = json.loads(Path(path).read_text())["permissions"]

    def bodies(key):
        return [r[len("Bash("):-1] for r in data.get(key, []) if r.startswith("Bash(") and r.endswith(")")]

    return bodies("allow"), bodies("ask")


def main():
    default_rules = Path(__file__).resolve().parent.parent / "docs/agents/ssh-permissions.proposed.json"
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="mode", required=True)
    sub.add_parser("generate")
    ck = sub.add_parser("check")
    ck.add_argument("-r", "--rules", default=str(default_rules))
    ck.add_argument("-c", "--corpus")
    ck.add_argument("commands", nargs="*")
    args = ap.parse_args()

    if args.mode == "generate":
        json.dump(generate(), sys.stdout, indent=2)
        print()
        return 0

    allow, ask = load_rules(args.rules)
    status = 0
    if args.corpus:
        for n, line in enumerate(Path(args.corpus).read_text().splitlines(), 1):
            if not line.strip() or line.startswith("#"):
                continue
            want, _, cmd = line.partition("\t")
            cmd = cmd.replace("<NL>", "\n")  # a corpus line cannot hold a real newline
            got, why = classify(cmd, allow, ask)
            if got != want:
                status = 1
                print(f"MISMATCH line {n}: expected {want}, got {got} ({why})\n    {cmd}")
    for cmd in args.commands:
        got, why = classify(cmd, allow, ask)
        print(f"{got:6} {cmd}\n       {why}")
    return status


if __name__ == "__main__":
    sys.exit(main())
