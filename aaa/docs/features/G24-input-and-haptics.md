# G24 Input and haptics (added 2026-12-21)

**Rating: 45 / 100.** Goal: 100. Controllers, rumble and adaptive triggers.

## What 100 looks like

DualSense adaptive triggers and haptics in Returnal and Astro Bot.

## Sub-features a 100 requires

- Remapping
- Haptics and adaptive triggers
- Gyro aiming

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- Every action remappable

## Evidence that proves it

- Bindings test report

## Where we are

- **Stock Godot 4.7.2:** Input map, joypad vibration; [Godot 4.7](https://godotengine.org/releases/4.7/) added gyro aiming and a virtual joystick.
- **Ours:** Harness `device` and `bindings` requests (merged).
- **Gap to 100:** Haptics and triggers.

## How it gets built

- **Engine or add-on:** GDExtension.
- **Depends on:** none

Next steps, in order:

1. SDL3 haptics
