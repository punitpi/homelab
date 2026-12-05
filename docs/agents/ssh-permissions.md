# ssh permissions for the AI assistant

Status: **proposal, not applied.** Issue #12. These rules decide which `ssh` commands Claude Code
runs without asking you. They are not enforced by anything in this repo: you adopt them by editing
your own settings file. Nothing here has touched `.claude/settings.local.json`.

## Why

The live file `.claude/settings.local.json` (untracked: `.gitignore` line 137) contains one
rule, `Bash(ssh:*)`. That allows every ssh command without a prompt, including
`ssh homelab@merry "docker compose down"`, `... "rm -rf ..."`, `... "rclone purge ..."` and
`... "sudo reboot"`. The proposal keeps read-only diagnostics prompt-free and makes everything else
ask.

## Adopting it

1. Review `docs/agents/ssh-permissions.proposed.json`. It is the full replacement for the live file:
   `outputStyle` and the empty `deny` list are unchanged, the `Bash(ssh:*)` allow rule is replaced
   by narrow allow rules, and the `ask` list is filled.
2. Copy its contents over `.claude/settings.local.json` (or merge the `permissions` block).
3. Check the result in `/permissions` (it lists every rule and its source file).
4. Try it: `python3 scripts/ssh_permissions.py check 'ssh -o BatchMode=yes homelab@merry "docker ps"'`.

The file is generated. Edit the tables in `scripts/ssh_permissions.py`, then run
`python3 scripts/ssh_permissions.py generate > docs/agents/ssh-permissions.proposed.json`.
`make test` fails if the two drift apart.

Other settings can undo this: a rule in your user settings (`~/.claude/settings.json`) or a
hook/plugin that approves commands is evaluated alongside. Permission modes also matter: the rules
are for the default mode, and `bypassPermissions` skips them.

## The rule set

**Canonical form.** Allow rules recognise one spelling only:

```
ssh -o BatchMode=yes homelab@<merry|ub-friend-blue> "<remote command>"
```

Anything else (single quotes, no quotes, no `BatchMode`, another host, `ssh` with other options)
simply does not match an allow rule and prompts. That costs a prompt, never safety. Assistants
should write the canonical form; add a line to `CLAUDE.md` if you want that stated for every session.

**Allow rules** (each exists for both nodes). "args" means the command may take arguments.

| Remote command | Why it is safe enough |
| --- | --- |
| `docker ps`, `images`, `logs *`, `inspect *`, `stats --no-stream`, `system df`, `volume ls`, `network ls`, `version` | Listing and reading. `docker inspect` prints container environment variables, see known holes. |
| `rclone lsd *`, `lsf *`, `ls *`, `size *`, `about *`, `listremotes` | Listing only. The writers (`purge`, `delete`, `copy`, `sync`, `move`, `mount`, `config`) have no allow rule. |
| `df`, `free`, `uptime`, `hostname`, `uname`, `date` | Plain status. |
| `systemctl status *`, `is-active *`, `is-enabled *`, `list-timers`, `--failed` | Read-only subcommands. `restart`, `stop`, `start`, `enable`, `disable` are not listed. |
| `journalctl -u *`, `-n *`, `--since *`, `--no-pager *` | Reading logs. The write flags are guarded, below. |
| `tail -n * /var/log/backup.log`, `/var/log/auth.log`; `cat /var/log/backup.log` | Named log files only, not "any file". |
| `curl -s/-sS/-fsS http://localhost:*` and `http://127.0.0.1:*` | Health checks of the apps from the node itself. Weakest rule, see known holes. |
| `/opt/backups/backup_preflight.sh *` | The repo's read-only backup check (`make backup-preflight`). |
| `'bash -s' < scripts/check_fan.sh`, `scripts/check_urls.sh` | The repo's two read-only check scripts, exact text. Any other script after `<` prompts. |

**Ask rules (guards).** An `ask` rule beats an `allow` rule, so these turn an otherwise allowed
command into a prompt. Each applies to every ssh command, not just allowed ones.

| Guard | Why |
| --- | --- |
| `*;*` `*&*` `*\|*` `*>*` `*$*` and backtick | Shell operators inside the quotes. See "How matching works": a `*` in an allow rule matches them. Covers chaining, pipes to `tee`, redirects, `$(...)`, `${...}`. |
| `*sudo*` `*doas*` | Privileged prefix. Defence in depth: no allow rule starts with these. |
| `*.env*` `*secret*` `*rclone.conf*` `*.ssh*` `*/etc/*` `*/proc/*` `*..*` | The `tail` and `cat` rules take a free-form argument before the log path; these stop it naming a secret file or climbing out of `/var/log`. |
| `* -f *` `*--follow*` | `logs -f` and `tail -f` never exit and would hang the session. Not a safety rule. |
| `*--log-file*`, `journalctl` with `--vacuum`, `--rotate`, `--flush`, `--sync`, `--setup-keys`, `--relinquish`, `--update-catalog` | Flags that make a read-only command write or change journal state. |
| `curl` with `@`, a second `://`, or any ` -option` after the URL | Stops `http://localhost:80@evil.example/` (userinfo trick), a second URL, and `-o`, `-X`, `-d`, `-T`, `-K` and bundles such as `-sSo`. |

