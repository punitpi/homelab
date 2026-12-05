# Research: connecting the Ledvance and WiZ Wi-Fi bulbs to Home Assistant

Ticket: #29 (map #26). Researched 2026-12-05 against Home Assistant 2026.12.0. Nothing was run on merry.

Every claim is tagged **[verified]** with its source, **[inference]** (reasoned from verified facts, not stated by a source), or **[unverified]** (seen only in a search snippet or secondary site, or not checked).

## Answer

- **Ledvance: use the built-in Matter integration, sharing each bulb from Apple Home (multi-admin).** This needs a separate Matter server container. Nothing goes through the cloud, and Apple Home keeps working alongside Home Assistant.
- **Matter server: `ghcr.io/matter-js/matterjs-server`, pinned to `1.6.1`.** python-matter-server is archived and 8.1.2 is its last release. Run it with host networking, with IPv6 enabled on merry's LAN interface.
- **WiZ: use the built-in WiZ integration (local push, UDP).** In the WiZ app, set Security to "Allow local" and "Allow all controls". On newer firmware this setting is required, because Home Assistant 2026.12.0 cannot sign WiZ commands.
- **Spec-changing finding: UFW on merry filters host-network containers.** Both Home Assistant and the Matter server run with host networking, so merry's default-deny UFW applies to them. The bootstrap script sets that default. The spec needs a UFW allow rule scoped to the LAN interface (not to ports), plus higher conntrack UDP timeouts.
- **Backup-relevant finding: the Matter server's `/data` directory holds the Matter fabric credentials.** If it is lost, every bulb must be shared from Apple Home again. It belongs in the nightly backup next to Home Assistant's `/config`.

## Ledvance bulbs

### What the bulbs are

