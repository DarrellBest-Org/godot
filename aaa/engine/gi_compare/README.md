# Comparing bounce light with a reference

A small test room for changes to the light probes and the final gather in the engine (`aaa/4.7`), and a script that says how
far a picture is from a path traced one. A picture that looks better is not proof: the errors below are small and easy to miss.

```bash
# 1. Once per engine version: build the reference engine and render the reference (sun, and sky only).
aaa/engine/gi_compare/make_reference.sh ~/src/godot-engine /tmp/gi/engine_reference
GI_REFERENCE=1 aaa/engine/gi_compare/run.sh /tmp/gi/engine_reference /tmp/gi/reference

# 2. The engine before and after your change.
aaa/engine/gi_compare/run.sh /tmp/gi/engine_before /tmp/gi/before /tmp/gi/reference
aaa/engine/gi_compare/run.sh /tmp/gi/engine_after /tmp/gi/after /tmp/gi/reference
```

It needs `xvfb`, Python with NumPy and Pillow, and a Vulkan driver. Mesa's software driver works and supports ray queries, so this
runs without a graphics card. Never read speed from it.

| Picture | What it shows |
|---|---|
| `*_probes` | Light probes only, no ray tracing |
| `*_gather` | Per-pixel gather through the depth buffer, no ray tracing |
| `*_gather_rt` | Per-pixel gather with ray tracing |
| `*_probes_inset` | Probes in a box smaller than the room, so the roof is outside it |

Average errors with PR 262, on a software driver (the reference takes about 6 minutes, the eight pictures about 5):

| | `probes` | `gather` | `gather_rt` | `probes_inset` |
|---|---|---|---|---|
| Sun | 0.51 | 0.31 | 0.18 | 0.36 |
| Sky only | 0.47 | 0.31 | 0.17 | 0.52 |

Errors are in stops (1 stop is twice as bright): the average, the bias (positive is too bright) and where the worst 5% start.

- The reference is our own ray tracer without shortcuts, not another renderer. It cannot show errors that both share: use Cycles,
  below, for that.
- Compare runs with the same number of frames, one at a time.
- Look at the pool too (`slices/pool/pool_probe_gi.tscn`). It has shown faults that this room does not.

## Against Blender Cycles

The reference above is our own ray tracer, so it cannot show an error that both share. This one shares no code with the engine:

```bash
export AAA_BLENDER=~/bpy/bin/python   # Blender, or a Python with the bpy module
aaa/engine/gi_compare/run_cycles.sh /tmp/gi/engine ~/godot/Godot_v4.7.2-stable_linux.x86_64 /tmp/gi/cycles
```

`room.gd` writes what is in the room beside each picture, and `cycles_room.py` builds the same room from that. `report.py` measures
the ten regions of `regions.json` for each light (`report_sun/`, `report_sky/`): `report.json` with every number and pin,
`sheet.png` with the pictures and their error, `crops.png` with each region side by side.

| Picture | What it shows |
|---|---|
| `*_probes`, `*_gather`, `*_gather_rt` | As above, with our engine |
| `*_stock_sdfgi`, `*_stock_voxelgi` | What stock Godot has for the same room |
| `*_none`, `*_stock_none` | Flat ambient light alone |

Worst region in stops (positive is too bright), 200 frames, 960x540, on a software driver, engine `03575a443e`, stock 4.7.2:

| | `probes` | `gather` | `gather_rt` | `stock_sdfgi` | `stock_voxelgi` |
|---|---|---|---|---|---|
| Sun | +1.17 | +0.95 | +0.66 | -2.68 | +1.24 |
| Sky only | +2.00 | +1.66 | +1.39 | -1.92 | +2.92 |

Much of our engine's error is one fault: a plain-colour sky is read as linear light when it is sRGB, which makes this one 1.07 stops
too bright ([issue 511](https://github.com/DarrellBest-Org/godot/issues/511)). Handed over linear, `gather_rt` is within 0.15 stops
of Cycles with sun and 0.34 with sky only. The reference above has the same fault, so it could not show it.
See [with sun](../../docs/images/gi-vs-cycles-sun.jpg) and [sky only](../../docs/images/gi-vs-cycles-sky.jpg).

- Nothing is scaled to match. Both sides render at exposure 1 with a linear tonemapper, so a picture that is too dark everywhere fails.
- Limits are R3's: 1.0 stop for MEDIUM, 0.5 for HIGH. A region that is mostly sunlit, or where the reference is too noisy, is
  `unavailable` and never passes. Missing a limit is a result, not a failed run.
- A sunlit pixel, and 5 pixels around it, are left out: shadow edges are the shadow map's business.
- The surfaces keep Godot's default gloss, and Cycles gets the same 4% reflectance. `cycles_room.py --matte` leaves it out,
  which darkens the reference by 0.2 stops at most.
- `GI_SKY_LINEAR=1` hands the sky's colour over already linear (issue 511).

**Time.** On a real graphics card add `GI_DISPLAY=1 GI_SIZE=2560x1440 GI_PERF=10`. `report.json` then has each pass, and the cost of
bounce light: the frame's GPU time less that of the same frame without any, because relighting the probes has no timestamp of its own.
The two frames have to share the room, light, size, engine, card, driver and every setting that is not the method's own, and each needs
30 timed frames without a faulty value. Anything else, or a cost that is not above 0, is `unavailable`. Only an RTX 3080 at that size is held against the 2.5 ms budget. Another card's time is kept under its own name, and a software
renderer's is never reported.
