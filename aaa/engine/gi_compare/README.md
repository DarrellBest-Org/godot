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

- The reference is our own ray tracer without shortcuts, not another renderer. It cannot show errors that both share.
- Compare runs with the same number of frames, one at a time.
- Look at the pool too (`slices/pool/pool_probe_gi.tscn`). It has shown faults that this room does not.
