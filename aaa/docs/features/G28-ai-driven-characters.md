# G28 AI-driven characters (added 2026-12-21)

**Rating: 0 / 100.** Goal: 100. Characters that listen and talk.

**Rating basis:** Nothing in stock Godot or ours.

## What 100 looks like

NVIDIA ACE: on-device speech recognition and TTS models (600M parameters each, [RTX Kit 2026.3](https://developer.nvidia.com/blog/whats-new-for-game-developers-dlss-5-with-3d-guided-neural-rendering-nvidia-ace-updates-and-new-rtx-kit-capabilities) page).

## Sub-features a 100 requires

1. On-device speech recognition
2. On-device TTS with voice selection
3. LLM dialogue with guardrails and game-state grounding
4. Lip sync from generated speech (G25)
5. Latency and VRAM budgets per character

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Response 1 s or less on RTX 3080 (timed in a harness test).

## Evidence that proves it

- Conversation video

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** Nothing.
- **Gap to 100:** Everything.

## How it gets built

- **Engine or add-on:** GDExtension.
- **Depends on:** [G17](G17-audio.md)

Next steps, in order:

1. Only if a game asks for it
