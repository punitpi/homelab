# Operations Guide

Day-to-day operations and maintenance. Run `make help` for every command. In `ssh` examples, `merry` is the hostname of node `rpi-home` and `ub-friend-blue` is the hostname of node `rpi-friend` (see [GLOSSARY.md](../GLOSSARY.md)).

---

## Table of Contents

1. [Daily Operations](#daily-operations)
2. [Weekly Tasks](#weekly-tasks)
3. [Monthly Tasks](#monthly-tasks)
4. [Backup Management](#backup-management)
5. [Failover](#failover)
6. [Service Management](#service-management)
7. [Monitoring](#monitoring)
8. [Maintenance](#maintenance)
9. [Troubleshooting](#troubleshooting)

---

## Daily Operations

### Checking System Health

```bash
# One report for base and apps, per node: container state, port, Traefik route,
# with likely causes for anything failing (details: docs/HEALTH-CHECKS.md)
make check-health                  # every node
make check-health HOST=rpi-home    # one node (make check-urls is the same check)

# Or manually check containers on the node
ssh homelab@merry "docker ps --format 'table {{.Names}}\t{{.Status}}'"
```

The check derives each service's probes from its compose file: published ports and Traefik router labels. A service on host networking (`network_mode: host`, as in the home stack) has neither, so it declares them in labels that only the health check reads:

```yaml
    network_mode: host
    labels:
      - "homelab.health.port=8123"           # probed on 127.0.0.1: HTTP if a host is declared, else TCP
      - "homelab.health.host=ha.${DOMAIN}"   # optional: probed through this node's Traefik
```

A host-networked service without `homelab.health.port` is listed as `unchecked` (its container is still checked). Details: `docs/HEALTH-CHECKS.md`, "Host-networked services".

### Viewing Logs

```bash
# View logs from specific service
ssh homelab@merry "docker logs -f mealie"

# View all app logs
ssh homelab@merry "cd /opt/stacks/apps && docker compose logs -f"

# View backup logs
ssh homelab@merry "tail -f /var/log/backup.log"

# View system logs
ssh homelab@merry "journalctl -f"
```

### Accessing Services

All services are accessed via Tailscale (MagicDNS hostnames or direct ports):

```bash
# rpi-home Tailscale hostname: merry
# Access services directly by port:
# Mealie:         http://merry:9925
# Wallos:         http://merry:8282
# SterlingPDF:    http://merry:8082
# SearXNG:        http://merry:8083
# VS Code:        http://merry:8443
# OpenWebUI:      http://merry:8084
# Audiobookshelf: http://merry:13378
# n8n:            http://merry:5678
# Homarr:         http://merry:7575
# Paperless:      http://merry:8000
```

---

## Weekly Tasks

### Check Backup Status

```bash
# One command: confirms the remote decrypts, lists every node folder, shows each node's
# newest backup and its age, and warns when one is older than 26 hours (read-only)
make backup-preflight HOST=rpi-home            # add NODE=rpi-friend to check one node, MAX_AGE_HOURS=48 to change the threshold

# View recent backup logs
ssh homelab@merry "tail -n 100 /var/log/backup.log"

# List recent snapshots in B2
ssh homelab@merry "rclone lsd b2-crypt:rpi-homelab-backup/"

# Check B2 storage usage
ssh homelab@merry "rclone size b2-crypt:rpi-homelab-backup/"
```

### Review Disk Space

```bash
# Check disk usage on all nodes
ansible all -i inventory/hosts.ini -m shell -a "df -h /"

# Check Docker disk usage
ansible all -i inventory/hosts.ini -m shell -a "docker system df"

# Clean up if needed (removes unused images, containers, networks)
ssh homelab@merry "docker system prune -a -f"
```

### Update System Packages

```bash
# Update all nodes
ansible all -i inventory/hosts.ini -b -m apt -a "update_cache=yes upgrade=dist"

# Reboot if kernel was updated
ansible all -i inventory/hosts.ini -b -m reboot -a "reboot_timeout=300"
```

---

## Monthly Tasks

### Backup Integrity Test

** Critical: Do this monthly!**

```bash
# Restore drill: restores the newest backup of a node into a scratch directory, checks that a
# database dump (valid gzip) and every expected appdata directory are present, prints the
# backup's age and size, then removes the scratch copy. Never touches live data. Exits
# non-zero if the backup is missing, empty, or fails any check.
make restore-drill HOST=rpi-friend NODE=rpi-home     # run on rpi-friend, drilling rpi-home's backup

# Output: one BACKUP line (node, folder, age_hours, size_bytes, files), then PASS/FAIL per check.
# Expected appdata directories come from the deployed compose files; override with
# DRILL_APPDATA_DIRS="paperless mealie". Scratch space defaults to /var/tmp (DRILL_TMPDIR).

# Older, manual variant: restore to /tmp/rclone_restore_test/ and inspect by hand
make restore-test HOST=rpi-friend

# Verify restored data
ssh homelab@ub-friend-blue "ls -lh /tmp/rclone_restore_test/"

# Clean up test data
ssh homelab@ub-friend-blue "rm -rf /tmp/rclone_restore_test/"
```

### Security Updates

```bash
# Check for security updates
ansible all -i inventory/hosts.ini -m shell -a "apt list --upgradable | grep -i security"

# Apply security updates
ansible all -i inventory/hosts.ini -b -m apt -a "upgrade=yes update_cache=yes"

# Check if reboot required
ansible all -i inventory/hosts.ini -m shell -a "[ -f /var/run/reboot-required ] && echo 'Reboot Required' || echo 'No Reboot Needed'"
```

### Review Logs for Issues

```bash
# Check for Docker errors
ssh homelab@merry "journalctl -u docker --since '1 month ago' | grep -i error"

# Check for failed systemd services
ssh homelab@merry "systemctl --failed"

# Check for SSH login attempts
ssh homelab@merry "grep 'Failed password' /var/log/auth.log | tail -n 20"
```

### Backup Retention

`backup_now.sh` prunes only after the new backup has completed and been recorded, so a failed run never deletes anything. `backup_retention.py` decides what goes (it only plans; the script does the deleting). A set is kept if any of these holds:

| Rule | Default | Variable |
| --- | --- | --- |
| It is the newest successful set | always | |
| It is among the newest N successful sets, whatever their age | 3 | `RETENTION_MIN_KEEP` |
| It is the newest of its calendar day, for recent days | 7 days | `RETENTION_DAILY_DAYS` |
| It is the newest of its ISO week, for the weeks after that | 4 weeks | `RETENTION_WEEKLY_WEEKS` |
| It is the newest of its month, for the months after that | 6 months | `RETENTION_MONTHLY_MONTHS` |
| It holds a `.protected` marker | always | |

What counts as a successful set: one with a `backup-status.json` (see Backup Status Record). A set with no record that is older than the oldest set that has one predates records ("legacy") and counts as successful. This is a deliberate trade-off: a half-written set from before records existed cannot be told from a good one, so it is treated as good until it ages out of the policy. Restore, the drill and the preflight use the newest set that has a record, never a newer partial one. A set with no record that is newer than that never completed: it does not count, and is pruned once older than `RETENTION_INCOMPLETE_GRACE_HOURS` (48; a younger one may be a run in progress). With-media sets do not take part.

**Sanity check.** If the new set is smaller than `RETENTION_MIN_SIZE_PERCENT` (50) of the previous successful set, nothing is pruned and the status record's `retention` field says `skipped: ...` with the sizes. This is what stops a nearly empty backup after a rebuild from evicting the real ones.

**Protected sets.** A restore marks the set it restored from as protected, and the next backup on that node is tagged `baseline: true` in its record (the start of a new history after a rebuild). To pin a set by hand, or release one:

```bash
echo pinned | rclone rcat b2-crypt:rpi-homelab-backup/rpi-home/2026-12-03_03-00-01/.protected
rclone deletefile b2-crypt:rpi-homelab-backup/rpi-home/2026-12-03_03-00-01/.protected
```

The `retention` field of the status record reports the outcome of the last run (`ok: pruned 2, kept 9`, `skipped: ...`, or `error: ...`, which also fails the run).

```bash
# List backup contents
ssh homelab@merry "rclone lsd b2-crypt:rpi-homelab-backup/"

# Check storage usage
ssh homelab@merry "rclone size b2-crypt:rpi-homelab-backup/"
```

---

## Backup Management

### Manual Backup

```bash
# Backup specific host
make backup-now HOST=rpi-home

# Backup all nodes
make backup-all
```

### Backup Layout and Environment Loading

`scripts/backup_lib.sh` is the one place that defines the backup layout and loads the env files. Backup, restore, the restore drill, the preflight and the database dump all source it (it is deployed next to them in `/opt/backups`), so a change to naming happens once and they agree by construction:

- Sets live at `<remote>:rpi-homelab-backup/<node name>/<YYYY-MM-DD_HH-MM-SS>/{stacks,appdata,db_dumps}`; a with-media set is `with-media_<timestamp>` and never counts as the "latest" backup. The key is the inventory node name (`NODE_NAME`), also for the Linode mirror (`s3:<bucket>/<node name>/<timestamp>`).
- Env files are loaded in the order `common.env`, `secrets.env`, `local.env` (later wins). Values are parsed as text, never executed: spaces, quotes, `=` and `#` are safe (`KEY=pa#ss` keeps the `#`; an unquoted value ends at a space followed by `#`; quoted values keep everything inside). A missing `common.env` is an error.
- `backup_now.sh` accepts `--with-media` or `--copy-to-linode`, not both; an unknown option fails before anything runs.

### Backup Status Record

Every run of `backup_now.sh` leaves a JSON record, whether it succeeded or failed, at `/opt/backups/last-backup.json` on the node. On success the same record is also stored inside the backup folder on the remote as `backup-status.json`; a backup folder without it was never completed. "Successful backup" for retention and the freshness alert means a record with `result: success`.

| Field | Meaning |
| --- | --- |
| `node` | Inventory node name (the key the backups are stored under) |
| `result` | `success` or `failure` |
| `started`, `finished` | UTC, ISO-8601 (`2026-12-03T03:00:12Z`) |
| `backup` | Backup folder name this record describes (empty when the run failed before one existed) |
| `size_bytes`, `object_count` | Size and file count of the backup set as stored on the remote (not counting the record itself); 0 on failure |
| `baseline` | `true` for the first backup after a restore (start of a new history) |
| `restored_from` | For a baseline, the `node/folder` that was restored; otherwise `null` |
| `retention` | Outcome of the retention step of this run (see Backup Retention); `null` on failure |
| `error` | Why it failed, otherwise `null` |

The script exits non-zero on any failure, so cron and `systemd-run` see it. A step that fails after the backup was uploaded (retention, Linode mirror) also exits non-zero, but the backup stays recorded as a success because the set itself is complete.

### rclone Configuration Escrow

Every backup is encrypted with an rclone crypt remote, so the backups are unreadable without the node's `rclone.conf` (B2 key plus the crypt `password` and `password2`). The file is not in the repository and Ansible does not manage it. It must exist in two places other than the node it protects:

1. The same file on the other node (`/home/homelab/.config/rclone/rclone.conf`). Do not rely on this alone: a rebuild of both nodes, or a standby copy that predates a change, loses it.
2. A password-manager entry holding the complete `rclone.conf` text, with a note of which B2 bucket and crypt remote it belongs to. This is the copy that survives losing both nodes. Update it whenever the file changes (new remote, rotated key).

No secret belongs in this repository, issues or chat. To prove a copy is good, put it on a node and run `make backup-preflight HOST=<node>`: it fails if the remote cannot be read or decrypted, and a `bad PKCS#7 padding` error means the crypt password or salt is wrong.

### View Backup History

```bash
# List backup directories in B2
ssh homelab@merry "rclone lsd b2-crypt:rpi-homelab-backup/"
```

### Restore Operations

#### Non-Destructive Test Restore

```bash
# Test restore to /tmp/rclone_restore_test/
make restore-test HOST=rpi-friend

# Verify data
ssh homelab@ub-friend-blue "ls -lh /tmp/rclone_restore_test/"
```

#### Destructive Full Restore

** WARNING: This will overwrite existing application data!**

The restore brings back **application data and database dumps only**. The deployed compose and env files in `/opt/stacks` belong to the repo and Ansible and are never overwritten, so a restore cannot change which image versions run. The backup's old copies of them are saved to `/opt/backups/restored-reference/stacks` (mode 0700) in case you need to look something up, for example a variable that was lost.

Before it changes anything the script finds the newest backup for the source node and prints the node and folder it will use. If the node has no backups it exits non-zero without stopping any service. Backups are keyed by the inventory node name (`rpi-home`), not the OS hostname.

```bash
# Restore from backup (stops the stacks, restores data, asks for confirmation first)
make restore-latest HOST=rpi-home

# Redeploy the stacks from the repo, then the apps
make deploy-base          # also recreates the app database roles (db_bootstrap.sh)
make deploy-apps target=rpi-home

# Verify services are running
ssh homelab@merry "docker ps"
```

#### Selective Restore

```bash
# Restore specific app data using rclone
ssh homelab@merry
rclone copy b2-crypt:rpi-homelab-backup/appdata/mealie /tmp/restore/mealie
sudo cp -a /tmp/restore/mealie /srv/appdata/
```

### Backup Troubleshooting

#### Backup Fails to Connect

```bash
# Test B2 credentials via rclone
ssh homelab@merry "rclone lsd b2-crypt:rpi-homelab-backup/"

# Check backup logs
ssh homelab@merry "tail -n 100 /var/log/backup.log"
```

#### Backup Takes Too Long

```bash
# Check backup stats
ssh homelab@merry "tail -n 200 /var/log/backup.log"

# Exclude large directories (edit backup script)
ssh homelab@merry
sudo nano /opt/backups/backup_now.sh
# Add: --exclude="path/to/large/dir"
```

---

## Fan Control

Both nodes are Raspberry Pi 4 boards, which have no fan header: a fan is wired to a GPIO pin and switched in software. The `fan-control` role writes one managed block into the node's boot configuration (`/boot/firmware/config.txt`) from a per-node **fan profile**. A node with no profile is left untouched, and the role never reboots a node (`merry` runs the apps), so a change only takes effect when you reboot.

### Declare a profile

In `inventory/host_vars/<node name>.yml` (for example `rpi-home.yml`):

```yaml
fan_profile:
  mode: speed          # speed (PWM) or onoff
  gpio_pin: 18         # BCM GPIO number driving the transistor or MOSFET
  steps:               # optional, up to four; these are the defaults for speed mode
    - { temp: 50000, hyst: 5000, speed: 90 }    # temp and hyst in millidegrees C
    - { temp: 60000, hyst: 5000, speed: 150 }
    - { temp: 70000, hyst: 5000, speed: 255 }
```

Rules (checked at deploy time, failing with the node name and reason): thresholds strictly increasing; each hysteresis smaller than the gap to the previous threshold; speed 0 to 255; `onoff` takes exactly one step. With only `mode` and `gpio_pin` the default curve above is used. The overlay is chosen from what the node ships: `pwm-fan` (hardware PWM, GPIO 12, 13, 18 or 19 only) when present and the pin allows it, else `pwm-gpio-fan` (software PWM, any pin), and `gpio-fan` for `onoff`. Raspberry Pi OS (`merry`) has all three; Ubuntu (`ub-friend-blue`) has no `pwm-fan`, so a speed profile there uses software PWM. Removing a profile removes the block the role added. Pins with another default function (audio on 12, 13, 18 and 19, I2C, SPI, serial) deploy with a warning.

```bash
make deploy-fan-control target=rpi-home CHECK=1   # show the exact change, change nothing
make deploy-fan-control target=rpi-home           # apply; prints REBOOT REQUIRED if anything changed
# then reboot when it suits you, and:
make check-fan                                    # read-only: overlay configured and loaded, temperature, throttling
```

`make check-fan` flags `PENDING REBOOT` (configured but not loaded), `NO FAN ACTIVITY` (at or above the first threshold while the fan reports no cooling: dead fan or wiring) and reports an unreachable node without failing the run. The throttling flag needs `vcgencmd` as root, so it shows as unavailable when run as `homelab`.

### Wiring a fan that has its own control wire (merry)

Many small 5 V Pi fans have three wires: red (5 V), black (ground) and blue (control input, with a driver already built in). These need no MOSFET: red to pin 4 (5 V), black to pin 6 (ground), blue to the GPIO the profile names. Merry's fan is wired red to pin 4, black to pin 6, blue to **pin 12 = GPIO 18** (hardware PWM, so `pwm-fan` is used), and its profile is in `inventory/host_vars/rpi-home.yml`. Whether the blue input accepts true PWM speed control or only on/off is not verified for this fan: if it only switches, set `mode: onoff` with one step, or expect the fan to behave as on/off at any speed above its threshold. Merry's `dtparam=audio=on` shares the PWM block with GPIO 18; nothing uses analogue audio on a headless node, so this is expected to be harmless but is unverified.

### Wiring a 3-pin fan with no control wire

A 3-pin fan (supply, ground, tach) has no PWM input, so its speed is changed by switching its supply through a transistor or MOSFET driven from the GPIO pin:

1. Fan supply (red) to the supply rail, **not** through the GPIO.
2. Fan ground (black) to the **drain** of an N-channel logic-level MOSFET (or the collector of an NPN transistor); the source (emitter) goes to ground.
3. GPIO pin to the gate (base) through a resistor, about 220 ohm to 1 kohm for a MOSFET or 1 kohm for a transistor, with a 10 kohm pull-down from gate to ground so the fan is off while the Pi boots.
4. A flyback diode across the fan (cathode to supply) if it is a brushed or large fan.
5. The tach wire (yellow) is not connected: none of the overlays read it.

**Voltage:** a 5 V fan can take its supply from the Pi's 5 V pin (mind its current). A **12 V fan needs its own 12 V supply** and a MOSFET rated for it, with the grounds joined; never feed 12 V to the Pi or to a GPIO. The GPIO is 3.3 V, so use a logic-level MOSFET.

**Verify once:** with the fan configured and the node rebooted, load the CPU (`stress-ng --cpu 4`, if installed, or a few busy loops) and watch `make check-fan` and the sound of the fan as the temperature crosses each threshold. Software PWM may make a fan hum or whine; use a hardware-PWM pin on `merry`, or a different fan.

### Known unknowns (confirm on the first real deploy)

The exact `pwm-fan` pin parameter (`fan_gpio_<pin>`), the PWM frequency of the overlays, whether both operating systems use `/boot/firmware/config.txt`, the thermal cooling-device names `check-fan` matches, and how a given fan behaves at low duty cycles are unverified. On `ub-friend-blue` the overlays directory holds a `.bak` copy of **every** overlay (350 files, not just the fan ones), which looks like a firmware package update's backup. The role ignores them and `check-fan` only counts them.

## Traefik Network Subnet

The base stack pins the `traefik` Docker network to `172.18.0.0/16`. The file pins only the subnet; the gateway, the host's address on the bridge, is `172.18.0.1` on merry today. The home stack's Traefik route, its UFW rule and Home Assistant's trusted proxies use these addresses, so they must not depend on what Docker picked when the network was first created.

### Does Compose recreate the network?

**Yes**, on the first deploy of the pinned file. Compose stamps each network it creates with a `com.docker.compose.config-hash` label, a hash of the whole network definition (`ipam` included). When the hash in the file differs from the label on the live network, `docker compose up` stops the base project's containers on it, disconnects them, removes the network and creates it again. Checked in the Compose source, not by running it: `pkg/compose/reconcile.go` (`reconcileNetworks`, `planRecreateNetworks`) and `internal/confighash/hash.go` at v5.8.0 (merry), `pkg/compose/create.go` (`removeDivergedNetwork`) at v5.0.2 (ub-friend-blue). A network with no hash label would be left alone, but both nodes' networks carry one (read on 2026-12-05).

Two Docker refusals follow from that (inferred from Docker's behaviour, not observed here), and the rollout below avoids both. Each would fail the deploy **after** the base containers were already stopped, leaving Traefik, Postgres and Redis down:

- **Other projects' containers on the network.** Compose only stops and disconnects its own project's containers, and Docker refuses to remove a network with active endpoints. On merry every app container (the apps stack uses `traefik` as an external network) is attached, so the apps stack must be taken down first.
- **Another network holding the subnet.** On ub-friend-blue the `traefik` network is `172.19.0.0/16`, because a stale, empty `base_default` network (left by Compose 2.39.4 in October 2025) holds `172.18.0.0/16`. Docker refuses to create a network whose subnet overlaps another, so `base_default` must be removed first. The standby's subnet then changes from `.19` to `.18`.

What restarts: on merry, the base containers (stopped and reconnected, not recreated, in Compose v5.8.0) and every app container (removed by `down` and recreated by the apps deploy; their data is bind-mounted under the app data path, so nothing is lost). On ub-friend-blue, the base containers (recreated in Compose v5.0.2). Until a node is rolled out, every base deploy there (`make deploy-base`, `make failover`) recreates the network, so do this before the next routine deploy.

### Rollout (owner-run, one node at a time, at a quiet time)

`make deploy-base` deploys to every RPi node at once; use the per-node commands below instead.

1. **Preview.** Check mode shows the change to `compose.yml` but cannot show the recreate: the copy task writes nothing in check mode, so Compose's dry run still reads the node's old file. Expect the `compose.yml` diff to add the `ipam` lines; that check-mode run of this playbook works end to end is unverified (it has not been run against a node).

   ```bash
   ansible-playbook -i inventory/hosts.ini ansible/site.yml --tags base --limit rpi-home --check --diff --ask-vault-pass
   ```

2. **merry (rpi-home).** Take the apps stack down, deploy base, then deploy apps:

   ```bash
   ssh homelab@merry "cd /opt/stacks/apps && docker compose down"
   ansible-playbook -i inventory/hosts.ini ansible/site.yml --tags base --limit rpi-home --ask-vault-pass
   make deploy-apps target=rpi-home
   ```

3. **ub-friend-blue (rpi-friend).** Remove the stale network (Docker refuses if a container still uses it), preview as in step 1 with `--limit rpi-friend`, then deploy base:

   ```bash
   ssh homelab@ub-friend-blue "docker network rm base_default"
   ansible-playbook -i inventory/hosts.ini ansible/site.yml --tags base --limit rpi-friend --ask-vault-pass
   ```

4. **Confirm**, on each node:

   ```bash
   ssh homelab@merry "docker network inspect traefik --format '{{json .IPAM.Config}} {{range .Containers}}{{.Name}} {{end}}'"
   # expect [{"Subnet":"172.18.0.0/16","Gateway":"172.18.0.1"}] and traefik, postgres-base, redis-base (plus the apps on merry)
   make check-health HOST=rpi-home
   make check-urls HOST=rpi-home
   ```

If a deploy fails part-way, the base containers may be stopped: read the error, fix its cause (an attached container or an overlapping network, `docker network ls`), and run the same deploy again.

## Failover

`make failover` makes the standby the active node. The active node is tracked locally in `.active-node` (`rpi-home` or `rpi-friend`); failover always switches to the other node, so running it again switches back.

What it does, in order:

1. Restores the active node's latest backup set onto the other node (unless `SKIP_RESTORE=true`)
2. Writes `APPS_ENABLED=true` to the new node's `/opt/stacks/env/local.env`
3. Deploys the base stack, then the apps stack, to the new node
4. Updates `.active-node`
5. Stops the stacks on the old node (unless `STOP_OLD_ACTIVE=false`)

| Situation | Command |
| --- | --- |
| Planned switch with the latest data | `make failover` |
| Planned switch, data already in sync (much faster) | `make failover SKIP_RESTORE=true` |
| Old node is down or unreachable | `make failover STOP_OLD_ACTIVE=false` |
| Testing, keep both nodes running | `make failover SKIP_RESTORE=true STOP_OLD_ACTIVE=false` |

If the automatic failover fails part-way, the same steps by hand:

```bash
make restore-latest HOST=rpi-friend FROM=rpi-home
ssh homelab@ub-friend-blue "grep -q '^APPS_ENABLED=true' /opt/stacks/env/local.env || echo 'APPS_ENABLED=true' >> /opt/stacks/env/local.env"
make deploy-base
make deploy-apps target=rpi-friend
echo "rpi-friend" > .active-node
```

The restore overwrites the deployed compose and `.env` files with the backup's copies; run `make deploy-base` again afterwards (see the gotchas in `CLAUDE.md`).

---

## Service Management

### Starting/Stopping Services

```bash
# Stop all apps (for maintenance)
ssh homelab@merry "cd /opt/stacks/apps && docker compose down"

# Start apps
ssh homelab@merry "cd /opt/stacks/apps && docker compose up -d"

# Restart specific service
ssh homelab@merry "docker restart mealie"

# Stop specific service
ssh homelab@merry "cd /opt/stacks/apps && docker compose stop mealie"
```

### Updating Services

```bash
# Update all services on primary node
ssh homelab@merry "cd /opt/stacks/apps && docker compose pull"
ssh homelab@merry "cd /opt/stacks/apps && docker compose up -d"

# Update specific service
ssh homelab@merry "cd /opt/stacks/apps && docker compose pull mealie"
ssh homelab@merry "cd /opt/stacks/apps && docker compose up -d mealie"

# Or use Ansible (recommended - ensures config consistency)
make deploy-apps target=rpi-home
```

### Adding New Services

1. Edit `stacks/apps/compose.yml` on management machine
2. Add service configuration
3. Update `env/secrets.env` if needed
4. Deploy using Ansible:

```bash
make deploy-apps target=rpi-home
```

### Removing Services

1. Remove service from `stacks/apps/compose.yml`
2. Deploy changes:

```bash
make deploy-apps target=rpi-home
```

3. Clean up volumes (optional):

```bash
ssh homelab@merry "docker volume rm apps_<service>_data"
```

---

## Monitoring

### Container Health

```bash
# Check all containers
ssh homelab@merry "docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'"

# Check resource usage
ssh homelab@merry "docker stats --no-stream"

# Check for unhealthy containers
ssh homelab@merry "docker ps --filter 'health=unhealthy'"
```

### System Resources

```bash
# CPU and memory usage
ssh homelab@merry "top -bn1 | head -n 20"

# Disk usage
ssh homelab@merry "df -h"

# Network connections
ssh homelab@merry "netstat -tlnp"

# Temperature (Raspberry Pi)
ssh homelab@merry "vcgencmd measure_temp"
```

### Tailscale Status

```bash
# Check Tailscale connection
ssh homelab@merry "tailscale status"

# Check Tailscale IP
ssh homelab@merry "tailscale ip -4"

# Ping other nodes via Tailscale
ssh homelab@merry "tailscale ping rpi-friend"
```

### Database Health

```bash
# Check PostgreSQL
ssh homelab@merry "docker exec postgres-base psql -U postgres -c '\l'"

# Check database sizes
ssh homelab@merry "docker exec postgres-base psql -U postgres -c \"SELECT pg_database.datname, pg_size_pretty(pg_database_size(pg_database.datname)) AS size FROM pg_database;\""

# Check Redis
ssh homelab@merry "docker exec redis-base redis-cli PING"
ssh homelab@merry "docker exec redis-base redis-cli INFO memory"
```

---

## Maintenance

### Docker Cleanup

```bash
# Remove unused containers, networks, images
ssh homelab@merry "docker system prune -a -f"

# Remove unused volumes ( be careful!)
ssh homelab@merry "docker volume prune -f"

# View disk space before and after
ssh homelab@merry "docker system df"
```

### Log Rotation

```bash
# Check log sizes
ssh homelab@merry "du -sh /var/lib/docker/containers/*/*-json.log"

# Rotate Docker logs (configure in daemon.json)
ssh homelab@merry "sudo nano /etc/docker/daemon.json"
# Add:
# {
#   "log-driver": "json-file",
#   "log-opts": {
#     "max-size": "10m",
#     "max-file": "3"
#   }
# }

# Restart Docker daemon
ssh homelab@merry "sudo systemctl restart docker"
```

### Database Maintenance

```bash
# Vacuum PostgreSQL databases
ssh homelab@merry "docker exec postgres-base psql -U postgres -c 'VACUUM ANALYZE;'"

# Optimize Redis memory
ssh homelab@merry "docker exec redis-base redis-cli BGREWRITEAOF"
```

### Security Audits

```bash
# Check for outdated Docker images
ssh homelab@merry "docker images --format 'table {{.Repository}}\t{{.Tag}}\t{{.CreatedAt}}'"

# Update Docker daemon
ssh homelab@merry "sudo apt update && sudo apt install docker-ce docker-ce-cli"

# Check SSH security
ssh homelab@merry "sudo grep -E '(PermitRootLogin|PasswordAuthentication)' /etc/ssh/sshd_config"

# Review UFW rules
ssh homelab@merry "sudo ufw status verbose"
```

---

## Troubleshooting

### Service Won't Start

```bash
# Check logs
ssh homelab@merry "docker logs <service-name>"

# Check configuration
ssh homelab@merry "cd /opt/stacks/apps && docker compose config"

# Verify environment variables
ssh homelab@merry "docker exec <service-name> env"

# Check port conflicts
ssh homelab@merry "netstat -tlnp | grep <port>"
```

### Database Connection Issues

```bash
# Check if database is running
ssh homelab@merry "docker ps | grep postgres"

# Test database connection
ssh homelab@merry "docker exec postgres-base psql -U postgres -c 'SELECT 1;'"

# Check database logs
ssh homelab@merry "docker logs postgres-base"

# Restart database
ssh homelab@merry "docker restart postgres-base"
```

### Network Issues

```bash
# Check Tailscale connectivity
ssh homelab@merry "tailscale status"

# Restart Tailscale
ssh homelab@merry "sudo systemctl restart tailscaled"

# Check Docker network
ssh homelab@merry "docker network inspect apps_default"

# Check firewall
ssh homelab@merry "sudo ufw status"
```

### Disk Space Issues

```bash
# Find large files
ssh homelab@merry "du -h / | sort -rh | head -n 20"

# Clean Docker
ssh homelab@merry "docker system prune -a --volumes -f"

# Clean apt cache
ssh homelab@merry "sudo apt clean"

# Clean journal logs
ssh homelab@merry "sudo journalctl --vacuum-time=7d"
```

### Performance Issues

```bash
# Check system load
ssh homelab@merry "uptime"

# Check memory usage
ssh homelab@merry "free -h"

# Check disk I/O
ssh homelab@merry "iostat -x 1 5"

# Check for OOM kills
ssh homelab@merry "dmesg | grep -i 'killed process'"

# Restart services to clear memory
ssh homelab@merry "cd /opt/stacks/apps && docker compose restart"
```

---

## Emergency Procedures

### Complete System Failure

See [DISASTER-RECOVERY.md](DISASTER-RECOVERY.md) for full procedures.

Quick recovery:

```bash
# 1. Deploy base services to standby node
make failover

# 2. Restore data from backup
make restore-latest HOST=rpi-friend

# 3. Verify services
ssh homelab@ub-friend-blue "docker ps"
```

### Data Corruption

```bash
# 1. Stop affected service
ssh homelab@merry "docker stop <service>"

# 2. Restore from backup
make restore-latest HOST=rpi-home

# 3. Restart service
ssh homelab@merry "docker start <service>"
```

### Lost Access

If you lose SSH access:

1. Connect to node physically (keyboard + monitor)
2. Login as `homelab` user
3. Check SSH service: `sudo systemctl status ssh`
4. Check firewall: `sudo ufw status`
5. Re-add SSH keys if needed

---

## Maintenance Schedule

### Daily

-  Automated backups run (no action needed)
- 👁 Quick health check if desired

### Weekly

-  Check backup logs
-  Review disk space
-  Update system packages

### Monthly

-  **Test backup restoration** (critical!)
-  Apply security updates
-  Review logs for errors
-  Prune old backups
-  Database maintenance

### Quarterly

-  Full security audit
-  Review service usage
-  Update documentation
-  Test disaster recovery procedures

### Annually

-  Hardware inspection
-  Cable management
-  Review and update passwords
-  Full DR drill

---

## Additional Resources

- [DISASTER-RECOVERY.md](DISASTER-RECOVERY.md) - Emergency procedures
- [TESTING.md](TESTING.md) - Testing scenarios
- [TROUBLESHOOTING.md](TROUBLESHOOTING.md) - Detailed troubleshooting
- [SETUP.md](SETUP.md) - First-time setup
