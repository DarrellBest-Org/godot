# G25 Facial animation and performance capture (added 2026-12-21)

**Rating: 4 / 100.** Goal: 100. Faces that speak and emote.

**Rating basis:** A facial rig to drive (G11: 55 ARKit-named expressions as animatable properties) and an eye and blink model (`AaaFaceIdle`, gaze with lids). No capture, retargeting or cleanup tools. The [#303](https://github.com/DarrellBest-Org/godot/pull/303) audio-to-viseme runtime merged at [`76552c9b`](https://github.com/DarrellBest-Org/godot/commit/76552c9bb8784273c378d8aa380d82c599f81728); timing and corrected bilabial closure passed on the custom fork. Hand-keyed reference accuracy is not yet verified. The rating remains unchanged pending that gate.

## What 100 looks like

MetaHuman Animator: face and full-body capture from a single webcam ([UE 5.8](https://www.unrealengine.com/en-US/news/unreal-engine-5-8-is-now-available)).

## Sub-features a 100 requires

1. Facial rig (G11)
2. Capture from a single webcam or phone video
3. Lip sync from audio with visemes
4. Retargeting captured performance to any face rig
5. Eye and blink models
6. Cleanup tools in the animation editor

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Lip-sync error 2 frames or less vs hand-keyed reference visemes (to build).

## Evidence that proves it

- Capture vs result video

## Where we are

- **Stock Godot 4.7.2:** Blend shapes only.
- **Ours:** `AaaHead.set_expression`, `gaze`, `alive`, and merged audio-to-viseme playback (see [COMMANDS](../COMMANDS.md#people-addonsaaa_character)). Corrected native PP poses and 10 targeted tests passed.
- **Gap to 100:** Independent hand-keyed reference on a distinct rig, actual reference accuracy, capture, retargeting and cleanup tools ([#382](https://github.com/DarrellBest-Org/godot/issues/382)).

## How it gets built

- **Engine or add-on:** Add-on and tools.
- **Depends on:** [G11](G11-characters-and-digital-humans.md)

Next steps, in order:

1. Validate merged audio-driven lip sync against independent hand-keyed reference and a genuinely distinct rig.
2. Capture/retarget and cleanup tools.

### Lip-sync review evidence (merged corrective runtime; reference accuracy pending)

- Custom 4.7.2 mono engine `ce658197e`, RTX PRO 6000 Blackwell, 10 targeted tests passed. For an original intelligible 5.461-second English TTS line, the CLI produced 328 samples at 60 Hz in audio-only (91 segments) and transcript-aligned (59 segments) modes. The live player test checks the computed lip clock against the same latency-adjusted engine audio clock, not actual speaker latency or human-keyed visemes. At 60/30 FPS, median disagreement was 0.012/0.017 ms, p95 0.031/0.044 ms and max 2.561/16.019 ms. With injected 400 ms stall and forward/backward seeks, first sampled clock jumps disagreed by <0.05 ms. Rendered 355 frames with actual audio on the RTX. The original bilabial poses distorted the lips because the rig's mouthClose corrective was applied at full strength with the jaw already closed. The corrected speech layer limits the corrective to the remaining jaw travel and uses a gentle press with no roll. Native before/after front and three-quarter captures on the same line preserve all 44 peak PP frames and 86 frames above 0.5. At peak PP, the maximum central lower outer-lip movement is reduced from 35.84 mm to 0.126 mm and inner-lip movement from 40.42 mm to 0.086 mm; inner-lip landmark overlap is now 0.44–0.55 mm, close to the neutral scan. The targeted suite (10/10) checks the packed shader pose and closure intent separately, including an open-jaw user expression and the 60-second audio clock. The corrected vowel/closure pictures are visually coherent; a human-keyed reference remains outstanding for the broader G25 accuracy milestone.
- Reproduce with `lipsync_live_check.gd`: provide a fixture directory with `dialogue.wav`, `aligned.json` and optionally `audio.json` produced by `aaa lipsync`, run `godot --path game --script res://addons/aaa_character/lipsync_live_check.gd -- DIR live 60 aligned` or `live 30 aligned`. For the movie use `--fixed-fps 60 --write-movie FILE.avi` with `DIR movie 60 aligned`. The script samples the in-engine clock directly; speech input is supplied by the tester, not redistributed here.
