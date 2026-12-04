#!/usr/bin/env python3
"""Turn a node's fan profile into the Raspberry Pi boot-configuration overlay line.

A pure function: profile and the overlays the node ships in, one `dtoverlay=` line (or a
validation error that names the node) out. The fan-control Ansible role calls it, and
tests/test_fan_overlay.sh exercises it directly.

    fan_overlay.py --node rpi-home --available pwm-fan,pwm-gpio-fan,gpio-fan --profile '{"mode":"speed","gpio_pin":18}'

Profile (JSON):
    mode      "speed" (variable speed by PWM) or "onoff"
    gpio_pin  BCM GPIO number driving the transistor/MOSFET that switches the fan (0-27)
    steps     optional list of up to four cooling steps, each
                temp   threshold in millidegrees C (50000 = 50 C), strictly increasing
                hyst   hysteresis in millidegrees C, smaller than the gap to the previous
                       threshold (for the first step, smaller than its own temp). Default 5000
                speed  0-255, speed mode only
              Default for speed mode: 50 C -> 90, 60 C -> 150, 70 C -> 255 (hysteresis 5 C).
              Default for onoff mode: one step at 55 C, hysteresis 5 C. onoff takes exactly one step.

Overlay choice (from what the node ships):
    onoff  -> gpio-fan
    speed  -> pwm-fan (hardware PWM, only GPIO 12/13/18/19) when available and the pin allows it,
              otherwise pwm-gpio-fan (software PWM, any pin), otherwise an error.

Output (stdout, JSON): {"overlay": ..., "line": ..., "warnings": [...]}. On an invalid profile:
exit 1 and "ERROR: <node>: <reason>" on stderr.

Unverified on hardware (confirm on first deploy): that pwm-fan takes its pin as the bare flag
fan_gpio_<pin>; the PWM frequency of the overlays; the exact firmware defaults (the defaults
above are chosen here, not copied from the firmware).
"""
import argparse
import json
import sys

HW_PWM_PINS = (12, 13, 18, 19)
MAX_STEPS = 4
DEFAULT_HYST = 5000
DEFAULT_SPEED_STEPS = [
    {"temp": 50000, "hyst": DEFAULT_HYST, "speed": 90},
    {"temp": 60000, "hyst": DEFAULT_HYST, "speed": 150},
    {"temp": 70000, "hyst": DEFAULT_HYST, "speed": 255},
]
DEFAULT_ONOFF_STEPS = [{"temp": 55000, "hyst": DEFAULT_HYST}]

# Functions a pin has by default on a Pi 4 header; using it for the fan can clash with them.
PIN_WARNINGS = {
    2: "I2C data (SDA1)",
    3: "I2C clock (SCL1)",
    7: "SPI0 chip select",
    8: "SPI0 chip select",
    9: "SPI0 MISO",
    10: "SPI0 MOSI",
    11: "SPI0 clock",
    12: "PWM audio (headphone jack)",
    13: "PWM audio (headphone jack)",
    14: "serial console TX",
    15: "serial console RX",
    18: "I2S audio clock",
    19: "I2S audio frame sync",
    20: "I2S audio data in",
    21: "I2S audio data out",
}


class ProfileError(Exception):
    pass


def as_int(value, what):
    if isinstance(value, bool) or not isinstance(value, int):
        raise ProfileError("%s must be a whole number, got %r" % (what, value))
    return value


