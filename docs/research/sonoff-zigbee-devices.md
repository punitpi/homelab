# Zigbee2MQTT support for the Sonoff Type F plug and the TRV Gen2

Research for issue #28, part of map #26 (Home Assistant, Zigbee2MQTT and Mosquitto on merry). Researched 2026-12-05 against Zigbee2MQTT **2.14.4** (released 2026-12-01).

## Trust labels

- **verified:** read in a primary source: Zigbee2MQTT or converter source code at the version 2.14.4 ships, Zigbee2MQTT documentation, or Sonoff's own help center. The source URL is given.
- **reported:** a user report in a GitHub issue. It shows the problem happens to people. It was not reproduced here.
- **vendor reply:** a comment in a GitHub issue from an account that says it is the SONOFF team. That identity was not checked.
- **unverified:** inference, or not checked.

## Short answer

1. **The thermostat is a SONOFF TRV-ZBT ("TRV Gen2"). It is not the TRVZB.** The owner's name "ZBT TRV Gen2" is this model with its words in a different order. The TRVZB is the first-generation valve. It has its own Zigbee2MQTT page and different ranges, so do not follow the TRVZB page for this device. Confirm the model on the device label, or from the `modelId` Zigbee2MQTT shows after pairing.
2. **The plug is probably the S60ZBTPF ("iPlug S60", Type E/F, 16 A, energy metering).** One other Sonoff Zigbee plug is sold as Type F: the older **S26R2ZB** (sold as S26R2ZBTPF). It has on/off only, and Zigbee2MQTT's own documentation says some versions of it are poor routers. To tell them apart: if the plug shows power or energy readings in eWeLink, or carries "S60" on its label, it is the S60ZBTPF.
3. **Both are supported by Zigbee2MQTT 2.14.4.** Its pinned converters (zigbee-herdsman-converters 26.139.0) define TRV-ZBT, S60ZBTPF and S26R2ZB, and each has OTA support enabled except the S26R2ZB.
4. **The plugs are Zigbee routers. The TRV is a battery end device.** The TRV joins through one parent, normally the closest router or the coordinator at the time it pairs. Pair the plugs first, then pair the TRV where it will be mounted.
5. **The TRV-ZBT has open, unresolved problems on its latest firmware (1.1.3).** It drops off the network at random and does not recover until someone presses its button. Users also report overheating with `smart_temperature_control`, and that `child_lock` stops the motor. Adding routers did not fix the dropouts. After a restart Zigbee2MQTT republishes the last cached state, so a valve that has dropped off still looks alive in Home Assistant. That calls for availability tracking (see below).
6. **The S60ZBTPF works, with rough edges in its energy readings.** `power` sometimes stops updating. The total `energy` was scaled 1000x too high for one user, and re-reading the device fixed it. `overload_protection` shows up in Home Assistant as one raw JSON sensor. Overload settings were reported to reset to zero. `on_time` does not work.

## Thermostat: SONOFF TRV-ZBT (TRV Gen2)

### Model identity

