# Homelab

Self-hosted apps on a small set of machines at home, with encrypted off-site backups and a standby ready to take over.

## Nodes

**Node**:
A machine managed by this repo, such as a Raspberry Pi or the optional cloud VM.
_Avoid_: host, server, box, device

**Node name**:
The name a node has in the inventory, such as `rpi-home`. It identifies the node everywhere in this repo, including where its backups are kept.
_Avoid_: hostname (that is a different thing), inventory name

**Hostname**:
The name the node's operating system and Tailscale use, such as `merry`. It can change when a node is rebuilt, while the node name stays the same.
_Avoid_: node name, Tailscale name (same thing; say hostname)

**Primary**:
The node that normally runs the apps.
_Avoid_: main node, home node

**Standby**:
A node that runs only the base stack and can take over the apps from the primary.
_Avoid_: backup node (a backup is data, not a node), secondary, friend node

**Active node**:
The node currently running the apps. It is the primary until a failover makes it the standby.
_Avoid_: current node, live node

**Failover**:
Making the standby the active node, by restoring the active node's latest backup onto it and starting the apps there.
_Avoid_: promotion, switchover

## Stacks

**Stack**:
A named group of containers deployed together to a node: base, apps, home or cloud.
_Avoid_: service, project, deployment

**Base stack**:
The stack every Raspberry Pi node runs: reverse proxy, database and cache.

**Apps stack**:
The stack of user-facing apps, run only on the active node.

**Home stack**:
The home-automation containers (Home Assistant, Zigbee2MQTT, the Mosquitto MQTT broker and the Matter server), run only on the node that holds the Zigbee coordinator. Enabled per node in the inventory (`home_stack_enabled`), independent of the active node: a failover never moves it.
_Avoid_: home automation stack, HA stack, smart-home stack

## Hardware

**Fan profile**:
A node's declared fan behaviour: control mode, the GPIO pin driving the fan, and its cooling steps. Held per node in the inventory.
_Avoid_: fan config, fan curve (the curve is the cooling steps)

**Cooling step**:
One temperature threshold with the fan speed to run at once it is reached, and a hysteresis so the fan does not flap around it. A profile has up to four.
_Avoid_: fan level, trip point

## Backups

**Backup set**:
One timestamped copy of a node's stacks, app data and database dumps, stored off-site under its node name.
_Avoid_: snapshot, backup (when the single copy is meant), archive

**With-media backup set**:
A backup set that also includes media files. It is kept apart from the normal backup sets and does not count toward retention.

**Retention**:
The rule deciding which backup sets are kept and which are deleted.
_Avoid_: rotation, cleanup, pruning policy

**Status record**:
The small JSON file (`backup-status.json`) a completed backup run stores inside its backup set; a set without one never completed. The local copy, `last-backup.json`, describes the latest run on a node.
_Avoid_: manifest, log

**Protected set**:
A backup set marked `.protected`, so retention never deletes it. A restore protects the set it restored from.
_Avoid_: pinned backup, keeper

**Baseline**:
The first backup after a restore or rebuild, tagged in its status record as the start of a new history.
_Avoid_: first backup, reset backup

**Restore drill**:
A restore of a node's newest complete backup set into a scratch location, to check it is usable, without touching live data.
_Avoid_: restore test (the manual variant that restores to `/tmp` for inspection)

**Restore**:
Bringing a node's data back from a backup set onto a node, which may be a different node from the one that made it.
_Avoid_: recovery (recovery is the whole rebuild, of which restore is one step)

**Rebuild**:
Bringing a dead node back from a fresh operating system install to fully working, including a restore.
_Avoid_: reinstall, disaster recovery (as a step name)
