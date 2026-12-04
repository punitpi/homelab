#!/usr/bin/env bash
# Read-only fan check, run ON a node (make check-fan pipes it over ssh to every Pi node).
# Changes nothing. Reports: the fan overlay configured in the boot file, whether the kernel
# has actually loaded a fan, CPU temperature, throttling, and three flags:
#   PENDING REBOOT  an overlay is configured but no fan cooling device is loaded
#   NO FAN ACTIVITY the CPU is at or above the first threshold but the fan reports state 0
#   NOTE            .bak overlay files are present (counted and reported, never touched)
#
# Unverified on hardware: the thermal cooling-device type names of the fan drivers are matched
# loosely (*fan*), and cur_state is taken as "fan running" when above 0.
set -u

config=""
for c in /boot/firmware/config.txt /boot/config.txt; do
    [[ -f "${c}" ]] && config="${c}" && break
done

echo "node: $(hostname -s)"
if [[ -z "${config}" ]]; then
    echo "config: no boot configuration file found"
    exit 0
fi

block="$(sed -n '/BEGIN ANSIBLE MANAGED BLOCK: fan-control/,/END ANSIBLE MANAGED BLOCK: fan-control/p' "${config}" | grep '^dtoverlay=' || true)"
if [[ -n "${block}" ]]; then
    echo "configured: ${block}"
else
    echo "configured: no fan overlay managed by this repo in ${config}"
fi

# First threshold in millidegrees: fan_temp0= (pwm overlays) or temp= (gpio-fan).
first_threshold=""
if [[ -n "${block}" ]]; then
    first_threshold="$(grep -o 'fan_temp0=[0-9]*' <<< "${block}" | head -n 1 | cut -d= -f2)"
    [[ -n "${first_threshold}" ]] || first_threshold="$(grep -o ',temp=[0-9]*' <<< "${block}" | head -n 1 | cut -d= -f2)"
fi

temp_milli=""
[[ -r /sys/class/thermal/thermal_zone0/temp ]] && temp_milli="$(cat /sys/class/thermal/thermal_zone0/temp)"
if [[ -n "${temp_milli}" ]]; then
    echo "temperature: $((temp_milli / 1000)).$(((temp_milli % 1000) / 100)) C"
else
    echo "temperature: unavailable"
fi

if command -v vcgencmd > /dev/null 2>&1; then
    throttled="$(vcgencmd get_throttled 2>&1 || true)"
    if [[ "${throttled}" == throttled=* ]]; then
        echo "throttled: ${throttled#throttled=}"
    else
        echo "throttled: unavailable (vcgencmd cannot read the firmware as this user; try it with root)"
    fi
else
    echo "throttled: unavailable (no vcgencmd on this OS)"
fi

# Loaded fan cooling devices and their current state.
fan_loaded=0
fan_active=0
for dev in /sys/class/thermal/cooling_device*; do
    [[ -r "${dev}/type" ]] || continue
    type="$(cat "${dev}/type")"
    [[ "${type}" == *fan* ]] || continue
    fan_loaded=1
    state="$(cat "${dev}/cur_state" 2> /dev/null || echo 0)"
    echo "loaded: ${type} (state ${state})"
    [[ "${state}" -gt 0 ]] 2> /dev/null && fan_active=1
done
[[ ${fan_loaded} -eq 1 ]] || echo "loaded: no fan cooling device"

if [[ -n "${block}" && ${fan_loaded} -eq 0 ]]; then
    echo "PENDING REBOOT: a fan overlay is configured but not loaded. Reboot the node to apply it."
fi
if [[ -n "${first_threshold}" && -n "${temp_milli}" && ${fan_loaded} -eq 1 && ${fan_active} -eq 0 && ${temp_milli} -ge ${first_threshold} ]]; then
    echo "NO FAN ACTIVITY: ${temp_milli} is at or above the first threshold (${first_threshold}) but the fan reports no cooling. Check wiring and supply."
fi

# A .bak copy of the overlay directory (a firmware package update leaves these) is reported, never touched.
bak_count="$(find "$(dirname "${config}")/overlays" -maxdepth 1 -name '*.bak' 2> /dev/null | wc -l | tr -d ' ')"
if [[ "${bak_count}" -gt 0 ]]; then
    fan_baks="$(find "$(dirname "${config}")/overlays" -maxdepth 1 -name '*fan*.bak' -exec basename {} \; 2> /dev/null | tr '\n' ' ')"
    echo "NOTE: ${bak_count} .bak files in the overlays directory (not touched); fan-related: ${fan_baks:-none}"
fi
exit 0
