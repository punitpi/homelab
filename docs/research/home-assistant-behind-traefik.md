# Research: Home Assistant in a container behind the existing Traefik

Ticket: #30 (map #26). Researched 2026-12-05 against Home Assistant 2026.12.0, Traefik v3.6 (docs), Docker Engine 29.10.0 as running on merry, Tailscale 1.104.7 as running on merry.

Each claim is marked **verified** (with source), **probed** (measured on merry, read-only), **inferred** (follows from verified facts but not tested), or **unverified**.

## Answer in brief

- Run Home Assistant with `network_mode: host`, the documented container install. It is not on the `traefik` Docker network, so it cannot be routed by Docker labels the way the other apps are. Route it with a file-provider router in `stacks/base/traefik-config/` that points at the host's address on the `traefik` bridge, `http://172.18.0.1:8123`.
- This route does not work today. UFW drops traffic from the Traefik container to host ports. Only port 22 gets through. A UFW allow rule for TCP 8123 from the `traefik` subnet is needed, and nothing in the repo manages UFW rules on the RPi nodes yet.
- Home Assistant must trust Traefik as a proxy (Trust X-Forwarded-For plus Trusted proxies). Without that, every request through Traefik gets HTTP 400. Since 2026.8 these settings live in the UI (stored in `.storage/http`). The `http:` YAML block is imported once and then ignored, and the YAML path breaks in 2027.2.0. WebSockets need no Traefik configuration.
- Host networking puts Home Assistant behind UFW, unlike Docker-published ports. Over Tailscale, 8123 is reachable directly. From the LAN it is blocked by default. That fits the Tailscale-only rule, and it is stricter than the other apps.
- Home Assistant can run bridged for this device set: Zigbee goes through MQTT, and the WiZ bulb can be added by IP. Bridged, it loses LAN auto-discovery and WiZ push updates (it polls every 15 s instead). The Matter server needs host networking regardless, so Matter keeps the container-to-host firewall problem either way.

## 1. How the repo routes today

- Traefik `v3.6` runs on the `traefik` bridge network. It uses the Docker provider (`exposedbydefault=false`, `network=traefik`) and the file provider (`--providers.file.directory=/config`, watched, mounted from `stacks/base/traefik-config`). There is one cert resolver, `cloudflare` (DNS challenge). Ports 80 and 443 are published on `0.0.0.0`. Source: `stacks/base/compose.yml`.
- Apps join the `traefik` network and set `traefik.http.routers.<name>.{rule,entrypoints,tls.certresolver}` and `...services.<name>.loadbalancer.server.port` labels. Source: `stacks/apps/compose.yml`.
- The `traefik` network has no `ipam` block, so Docker picked the subnet. **Probed:** `docker network inspect traefik` shows subnet `172.18.0.0/16`, gateway `172.18.0.1`, interface `br-8083f44b5801`. `docker0` is `172.17.0.1/16` (down, no containers). merry has no `/etc/docker/daemon.json`, and Docker's firewall backend is `iptables` (on `xtables-nft-multi`).
- The file provider holds only `middlewares.yml` (`secure-headers`).

## 2. Home Assistant container: what the docs prescribe

