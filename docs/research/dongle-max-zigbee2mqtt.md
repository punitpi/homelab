# Research: Sonoff Dongle Max MG24 with Zigbee2MQTT in a container

Ticket: punitpi/homelab#27 (map #26). Researched 2026-12-05 against Zigbee2MQTT 2.14.4.

Each claim is tagged **[verified]**, with the source that owns it, or **[unverified]**, with the reason. Links into GitHub are pinned to the commit read. Nothing on merry was touched; no command was run on any node.

## Short answer

- **Adapter and serial settings:** `adapter: ember`, `baudrate: 115200`, `rtscts: false` (software flow control, XON/XOFF). Three independent primary sources agree. [verified, S1 S2 S4 S6]
- **Firmware:** Sonoff's own Zigbee coordinator (NCP) firmware for the Dongle Max is EmberZNet 7.4.5 at 115200. Zigbee2MQTT 2.14.4 supports 7.4.x, so **no flash is needed for compatibility**. [verified, S1 S3 S4 S7]
- **Factory mode is not confirmed.** The dongle has three modes (Zigbee Coordinator, Zigbee Router, Thread RCP), switched in its web console. No Sonoff page read says which mode it ships in. [unverified]
  - The first Zigbee2MQTT start settles it. A coordinator logs `Adapter version info: {... "revision":"7.4.5 [GA]" ...}`. Router or Thread firmware fails the EZSP handshake.
  - If the mode is wrong, the fix is a mode switch in the web console, not a manual flash. That needs the dongle on Ethernet or Wi-Fi once, because the console is not reachable over USB.
- **Container:** pass the host `/dev/serial/by-id/...` path through `devices:` to a fixed container path, and point `serial.port` at the container path. No group mapping is needed unless the container runs rootless (`group_add: dialout`). Pin `ghcr.io/koenkk/zigbee2mqtt:2.14.4`, which exists for `linux/arm64`. [verified, S8 S9]
- **Pi 4 and USB 3:**
  - The "VIA Labs hub" is most likely the Pi 4's own on-board USB controller, not an external hub. [inference]
  - Zigbee2MQTT's guidance is to keep the dongle off USB 3 ports, away from the SSD adapter and the Wi-Fi router, on a cable of 50 cm or more.
  - The Dongle Max ships with a 1 m USB-C cable, so the dongle body can sit away from the Pi.
  - Its 5 V 1 A input rating and the SATA adapter share the Pi 4's 1.2 A USB budget. Check for under-voltage before blaming the radio.
  - [verified, S10 S11 S12 S13; the budget risk is an inference]

## 1. Adapter type and serial settings

| Setting | Value | Evidence |
| --- | --- | --- |
| `serial.adapter` | `ember` | Sonoff's Zigbee2MQTT guide for the Dongle Max uses `adapter: ember` for USB and TCP [S2]. Zigbee2MQTT's EmberZNet page lists the "SONOFF Dongle-M" and gives `adapter: ember` as the configuration; `ezsp` is deprecated [S1]. The auto-detection table in zigbee-herdsman puts the Dongle Max under `ember` [S4]. [verified] |
| `serial.baudrate` | `115200` | Sonoff's USB example: `baudRate: 115200` [S2]. Sonoff's firmware index: `donglem_mg24_zigbee_stable_1.0.0_115200_7.4.5.gbl` [S3]. Sonoff's May 2026 blog table: Dongle-M, Zigbee NCP, 7.4.5, 115200 [S7]. Nerivec's community build: `sonoff_dongle-m_zigbee_ncp_8.2.2.0_115200_sw_flow.gbl` [S6]. [verified] |
| `serial.rtscts` | `false` | The herdsman fingerprint for the Dongle Max sets `options: {rtscts: false}` [S4]. Sonoff's TCP example sets `rtscts: false` [S2]. Nerivec's build is named `sw_flow` [S6]. Zigbee2MQTT says the sibling Dongle-PMG24 and ZBDongle-E "only support software flow control (make sure not to set `rtscts: true`)" [S1]. [verified] |

Notes:

