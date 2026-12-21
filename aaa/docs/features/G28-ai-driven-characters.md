# G28 AI-driven characters (added 2026-12-21)

**Rating: 0 / 100.** Goal: 100. Characters that listen and talk.

## What 100 looks like

NVIDIA ACE with on-device speech recognition and TTS models ([RTX Kit 2026.3](https://developer.nvidia.com/blog/whats-new-for-game-developers-dlss-5-with-3d-guided-neural-rendering-nvidia-ace-updates-and-new-rtx-kit-capabilities) page).

## Sub-features a 100 requires

- On-device speech recognition
- On-device TTS
- LLM dialogue with guardrails

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- Response under 1 s on RTX 3080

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
