# P4 Auto exposure

**Rating: 50 / 100.** Goal: 100. The camera adapting to dark rooms and bright windows.

## What 100 looks like

Physical exposure in EV with histogram metering and masks, as in Unreal and Frostbite.

## Sub-features a 100 requires

- EV units end to end
- Histogram metering ignoring windows and lamps
- Metering masks
- Snap on cuts, ease otherwise

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- Interior views within 0.5 stop of the authored target
- Under 0.2 ms

## Evidence that proves it

- Walk from outside to inside, video with an EV readout

## Where we are

- **Stock Godot 4.7.2:** Linear mean of the whole frame, no snap.
- **Ours:** `AaaAutoExposure` histogram meter, measured on RTX 3080 (PR 17, open).
- **Gap to 100:** EV units, masks.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [P3](P3-tonemapping-and-grading.md)

Next steps, in order:

1. Merge PR 17
2. EV units