- Ledvance sells two Wi-Fi lines: SMART+ MATTER, and the older SMART+ WiFi. "SMART+ Matter products are not compatible with the old LEDVANCE SMART+ WiFi App." **[verified]** [Ledvance SMART+ Matter FAQ §2.1.1](https://www.ledvance.com/en-uk/home-lighting/services/faq/faq-for-smart-app_matter-products)
- The SMART+ MATTER products "are based on Matter over WiFi technology" (§1.2). They "can be used in any Matter system or Matter compatible App" (§1.2). "All Matter devices can communicate locally with each other. The cloud is optional." (§1.1) **[verified]** same FAQ
- Each SMART+ MATTER product supports up to 5 Matter fabrics (§2.1.2). Apple Home, Home Assistant and the SMART+ app together use 3. **[verified]** same FAQ
- LEDVANCE joined Works with Home Assistant in October 2026. Every certified LEDVANCE device "uses Matter with a Wi-Fi connection" and was tested with Home Assistant's Matter integration. The devices "operate locally without the need for cloud". **[verified]** [Home Assistant blog, 2026-10-13](https://www.home-assistant.io/blog/2026/10/13/ledvance-joins-works-with-home-assistant/)
- The Works with Home Assistant list contains many SMART+ MATTER bulbs, all "Matter over WiFi". Examples: Multicolor Classic A60 9W E27 (EAN 4099854461286), Classic A60 9W TW E27 (4099854528798), Filament Dimmable Classic A60 6W E27 (4099854530005), and Multicolor Spot PAR16 GU10 (4099854462191). **[verified]** [WWHA certified products, Ledvance/Osram filter](https://works-with.home-assistant.io/certified-products/?brand=ledvance-osram). The page was read in two parts. The bulb list in the doc is what the page returned for name keywords, so check the page directly for your EAN.
- Ledvance's product page for the "SMART+ MATTER Multicolor Classic A60 9W E27" lists "Network protocol: Matter over WiFi" and names Apple Home and Home Assistant as compatible. **[verified]** [Ledvance product page](https://www.ledvance.com/shortlink/4099854194825)
- A CSA certificate exists for "Ledvance Matter Classic A RGBW" (CSA23C06MAT41716-24, Wi-Fi transport, Matter 1.0, certified 2023-09-19). **[verified]** [CSA listing](https://csa-iot.org/csa_product/ledvance-matter-classic-a-rgbw-4/). How the CSA SKU (AC52854) maps to a retail EAN is **[unverified]**.
- The owner's bulbs are in Apple Home over Matter, so they are almost certainly SMART+ MATTER and not the old SMART+ WiFi line. **[inference]** A search snippet of a Ledvance FAQ said "The SMART+ WiFi Products are not compatible with Apple Home", but that page returned 404 and the current FAQ has no such sentence. **[unverified]**

### Does Home Assistant need the cloud or the SMART+ app?

- No, for control. Matter control is local (FAQ §1.1, HA blog above). **[verified]**
- Firmware updates are a different matter. "A firmware update to the latest version can be done by using the SMART+ app" (§2.1.3). Matter OTA is "still under development in most of the Matter systems and currently not available" (§1.1). **[verified]** same FAQ. Without the SMART+ app, the bulb firmware stays where it is. **[inference]**
- Home Assistant has no Ledvance-specific integration in 2026.12.0. The `homeassistant/components` tree has no `ledvance` or `osram` folder. **[verified]** [home-assistant/core at 2026.12.0](https://github.com/home-assistant/core/tree/2026.12.0/homeassistant/components). The only local route is Matter. The old Tuya-based SMART+ WiFi bulbs would need a community (HACS) integration; this was not researched, because the owner's bulbs are Matter.

### Sharing from Apple Home to Home Assistant (multi-admin)

Home Assistant's documented flow **[verified]** [HA Matter integration docs](https://www.home-assistant.io/integrations/matter/):

1. Prerequisites: the Matter integration is set up in Home Assistant, the Companion app is current, and the device is already in Apple Home.
2. In the Home Assistant Companion app, go to Settings > Connectivity > Matter > Add device.
3. Choose the option for a device that is already in use, then select Apple Home.
4. Follow the prompts. The device can then be controlled from both Home Assistant and Apple Home.

Notes:

- For Wi-Fi devices, "the phone should be on the same 2.4 GHz network as the devices" during commissioning. **[verified]** HA Matter docs
- The phone must also reach Home Assistant. With the UI only on Tailscale (`ha.igh.one`), the phone needs to be on the home Wi-Fi with Tailscale connected while commissioning. **[inference]**
- Ledvance says another app can share the device from its device settings by generating "a new QR-Code or 11 digits code" (FAQ §2.1.2(b)). **[verified]** The exact Apple Home menu wording (for example "Turn On Pairing Mode") was not confirmed on an Apple page. **[unverified]** [Apple: Pair and manage your Matter accessories](https://support.apple.com/en-us/102135) does not describe this step.
- Sharing from Apple Home commissions over IP, so the Matter server should not need Bluetooth or a D-Bus mount for these bulbs. **[inference]**
- Apple recommends a home hub (HomePod or Apple TV) for Matter. From iOS 18 one is not strictly required. **[verified]** Apple page above. Ledvance's FAQ also says Apple Home needs "a suitable hub like the Apple HomePod Mini" (§4.1.1). **[verified]** The bulbs already work in Apple Home, so this is already satisfied or not needed.

### Matter server for a container install

- python-matter-server is **archived**. Its README says: "The version 8.1.2 is the final version of the python-matter-server, libraries, and docker-container. Please migrate to the new server". **[verified]** [home-assistant-libs/python-matter-server](https://github.com/home-assistant-libs/python-matter-server) (GitHub reports `archived: true`)
- The replacement is the Open Home Foundation Matter(.js) Server, a "drop-in replacement for the Python Matter Server". **[verified]** [matter-js/matterjs-server README](https://github.com/matter-js/matterjs-server)
- Latest stable release: **v1.6.1 (2026-11-25)**. Later releases are `1.6.2-alpha` nightlies. **[verified]** `gh release list -R matter-js/matterjs-server`
- The `1.6.1` and `stable` images are multi-arch and include `linux/arm64`. **[verified]** GHCR manifest index queried 2026-12-05
- Home Assistant 2026.12.0's Matter integration requires `matter-python-client==1.6.1`, which matches the server version. **[verified]** [matter/manifest.json at 2026.12.0](https://github.com/home-assistant/core/blob/2026.12.0/homeassistant/components/matter/manifest.json). Upgrade Home Assistant and the Matter server together. **[inference]**
- From the HA docs: "If you run Home Assistant in a container, you can run a Docker image of the Matter server." "If you run the Matter server in a container, use Matter Server 1.5.0 or newer." "Running Matter Server as a standalone Docker container is unsupported". Only HA OS with the app is supported. **[verified]** HA Matter docs. The matterjs-server docs also say the image is "provided as-is and without official support." **[verified]** [docs/docker.md](https://github.com/matter-js/matterjs-server/blob/main/docs/docker.md)

Container settings from [docs/docker.md](https://github.com/matter-js/matterjs-server/blob/main/docs/docker.md) and [docs/os_requirements.md](https://github.com/matter-js/matterjs-server/blob/main/docs/os_requirements.md), all **[verified]** unless marked:

- `--network=host` is required: "Bridge networking will not work."
- Data lives in `/data` (`STORAGE_PATH=/data`). The container runs unprivileged as uid 1000, so the host directory must be owned by `1000:1000`.
- The WebSocket API is `ws://localhost:5580/ws`. Home Assistant connects to it. The page at `http://<host>:5580/` is a dashboard.
- "The server binds to all network interfaces by default." The docs suggest `LISTEN_ADDRESS=127.0.0.1`. Home Assistant also uses host networking, so `localhost` still reaches it. **[inference]** Setting this keeps the unauthenticated dashboard off the LAN and Tailscale.
- `PRIMARY_INTERFACE=<iface>` selects the interface for link-local addresses. merry also has `tailscale0` and Docker bridges, so set it to the LAN interface. **[inference]**
- The upstream compose file sets `read_only: true` and `restart: unless-stopped`.
- The first start migrates python-matter-server data. Not relevant here, because nothing exists yet. **[inference]**
- `NODE_OPTIONS=--max-old-space-size=512` is only advised under real memory pressure. Actual RAM use on a Pi 4 was not measured. **[unverified]**

Host and network requirements (Wi-Fi Matter devices, no Thread), **[verified]** from os_requirements.md and the HA Matter docs:

- IPv6 must be enabled on the host interface. Matter uses IPv6 link-local multicast and mDNS, which "do not work across different LANs or VLANs". merry must be on the same LAN/VLAN as the bulbs and the commissioning phone.
- Only 64-bit OSes are supported. merry runs arm64. **[inference]** The `rclone-mount` role asserts `aarch64` and is deployed there.
- Turn off router "multicast optimisation" or IGMP-snooping features, and run no mDNS reflectors or forwarders.
- The RA, `accept_ra_rt_info_max_plen` and IPv6-forwarding sysctls appear under the Thread heading. They are not needed for Wi-Fi bulbs. **[inference]** from the doc's structure
- merry runs Debian 13 with NetworkManager, and its router hands out IPv6. **[verified]** repo `docs/DNS-CONFIGURATION.md`, observed 2026-12-05. Whether merry's LAN interface has a link-local IPv6 address is an owner check.

### The UFW finding

- os_requirements.md: "`--network=host` bypasses Docker's own iptables rules but **not** firewalld or ufw on the host kernel." Also: "**DO NOT** filter Matter UDP traffic by destination port" and "do not pin firewall rules to UDP/5540". "If you must filter, scope rules by network interface or by source IPv6 prefix". **[verified]**
- The same doc says to raise `net.netfilter.nf_conntrack_udp_timeout` and `nf_conntrack_udp_timeout_stream` to at least 3700 on the kernel that filters. Docker hosts with ufw are named explicitly. It gives the `/etc/sysctl.d/99-matter.conf` and `modules-load.d` snippet. **[verified]**
- `scripts/bootstrap.sh` sets `ufw default deny incoming` and allows only SSH and Tailscale ports. **[verified]** repo. Whether UFW is active on merry today was not checked. **[unverified]** Owner check: `sudo ufw status verbose`.
- `SECURITY.md` says Docker-published ports bypass UFW. That is true for bridge-mode published ports. It does not apply to Home Assistant or the Matter server on host networking. **[inference]**, consistent with the quote above.
- Implication for the spec: add a UFW rule allowing inbound traffic on merry's LAN interface (for example `ufw allow in on <lan-iface>`, or from the LAN prefix), and set the conntrack sysctls. **[inference]** This also covers WiZ (below).

## Philips WiZ bulb

### Integration

- The built-in WiZ integration is "Local Push". The bulbs "don't need any additional bridge or gateway". It supports lights and sockets. **[verified]** [HA WiZ docs](https://www.home-assistant.io/integrations/wiz/)
- "Local communication is turned on by default, but you can turn it on or off in the WiZ app." In the app, open Settings > Security and turn on "Allow local" and "Allow all controls". **[verified]** HA WiZ docs
- HA 2026.12.0 uses `pywizlight==0.6.7` and `iot_class: local_push`. **[verified]** [wiz/manifest.json at 2026.12.0](https://github.com/home-assistant/core/blob/2026.12.0/homeassistant/components/wiz/manifest.json)

### The firmware signing issue

- pywizlight 0.6.7 README: "Some newer firmware answers every request with `"env":"pro"`... `setPilot` without a signature fails with `-32602 Invalid params`". The key is the `udp_signing_key` from the WiZ app's local-integration export. **[verified]** [sbidy/pywizlight README](https://github.com/sbidy/pywizlight#signed-requests-newer-firmware)
- HA 2026.12.0's WiZ integration does not pass a signing key: there is no `sign` reference in its `__init__.py` or `config_flow.py`. **[verified]** source at tag `2026.12.0`. PR [home-assistant/core#194638](https://github.com/home-assistant/core/pull/194638) "Add signing key support to WiZ" is open. Its body says firmware 1.38.0 rejects unsigned `setPilot`. **[verified]**
- Users on firmware 1.38.0 and 1.39.0 fixed the error by setting WiZ app Security to "Allow all controls". One user had to switch to "Only verified controls" and back. **[verified]** comments on [home-assistant/core#177463](https://github.com/home-assistant/core/issues/177463) and [#183004](https://github.com/home-assistant/core/issues/183004). That "Only verified controls" is what turns on signature enforcement is **[inference]**.
- So "Allow all controls" is required, not optional, until #194638 ships. **[inference]**

### Discovery in a container

- Home Assistant discovers WiZ two ways. It sends UDP broadcasts to port 38899 on each IPv4 broadcast address (`wiz/discovery.py`). It also matches DHCP (WiZ MAC prefixes `A8BB50`, `D8A011`, `444F8E`, `6C2990`, hostname `wiz_*`). **[verified]** HA 2026.12.0 source and manifest
- pywizlight sends commands to the bulb on UDP 38899. For push updates it listens on UDP 38900 on the Home Assistant host and registers that IP with the bulb. **[verified]** [pywizlight push_manager.py](https://github.com/sbidy/pywizlight/blob/master/pywizlight/push_manager.py) (`RESPOND_PORT = 38899`, `LISTEN_PORT = 38900`)
- Both need Home Assistant on host networking, which the official compose example already uses (`network_mode: host`, `privileged: true`). **[verified]** for the example ([HA Linux install](https://www.home-assistant.io/installation/linux/)). That bridge mode would break broadcast discovery and push is **[inference]**.
- Under UFW default-deny, unsolicited pushes to 38900 and broadcast replies may be dropped. The LAN-interface allow rule above covers them. **[inference]**, not tested. If discovery fails, the integration can be added by IP (Settings > Devices & services > Add Integration > WiZ). **[verified]** HA WiZ docs
- Some WiZ products also support Matter. If the owner's bulb does, add it one way only: the WiZ integration is the documented local route, and it has more features (effects, scenes). Issue #183004 reports the same failure over Matter on firmware 1.38.0. **[unverified]**, one user report.

## What the owner must check

1. **Ledvance box or bulb:** look for the Matter badge on the packaging, and the Matter QR code or 11-digit code on the bulb (FAQ §1.2). Note the product name and EAN from the box, then find the EAN in the [WWHA list](https://works-with.home-assistant.io/certified-products/?brand=ledvance-osram).
2. **Ledvance in Apple Home:** confirm the bulbs show up as Matter accessories, and check that no bulb already uses all 5 fabrics.
3. **WiZ app:** Settings > Security > "Allow local" on, and "Allow all controls" selected. If control fails anyway, switch to "Only verified controls", save, and switch back. Note the bulb firmware version (1.38.0 or later is affected).
4. **On merry (owner runs these):** `sudo ufw status verbose`. `ip -6 addr` (the LAN interface needs an `fe80::` address). `nmcli device` (is the LAN interface `eth0` or `wlan0`, and is it on the same network and VLAN as the bulbs?).
5. **Router:** no multicast optimisation, IGMP snooping or mDNS forwarding, and the bulbs on the same SSID/VLAN as merry.

## Inputs for the spec (#26)

- Add a `matter-server` service: `ghcr.io/matter-js/matterjs-server:1.6.1`, `network_mode: host`, `read_only: true`, `LISTEN_ADDRESS=127.0.0.1`, `PRIMARY_INTERFACE=<lan-iface>`, a data dir owned `1000:1000`, `restart: unless-stopped`. In Home Assistant, point the Matter integration at `ws://localhost:5580/ws`.
- Pin Home Assistant and the Matter server as a pair, using the `matter-python-client` version in HA's Matter manifest.
- Back up the Matter server data dir alongside HA `/config`.
- Firewall: a UFW allow on the LAN interface, plus conntrack UDP timeouts of 3700 or more (sysctl.d and modules-load.d), managed by Ansible.
- No Bluetooth or D-Bus mount is needed for the Matter server for these bulbs. **[inference]**
