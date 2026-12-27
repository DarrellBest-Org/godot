# T2 Visual testing and baselines

**Rating: 73 / 100.** Goal: 100. Proving a picture is right.

**Rating basis:** Our compares, baselines and seam test (merged), with RTX 3080 baselines (PR 10, merged). No perceptual metrics, no Thor baselines. Re-scored 58 to 60 on 2026-12-21 when its PRs merged (no longer counted at 70%); the remaining gaps keep the rest of the credit out. 60 to 63 (2026-12-21): NVIDIA FLIP in `aaa compare` and every baseline report (perceptual metric 1 of 3; LPIPS and DINOv2 still to wire in). 63 to 66 (2026-12-21): LPIPS (AlexNet v0.1) in compare and baselines with the `perceptual` extra (metric 2 of 3); on the pool's 0.25-stop exposure change FLIP reads 0.18 and LPIPS 0.006-0.011, so they answer different questions. 66 to 69 (2026-12-21): DINOv2 feature similarity (`dinov2`, ViT-S/14) in every whole-frame pixel compare and in baseline reports: on a pool view, one stop darker 0.9966 (SSIM 0.72), a grey box over 1/16 of the frame 0.9642 (SSIM 0.95), another view 0.740; it ranks a missing object below a lighting change, where SSIM does the opposite. 69 to 71 (2026-12-21): `aaa baseline check --metric` makes the verdict on DINOv2, FLIP or LPIPS, so a lighting change can pass while a lost object fails (in review). 71 to 73 (2026-12-22): measured default thresholds for the FLIP (0.05) and LPIPS (0.013) verdicts, from the pool's run-to-run noise (12 repeat runs: FLIP up to 0.022, LPIPS up to 0.0074) and the Sun at half energy (FLIP 0.120 or more, LPIPS 0.023 or more in the five sunlit views), with 3 repeat runs each at 320x180 and 1920x1080 fitting the same defaults; a rendered test fails the half-energy Sun in the five sunlit views and passes a repeat run (in review). Found on the way: the committed RTX 3080 pool baselines no longer match master's pool (`aaa baseline check` on 2026-12-22: SSIM 0.09 to 0.48 over the seven views, numbers in PR 213), so they need a new approval.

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
- The same on the difference metrics: the Sun at half energy fails `--metric flip` and `--metric lpips` at their defaults in every sunlit view, and a repeat run passes (`tests/test_integration.py`).

## Evidence that proves it

- Baseline reports

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** Compares with FLIP, `aaa baseline`, seam test (merged); RTX 3080 baselines (PR 10, merged).
- **Gap to 100:** Thor baselines; the pool's RTX 3080 baselines approved again on the rebuilt pool; thresholds measured on a second scene (CONA) and on Thor.

## How it gets built

- **Engine or add-on:** Tools.
- **Depends on:** [T5](T5-profiling-and-performance-gates.md)

Next steps, in order:

1. Thor baselines
2. The pool's RTX 3080 baselines approved again (the committed ones predate the rebuilt hall)
3. The FLIP and LPIPS defaults measured again on CONA and on Thor (the pool on an RTX 3080 is one scene, one GPU)
