# T2 Visual testing and baselines

**Rating: 58 / 100.** Goal: 100. Proving a picture is right.

**Rating basis:** Our compares, baselines and seam test (merged), with RTX 3080 baselines (open). No perceptual metrics, no Thor baselines.

## What 100 looks like

Studios gate builds on image baselines per GPU (Frostbite, Unity Graphics tests).

## Sub-features a 100 requires

1. Pixel and perceptual compares (LPIPS, DINOv2)
2. Baselines per GPU
3. Street-photo survey for CONA

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Approved baselines for 100% of slice views on Thor and RTX 3080 (`aaa baseline list`).
- A seeded 1-stop lighting change fails `aaa baseline check` (SSIM below 0.97) in pytest.

## Evidence that proves it

- Baseline reports

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** Compares, `aaa baseline`, seam test (merged); RTX 3080 baselines (PR 10, open).
- **Gap to 100:** Perceptual scores, Thor baselines.

## How it gets built

- **Engine or add-on:** Tools.
- **Depends on:** [T5](T5-profiling-and-performance-gates.md)

Next steps, in order:

1. Merge PR 10
2. Thor baselines