- **Which flow control:** with `rtscts: false`, EZSP falls back to XON/XOFF. Silicon Labs: "EZSP requires flow control for operation. This can be in the form of either XON/XOFF software flow control or RTS/CTS hardware flow control." [verified, S14] Herdsman's ASH layer handles XON/XOFF bytes when `rtscts` is off [verified, S5 `ash.ts` L1466-L1475].
- **Key spelling:** Sonoff's USB example writes `baudRate` (camelCase). Zigbee2MQTT's settings schema key is `baudrate` [verified, S9 schema]. Use `baudrate`. 115200 is also the default for EZSP, per Zigbee2MQTT's adapter-settings page [verified, S8 adapter-settings L70].
- **Baud rate is fixed:** Sonoff's firmware index offers the Dongle Max Zigbee firmware only at 115200 [verified, S3]. A forum thread says a higher rate was "being worked on" in early 2026 [unverified, secondary source only]. Do not set 460800 or 921600.
- **Auto-detection:** herdsman fingerprints the Dongle Max as `vendorId 10c4`, `productId ea60`, `manufacturer SONOFF` and `pathRegex .*sonoff.*max.*`. It compiles that regex case-insensitively (`new RegExp(regexStr, "i")`), so merry's path `usb-SONOFF_SONOFF_Dongle_Max_MG24_947f...-if00-port0` would match [verified, S4 L157-L165, L399]. Auto-detection needs `/run/udev` mounted [verified, S8 docker L52]. The explicit config above makes both unnecessary, and an explicit config is more predictable.

## 2. Firmware: does it work as shipped, or must it be flashed?

**Supported range.** Zigbee2MQTT's EmberZNet page: "Currently supported firmware version: 7.4.x, 8.0.x, 8.1.x, 8.2.x, 9.0.x, 9.1.x". It also says "Multiprotocol firmware is not supported." [verified, S1 L3-L7] Herdsman accepts EZSP protocol versions 13 (`0x0d`) through 19 (`0x13`) and throws on anything outside that range [verified, S5 `ezsp/consts.ts` L4-L6, `emberAdapter.ts` L1420-L1430]. 7.4.x is EZSP v13 [verified, S1 L458].

**What Sonoff ships for this dongle.**

- **Sonoff's firmware index** lists four MG24 images for the Dongle-M [verified, S3]:
  - Zigbee 7.4.5 at 115200
  - OpenThread 2.4.4
  - MultiPAN 4.6.0
  - ESP32 "factory" 1.0.5, 1.0.7 and 1.0.10
- **No newer Zigbee image from Sonoff:** the index has no Zigbee build newer than 7.4.5 for the Dongle-M [verified, S3 at `daabe19`, 2026-12-04].
- **Sonoff's blog** (2026-05-30) tested a Dongle-M running "Zigbee NCP 7.4.5, 115200" [verified, S7].
- **MultiPAN firmware** is in the same index and must not be used with Zigbee2MQTT ("Multiprotocol firmware is not supported") [verified, S1].

**Modes.** The web console's "EFR32MG24 Operation Mode" has three mutually exclusive options [verified, S15]:

- Zigbee Router Mode
- Zigbee Coordinator Mode
- Thread RCP Mode

Switching between Zigbee and Thread "requires about 10 seconds for firmware download & flashing". The console flashes the radio itself. [verified, S15]

**Factory default mode.** [unverified] None of these say which mode a new unit ships in: Sonoff's introduction, hardware specification, getting-started, connection, Zigbee2MQTT, web console, FAQ and flashing pages, and the SmartHomeScene review. The Sonoff product page (sonoff.tech) returned HTTP 429 on every attempt. A search-engine summary claimed it ships as a coordinator, but no page read confirms that. Zigbee2MQTT has a separate device page for the Dongle-M "with router firmware" [S16]. That page covers the dongle used as a router in someone else's network, not this use.

**How to check without flashing.** Start Zigbee2MQTT against the dongle and read the log:

- **Coordinator:** herdsman logs `Adapter version info: {...}` at info level, with a `revision` such as `7.4.5 [GA]`. It warns if the firmware is not GA. [verified, S5 `emberAdapter.ts` L1442-L1452]
- **Wrong firmware:** Zigbee2MQTT's troubleshooting page lists "Your hardware adapter is flashed with the router firmware and not with the coordinator firmware" as a cause of `HOST_FATAL_ERROR` at start [verified, S17 L18-L30]. A Thread RCP image does not speak EZSP either. The expected symptom is the same kind of start failure. [inference]

**If it is not in coordinator mode.** Switch it in the web console. This is Sonoff's own flashing path, with Sonoff images, and it is reversible by switching back.

