# P10 Shader compile stutter

**Rating: 65 / 100.** Goal: 100. No hitch the first time anything is seen.

## What 100 looks like

PSO precaching in Unreal and Unity 6.4's PSO tracing and warming; zero first-use hitches.

## Sub-features a 100 requires

- Ubershaders
- Pipeline caches shipped per driver
- Shader baker at export
- Stutter test in the gate

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- No frame over 33 ms on a first-run route on RTX 3080 and Steam Deck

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
