# G24 Input and haptics (added 2026-12-21)

**Rating: 50 / 100.** Goal: 100. Controllers, rumble and adaptive triggers.

**Rating basis:** Stock input map and vibration (4.7 added gyro aiming) plus our harness input requests (45 points).
Five additional points cover deterministic pattern mixing, falloff and lifecycle checks with simulated output.
Real controller response, input latency and adaptive triggers still need hardware evidence (#369).

## What 100 looks like

DualSense adaptive triggers and haptics (Returnal, Astro Bot).

## Sub-features a 100 requires

1. Remapping
2. Haptics and adaptive triggers
3. Gyro aiming
4. Input latency (P13)

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Mix eight patterns in at most 0.05 ms per frame with no steady memory growth on the CPU fixture.
  Stop both motors on pause, device loss and shutdown.
- 100% of actions remappable (harness `bindings` coverage).

## Evidence that proves it

- Bindings report
- [Motor commands for five patterns](../images/haptics_patterns.png) at 120 Hz. Regenerate from
  `aaa/` with `AAA_KEEP_PICTURES="$PWD/docs/images" pytest -q tests/test_haptics.py`.
  These curves show the commands sent by the mixer. Measure physical output separately.

## Where we are

- **Stock Godot 4.7.2:** Input map, joypad vibration; [Godot 4.7](https://godotengine.org/releases/4.7/) added gyro aiming and a VirtualJoystick node.
- **Ours:** Harness `device` and `bindings` requests and the optional `aaa_input` GDScript mixer.
- **Gap to 100:** Real device tests, adaptive triggers, remapping and latency.

## How it gets built

- **Engine or add-on:** GDScript add-on for rumble and GDExtension for device-specific capabilities.
- **Depends on:** none

Next steps, in order:

1. Compare the five reference patterns on real controllers before adding device-specific output.
