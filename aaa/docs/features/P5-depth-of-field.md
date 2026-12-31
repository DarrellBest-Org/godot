# P5 Depth of field

**Rating: 65 / 100.** Goal: 100. Focus blur.

**Rating basis:** Stock bokeh DOF; CONA's aim DOF is game code. Built `AaaDepthOfField` (thin-lens units, separate near and far layers, blades and cat-eye, autofocus): mean error vs a 256-render accumulation is about 40% to 85% lower than stock on five cases, no halo at depth edges, lamp light kept, off is bit-identical. No GPU numbers, 2x MSAA unchecked, not on in the pool. 62 to 65 (2026-12-26): accumulated depth of field for recordings (`playtest --camera-samples N --camera-fstop F`), focused by the camera path's `focus` keys. On the pool's focus pull the picture moves per metre across the lens as a thin lens says, within the measurement's 20 px or so: 14 and 45 px for the duck's beak just in front of the focus (32), 217 to 219 px for the wall behind (216 at 3 m). Not yet rated (2026-12-31), until it has run on the RTX 3080: on a software renderer all four edges of `aaa dof-edges` are within FLIP 0.10 of Cycles; the two blurred in front of the focus went from 0.120 and 0.124 to 0.078 and 0.075.

## What 100 looks like

Scatter-based cinematic bokeh with near-field handling; [UE 5.8](https://www.unrealengine.com/en-US/news/unreal-engine-5-8-is-now-available) added Accumulation Depth of Field for film-style results.

## Sub-features a 100 requires

1. Scatter-gather bokeh with shaped apertures
2. Near-field blur over in-focus edges
3. Physical camera (f-stop, focal length)
4. Accumulation DOF for offline capture
5. Autofocus for agents and cinematics

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- No halo: edge test FLIP 0.1 or less vs Cycles DOF (`aaa dof-edges`).
- DOF PASS-MS 1 ms or less at 1440p HIGH (`aaa dof-edges --cost`).

## Evidence that proves it

- Bokeh test frames

## Where we are

- **Stock Godot 4.7.2:** Bokeh DOF and physical camera attributes.
- **Ours:** `AaaDepthOfField` (`addons/aaa_render/depth_of_field.gd`), a compositor effect: thin-lens blur from f-stop, focal
  length, focus distance and sensor size, separate near and far layers, round, bladed and cat's eye apertures,
  autofocus, ring counts in the quality presets. `aaa dof` measures it against an accumulation of 256 points on the lens
  (the mean of sharp pictures, in the test scene `slices/dof`) and next to Godot's own: mean FLIP 0.02 to 0.09 where
  Godot's has 0.03 to 0.12, no halo beside an object in focus. Numbers in [COMMANDS.md](../COMMANDS.md). Not on in the pool.
- **Edges against Cycles (2026-12-31):** `aaa dof-edges` passes both edges in focus before a blurred wall (FLIP 0.012 and
  0.050 at 720p) and both edges blurred in front of the focus (0.078 and 0.075, limit 0.10).
  What a near object hides is filled from the nearest visible background, found by jump flooding.
- **Gap to 100:** The edges and PASS-MS are not measured on a GPU (none here). Rims of
  small discs are soft; true sprites for the brightest lights would sharpen them. Under MSAA up to a fifth of a small
  lamp's light is lost at its rim. Accumulated recordings use a round, full-frame lens only (no blades or cat's eye). Transparent surfaces
  blur as what is behind them. MSAA 2x, FSR 2 and stereo are untested (2x cannot be read on llvmpipe).

## How it gets built

- **Engine or add-on:** Add-on first.
- **Depends on:** [G18](G18-cinematics.md)

Next steps, in order:

1. Measure the effect on the RTX 3080 (`aaa dof-edges --cost`)
2. A focus key per camera-path key (G18) that sets `focus_distance`
3. Accumulation DOF for `playtest --record` (done: `--camera-fstop`; open: blades, cat's eye, sensor size)
4. Scatter the brightest lights as sprites
