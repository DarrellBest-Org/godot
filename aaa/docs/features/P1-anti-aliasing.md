# P1 Anti-aliasing

**Rating: 59 / 100.** Goal: 100. Removing jaggies and shimmer without blurring the picture.

**Rating basis:** Stock credit: TAA, SMAA, FXAA and MSAA all work. Godot's TAA ghosts on thin geometry, and there is no TSR-class upscaler. 50 to 52 (2026-12-21): `aaa stability` measures TSTAB and POP (pool still views 0.995-0.996 at 1280x720, RTX 3080); GHOST and the AA test scene are still to build. 52 to 54 (2026-12-21): GHOST under camera motion in `aaa stability --dolly` (last moving frame vs the same pose settled, AaaAutoExposure held after it adapted, noise floor from two settled frames): pool view 2 at 8 cm/frame, shipped MSAA 2x + FXAA GHOST 0.0046 on a floor of 0.0040 (no lag to speak of), TAA forced on 0.0402 on a floor of 0.0026 (10x the floor), while TSTAB rose 0.541 to 0.633; the moving-object trail in pixels and the AA test scene are still to build. 54 to 57 (2026-12-21, in review): the AA test scene and GHOST in pixels (`aaa ghost-trail`): a 4 px bar sliding over a striped board, its last moving frame against the same pose settled; Godot's TAA leaves a trail about 30 frames of motion long (mean difference 0.02-0.05 behind the bar) (125 px at 4 px a frame, 245 at 8, 445 at 16; a transparent bar 215), no AA, FXAA and SMAA 0. The target (2 px) needs the TAA work in step 1 of "What 100 looks like". 57 to 59 (2026-12-22, engine PR "TAA: reject the history of uncovered pixels"): that step 1 is done for opaque objects: `trail_px` 0 at 2, 4, 8 and 16 px a frame on llvmpipe (before 37, 53, 74, 158; the RTX 3080 numbers 125, 245, 445 are still to be re-measured with it), a perspective camera at 8 px a frame 180 to 0, a slanted bar over soft noise against a 4x supersampled reference 40.9 to 14.1 at the edge; pool TSTAB within 0.0003 of before on all seven still views, dolly GHOST 0.0854 to 0.0757. Transparent bars still trail (73 px), render scale 0.75 leaves 10 px and MSAA 2x with TAA 180 px (resolved depth empty on llvmpipe), PASS-MS unmeasured, so 2 points not more. Evidence `docs/images/taa-history-rejection.png`.

## What 100 looks like

Temporal super resolution (Unreal TSR) and ML anti-aliasing (DLAA, FSR ML upscaling at native). Sony's reworked PSSR ([SIGGRAPH 2026 Advances](https://advances.realtimerendering.com/s2026/)) restores closed-form steps and keeps the network for pattern recognition.

## Sub-features a 100 requires

1. Jittered TAA with velocity dilation and neighbourhood clamping (Unreal TSR, Frostbite TAA). Target: GHOST 2 px or less behind a moving test object.
2. Reactive mask for particles and transparents (FSR 2 practice). Target: GHOST 2 px or less on rain particles.
3. Disocclusion handling with history rejection. Target: no smear frames after a door opens (TSTAB recovers in 4 frames or fewer).
4. Thin geometry preservation (wires, fences) via sub-pixel coverage. Target: wire continuity 95% of pixels kept vs 8x supersampled reference (FLIP).
5. TSR-class temporal upscaler as the vendor-neutral default. Target: FLIP 0.08 or less vs native 4x supersampled at 67% render scale.
6. SMAA 1TX or 2TX as the low-cost option. Target: PASS-MS 0.3 ms or less at 1440p.
7. Sharpening tuned per preset (RCAS or CAS). Target: no ringing at default (visual check with the crop sheet).
8. Vendor ML AA where available (DLAA, FSR ML at native) through P2.
9. Specular aliasing control in materials (geometric roughness). Target: TSTAB 0.98 or higher on shiny floors.
10. Automated AA test scene in the harness (wires, fences, rain, shiny floor, fast pan).

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- GHOST 2 px or less behind the moving test object (`aaa ghost-trail`, `trail_px`; Godot's TAA: 245 at 8 px a frame).
- TSTAB 0.98 or higher on the walk route (to build).
- FLIP 0.08 or less vs a 4x supersampled reference at native resolution (to build).
- AA PASS-MS 1 ms or less at 1440p on RTX 3080.

## Evidence that proves it

- Crop sheet per AA mode
- Walk and pan video
- Ghost test frames

## Where we are

- **Stock Godot 4.7.2:** TAA, SMAA, FXAA, MSAA.
- **Ours:** TSTAB and POP measurement (`aaa stability`); an analytic filter for the procedural tile and the debris
  (`surface_filter.gdshaderinc`, item 9) with its test floor `slices/shimmer/`: TSTAB of the far floor 0.992 to 0.996
  dry, 0.983 to 0.993 wet, 0.962 to 0.980 with debris (llvmpipe, 640x360, MSAA 2x + FXAA).
- **Gap to 100:** A TSR-class upscaler, reactive masks, ghosting fixes, a test scene.

## How it gets built

- **Engine or add-on:** Engine C++.
- **Depends on:** [P2](P2-upscaling-and-frame-generation.md)

Next steps, in order:

1. Done for opaque objects (see the rating basis). Left: render scale below 1 (10 px), MSAA 2x with TAA, the RTX 3080 numbers and PASS-MS
2. Reactive masks
3. TSR-class upscaler
