# P6 Motion blur

**Rating: 62 / 100.** Goal: 100. Blur from camera and object motion.

**Rating basis:** No stock motion blur. `AaaMotionBlur` blurs by camera and object motion; against a true exposure it removes 89 to 94 % of the error with no history and 64 to 83 % under TAA and FSR 2, and its edges end within 2 px of the true smear. 25 to 62 on 2026-12-22. No real-GPU time yet (that caps it at 70), no DLSS, and what is transparent takes the vectors of what is behind it.

## What 100 looks like

Per-object motion blur correct under upscalers (Unreal, Call of Duty).

## Sub-features a 100 requires

1. Per-object and camera blur from velocity
2. Tile max and neighbour max passes
3. Correct under DLSS and FSR
4. Presets

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- No edge ghosting: GHOST 2 px or less (`aaa motion-blur`; met on llvmpipe: medians 0 to -1 px at 32 px a frame).
- Close to the truth: linear error at most 0.15 of the unblurred frame's with no history, 0.45 under TAA and FSR 2 (`aaa motion-blur`; met).
- Nothing moves, or the camera cuts: the frame is unchanged, bit for bit (`aaa motion-blur`; met).
- PASS-MS 0.5 ms or less at 1440p (owed: needs a real GPU).

## Evidence that proves it

- Pan video before and after

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** `AaaMotionBlur` (`addons/aaa_render/motion_blur.gd`), the measuring tool `aaa motion-blur`, on in the pool, tap counts in the quality presets.
- **Gap to 100:** GPU cost measured and within budget; DLSS (needs P2); vectors for transparent surfaces and particles; blur along curved paths (wheels, propellers).

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [P2](P2-upscaling-and-frame-generation.md)

Next steps, in order:

1. Measure the passes on Thor or the RTX 3080, and halve the prep textures if over budget
2. Motion vectors for transparent surfaces (engine)
3. Curved smears for spinning objects