What prompts under these rules, by the issue's list: `docker compose down/up`, `docker rm/stop/restart/exec/prune`,
`rm`, `rclone purge/delete/copy/sync/move`, `apt`, `reboot`, `systemctl restart/stop/start`, `tee`,
any redirect, anything starting with `sudo`, any chaining. The sample corpus in
`tests/ssh_permissions_corpus.tsv` has an example of each.

## How matching works

Sources: <https://code.claude.com/docs/en/permissions> (the page `docs.claude.com/en/docs/claude-code/permissions`
redirects there), sections "Manage permissions", "Wildcard patterns", "Compound commands", "What a
Bash rule doesn't match", "Redirections". Fetched 2026-12-05.

Verified in the documentation:

- Order is deny, then ask, then allow; the first match wins and specificity does not matter. An
  ask rule prompts even when a narrower allow rule matches.
- `*` in a Bash rule "matches any text, including spaces". With no `*` the rule is an exact match.
  A trailing ` *` (space star) also matches the bare command. `:*` at the end is the older, equivalent form.
- Claude Code splits compound commands on `&&`, `||`, `;`, `|`, `|&`, `&` and newlines. Every
  subcommand must be allowed. Ask and deny rules apply if any subcommand, including one nested in a
  command substitution, matches.
- Rules match the command text as written. They do not match other spellings of the same program
  (`/usr/bin/ssh`, `sh -c '...'`), and the docs state a rule is "not a security boundary". A
  fixed set of wrappers (`timeout`, `time`, `nice`, `nohup`, `stdbuf`, `command`, `builtin`) is
  stripped before matching; `docker exec`, `npx` and similar are not.
- Patterns that constrain arguments are called "fragile" (their `curl` example).
- Local output redirects are checked against Edit rules and the working directories.

**The consequence the docs do not spell out, tested here.** The splitting is quote-aware: the
remote command inside `"..."` is one argument of `ssh`, not a list of subcommands. So `&&`, `|`,
`>`, `$(...)` and backticks inside the quotes are ordinary text to the splitter, and an allow rule
with a `*` matches straight through them. Observed on Claude Code 2.1.329, allow rule
`Bash(fakessh -o BatchMode=yes homelab@merry "docker ps *")` and no guards:

| Command | Result |
| --- | --- |
| `... "docker ps -a"` | runs, no prompt |
| `... "docker ps && echo X"` | **runs, no prompt** |
| `... "docker ps \| wc -l"` | **runs, no prompt** |
| `... "docker ps > /tmp/x"` | **runs, no prompt** |
| `... "docker ps $(echo X)"` and backticks | **runs, no prompt** |
| `... "docker ps; echo X"` | prompts (the engine treats `;` inside quotes specially) |
| newline inside the quotes | prompts |
| `... docker ps -a` (no quotes) | prompts (rule has the quotes) |
| `... "docker ps" && echo X`, local `;` | runs: each side is judged alone and `echo` is read-only |

So a prefix allow rule alone is **not** a safe way to allow `ssh host "docker ps ..."`. The guards
above are what make it safe: with them, the same commands prompt (live results below).
Ask rules are matched per subcommand after the split: a guard `*&*` did not fire on a local
`&&` outside the quotes.

## What the rules stop and what they do not

Stops (live-tested, see below):

- Chaining inside the quotes with `&&`, `||`, `;`, `|`, newline, `$(...)`, backticks, `${...}`.
- Redirects inside the quotes (`>`), and local file redirects after the command.
- Any remote command with no allow rule: compose, `rm`, `rclone` writers, `apt`, `reboot`,
  `systemctl` writers, `docker rm/stop/restart/exec`, `tee`, `sudo`.
- Other hosts, extra ssh options (`-o ProxyCommand=...` before or after the host), other spellings
  of ssh, unquoted remote commands, running any script but the two named check scripts.
- Reading `.env`, `rclone.conf`, `.ssh`, `/etc`, `/proc` through the `tail`/`cat` rules, and
  `..` traversal.

Does not stop (known holes):

1. **Secrets via `docker inspect`.** It prints container environment variables, including database
   passwords. The policy asks for `inspect` to be allowed; the guards cannot tell a safe field
   from `.Config.Env`. Your CLAUDE.md rule against reading secrets is the only protection.
   Decision for you: drop the `docker inspect` allow rule, or accept it.
2. **`docker logs` and `journalctl`** can contain secrets an app printed.
3. **curl** cannot be made read-only by pattern. The rule limits it to the first URL on
   localhost with no later options, but a GET to a local app can still have side effects (an app
   with a state-changing GET endpoint). Decision for you: keep or drop the curl rules.