def validate(profile):
    if not isinstance(profile, dict):
        raise ProfileError("the fan profile must be a mapping")
    mode = profile.get("mode")
    if mode not in ("speed", "onoff"):
        raise ProfileError("mode must be 'speed' or 'onoff', got %r" % (mode,))
    if "gpio_pin" not in profile:
        raise ProfileError("gpio_pin is required")
    pin = as_int(profile["gpio_pin"], "gpio_pin")
    if not 0 <= pin <= 27:
        raise ProfileError("gpio_pin %d is not a GPIO on the 40-pin header (0-27)" % pin)

    steps = profile.get("steps")
    if steps is None:
        steps = DEFAULT_SPEED_STEPS if mode == "speed" else DEFAULT_ONOFF_STEPS
    if not isinstance(steps, list) or not steps:
        raise ProfileError("steps must be a non-empty list")
    if len(steps) > MAX_STEPS:
        raise ProfileError("at most %d steps are supported by the overlays, got %d" % (MAX_STEPS, len(steps)))
    if mode == "onoff" and len(steps) != 1:
        raise ProfileError("onoff mode takes exactly one threshold (gpio-fan), got %d steps" % len(steps))

    clean = []
    previous = None
    for i, step in enumerate(steps):
        if not isinstance(step, dict):
            raise ProfileError("step %d must be a mapping" % i)
        temp = as_int(step.get("temp"), "step %d temp" % i)
        hyst = as_int(step.get("hyst", DEFAULT_HYST), "step %d hyst" % i)
        if temp <= 0:
            raise ProfileError("step %d temp must be positive millidegrees" % i)
        if previous is not None and temp <= previous:
            raise ProfileError("step temperatures must be strictly increasing (step %d: %d is not above %d)" % (i, temp, previous))
        gap = temp - (previous if previous is not None else 0)
        if hyst < 0 or hyst >= gap:
            raise ProfileError("step %d hyst %d must be at least 0 and smaller than the %d gap below its threshold" % (i, hyst, gap))
        entry = {"temp": temp, "hyst": hyst}
        if mode == "speed":
            speed = as_int(step.get("speed"), "step %d speed" % i)
            if not 0 <= speed <= 255:
                raise ProfileError("step %d speed %d must be between 0 and 255" % (i, speed))
            entry["speed"] = speed
        clean.append(entry)
        previous = temp
    return mode, pin, clean


def choose_overlay(mode, pin, available):
    if mode == "onoff":
        if "gpio-fan" not in available:
            raise ProfileError("onoff mode needs the gpio-fan overlay, which this node does not ship")
        return "gpio-fan"
    has_hw = "pwm-fan" in available
    has_sw = "pwm-gpio-fan" in available
    if has_hw and pin in HW_PWM_PINS:
        return "pwm-fan"
    if has_sw:
        return "pwm-gpio-fan"
    if has_hw:
        raise ProfileError(
            "GPIO %d has no hardware PWM (pwm-fan supports only %s) and the software overlay pwm-gpio-fan is not available"
            % (pin, ", ".join(str(p) for p in HW_PWM_PINS))
        )
    raise ProfileError("speed mode needs pwm-fan or pwm-gpio-fan, and this node ships neither (available: %s)" % (", ".join(sorted(available)) or "none"))


def build_line(overlay, pin, steps):
    if overlay == "gpio-fan":
        return "dtoverlay=gpio-fan,gpiopin=%d,temp=%d,hyst=%d" % (pin, steps[0]["temp"], steps[0]["hyst"])
    parts = ["dtoverlay=" + overlay, ("fan_gpio_%d" % pin) if overlay == "pwm-fan" else ("fan_gpio=%d" % pin)]
    for i, s in enumerate(steps):
        parts.append("fan_temp%d=%d" % (i, s["temp"]))
        parts.append("fan_temp%d_hyst=%d" % (i, s["hyst"]))
        parts.append("fan_temp%d_speed=%d" % (i, s["speed"]))
    return ",".join(parts)


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--node", required=True, help="inventory node name (used in error messages)")
    ap.add_argument("--available", required=True, help="comma separated overlays the node ships")
    ap.add_argument("--profile", required=True, help="the fan profile as JSON")
    args = ap.parse_args()
    available = {a.strip() for a in args.available.split(",") if a.strip()}
    try:
        try:
            profile = json.loads(args.profile)
        except ValueError as exc:
            raise ProfileError("the fan profile is not valid JSON: %s" % exc)
        mode, pin, steps = validate(profile)
        overlay = choose_overlay(mode, pin, available)
    except ProfileError as exc:
        print("ERROR: %s: %s" % (args.node, exc), file=sys.stderr)
        return 1
    warnings = []
    if pin in PIN_WARNINGS:
        warnings.append("GPIO %d is also %s by default; check nothing else on this node uses it" % (pin, PIN_WARNINGS[pin]))
    print(json.dumps({"overlay": overlay, "line": build_line(overlay, pin, steps), "warnings": warnings}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
