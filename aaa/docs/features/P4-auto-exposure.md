# P4 Auto exposure

**Rating: 53 / 100.** Goal: 100. The camera adapting to dark rooms and bright windows.

**Rating basis:** Stock mean metering plus our histogram meter for interiors (PR 17, merged, measured on RTX 3080). Re-scored 50 to 53 on 2026-12-21 when its PRs merged (no longer counted at 70%); the remaining gaps keep the rest of the credit out.

## What 100 looks like

Physical exposure in EV with histogram metering and masks (Unreal, Frostbite).

## Sub-features a 100 requires

1. EV units end to end
2. Histogram metering ignoring windows and lamps
3. Centre and mask weighting
4. Snap on cuts, ease otherwise
5. Exposure compensation curves per scene
6. Exposure readout for agents

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Interior views within 0.5 stop of the authored target (`aaa reference` exposure readout).
- Exposure PASS-MS 0.2 ms or less.

## Evidence that proves it

- Outside-to-inside walk video with an EV readout

## Where we are

- **Stock Godot 4.7.2:** Linear mean of the whole frame, no snap.
- **Ours:** `AaaAutoExposure` (PR 17, merged).
- **Gap to 100:** EV units, masks.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [P3](P3-tonemapping-and-grading.md)

Next steps, in order:

1. Merge PR 17
2. EV units