4. **The guards are a backstop, not the main defence.** They are substring patterns and a
   determined command can be spelled around them. The main defence is that each allow rule is
   specific and anything without an allow rule prompts. Do not widen an allow rule on the
   assumption that the guards will catch the abuse.
5. **`tail -n * /var/log/backup.log`** accepts any text where the `*` is, so extra file names before
   the log path are possible. Only the guard words above block the obvious secret paths; a file
   outside those words (for example `/home/homelab/.bash_history`) can be read.
6. **Not a boundary.** Per the documentation, a Bash rule matches the text as written. A different
   spelling of ssh (`/usr/bin/ssh`, `sh -c 'ssh ...'`) matches no allow rule here and so prompts, which
   is the safe direction, but that is a side effect of the allow rules being narrow, not a promise.
   For a hard boundary use a PreToolUse hook or the sandbox.
7. **Other tools and layers.** A hook or plugin that approves commands, a user-settings allow rule,
   `bypassPermissions`/auto modes, and the `Makefile` targets (`make failover`, `make backup-now`),
   which run ssh from inside `make` and are governed by their own `Bash(make ...)` rules, are outside
   this rule set.
8. **Convenience cost.** Any `$`, `&`, `|`, `>` or `;` inside the quotes prompts, even a harmless
   one such as `"docker logs x 2>&1 | tail"`. Outside the quotes they are fine when the other
   side is read-only: `ssh ... "docker ps" 2>&1` and `ssh ... "docker ps" | head` run unprompted.
   The remote journal pipe in `docs/OPERATIONS.md` (`journalctl ... | grep -i error`) prompts.

## Extending deliberately

1. Decide that the command is read-only on the node, including every flag you are allowing. Check
   its man page for flags that write files (`--log-file`, `-o`), run programs (`-exec`,
   `-e`) or print secrets (env dumps).
2. Add `("<command prefix>", "args")` or `"exact"` to `REMOTE_ALLOW` in `scripts/ssh_permissions.py`.
   Put the `*` after the subcommand, never before it. Prefer `"docker logs *"` over `"docker *"`.
   Never allow a bare program (`rclone *`, `systemctl *`, `docker *`), `docker exec`, `docker compose`
   (needs `cd` and `&&`, which prompt; allow a specific `docker compose -f <file> ps` instead),
   `bash -c`, `sh`, `xargs`, `find`, `sed`, `awk` (can write or run programs).
3. If a flag can write or never exits, add an ask guard to `ASK_GUARDS`.
4. Add at least one `ALLOW` line and one `PROMPT` line for it (the abuse you are worried about)
   to `tests/ssh_permissions_corpus.tsv`.
5. Run `python3 scripts/ssh_permissions.py generate > docs/agents/ssh-permissions.proposed.json`,
   `make test`, then copy the file over your settings.

For a one-off command, answer the prompt instead of adding a rule. "Yes, don't ask again" in the
dialog writes a rule for that exact command into your settings and bypasses this review.

## Testing

- `make test` runs `tests/test_ssh_permissions.sh`: the corpus, the no-drift check, and a check
  that every allow rule is anchored to the canonical prefix and a known host.
- The classifier (`scripts/ssh_permissions.py check`) is a **model** of the documented rules, not
  Claude Code itself. It passes when the rule file and my reading of the docs agree.
- **Live check against the real engine.** The proposed JSON was run through Claude Code 2.1.329
  (`claude -p`, default permission mode, only that settings file) with a stub `fssh` script that
  only echoes its arguments, in place of ssh, and the rules renamed `ssh` to `fssh`; 94 commands from
  the corpus, each as its own Bash call. Result: every ALLOW ran without a prompt and every
  PROMPT was refused for approval (a command with an unapproved second part is refused as a
  whole). Method files are not in the repo. Three disagreements with my first model were found and
  fixed in it: ask rules fire per subcommand (not on the whole line), `2>&1` and `2>/dev/null`
  after the quotes are ignored, and `;` or a newline inside the quotes always prompts.
- **Not covered by that live check:** the real `ssh` binary name. On this machine a
  `command-tiers` plugin (your dotfiles) also judges commands, and in a first attempt it denied every
  command that began with `ssh`, so the stub was renamed. Whether it prompts, denies or defers
  for these rules is unverified; it is evaluated in addition to these rules. Also unverified:
  other Claude Code versions (matching has changed between versions, so re-run the check after
  upgrades), wrapper stripping (`timeout 30 ssh ...` should match like `ssh ...`, not tested),
  and the `auto` and `acceptEdits` modes.
- To repeat a live check: copy the settings with `ssh` renamed to a stub, put the stub first on
  `PATH`, and give `claude -p --setting-sources local --settings <file>` the corpus commands.