- **Verified** ([HA Linux install](https://www.home-assistant.io/installation/linux)): the Compose example uses `ghcr.io/home-assistant/home-assistant:stable`, `network_mode: host`, `privileged: true`, `restart: unless-stopped`, `/PATH:/config` and `/run/dbus:/run/dbus:ro`. The UI is at `http://<host>:8123`. The page tells you to allow incoming TCP 8123 in the host firewall. It also says D-Bus is only needed for Bluetooth. It gives no reason for host networking or for `privileged`, and says nothing about running without them.
- **Inferred:** for this device set (no Bluetooth, and Zigbee through Zigbee2MQTT rather than a USB stick on HA), Home Assistant needs neither `privileged` nor `/run/dbus`. Deciding to drop them is for #31.

## 3. Routing `ha.igh.one` to a host-networked container

### Two ways Traefik can reach a host-network service

1. **Docker labels on the HA container.** **Verified** ([Traefik Docker provider, "Host networking"](https://doc.traefik.io/traefik/reference/install-configuration/providers/docker/)): for a host-networked container, Traefik resolves the host by looking up `host.docker.internal`, then `host.containers.internal`, and falls back to `127.0.0.1`. **Probed:** the Traefik container has no `host.docker.internal` entry in `/etc/hosts`, so this would fall back to `127.0.0.1`, which is Traefik itself. Making it work needs an `extra_hosts` entry on Traefik. **Verified** ([dockerd reference](https://docs.docker.com/reference/cli/dockerd/)): `host-gateway` "resolves to the IPv4 address of the default bridge", which on merry is `docker0`, `172.17.0.1`.
2. **File provider (recommended).** **Verified** ([Traefik file provider](https://doc.traefik.io/traefik/reference/install-configuration/providers/others/file/), [HTTP router reference](https://doc.traefik.io/traefik/reference/routing-configuration/http/routing/router/)): a file-provider router takes `rule`, `entryPoints`, `middlewares`, `service` and `tls.certResolver`, and a service takes `loadBalancer.servers[].url`. The repo already watches this directory.

The file provider is the better fit:
- It puts the HA route in plain sight next to `middlewares.yml`.
- It needs no change to the Traefik container.
- It does not depend on Traefik's host-lookup fallback.

### Which host address

- `172.18.0.1` is the host's address on the network Traefik already sits on. Traffic to it stays on that bridge. HA (listening on all interfaces) sees the Traefik container's `172.18.0.x` address as the peer, because the traffic is routed, not NATed. **Inferred** from how the bridge works. HA's error log names the peer if this is wrong (see section 4).
- Do not use the Tailscale IP (`100.77.112.37`). It can change when the node is re-registered (the Nov 2026 rebuild registered a new Tailscale device, `merry`).
- `host.docker.internal` via `host-gateway` (`172.17.0.1`) also works. However, the source address HA sees is still Traefik's `172.18.0.x` (**inferred**), so it does not remove the dependence on the `traefik` subnet.

### The subnet dependency

**Not pinned.** Three things would hang off `172.18.0.0/16`: the service URL, the UFW rule (section 5) and HA's trusted proxies. The `traefik` network takes whatever subnet Docker hands out when it is created. On a rebuild, or after `docker network rm`, it can come back as a different subnet. The route would then fail (Traefik cannot connect, or HA returns 400) with nothing pointing at the cause.

- **Recommendation:** pin the subnet and gateway under `networks.traefik.ipam.config` in `stacks/base/compose.yml`, keeping the current `172.18.0.0/16` and `172.18.0.1`.
- **Optional hardening:** give Traefik a fixed `ipv4_address` (for example `172.18.0.2`). Then trust only that /32 in HA and in UFW. Otherwise any container on `traefik` (every app) can reach `:8123` and set `X-Forwarded-For`.
- **Unverified:** whether `docker compose` accepts an `ipam` block added to an existing network or demands that the network be recreated. Recreating it means stopping every container on it, base and apps. #31 decides how to roll this out.

### Traefik behaviour HA relies on

- **Verified** ([Traefik v3.4 WebSocket guide](https://doc.traefik.io/traefik/v3.4/user-guides/websocket/); that page is for v3.4, and I found no v3.6-specific change): "Traefik supports WebSocket and WebSocket Secure (WSS) out of the box." HA's frontend uses a WebSocket at `/api/websocket`, and no middleware is needed for it.
- **Verified** ([Traefik entrypoints reference](https://doc.traefik.io/traefik/reference/install-configuration/entrypoints/)): Traefik appends the client address to `X-Forwarded-For` unless `notAppendXForwardedFor` is set. So HA always receives that header through Traefik and must trust the proxy.

### Proposed file

`stacks/base/traefik-config/home-assistant.yml` (sketch, not tested):

```yaml
http:
  routers:
    home-assistant:
      rule: "Host(`ha.igh.one`)"
      entryPoints: [websecure]
      service: home-assistant
      tls:
        certResolver: cloudflare
  services:
    home-assistant:
      loadBalancer:
        servers:
          - url: "http://172.18.0.1:8123"
```

- The file provider does not expand `${DOMAIN}`. The host is literal here, unlike in the Compose labels. If it must follow `DOMAIN`, Ansible can template this file.
- Leave `secure-headers` off at first. Its `frameDeny` adds nothing HA needs, and HA already sends `X-Frame-Options` by default (`use_x_frame_options`, default true, `homeassistant/components/http/__init__.py` at 2026.12.0).

## 4. Home Assistant settings behind a reverse proxy

- **Verified** ([HA http integration](https://www.home-assistant.io/integrations/http/)): "When using a reverse proxy, turn on **Trust X-Forwarded-For** and add the proxy to **Trusted proxies**. Requests from reverse proxies are blocked if these options are not set." A CIDR must use the network address (for example `172.18.0.0/16`). These settings sit under **Settings > System > Network**, in the HTTP server section.
- **Verified** (source, [`http/forwarded.py` at 2026.12.0](https://github.com/home-assistant/core/blob/2026.12.0/homeassistant/components/http/forwarded.py)):
  - If a request carries `X-Forwarded-For` while `use_x_forwarded_for` is off, HA logs "A request from a reverse proxy was received from <ip>, but your HTTP integration is not set-up for reverse proxies" and returns HTTP 400.
  - If the peer is not in `trusted_proxies`, HA logs "Received X-Forwarded-For header from an untrusted proxy <ip>" and returns HTTP 400.
  - Both logs name the peer IP, which is how to confirm the address Traefik connects from.
- **Verified** (source, [`http/config.py` at 2026.12.0](https://github.com/home-assistant/core/blob/2026.12.0/homeassistant/components/http/config.py), [`strings.json`](https://github.com/home-assistant/core/blob/2026.12.0/homeassistant/components/http/strings.json); also [2026.8 release notes](https://www.home-assistant.io/blog/2026/08/05/release-20268)):
  - The http config is now stored in `.storage/http` (storage key `http`, version 3).
  - An `http:` block in `configuration.yaml` is migrated once, on the first start that finds it. After that it is ignored, with a repair issue ("HTTP YAML configuration is ignored after migration").
  - All the YAML deprecation issues carry `breaks_in_ha_version="2027.2.0"`.
  - With no YAML present, the store is the source of truth from the first boot.
- **Inferred** (from the above): on a new install no proxy is trusted, so `https://ha.igh.one` returns 400 until the proxy settings are made. There are two ways in:
  - **(a) Recommended:** onboard over Tailscale at `http://100.77.112.37:8123` (or `http://merry:8123`), then set Trust X-Forwarded-For on and Trusted proxies to the Traefik address or subnet under Settings > System > Network. This is a one-off manual step, and the result is kept in `.storage/http` and backed up with `/config` (relevant to #35).
  - **(b)** Seed `configuration.yaml` with `http: {use_x_forwarded_for: true, trusted_proxies: [172.18.0.0/16]}` before the first start. It is imported once, and then the block should be removed. This stops working at 2027.2.0, and an Ansible template that keeps writing the block would leave a permanent repair warning.
- Settings not needed: `server_port` (8123 is the container default when there is no Supervisor, per `SERVER_PORT` in `config.py`) and `server_host` (leave empty to listen on all interfaces; UFW does the filtering, see section 5).
- **Low-trust context only:** [community thread](https://community.home-assistant.io/t/http-yaml-deprecation-how-to-access-new-install-behind-proxy/1021476) on the fresh-install lockout. It is not an official answer; its fix is to edit `.storage/http` offline.

## 5. What host networking means for the firewall on merry

### How the layers interact

- **Verified** ([Docker packet filtering and firewalls](https://docs.docker.com/engine/network/packet-filtering-firewalls/)): published container ports are diverted in the `nat` table "before it reaches the `INPUT` and `OUTPUT` chains that ufw uses". That is why `SECURITY.md` says the other apps' ports are reachable from the LAN despite UFW. The same page says "No rules are created for `ipvlan`, `macvlan` or `host` networking".
- **Verified** ([Docker host network driver](https://docs.docker.com/engine/network/drivers/host/)): in host mode, `-p` and `ports:` are ignored ("Published ports are discarded when using host network mode").
- **Inferred:** a host-networked HA is an ordinary host listener, so UFW's INPUT rules apply to it in full. This is the opposite of the other apps.
- **Verified** (Tailscale source, [`util/linuxfw/iptables_runner.go` at v1.90.0](https://github.com/tailscale/tailscale/blob/v1.90.0/util/linuxfw/iptables_runner.go), `addBase4`): tailscaled installs a `ts-input` chain with `-i tailscale0 -j ACCEPT` and hooks it into `INPUT`. (merry runs 1.104.7; I read v1.90.0 source and did not re-check it at 1.104.7.)

### Probes (read-only TCP connects, 2026-12-05)

| From | To | Result |
| --- | --- | --- |
| Mac over Tailscale | `100.77.112.37:111` (rpcbind, a plain host listener, no UFW allow known) | open |
| Mac over Tailscale | `100.77.112.37:22` | open |
| Traefik container | `172.18.0.1:22` | open |
| Traefik container | `172.18.0.1:111` | dropped (4 s timeout, not refused) |
| Traefik container | `172.17.0.1:111` | dropped |
| Traefik container | `100.77.112.37:111` | dropped |
| Traefik container | `172.18.0.1:443` | dropped |

These match UFW default-deny on INPUT: SSH is allowed, and everything over `tailscale0` is accepted by `ts-input`. Container-to-host traffic arrives on `br-8083f44b5801`, so it falls to UFW's default deny.

### Consequences

1. **A UFW rule is required for the route.** Something like `ufw allow proto tcp from 172.18.0.0/16 to any port 8123` (or `from 172.18.0.2` if Traefik gets a fixed IP).
   - Match on source address, not the `br-…` interface name, which changes whenever the network is recreated.
   - **Probed/verified:** the repo manages no UFW rules for the RPi nodes. They come only from `scripts/bootstrap.sh` (deny incoming, allow ssh, 51820/udp, 41641/udp). The only `ufw_rules` variable is in `inventory/host_vars/cloud-vm.yml`. Where this rule lives (an Ansible task in the common role or a new HA role, or `bootstrap.sh`) is for #31. Applying it needs sudo, so the owner runs it.
2. **Port 8123 is reachable over Tailscale directly** (inferred from the `ts-input` rule and the port-111 probe). This is plain HTTP inside WireGuard. It is the bootstrap path in section 4(a), and the direct path also skips Traefik. Tailscale ACLs are the place to restrict it, if wanted.
3. **Port 8123 is not reachable from the home LAN** (inferred from default-deny and the HA docs' instruction to open it; I did not test from a LAN device). This matches the Tailscale-only rule and is stricter than the other apps.
4. **LAN-initiated traffic to HA is filtered by UFW.** This matters for discovery and push:
   - **Verified (upstream, not merry's copy)** ([ufw `conf/before.rules`](https://git.launchpad.net/ufw/plain/conf/before.rules)): stock UFW accepts `RELATED,ESTABLISHED`, mDNS multicast (`224.0.0.251:5353`) and SSDP multicast (`239.255.255.250:1900`) on input. **Unverified on merry:** `/etc/ufw/before.rules` (dated Jan 2025, likely the package default) and `/etc/ufw/after.rules` (modified 22 Nov 2026) are root-only, and I could not read them.
   - **WiZ push.** **Verified** (source, [pywizlight 0.6.7 `push_manager.py`](https://github.com/sbidy/pywizlight/blob/v0.6.7/pywizlight/push_manager.py)): HA registers its source IP with the bulb as `phoneIp` and listens on UDP 38900. **Unverified:** whether the bulb's pushes count as conntrack-ESTABLISHED or as new flows. If they are new flows, UFW drops them. HA then still polls every 15 s (**verified**, `wiz/coordinator.py` `update_interval=timedelta(seconds=15)` at 2026.12.0). The fix, if wanted, is `ufw allow proto udp from 192.168.0.0/24 to any port 38900`.
   - **Matter.** Section 6 and #29: the Matter server will need its own inbound rules (**unverified** which ports).
5. **Mosquitto (for #36).** **Inferred:** a host-networked HA can reach a Mosquitto that publishes `127.0.0.1:1883` over loopback with no UFW change. Postgres and Redis are already reached the same way.

## 6. Can Home Assistant run without host networking for this device set?

Yes. Bridged on the `traefik` network, it would use labels like every other app, need no UFW rule and no proxy subnet pinning, and not expose 8123 on the tailnet. What each device family needs:

| Devices | Bridged HA | Notes |
| --- | --- | --- |
| Sonoff Type F plugs, ZBT TRV Gen2 | works | They reach HA through Zigbee2MQTT and MQTT, which are container-to-container. |
| Philips WiZ bulb | works, degraded | **Verified:** the config flow accepts a host IP (`wiz/config_flow.py`, `CONF_HOST`). Discovery is broadcast (`async_discover_devices`) plus DHCP matchers (`wiz/manifest.json`). **Inferred:** neither reaches a bridged container, and push registration would advertise the container's `172.18.x` address, so HA falls back to the 15 s poll. The bulb needs a DHCP reservation. |
| Ledvance bulbs over Matter | depends on the Matter server | **Verified** ([python-matter-server docker docs](https://github.com/home-assistant-libs/python-matter-server/blob/main/docs/docker.md)): the server container uses host networking, "Required for mDNS to work correctly". HA talks to it over a WebSocket ([HA Matter docs](https://www.home-assistant.io/integrations/matter/)). A bridged HA reaching a host-networked Matter server is container-to-host traffic, the same UFW problem as section 5. Port and path are **unverified** here; see #29. |

Bridged HA also loses, generally:
- **Inferred:** zeroconf/mDNS, SSDP and DHCP discovery. Docker bridges do not carry LAN multicast or broadcast into the container. I found no Docker or HA page that states this outright, so treat it as **unverified**.
- **Inferred:** Bluetooth, which is not in this device set.

Future Sonoff devices are Zigbee, so they are unaffected.

## Recommended shape

1. **Home Assistant** with `network_mode: host`, image pinned per #33, `/config` under `APPDATA_PATH`. Leave out `privileged` and `/run/dbus` unless Bluetooth is added (decision for #31).
2. **Pin the `traefik` network** in `stacks/base/compose.yml` (`ipam.config: [{subnet: 172.18.0.0/16, gateway: 172.18.0.1}]`). Optionally give Traefik `ipv4_address: 172.18.0.2`. #31 must work out a safe rollout, since the network may have to be recreated.
3. **Route:** add `stacks/base/traefik-config/home-assistant.yml` as in section 3, with service URL `http://172.18.0.1:8123`, entrypoint `websecure` and cert resolver `cloudflare`. Add no WebSocket configuration.
4. **Firewall:** allow `tcp/8123` from `172.18.0.0/16` (or the Traefik /32), managed by Ansible rather than by hand. Optionally allow `udp/38900` from `192.168.0.0/24` for WiZ push. No rule is needed for Tailscale access.
5. **HA http settings:**
   - Trust X-Forwarded-For: on. Trusted proxies: `172.18.0.0/16` (or the Traefik /32).
   - Set them in the UI during onboarding over `http://merry:8123` on Tailscale. Do not use YAML (deprecated, breaks at 2027.2.0).
   - They persist in `.storage/http`, which the `/config` backup must include (#35).
6. **Check after deploy:** `https://ha.igh.one` loads and the frontend stays connected (WebSocket). The HA log has no "untrusted proxy" lines, and if it does, they name the peer IP to trust.

## Owner checks (need sudo)

- `sudo ufw status verbose` and `sudo cat /etc/ufw/after.rules`: confirm there are no extra rules (after.rules was modified on 22 Nov 2026) that would change the analysis above.
- `sudo iptables -S ts-input`: confirms the Tailscale accept rule on merry's 1.104.7.
