#!/usr/bin/env python3
"""Drive a mouse program with the gamepad. Exits when B is pressed.

Stick moves the pointer, A clicks, X right-clicks, shoulders scroll, the d-pad
sends arrow keys, Y goes back a page.
"""
import select
import time

import evdev
from evdev import ecodes as e

# The PiBoy's driver names some buttons oddly: down is DPAD_UP and up DPAD_DOWN,
# and the shoulders are Z (left) and C (right).
HOLD = {e.BTN_A: e.BTN_LEFT, e.BTN_NORTH: e.BTN_RIGHT,
        e.BTN_DPAD_DOWN: e.KEY_UP, e.BTN_DPAD_UP: e.KEY_DOWN,
        e.BTN_DPAD_LEFT: e.KEY_LEFT, e.BTN_DPAD_RIGHT: e.KEY_RIGHT}
WHEEL = {e.BTN_Z: 1, e.BTN_C: -1}
DEAD, TICK = 20, 0.015

pads = [d for d in map(evdev.InputDevice, evdev.list_devices())
        if d.name == "PiBoy DMG Controller"]
out = evdev.UInput({e.EV_KEY: [*HOLD.values(), e.KEY_LEFTALT],
                    e.EV_REL: [e.REL_X, e.REL_Y, e.REL_WHEEL]}, name="PiBoy pad mouse")
AXES = {e.ABS_X: e.REL_X, e.ABS_Y: e.REL_Y}
stick = {(d.fd, a): 128 for d in pads for a in AXES}
part = dict.fromkeys(AXES, 0.0)
wheel, ticks, due = 0, 0, 0.0


def speed(v):                           # pixels per tick, gentle near the centre
    v -= 128
    if abs(v) < DEAD:
        return 0
    f = (abs(v) - DEAD) / (128 - DEAD)
    return (1 if v > 0 else -1) * (0.5 * f + 8 * f * f)


while True:
    moving = wheel or any(map(speed, stick.values()))
    # Move on the clock, not when input goes quiet: the stick never does.
    wait = max(0, due - time.monotonic()) if moving else None
    for pad in select.select(pads, [], [], wait)[0]:
        for ev in pad.read():
            if ev.type == e.EV_ABS and ev.code in AXES:
                stick[pad.fd, ev.code] = ev.value
            elif ev.type != e.EV_KEY or ev.value == 2:
                continue
            elif ev.code == e.BTN_B and ev.value:
                raise SystemExit
            elif ev.code in HOLD:
                out.write(e.EV_KEY, HOLD[ev.code], ev.value)
            elif ev.code in WHEEL:
                wheel, ticks = WHEEL[ev.code] * ev.value, 0
            elif ev.code == e.BTN_WEST and ev.value:
                for k, v in ((e.KEY_LEFTALT, 1), (e.KEY_LEFT, 1), (e.KEY_LEFT, 0), (e.KEY_LEFTALT, 0)):
                    out.write(e.EV_KEY, k, v)
                    out.syn()
    if time.monotonic() >= due:
        due = time.monotonic() + TICK
        for axis, rel in AXES.items():
            part[axis] += sum(speed(v) for (_, a), v in stick.items() if a == axis)
            whole = int(part[axis])
            part[axis] -= whole
            if whole:
                out.write(e.EV_REL, rel, whole)
        if wheel:
            if ticks % 6 == 0:
                out.write(e.EV_REL, e.REL_WHEEL, wheel)
            ticks += 1
    out.syn()
