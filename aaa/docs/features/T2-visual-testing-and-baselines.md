# T2 Visual testing and baselines

**Rating: 71 / 100.** Goal: 100. Proving a picture is right.

**Rating basis:** Our compares, baselines and seam test (merged), with RTX 3080 baselines (PR 10, merged). No perceptual metrics, no Thor baselines. Re-scored 58 to 60 on 2026-12-21 when its PRs merged (no longer counted at 70%); the remaining gaps keep the rest of the credit out. 60 to 63 (2026-12-21): NVIDIA FLIP in `aaa compare` and every baseline report (perceptual metric 1 of 3; LPIPS and DINOv2 still to wire in). 63 to 66 (2026-12-21): LPIPS (AlexNet v0.1) in compare and baselines with the `perceptual` extra (metric 2 of 3); on the pool's 0.25-stop exposure change FLIP reads 0.18 and LPIPS 0.006-0.011, so they answer different questions. 66 to 69 (2026-12-21): DINOv2 feature similarity (`dinov2`, ViT-S/14) in every whole-frame pixel compare and in baseline reports: on a pool view, one stop darker 0.9966 (SSIM 0.72), a grey box over 1/16 of the frame 0.9642 (SSIM 0.95), another view 0.740; it ranks a missing object below a lighting change, where SSIM does the opposite. 69 to 71 (2026-12-21): `aaa baseline check --metric` makes the verdict on DINOv2, FLIP or LPIPS, so a lighting change can pass while a lost object fails (in review).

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
- **Gap to 100:** a FLIP, LPIPS or DINOv2 verdict option, Thor baselines.

## How it gets built

- **Engine or add-on:** Tools.
- **Depends on:** [T5](T5-profiling-and-performance-gates.md)

Next steps, in order:

1. Thor baselines
2. Measured default thresholds for FLIP and LPIPS verdicts (`--metric` takes them, with a threshold given)
