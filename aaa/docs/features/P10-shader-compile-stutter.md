# P10 Shader compile stutter

**Rating: 55 / 100.** Goal: 100. No hitch the first time anything is seen.

**Rating basis:** Stock credit: ubershaders, pipeline caches and the shader baker address most stutter. No test proves it. We have built nothing.

## What 100 looks like

PSO precaching in Unreal; [Unity 6.4](https://docs.unity3d.com/6000.4/Documentation/Manual/WhatsNewUnity64.html) improved PSO tracing and warming.

## Sub-features a 100 requires

1. Ubershaders
2. Pipeline caches shipped per driver
3. Shader baker at export
4. First-run stutter test in the gate
5. Permutation budget (R10)

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- HITCH 0 frames over 33 ms on a first-run route on RTX 3080 and Steam Deck (`--perf` with a cleared cache).

## Evidence that proves it

- First-run frame-time graph

## Where we are

- **Stock Godot 4.7.2:** Ubershaders, pipeline cache, shader baker.
- **Ours:** Nothing.
- **Gap to 100:** The stutter test, shipped caches.

## How it gets built

- **Engine or add-on:** Add-on (test) and export settings.
- **Depends on:** [T5](T5-profiling-and-performance-gates.md)

Next steps, in order:

1. First-run stutter test