- **Console access:** the console is reached at `http://Dongle-M.local` or by IP on the LAN. A USB connection alone does not give access: "If you intend to use the WEB Console, an additional Ethernet or Wi-Fi connection is required." [verified, S18, S19] Plug in Ethernet (or join Wi-Fi) once, switch mode, then unplug the network.
- **Who:** the owner, because it needs physical access to the dongle and a browser on the home LAN.
- **Risk:** low by inference. It uses vendor images through the vendor UI, and the Sonoff web flasher exists as a recovery path if the console becomes unreachable [verified that the fallback exists, S20]. Any Zigbee network on the dongle is lost on a mode switch [inference]. That costs nothing here, because no network exists yet.

**Optional later upgrade.** Nerivec's community builds include `sonoff_dongle-m_zigbee_ncp_8.2.2.0_115200_sw_flow.gbl`, in release `v2025.6.2-update1` of 2026-03-28 [verified, S6]. The darkxst builds have no Dongle-M image [verified, release 20250627]. Zigbee2MQTT recommends 8.0.2 or later (darkxst or Nerivec builds) for `ERROR_EXCEEDED_MAXIMUM_ACK_TIMEOUT_COUNT` caused by "spammy devices" [verified, S17 L32-L45].

- **Not needed now.** 7.4.5 is supported.
- **Re-pairing:** Zigbee2MQTT says flashing an existing adapter can upgrade firmware "without needing to repair devices" [verified, S21].
- **Path for a third-party image:** the console's "Upload & Flash Firmware" [verified, S15]. Doing that is a separate, deliberate decision.

**Auto-update.** Sonoff's FAQ mentions "Automatic Updates" in the console, which install new firmware at midnight [verified, S22, S23]. It only matters if the dongle stays on the network. Whether it covers the MG24 radio firmware or only the ESP32 is [unverified]. If the dongle is put on Ethernet to switch modes, check this setting and turn it off, so the coordinator firmware does not change under Zigbee2MQTT.

## 3. Recommended Zigbee2MQTT configuration

Minimal `serial` block for this dongle (container path; see section 4):

```yaml
serial:
  port: /dev/ttyUSB0      # the container-side path from `devices:`
  adapter: ember
  baudrate: 115200
  rtscts: false
```

