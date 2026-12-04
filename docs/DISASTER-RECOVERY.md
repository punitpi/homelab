# Disaster Recovery

How to bring a dead node back, and what to do for smaller failures. The main part is one runbook, [Rebuild a node from a fresh OS](#rebuild-a-node-from-a-fresh-os), that takes a node from a blank install to fully restored.

This guide replaces an older one that described restic, FreshRSS and AdGuard. Those are gone; backups are `rclone` with a `crypt` remote on Backblaze B2, taken by `scripts/backup_now.sh`.

**Status of this runbook.** It is built from the real November 2026 rebuild (`docs/RECOVERY-LOG-2026-11-rpi-home.md`) and from the commands added since. It has **not yet been walked through end to end on a spare node or VM**, and the backup freshness alert it refers to does not exist yet (issue #8). Do that walk-through before you depend on it (issue #10).

## Contents

1. [Terms and names](#terms-and-names)
2. [What recovers how](#what-recovers-how)
3. [Rebuild a node from a fresh OS](#rebuild-a-node-from-a-fresh-os)
4. [Final verification checklist](#final-verification-checklist)
5. [Other failures](#other-failures)
6. [Troubleshooting a rebuild](#troubleshooting-a-rebuild)
7. [Practising](#practising)

## Terms and names

A node goes by **two names**, and the scripts use a third thing, the service user. Mixing them up is the commonest way to look in the wrong place.

| Name | Example | Where it is used |
| --- | --- | --- |
| **Node name** (inventory) | `rpi-home` | `inventory/hosts.ini`, `make ... HOST=`, and **the folder backups are stored under** |
| **Hostname** (OS and Tailscale) | `merry` | `ansible_host=` in the inventory, `ssh homelab@merry`, Tailscale admin console |
| **Service user** (not a name for the node) | `homelab` | The account Ansible and every script use on the node |

After a rebuild the hostname can change (`rpi-home` became `merry`); the node name must **not**, or the new node will not find its old backups. Backups for `rpi-home` are under `rpi-homelab-backup/rpi-home/<timestamp>` whatever the machine is called. The Tailscale name of the old, dead device must be removed from the admin console so the new machine can take its place.

Primary and standby are defined in `GLOSSARY.md`. The standby (`rpi-friend`, hostname `ub-friend-blue`) runs the base stack only and is never "restored"; to move the apps to it, use [failover](#node-offline-move-the-apps-to-the-standby).

## What recovers how

| What | Comes back from | Notes |
| --- | --- | --- |
| Compose files, Traefik and other stack config | **The repo**, via `make deploy-base` and `make deploy-apps` | A restore never writes these |
| Env files (`common.env`, `secrets.env`, `local.env`) | **The repo and the Ansible vault**, via deploy | `secrets.env` is not in git: it comes from the vault or your local `env/secrets.env` |
| Application data (`/srv/appdata`: Mealie, Paperless, Postgres data, Audiobookshelf config, ...) | **The backup**, via `make restore-latest` | |
| Database dumps | **The backup** | Restored to the dump directory; the live database comes back with Postgres' own data under appdata |
| Database roles and databases (Paperless) | **`db_bootstrap.sh`**, run by every base deploy | Needed because Postgres skips init on a restored data directory |
| `rclone.conf` (B2 keys, crypt passwords) | **Escrow**, never the backup (the backup is encrypted with it) | See [rclone configuration escrow](OPERATIONS.md#rclone-configuration-escrow) |
| Audiobook files | The Filen remote, via the rclone mount | `docs/RCLONE-MOUNTS.md` |
| Tailscale identity, DNS records, SSH keys | **By hand** (this runbook) | |

How much you lose is bounded by the newest backup: up to 24 hours if backups have been running, **possibly much more if they silently stopped** (in November 2026 they had stopped a year earlier). That is why step 8 looks at the backup's age before restoring.

## Rebuild a node from a fresh OS

Run everything from the management machine (the Mac, in the repo) unless a step says "on the node". Tailscale must be running on the Mac or the hostnames will not resolve.

### Prerequisites checklist

Do not start until you have all of these.

- [ ] A fresh Ubuntu or Raspberry Pi OS installed on the node, reachable on the LAN. Note the **OS user** the installer created (it is not `homelab`) and the node's LAN IP.
- [ ] Your SSH key on the Mac (`~/.ssh/id_ed25519`).
- [ ] A **Tailscale auth key** from the Tailscale admin console, and access to that console to remove the dead device.
- [ ] The **Ansible vault password**, and the vault's `ansible_sudo_pass` value (the `homelab` password you will set in step 2 must equal it).
- [ ] `env/secrets.env` on the Mac, or the vault's `vault_stack_secrets`.
- [ ] The **`rclone.conf`**: from the other node, or from the password-manager escrow entry. Without it the backups cannot be decrypted.
- [ ] Which node name is being rebuilt (for example `rpi-home`). Keep it.

### Steps

1. **Put your SSH key on the fresh OS.**
   ```bash
   ssh-copy-id -i ~/.ssh/id_ed25519.pub <os-user>@<lan-ip>
   ```
   Expect: `Number of key(s) added: 1`.

2. **Run bootstrap on the node.**
   ```bash
   scp scripts/bootstrap.sh <os-user>@<lan-ip>:/tmp/
   ssh <os-user>@<lan-ip>
   sudo bash /tmp/bootstrap.sh <timezone> <os-user>      # Europe/Vienna for merry, Asia/Kolkata for ub-friend-blue
   ```
   The first argument is the timezone of where the node physically is (also set it as `node_timezone` in `inventory/host_vars/<node name>.yml`); the last is the user whose `authorized_keys` are copied to `homelab`. When it asks for the `homelab` password, **use the vault's `ansible_sudo_pass` value**, otherwise Ansible's sudo fails later. Bootstrap turns off root login and password SSH only if the key copy worked.

3. **Join Tailscale (on the node)**, then give it a name and keep it off Tailscale DNS.
   ```bash
   sudo tailscale up --ssh --accept-routes --authkey=<key>
   sudo tailscale set --accept-dns=false
   tailscale ip -4
   ```
   Expect a `100.x.y.z` address. In the Tailscale admin console, **rename the machine** to the hostname you want and **remove the dead device**. If the DNS records for `igh.one` point at the old Tailscale IP, change them to the new one (they only work with Tailscale running).

4. **Point the inventory at the new hostname, keeping the node name.** In `inventory/hosts.ini`:
   ```ini
   rpi-home ansible_host=merry
   ```
   The left side (`rpi-home`) is the node name and must not change.

5. **Accept the host key and check hardening.**
   ```bash
   ssh homelab@merry "hostname; grep -E '^(PermitRootLogin|PasswordAuthentication)' /etc/ssh/sshd_config"
   ```
   Expect: a key login (no password prompt), the new hostname, and both settings `no`.

6. **Recover the rclone config** onto the node without printing it. From the other node:
   ```bash
   ssh homelab@ub-friend-blue "cat ~/.config/rclone/rclone.conf" | ssh homelab@merry "mkdir -p ~/.config/rclone && umask 077 && cat > ~/.config/rclone/rclone.conf"
   ssh homelab@merry "rclone lsd b2-crypt:rpi-homelab-backup/"
   ```
   If both nodes are gone, paste the file from the password-manager escrow entry instead. Expect one folder per node (`rpi-home`, `rpi-friend`). A `bad PKCS#7 padding` error means the crypt password or salt in the config is wrong.

7. **Validate and deploy the base stack.**
   ```bash
   make validate
   make deploy-base
   ```
   Expect Ansible to finish without failures, and Traefik, Postgres and Redis running (`make check-health`). The deploy also installs the backup scripts on the node, which later steps use. `make deploy-base` ends by running the database bootstrap; it fails loudly if a database password is empty.

8. **Look at what you are about to restore.** Do this before restoring, every time.
   ```bash
   make backup-preflight HOST=rpi-home
   make restore-test HOST=rpi-home
   ```
   `backup-preflight` lists every node folder with its newest backup and age, and prints a `WARNING` for any node whose newest backup is older than 26 hours. **If the node you are rebuilding shows a warning, stop and decide whether that data is good enough** (a stale backup is how a year of data was lost). `restore-test` restores into `/tmp/rclone_restore_test` on the node so you can inspect it; it changes nothing live. For a stricter check, `make restore-drill HOST=rpi-home NODE=rpi-home` restores to scratch, tests for a valid database dump and each expected appdata directory, and prints age and size.

9. **Restore.**
   ```bash
   make restore-latest HOST=rpi-home        # destructive: type yes
   ```
   It prints the node name and backup folder it will use before asking for confirmation, and exits without stopping anything if the node has no backup (usually the wrong node name). It then stops the stacks and restores **application data and database dumps only**. It does not overwrite the deployed compose or env files; the backup's old copies are saved to `/opt/backups/restored-reference/stacks` for reference. The set it restored from is marked protected from retention, and the next backup is tagged a post-rebuild baseline.

10. **Deploy everything from the repo**, so the final running configuration always comes from the repo and not from the backup.
    ```bash
    make deploy-base                      # starts Postgres on the restored data; recreates the Paperless role
    make deploy-apps target=rpi-home      # 30-45 minutes the first time (image pulls)
    make deploy-backup-automation
    ```
    If a container shows `Created` but never started, run `cd /opt/stacks/apps && docker compose up -d` on the node.

11. **Take a first backup and verify.**
    ```bash
    make check-urls HOST=rpi-home
    make backup-now HOST=rpi-home
    make backup-status HOST=rpi-home
    make backup-preflight HOST=rpi-home
    ```
    Expect every endpoint to respond (some apps answer slowly on a Pi for a few minutes after deploy), the backup to finish, and `backup-preflight` to show a fresh backup for the node. On the node, `/opt/backups/last-backup.json` should say `"result": "success"` and `"baseline": true`.

## Final verification checklist

The rebuild is not finished until every line is ticked.

- [ ] `make check-urls HOST=<node>`: all endpoints respond.
- [ ] Data is present: open Paperless, Mealie and the other apps you use and confirm recent content is there; compare with the backup's age from step 8.
- [ ] A backup run after the rebuild succeeded: `/opt/backups/last-backup.json` has `"result": "success"` and `"baseline": true`, and `make backup-preflight HOST=<node>` shows no warning.
- [ ] The backup cron exists: `ssh homelab@<hostname> "crontab -l"` lists the 03:00 `backup_now.sh` job.
- [ ] Freshness alert armed. **Not available yet** (issue #8). Until it exists, run `make backup-preflight HOST=<node>` at least weekly.
- [ ] The dead device is removed from the Tailscale admin console, and DNS records point at the new Tailscale IP.
- [ ] `rclone.conf` is escrowed (the other node and the password manager).
- [ ] The standby still works: `make check-health` shows its base stack up, and `make backup-preflight HOST=<standby>` shows a fresh backup for it too.
- [ ] Optional: `make restore-drill HOST=<node> NODE=<node>` passes.

## Other failures

### One service is down

```bash
ssh homelab@<hostname> "docker ps -a"
ssh homelab@<hostname> "docker logs --tail 100 <container>"
ssh homelab@<hostname> "cd /opt/stacks/apps && docker compose up -d <service>"
```
If a restart does not help, `make deploy-apps target=<node>` redeploys from the repo.

### Node offline: move the apps to the standby

```bash
make failover          # restores the active node's latest backup onto the other node, then deploys base and apps there
```
It restores application data only and deploys the stacks from the repo, like step 9 and 10 above. Run `make backup-preflight HOST=<standby>` first so you know how old the data is. `SKIP_RESTORE=true make failover` skips the restore. See `docs/OPERATIONS.md` for the options.

### Database damaged

Postgres data lives under appdata and is part of every backup, alongside a `pg_dumpall` dump taken just before each backup. Prefer restoring the whole node's data ([step 9](#steps)). To restore only the databases from a dump:

```bash
ssh homelab@<hostname> "ls -lh /tmp/db_dumps/"
# stop the apps, then load the newest dump into the base Postgres
ssh homelab@<hostname> "zcat /tmp/db_dumps/<newest>.sql.gz | docker exec -i postgres-base psql -U postgres"
```
Then run `make db-bootstrap HOST=<node>` to be sure the app roles have the right passwords, and start the apps. This loads into an existing server, so expect "already exists" noise for objects that survive; test the procedure with `make restore-drill` before you rely on it.

### Both nodes lost

Follow the runbook on new hardware. The only things that must survive are the repo, the vault password, `env/secrets.env` (or the vault), your SSH key and the **`rclone.conf` from the password-manager escrow**: the backups are unreadable without it. Rebuild the primary first, then the standby with steps 1 to 7 only (the standby runs the base stack and takes its own backups).

### Backups are failing or stale

```bash
make backup-preflight HOST=<node>          # remote readable? newest backup age per node?
ssh homelab@<hostname> "cat /opt/backups/last-backup.json; tail -n 50 /var/log/backup.log"
```
`last-backup.json` says whether the last run succeeded and why not. An unreadable remote or a `bad PKCS#7 padding` error means the rclone configuration is wrong. Retention never prunes after a failed run, and refuses to prune after a suspiciously small one; the rules are in `docs/OPERATIONS.md` ("Backup Retention").

### Tailscale or name resolution fails

On the Mac, `tailscale status` must show the node. If a name does not resolve, start Tailscale on the Mac first. See `docs/TROUBLESHOOTING.md` and `docs/DNS-CONFIGURATION.md`.

## Troubleshooting a rebuild

| Symptom | Cause | Fix |
| --- | --- | --- |
| `restore-latest` says no backups found | Wrong node name (using the hostname), or the rclone config is for a different bucket | Use the inventory node name; run `rclone lsd b2-crypt:rpi-homelab-backup/` on the node |
| `backup-preflight` warns the newest backup is old | Backups stopped (cron, credentials, full disk) | Find out why (`/var/log/backup.log`, `last-backup.json`) before restoring; decide if the age is acceptable |
| Every hostname returns 404 after a deploy; Traefik log says `client version 1.24 is too old` | Traefik older than 3.6 on Docker Engine 29 or newer (minimum API 1.40) | The compose file pins `traefik:v3.6`; run `make deploy-base`. Never restore an old base compose over the deployed one (the restore no longer does) |
| Paperless crash loop: `Role "paperless" does not exist` | Postgres skipped init because the data directory already existed | `make db-bootstrap HOST=<node>` (also run by every base deploy) |
| Paperless: `password authentication failed` | The role was created with a wrong or empty password | `make db-bootstrap HOST=<node>` re-sets it from `PAPERLESS_DB_PASSWORD`; it refuses to run if that variable is empty |
| Containers in `Created` state | Never started after deploy | `cd /opt/stacks/apps && docker compose up -d` on the node |
| Services "DOWN" a few minutes after deploy | Slow start on a Pi (load average above 5) | Wait, then `make check-urls HOST=<node>` |
| `secrets.env` values missing | Not in the vault and not on the Mac | Restore from the password manager; `make validate` lists required keys |

## Practising

- **Monthly:** `make restore-drill HOST=<node> NODE=<other-node>`: proves the newest backup restores and contains a database dump and the expected appdata, without touching live data.
- **Weekly (until the freshness alert exists):** `make backup-preflight HOST=<node>`.
- **After any change to the backup scripts:** `make test` (the shell test harness in `tests/`; needs only bash and rclone).
- **Once, and again after big changes:** walk this runbook on a spare node or VM and tick the final checklist. That is the acceptance step for issue #10.
