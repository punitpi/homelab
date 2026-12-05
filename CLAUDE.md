# CLAUDE.md

Guidance for Claude Code in this repo. Kept to navigation pointers and non-obvious gotchas: commands live in the Makefile (`make help`), details in `docs/`.

## What this is

Homelab infrastructure-as-code: Ansible + Docker Compose on Raspberry Pis, Tailscale mesh, rclone-with-crypt backups to Backblaze B2. Local-first (heavy work on cheap local hardware), databases collocated with their apps, cloud footprint minimal. Phase 1 is India (two RPis); phase 2 adds an Austria server for heavy workloads (media, Nextcloud, Home Assistant).

| Node | Role | Notes |
| --- | --- | --- |
| `rpi-home` | Primary, runs apps (`APPS_ENABLED=true` in its `local.env`) | Rebuilt Nov 2026. OS hostname and Tailscale name are now **`merry`**; the inventory name stays `rpi-home`. |
| `rpi-friend` | Standby, base stack only | Tailscale name `ub-friend-blue`. Promote with `make failover`. |
| `cloud-node` | Optional edge (Traefik, Uptime Kuma) | Commented out in `inventory/hosts.ini`. |
| Austria server | Future heavy workloads | Not built yet. |

## Where to look

- **Rebuilding or recovering a node, restoring from B2:** `docs/DISASTER-RECOVERY.md` is the runbook (fresh OS to restored, final checklist, troubleshooting). `docs/RECOVERY-LOG-2026-11-rpi-home.md` is the history of the Nov 2026 rebuild it was derived from. The runbook has not yet been walked through on a spare node (issue #10).
- **First-time setup of a node:** `docs/SETUP.md` (the README is now an overview and docs map).
- **Rclone cloud mounts (audiobooks):** `docs/RCLONE-MOUNTS.md`
- **Backup and restore code:** `scripts/backup_now.sh`, `scripts/restore_latest.sh`, `ansible/roles/backup-automation/`
- **Cloud proxy:** `docs/CLOUD-PROXY-SETUP.md` · **DNS and TLS:** `docs/DNS-CONFIGURATION.md` (neither node runs systemd-resolved; per-node `tailscale_accept_dns`, `make deploy-dns`, `make check-dns`), `docs/TAILSCALE-TLS-SETUP.md`, `docs/TRAEFIK-HTTPS-SETUP.md`
- **SSH and sudo setup:** `docs/SSH-SETUP.md`, `docs/ANSIBLE-SUDO-SETUP.md`
- **Operations, troubleshooting, testing:** `docs/OPERATIONS.md`, `docs/TROUBLESHOOTING.md`, `docs/TESTING.md`. Fan control (per-node `fan_profile`, `make deploy-fan-control`, `make check-fan`) is documented in `docs/OPERATIONS.md` ("Fan Control"). `make check` runs the CI guardrail (shellcheck, ansible-lint, validate in CI mode, `make test`); fix findings, and give every suppression a reason.
- **Security model:** `SECURITY.md`
- **Planned reliability work:** GitHub issue #1 (backup, restore and rebuild) and its sub-issues.

## How it fits together

- **Stacks:** `stacks/base` (Traefik, Postgres, Redis) goes to every RPi node; `stacks/apps` (Mealie, Wallos, Sterling PDF, SearXNG, Code Server, Open WebUI, Audiobookshelf, n8n, Homarr, Paperless-ngx) only to nodes whose `/opt/stacks/env/local.env` contains `APPS_ENABLED=true` (`make failover` writes it; there is no inventory variable for this); `stacks/cloud` to the cloud node.
- **Inventory vars:** `inventory/group_vars/rpi_nodes.yml` holds only variables a role reads. The `[primary]`/`[standby]` groups in `hosts.ini` are labels only; which node is live is tracked by `.active-node`. Terms are defined in `GLOSSARY.md`.
- **Ansible roles** (`ansible/site.yml`, tags `base`, `rclone-mount`, `apps`, `backup-automation`, `fan-control`): common, compose-deploy, rclone-mount, backup-automation, fan-control. `make deploy-all` runs base, rclone mounts, apps, backup automation, fan control, in that order, using `.active-node` (or `target=`).
- **Env files:** `env/common.env`, then `env/secrets.env` (not in git), then `env/local.env`. The node's `secrets.env` is written from `vault_stack_secrets` in the vault when that is set, else copied from the local `env/secrets.env` (`docs/ANSIBLE-SUDO-SETUP.md`). Personal values (`ACME_EMAIL`) belong in secrets, not `common.env`: the repo is public. Ansible merges them into `/opt/stacks/<stack>/.env` on each node, so containers restart cleanly after a reboot without a redeploy. Never read `env/secrets.env`; ask the user to run any check on it.
- **Network and security:** Tailscale only, no router port forwards, UFW default deny, SSH keys only, sudo password in Ansible Vault (every deploy prompts for the vault password). Apps bind `0.0.0.0` and are reached over Tailscale or Traefik (`*.igh.one`); Postgres and Redis bind `127.0.0.1`.
- **Backups:** rclone crypt remote `b2-crypt`, stored under `rpi-homelab-backup/<inventory node name>/<timestamp>`. The daily cron is hardcoded to 03:00 in the backup-automation role.

## Gotchas

- **Names differ:** inventory `rpi-home` vs OS/Tailscale `merry`; the old `ub-house-green` device is dead. Backups are keyed by the **inventory** name (`NODE_NAME`), not the hostname. Tailscale must be running on the Mac for MagicDNS names to resolve.
- **`restore_latest.sh` restores app data and database dumps only.** It never touches the deployed compose and env files in `/opt/stacks` (the repo and Ansible own those); the backup's old copies are saved under `/opt/backups/restored-reference/stacks` for reference. Redeploy with `make deploy-base` and `make deploy-apps` after a restore. It resolves the backup and fails before stopping anything if the source node has none. (Restoring stack files once downgraded Traefik and dropped a DB password in Nov 2026.)
- **Postgres init runs only on an empty data directory.** App roles and databases (Paperless) are therefore created by `scripts/db_bootstrap.sh`, which every base deploy runs (or `make db-bootstrap HOST=<node>`). It refuses an empty or placeholder password. Add new database-backed apps to `DB_APPS` there.
- **Traefik must be v3.6 or newer with Docker Engine 29+;** the compose file pins `traefik:v3.6`. Symptom of an old one: every hostname returns 404 and the log says `client version 1.24 is too old`.
- **`rclone.conf` (B2 and crypt secrets) is not managed by Ansible.** It lives at `/home/homelab/.config/rclone/rclone.conf` on each node; copy it from another node when rebuilding.
- **Retention is policy-based** (`scripts/backup_retention.py`, run after every successful backup): newest 3 successful sets always, one per day for 7 days, per week for 4 weeks, per month for 6 months, never a `.protected` set, and no pruning at all when the new set is under 50% of the previous one. A restore protects the set it restored from. Full rules in `docs/OPERATIONS.md` ("Backup Retention"). Until the new scripts are deployed (`make deploy-backup-automation`) a node still runs the old keep-last-7 retention.
- **Most app images are unpinned** (`:latest`, `:main`); `make update-images` can jump major versions.
- **Health checks:** `make check-health [HOST=<node>]` is the one check (`make check-urls` is the same, HOST defaulting to the active node). It derives services, published ports and Traefik hostnames from the compose files on the node, so a new service needs no second edit; the apps stack is checked only where `APPS_ENABLED=true`. It retries while services start and names likely causes. Why this source: `docs/HEALTH-CHECKS.md`.
- **First `deploy-apps` takes 30-45 minutes** (image pulls, Ansible async timeout 3600 s). Containers in `Created` state never started: run `cd /opt/stacks/apps && docker compose up -d` on the node.
- **Node lookup lives in one place:** `scripts/resolve_node.sh` turns an inventory node name (exact match) or the `.active-node` default into the SSH address, and `--group` lists a group's addresses. Makefile recipes call it through `$(RESOLVE)`; never parse `inventory/hosts.ini` in a recipe.
- **Timezone is per node.** merry is in Austria (`Europe/Vienna`), rpi-friend in India (`Asia/Kolkata`); each sets `node_timezone` in `inventory/host_vars/<node>.yml`, which the common role writes as `TZ=` into the node's `local.env` (overriding the default in `common.env`). Containers use `${TZ}`, and backup folder names are stamped in it, not in the system clock. Anything that turns a stamp into an age must load the env first, as the backup scripts, the drill and the preflight do. Cron times follow the system clock.
- **Never redirect output in a backup cron job.** The jobs run as `homelab` via `sudo`, and the redirect is opened by `homelab`'s shell, so a root-owned log (logrotate recreates it as root) makes every run fail silently before the script starts: this stopped backups on both nodes for a year. `backup_now.sh` logs itself to `/var/log/backup.log` as root. `tests/test_backup_cron.sh` guards it. Until `make deploy-backup-automation` is run, a node still has the old cron lines.
- **Multi-command over ssh:** put `&&` on the same line.
- **Authentik is gone from the repo (issue #13).** It was dropped from the RPi stacks in April 2026 and the cloud-stack pieces (containers, forward-auth middleware, overrides file, setup guide, Makefile targets) were removed with it. Only history mentions remain (CHANGELOG, recovery log, LICENSE). Do not re-add `authentik@file` labels or OIDC variables unless SSO is being set up on purpose. The cloud stack now has no auth layer in front of its routes: add one before enabling the cloud node.

## Agent skills

### Issue tracker

Issues are tracked in GitHub Issues for `punitpi/homelab` (via the `gh` CLI). See `docs/agents/issue-tracker.md`.

### Triage labels

Default five-label vocabulary: `needs-triage`, `needs-info`, `ready-for-agent`, `ready-for-human`, `wontfix`. See `docs/agents/triage-labels.md`.

### Domain docs

Single-context: one `GLOSSARY.md` and `docs/adr/` at the repo root. See `docs/agents/domain.md`.