Network settings that matter for the spec (#31), all [verified, S24]:

- **`advanced.channel`:** default 11. Changing it on a live network broadcasts a channel change, and "some Zigbee devices do not support changing channels" and may need re-pairing. Pick the channel before the first device joins.
  - Zigbee2MQTT suggests ZLL channels 11, 15, 20 or 25.
  - Zigbee2MQTT's stability guide explains Wi-Fi overlap [S10 L36-L42].
  - The router sits on the same desk, so choose the Zigbee channel against its Wi-Fi channel. [inference]
- **`advanced.network_key: GENERATE`:** "The `configuration.yml` gets updated with the new key." Changing the key later "requires re-pairing of all devices."
  - **Ansible:** the repo templates config, so it must not overwrite Zigbee2MQTT's `configuration.yaml` after the first start, or it can replace the generated key and orphan every device. [inference]
  - **Public repo:** the key is a secret. Zigbee2MQTT supports `network_key: '!secret.yaml network_key'` to keep it in a separate file.
- **`pan_id` / `ext_pan_id`:** `GENERATE` is supported for both.
- **Onboarding:** Zigbee2MQTT runs a web onboarding flow on port 8080 only "when no `configuration.yaml` exists" [verified, S25]. Seeding the file skips it. `Z2M_ONBOARD_NO_SERVER=1` disables it entirely.
- **`advanced.transmit_power`:** supported for `ember` [verified, S1]. Leave it unset at first and judge by link quality.
  - Sonoff rates the radio at "Max 20 dBi + antenna gain 5 dBi", sic: dBi for a power figure [verified as quoted, S26].
  - On LQI: Sonoff's own testing found that MG24 adapters "generally report relatively low LQI values", lower than MG21 adapters such as the ZBDongle-E. Sonoff's conclusion: "low LQI values do not noticeably affect device control success rate or control latency" [verified, S7]. Do not read low LQI alone as a fault.

## 4. Passing the device into the container

From Zigbee2MQTT's Docker page [verified, S8 docker L50, L137-L166]:

- In `devices:`, "the path before the `:` is the path on the host, the path after it is the path that is mapped to inside the container. You should always use the `/dev/serial/by-id/` path on the host."
- The compose example maps `/dev/serial/by-id/...:/dev/ttyACM0`. For a CP210x the conventional container name is `/dev/ttyUSB0`. Any fixed path works if `serial.port` matches it.
- `/run/udev:/run/udev:ro` is "required for auto-detecting the adapter". It is not needed with an explicit `port` and `adapter`.
- Rootless option: `user: <uid>:<gid>` plus `group_add: [dialout]`. The docs present this as the alternative to the default. That the default container runs as root, and so needs neither, is [inference from the docs' wording, not checked against the image].
- Tags: `latest`, `latest-dev`, or a specific release such as `2.0.0`. `ghcr.io/koenkk/zigbee2mqtt:2.14.4` exists and includes `linux/arm64` [verified against the ghcr.io registry manifest, 2026-12-05]. The docs warn that 32-bit images end in April 2027. Irrelevant on arm64.

For merry:

```yaml
devices:
  - /dev/serial/by-id/usb-SONOFF_SONOFF_Dongle_Max_MG24_947f0836eef0ef11b454c30a6d9880ab-if00-port0:/dev/ttyUSB0
```

Other container points:

- **One process per port.** Only one program may hold the port. ZHA, or anything else probing USB serial, causes `Cannot lock port` or `RESET_SOFTWARE` errors [verified, S17 L132-L145].
  - Do not pass the dongle into the Home Assistant container. Do not add ZHA. [inference]
  - Sonoff's FAQ also says Zigbee2MQTT and ZHA cannot share one dongle [verified, S22].
- **Replug behaviour.** If the dongle is unplugged or the USB bus resets, the by-id link is re-created on the host. Whether a running container keeps a working handle, or needs `docker compose up -d --force-recreate zigbee2mqtt`, was not checked against Docker documentation. [unverified] Plan for a container restart after any replug.
- **ModemManager.** Zigbee2MQTT says it "is known to cause problems" by probing serial ports [verified, S17 L198-L201]. Whether merry (Debian 13) has it installed is [unverified]. See the owner checks.

## 5. Raspberry Pi 4 and USB 3 specifics

- **USB 3 noise.** Zigbee2MQTT's stability guide [verified, S10 L18-L28]:
  - "A USB extension cable of 50 cm is already enough to reduce the interference."
  - "Be sure not to position the adapter too close to any other radio transmitting devices (e.g. a Wi-Fi router) or an SSD."
  - "It may help to plug the adapter to a USB 2 instead of USB 3 port."
  - Intel's white paper on USB 3.0 RFI in the 2.4 GHz band is the primary source for the mechanism [verified that the paper exists and covers this, S11; full text not read].
- **Cable.** The Dongle Max comes with a 1 m USB-C cable [verified, S27 packing list] and has two external antennas [verified, S1]. Put the body at the cable's length from the Pi, the SATA adapter and the router. [inference]
- **"VIA Labs hub."** All four Pi 4 ports hang off one VL805 controller: "two USB 3.0 ports and two USB 2.0 ports which are connected to a VL805 USB controller" [verified, S12]. That VIA Labs hub entry probably appears in `lsusb` even with no external hub attached [inference; the device IDs were not checked]. "Shared hub with the SATA adapter" is therefore probably just the Pi's own ports. `lsusb -t` shows whether the dongle is on a USB 2 (black) or USB 3 (blue) port.
- **Power budget.**
  - The Pi 4 delivers "1200mA total across all ports", with a 3.0 A supply recommended [verified, S12].
  - The Dongle Max input is rated "5V⎓1A for Type C" [verified, S26]. That is a rating, not a measured draw.
  - The USB 3 SATA adapter is on the same budget. Together they could exceed 1.2 A. [inference]
  - Zigbee2MQTT: under-voltage shows as `Under-voltage detected!` in `dmesg`. It suggests "connecting the adapter via a powered USB hub (especially if you have an SSD connected to the Pi)" [verified, S17 L158-L171].
  - Zigbee2MQTT also lists "improper / unstable power source" and "interference at USB or in 2.4GHz" as causes of `ERROR_EXCEEDED_MAXIMUM_ACK_TIMEOUT_COUNT` on EmberZNet [verified, S17 L32-L45].
- **PoE alternative.** The Dongle Max can be powered by PoE and reached over TCP (`tcp://Dongle-M.local:6638`) [verified, S2, S26].
  - Zigbee2MQTT and Sonoff both warn about serial-over-TCP stability; Sonoff recommends wired Ethernet if TCP is used [verified, S2, S28].
  - With the dongle on the same desk as the Pi, USB is the simpler choice. TCP is the fallback if USB power or noise proves to be a problem. [inference]
- **Driver.** The dongle already enumerates on merry as `10c4:ea60` and `/dev/ttyUSB0` (the CP210x driver loads). That is a fact from the ticket, not re-checked here.

## Open questions (unverified)

1. **Factory mode.** Coordinator, Router or Thread out of the box? Settled by the first Zigbee2MQTT start (log `Adapter version info`), or by the web console with the dongle on Ethernet.
2. **USB data path.** Does the CP2102N connect to the MG24 directly, or does the ESP32 sit in the USB data path? SmartHomeScene (secondary) says the ESP32 "is responsible for handling communication over Ethernet, Wi-Fi, and USB" [S29]. Sonoff's hardware page names only "USB-Serial Chip: CP2102(N)" [S26]. Low decision impact: the settings above apply either way.
3. **Auto-update scope.** Does the console's automatic update touch the MG24 firmware?
4. **Docker replug.** Container behaviour after a USB replug (section 4).
5. **Default TX power** of Sonoff's 7.4.5 image, and whether Sonoff's "Turbo mode" applies over USB.

## Owner checks before #31 is built (read-only on merry)

- `lsusb -t`: which port and bus speed the dongle and the SATA adapter are on.
- `dmesg | grep -i -E 'under-voltage|usb .*disconnect'`: power or cable trouble.
- `vcgencmd get_throttled`: non-zero bits mean past under-voltage or throttling. This one is not from the sources above; it is standard Raspberry Pi tooling, flagged as not verified here.
- `systemctl is-active ModemManager`: should be `inactive` or not found.
- If convenient: plug the dongle into Ethernet once, open `http://Dongle-M.local`, and read the Overview page. It shows the current MG24 operation mode, per the ESP32 1.0.3 release notes [S30]. Confirm Zigbee Coordinator Mode, and note the auto-update setting.

## Sources

Primary unless marked otherwise.

- S1. Zigbee2MQTT, "EmberZNet adapters (Silicon Labs)": https://www.zigbee2mqtt.io/guide/adapters/emberznet.html. Source read at https://github.com/Koenkk/zigbee2mqtt.io/blob/f5bff65afffa74a27463ec9f6d3739be7a15b4ec/docs/guide/adapters/emberznet.md (Dongle-M entry L293-L306; PMG24 flow control L73-L77)
- S2. Sonoff, "Connecting Dongle-M to Zigbee2MQTT": https://dongle.sonoff.tech/guide/dongle-m/donglem_connecting_to_zigbee2mqtt/
- S3. Sonoff Dongle Flasher firmware index: https://github.com/iHost-Open-Source-Project/hassio-ihost-sonoff-dongle-flasher/blob/daabe19cdd76cc08141f7e9c216c87ef73c51029/firmware-build/FIRMWARE_LIST.json
- S4. zigbee-herdsman USB fingerprints: https://github.com/Koenkk/zigbee-herdsman/blob/359a9ced3e7fe12c94b0462059d8637cdcc916a0/src/adapter/adapterDiscovery.ts#L157-L165 (case-insensitive match at L399)
- S5. zigbee-herdsman ember adapter, at master `342ee26`:
  - https://github.com/Koenkk/zigbee-herdsman/blob/342ee26420ab84442d48904222d25c43b2816a2d/src/adapter/ember/adapter/emberAdapter.ts#L1410-L1453
  - https://github.com/Koenkk/zigbee-herdsman/blob/342ee26420ab84442d48904222d25c43b2816a2d/src/adapter/ember/ezsp/consts.ts#L4-L6
  - https://github.com/Koenkk/zigbee-herdsman/blob/342ee26420ab84442d48904222d25c43b2816a2d/src/adapter/ember/uart/ash.ts#L1466-L1475
- S6. Nerivec silabs-firmware-builder release `v2025.6.2-update1`, with asset names: https://github.com/Nerivec/silabs-firmware-builder/releases/tag/v2025.6.2-update1 (community firmware, referenced from S1)
- S7. Sonoff blog, "Upgraded from ZBDongle-E to Dongle-PMG24 or Dongle-M, but the LQI Became Much Lower", 2026-05-30: https://sonoff.tech/blogs/news/upgraded-from-zbdongle-e-to-dongle-pmg24-or-dongle-m-but-the-lqi-became-much-lower-what-happened
- S8. Zigbee2MQTT, Docker: https://www.zigbee2mqtt.io/guide/installation/02_docker.html; Adapter settings: https://www.zigbee2mqtt.io/guide/configuration/adapter-settings.html
- S9. Zigbee2MQTT 2.14.4 release, published 2026-12-01: https://github.com/Koenkk/zigbee2mqtt/releases/tag/2.14.4. Settings schema: https://github.com/Koenkk/zigbee2mqtt/blob/dcca94f743f75851ceab01b63dd3431b629ca325/lib/util/settings.schema.json
- S10. Zigbee2MQTT, "Improve network range and stability": https://www.zigbee2mqtt.io/advanced/zigbee/02_improve_network_range_and_stability.html
- S11. Intel, "USB 3.0 Radio Frequency Interference Impact on 2.4 GHz Wireless Devices": https://www.intel.com/content/www/us/en/content-details/841692/usb-3-0-radio-frequency-interference-impact-on-2-4-ghz-wireless-devices-white-paper.html
- S12. Raspberry Pi, hardware documentation (Power supply; USB): https://www.raspberrypi.com/documentation/computers/raspberry-pi.html
- S13. Same as S10, USB 2 vs USB 3 line.
- S14. Silicon Labs, EZSP-UART Host Interfacing Guide, Physical Interfaces: https://docs.silabs.com/zigbee/9.0.2/emberznet-serial-protocol-uart-host-interfacing-guide/02-ezsp-uart-physical-interfaces
- S15. Sonoff, Dongle-M web console features: https://dongle.sonoff.tech/guide/dongle-m/web_console/
- S16. Zigbee2MQTT device page, Dongle-M (router firmware): https://www.zigbee2mqtt.io/devices/Dongle-M.html
- S17. Zigbee2MQTT, "Zigbee2MQTT fails to start/crashes runtime": https://www.zigbee2mqtt.io/guide/installation/20_zigbee2mqtt-fails-to-start_crashes-runtime.html
- S18. Sonoff, Dongle-M power supply and connection: https://dongle.sonoff.tech/guide/dongle-m/power_supply_and_connection/
- S19. Sonoff, Dongle-M web console first-time setup: https://dongle.sonoff.tech/guide/dongle-m/web_console_first_time_setup/
- S20. Sonoff, Dongle-M firmware flashing guide: https://dongle.sonoff.tech/guide/dongle-m/firmware_flashing_guide/
- S21. Zigbee2MQTT, Adapters overview ("Flashing an existing adapter"): https://www.zigbee2mqtt.io/guide/adapters/
- S22. Sonoff, Dongle-M FAQ: https://dongle.sonoff.tech/guide/dongle-m/donglem_faq/
- S23. Same as S20 (Automatic Updates at midnight).
- S24. Zigbee2MQTT, Zigbee network configuration: https://www.zigbee2mqtt.io/guide/configuration/zigbee-network.html
- S25. Zigbee2MQTT, Getting started, onboarding: https://www.zigbee2mqtt.io/guide/getting-started/
- S26. Sonoff, Dongle-M hardware specification: https://dongle.sonoff.tech/guide/dongle-m/hardware-specification-dongle-m/
- S27. Sonoff, Dongle-M introduction (packing list, modes): https://dongle.sonoff.tech/guide/dongle-m/introduction-dongle-m/
- S28. Zigbee2MQTT, remote adapter guidance, linked from S2: https://www.zigbee2mqtt.io/advanced/remote-adapter/connect_to_a_remote_adapter.html (not read in full; cited only for the existence of the warning that Sonoff refers to)
- S29. SmartHomeScene, Dongle Max review (secondary): https://smarthomescene.com/reviews/sonoff-dongle-max-mg24-zigbee-thread-poe-coordinator-review/
- S30. Sonoff, Dongle-M ESP32 firmware release notes: https://dongle.sonoff.tech/guide/dongle-m/donglem_esp32_firmware_release_notes/

Not reachable during research: the Sonoff product page (https://sonoff.tech/products/sonoff-dongle-max-zigbee-thread-poe-dongle-dongle-m) returned HTTP 429 on every attempt.
