# T2 Visual testing and baselines

**Rating: 63 / 100.** Goal: 100. Proving a picture is right.

**Rating basis:** Our compares, baselines and seam test (merged), with RTX 3080 baselines (PR 10, merged). No perceptual metrics, no Thor baselines. Re-scored 58 to 60 on 2026-12-21 when its PRs merged (no longer counted at 70%); the remaining gaps keep the rest of the credit out. 60 to 63 (2026-12-21): NVIDIA FLIP in `aaa compare` and every baseline report (perceptual metric 1 of 3; LPIPS and DINOv2 still to wire in).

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
- **Ours:** Compares with FLIP, `aaa baseline`, seam test (merged); RTX 3080 baselines (PR 10, merged).
- **Gap to 100:** LPIPS and DINOv2 scores, a FLIP-based verdict option, Thor baselines.

## How it gets built

- **Engine or add-on:** Tools.
- **Depends on:** [T5](T5-profiling-and-performance-gates.md)

Next steps, in order:

1. Thor baselines
2. LPIPS (the optional `perceptual` extra) in compare and baselines