| Claim | Status | Source |
| --- | --- | --- |
| Sonoff names the product "TRV Gen2" with model **TRV-ZBT**, MCU TLSR8258, Zigbee (IEEE 802.15.4) plus BLE, two AA cells, M30x1.5 thread, setting range 5-30 °C | verified | <https://help.sonoff.tech/docs/TRVZBT> |
| The first-generation valve is the **TRVZB** (separate product page, 3 AA cells, setpoint 4-35 °C in Zigbee2MQTT) | verified | <https://sonoff.tech/product/home-appliances/trvzb/>, <https://www.zigbee2mqtt.io/devices/TRVZB.html> |
| The converters also define a third Sonoff TRV, **TRV-ZBL**. No Sonoff product page for it was found, so what it is remains unknown. It is listed here only so the owner can rule it out from the label. | verified (exists in code); identity unverified | [sonoff.ts L11032 at v26.139.0](https://github.com/Koenkk/zigbee-herdsman-converters/blob/v26.139.0/src/devices/sonoff.ts#L11031-L11035) |

### Support in Zigbee2MQTT 2.14.4

- Zigbee2MQTT 2.14.4 pins `zigbee-herdsman-converters` **26.139.0** and `zigbee-herdsman` **11.3.0**. **verified:** [package.json at tag 2.14.4](https://github.com/Koenkk/zigbee2mqtt/blob/2.14.4/package.json)
- The TRV-ZBT definition at that version is [sonoff.ts L10474-L10785](https://github.com/Koenkk/zigbee-herdsman-converters/blob/v26.139.0/src/devices/sonoff.ts#L10474-L10785): vendor SONOFF, "Zigbee thermostatic radiator valve", `ota: true`, battery via `m.battery()`. **verified**
- Sonoff says: "To ensure full feature support for TRV-ZBT, please update Zigbee2MQTT to version 2.12.1 or later." 2.14.4 meets this. **verified:** <https://help.sonoff.tech/docs/TRVZBT>
- Device page (it tracks the newest code, which may be slightly ahead of 2.14.4): <https://www.zigbee2mqtt.io/devices/TRV-ZBT.html>. **verified**

### Exposed features

All of these are in the definition at v26.139.0 (**verified**, same source as above). Names are the MQTT and Home Assistant keys.

- **Climate:** `occupied_heating_setpoint` (5-30 °C), `local_temperature`, `local_temperature_calibration`, `system_mode` (`off`, `auto`, `heat`), `running_state` (`idle`, `heat`).
- **Battery:** `battery` (%). In earlier converters it stayed `null` because battery reporting was never configured. Fixed in converters 26.118.0 by switching to `m.battery()`, which 26.139.0 uses. **verified** in code. Fix history **reported** in [zigbee2mqtt#33615](https://github.com/Koenkk/zigbee2mqtt/issues/33615).
- **Settings:** `child_lock`, `open_window` (heating off when the temperature drops more than 1.5 °C in 5 minutes), `frost_protection_temperature`, `screen_direction` (0/90/180/270), `low_battery_valve_state` (`close` or `open_30`).
- **External sensor:** `temperature_sensor_select` (`local_temperature`, `remote_temperature`, `remote_source_offline`), `external_temperature_input` (0-99.9 °C, "synchronisation of this value with the external temperature sensor needs to happen outside of Zigbee2MQTT"), and remote temperature linkage settings.
- **Valve control:** `heating_valve_position` and `idle_valve_position` (0-100 %), `temperature_accuracy` (-1 to -0.2 °C), `smart_temperature_control` (PID mode, which disables the two position settings and accuracy), `valve_travel_calibration`, and the calibration status.
- **Temporary mode:** `temporary_mode_mode` (`disabled`, `timer`, `boost`), duration and target temperature.
- **Schedules:** three weekly schedule groups (`schedule_active_group`, `schedule_group_to_edit`, `weekly_schedule_<day>`).
- **Diagnostics:** `fault_status`, `heat_percentage_hour`, idle and closing steps, motor voltages, temperature control history, and a Bluetooth pairing trigger.
- **Option:** `thermostat_unit` (celsius/fahrenheit). **verified:** device page

### Pairing

- Sonoff's procedure: in manual mode set the valve to OFF, then long-press the middle button for 2 seconds. Pairing mode times out after 3 minutes. **verified:** <https://help.sonoff.tech/docs/TRVZBT>. The page describes it with the eWeLink app. With Zigbee2MQTT, enable permit join first.
- The Zigbee2MQTT TRV-ZBT page has no pairing notes. **verified**
- One user's TRV-ZBT joined and then left again repeatedly on 2.14.1 with a SONOFF MG24 dongle. They fixed it by adding the device to `configuration.yaml` and setting `tc_rejoins`. **reported:** [zigbee2mqtt#33162](https://github.com/Koenkk/zigbee2mqtt/issues/33162). No `rejoin` option exists in the [2.14.4 settings schema](https://github.com/Koenkk/zigbee2mqtt/blob/2.14.4/lib/util/settings.schema.json), so treat this workaround as **unverified**.
- Sonoff: older firmware can cause repeated calibration prompts, fixed in 1.1.0 ("Please upgrade the device firmware to v1.1.0 or above"). **verified:** <https://help.sonoff.tech/docs/TRVZBT>

### Firmware

- The Zigbee2MQTT OTA index (Koenkk/zigbee-OTA) has `SN-TLSR8258-TRV-01-v1.1.3.ota`, file version 4355, manufacturer code 4742. Its release notes include "Optimised Zigbee reconnection to reduce waiting times after prolonged disconnections". It is matched to TRV-ZBT by the TLSR8258 MCU in its name. **verified** (file in [index.json](https://github.com/Koenkk/zigbee-OTA/blob/master/index.json)). That 4355 is firmware 1.1.3 on a TRV-ZBT is **reported** in [zigbee2mqtt#33291](https://github.com/Koenkk/zigbee2mqtt/issues/33291).
- Zigbee2MQTT gets images from that repository by default. Updates are started by a check (automatic on device request, at most once a day, or manual) and then an update request. The docs warn: "Review the release notes before applying a firmware update." **verified:** [OTA updates guide](https://github.com/Koenkk/zigbee2mqtt.io/blob/master/docs/guide/usage/ota_updates.md)

### Known issues (open as of 2026-12-05)

| Issue | Status | Source |
| --- | --- | --- |
| The valve stops responding at random for hours and does not rejoin on its own; a button press brings it back. Reported on fw 1.1.0 and still on 1.1.3, on several coordinators. Adding routers next to the valves and raising LQI to 140-200 did not stop it. After a Z2M restart the last cached state is republished, so the valve looks alive in HA. | reported, open: [zigbee2mqtt#33291](https://github.com/Koenkk/zigbee2mqtt/issues/33291) |
| SONOFF says it is "investigating the Zigbee dropouts that some TRV-ZBT users are still seeing on firmware 1.1.3" and that 1.1.3 "reduced the maximum interval between reconnection attempts to 60 minutes" | vendor reply (2026-11-24), same issue |
| With `child_lock` enabled, the valve accepts new settings but the motor does not move and `running_state` stays `idle` | reported, same issue |
| With `smart_temperature_control` on, the valve kept heating above target. Turning it off closed the valve. Someone reported similar behaviour on the TRVZB with fw 1.4.9. | reported, open: [zigbee2mqtt#33489](https://github.com/Koenkk/zigbee2mqtt/issues/33489) |
| After a reconfigure, HA logs "Invalid value ... remote_setpoint_temperature: 0 (range 5.0 - 30.0)" repeatedly (fw 1.1.3) | reported, open: [zigbee-herdsman-converters#14030](https://github.com/Koenkk/zigbee-herdsman-converters/issues/14030) |
| ZHA support is not merged yet. Home Assistant needs Zigbee2MQTT, or ZHA with a manual script. This does not affect the planned Z2M setup. | verified: <https://help.sonoff.tech/docs/TRVZBT> |

**Implication for the spec (inference, unverified):** turn on Zigbee2MQTT's `availability` feature. Then a silent TRV shows as `offline` instead of showing stale state. By default, battery ("passive") devices are marked offline only after 25 hours without a check-in, and that timeout can be configured. **verified** for the feature and its defaults: [device-availability.md](https://github.com/Koenkk/zigbee2mqtt.io/blob/master/docs/guide/configuration/device-availability.md). Choosing a timeout for this valve is a spec decision. Leave `child_lock` and `smart_temperature_control` off until the issues above are closed.

## Plug: SONOFF S60ZBTPF (probable) or S26R2ZB

### Model identity

| Claim | Status | Source |
| --- | --- | --- |
| S60ZBTPF is the "SONOFF iPlug Zigbee Smart Plug": 16 A, 250 V, 4000 W resistive, plug types C/E/F, energy monitoring, overload protection | verified | <https://help.sonoff.tech/docs/s60zbtpf> |
| S26R2ZB is an older Sonoff Zigbee plug sold in E/F/G variants. Its Type F variant is S26R2ZBTPF, a retailer code. The official manual labels TPF as "DE". | verified (manual); variant naming from retailer pages | [S26R2ZB manual (PDF)](https://cdn.shopify.com/s/files/1/0252/6615/9704/files/S26R2ZB_User_Manual.pdf), <https://www.zigbee2mqtt.io/devices/S26R2ZB.html> |
| The owner's plugs are the S60ZBTPF | unverified (likely; the owner should check the label or eWeLink for energy readings) | none |

### Support in Zigbee2MQTT 2.14.4

- S60ZBTPF definition: [sonoff.ts L11279-L11410 at v26.139.0](https://github.com/Koenkk/zigbee-herdsman-converters/blob/v26.139.0/src/devices/sonoff.ts#L11279-L11410). It covers on/off with power-on behaviour, energy metering, the eWeLink custom cluster, inching, overload protection (max 4000 W, 17 A), and `ota: true`. **verified**
- S26R2ZB definition: [sonoff.ts L9829-L9834 at v26.139.0](https://github.com/Koenkk/zigbee-herdsman-converters/blob/v26.139.0/src/devices/sonoff.ts#L9829-L9834). On/off only, no power-on behaviour, no OTA. **verified**
- Sonoff says for S60ZBTPF: "Device access is now supported in Z2M v2.9.2." ZHA needs a script. **verified:** <https://help.sonoff.tech/docs/s60zbtpf>

### Exposed features (S60ZBTPF)

These are from the definition at v26.139.0 and the device page <https://www.zigbee2mqtt.io/devices/S60ZBTPF.html> (**verified**):

- `state` (ON/OFF/TOGGLE) and `power_on_behavior` (`off`, `on`, `toggle`, `previous`).
- `power` (W), `current` (A), `voltage` (V), `energy` (kWh total), `energy_today`, `energy_yesterday`, `energy_month`.
- `network_indicator` (blue LED on/off) and `outlet_control_protect`.
- `inching_control_set` (auto-off or auto-on after 0.5-3599.5 s).
- `overload_protection` (max power 0.1-4000 W and max current 0.1-17 A required; min power, voltage limits 165-277 V and min current optional).
- Options: calibration and precision for power, current, voltage and energy, and `state_action`.

### Pairing

- The plug enters pairing mode by default on first power-on. Otherwise hold the button for 5 seconds. The blue LED flashes slowly while pairing, and pairing lasts 180 seconds. **verified:** <https://help.sonoff.tech/docs/s60zbtpf>
- The page does not describe a factory reset separately. **verified (absence)**

### Firmware

- The OTA index has `SN-TLSR8656-S60-01-v2.1.3.ota` (file version 8451) with the notes "Fixed several known issues. Fix measurement precision issues". **verified:** [index.json](https://github.com/Koenkk/zigbee-OTA/blob/master/index.json)
- An OTA to 8451 failed with a parse error on Zigbee2MQTT 2.6.2. It worked on a newer version after the OTA refactor merged in January 2026 ([zigbee-herdsman#1612](https://github.com/Koenkk/zigbee-herdsman/pull/1612)). 2.14.4 should not be affected. **reported:** [zigbee-herdsman-converters#13884](https://github.com/Koenkk/zigbee-herdsman-converters/issues/13884). Not tested on 2.14.4.

### Known issues (as of 2026-12-05)

| Issue | Status | Source |
| --- | --- | --- |
| `power` sometimes stops updating for minutes to about 2 hours after a load change, while `current` keeps updating (fw 8451). Z2M reads power only from the eWeLink cluster. | reported, open: [zigbee2mqtt#33770](https://github.com/Koenkk/zigbee2mqtt/issues/33770) |
| Total `energy` was 1000x too high (Wh shown as kWh) on fw 2.1.3. A SONOFF developer could not reproduce it, and re-reading `seMetering` from the dev console fixed it for the reporter. | reported, open: [zigbee2mqtt#33733](https://github.com/Koenkk/zigbee2mqtt/issues/33733) |
| `overload_protection` values reset to zero and DISABLE a day after being set (fw 2.1.3, Z2M 2.14.2) | reported, open: [zigbee2mqtt#33479](https://github.com/Koenkk/zigbee2mqtt/issues/33479) |
| `overload_protection` appears in HA as one sensor whose state is a raw JSON string, not as switches and numbers | reported, open: [zigbee-herdsman-converters#14023](https://github.com/Koenkk/zigbee-herdsman-converters/issues/14023) |
| `{"state":"ON","on_time":300}` does not turn the plug off again (fw 1.0.2 to 2.0.3). The issue is marked stale. | reported, open: [zigbee2mqtt#32478](https://github.com/Koenkk/zigbee2mqtt/issues/32478) |

None of these affect switching or routing. They matter only if the spec relies on energy data or overload protection.

## Routers, end devices and mesh range

| Claim | Status | Source |
| --- | --- | --- |
| The S60ZBTPF is "Equipped with Zigbee repeater functionality", so it acts as a router | verified | <https://help.sonoff.tech/docs/s60zbtpf> |
| "Routers may not sleep"; end devices do not route and may sleep; "An end device only has one parent, either the coordinator or a router, generally the closest device when it was paired." | verified | [Zigbee network](https://www.zigbee2mqtt.io/advanced/zigbee/01_zigbee_network.html) |
| The TRV-ZBT joins as an `EndDevice` with `powerSource: Battery` | reported (a user's `database.db` entry in [zigbee2mqtt#33615](https://github.com/Koenkk/zigbee2mqtt/issues/33615)); consistent with the network doc | |
| "some versions of the SONOFF Smart Plug S26R2ZB are known to be limited" as routers. The fix is to add better routers and re-pair devices through them. | verified | [Improve network range and stability](https://github.com/Koenkk/zigbee2mqtt.io/blob/master/docs/advanced/zigbee/02_improve_network_range_and_stability.md) |
| USB adapters: use a USB extension cable ("50 cm is already enough"), keep the adapter away from "a Wi-Fi router or an SSD" and from USB or HDMI ports, and prefer a USB 2 port | verified | same page |

**What this means for onboarding (inference, unverified):**

- The plugs do extend the mesh, and that matters here. The TRV takes the nearest device as its parent at pairing time, so a plug between merry's desk and the radiator gives it a shorter, more reliable hop.
- Order: pair the plugs first, put the idle plug between the desk and the radiator, then pair the TRV in its mounted position.
- If the plugs turn out to be S26R2ZB, they may be weak routers. Check the network map (`zigbee2mqtt/bridge/request/networkmap`) after pairing.
- Routers do **not** fix the TRV-ZBT dropout bug (#33291). Users saw dropouts at high LQI with routers next to the valve.
- The interference guidance applies to merry as it stands. The dongle is on the desk with the Wi-Fi router, and the Pi's USB 3 SATA adapter is on the same hub. Both are named sources of interference in Zigbee2MQTT's docs.

## Not checked

- Whether the coordinator (SONOFF Dongle Max MG24) is the "Dongle-M" that Sonoff's TRV-ZBT page lists as a supported gateway. The converters define a `Dongle-M` model, but that the two are the same product is **unverified**. Coordinator support is a separate question.
- The owner's actual firmware versions on the plugs and TRV. These show in Zigbee2MQTT after pairing.
- What TRV-ZBL is.
- Nothing was tested on hardware. No change was made to merry or any other node.
