# G24 Input and haptics (added 2026-12-21)

**Rating: 45 / 100.** Goal: 100. Controllers, rumble and adaptive triggers.

**Rating basis:** Stock input map and vibration (4.7 added gyro aiming) plus our harness input requests (merged).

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

- 100% of actions remappable (harness `bindings` coverage).

## Evidence that proves it

- Bindings report

## Where we are

- **Stock Godot 4.7.2:** Input map, joypad vibration; [Godot 4.7](https://godotengine.org/releases/4.7/) added gyro aiming and a VirtualJoystick node.
- **Ours:** Harness `device` and `bindings` requests (merged).
- **Gap to 100:** Haptics and triggers.

## How it gets built

- **Engine or add-on:** GDExtension.
- **Depends on:** none

Next steps, in order:

1. SDL3 haptics
