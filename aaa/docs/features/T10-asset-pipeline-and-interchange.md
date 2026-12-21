# T10 Asset pipeline and interchange (added 2026-12-21)

**Rating: 50 / 100.** Goal: 100. Getting assets in from every tool.

## What 100 looks like

USD-based pipelines (Pixar, NVIDIA Omniverse, Unreal Interchange), glTF everywhere.

## Sub-features a 100 requires

- USD import
- glTF and FBX
- Texture compression per platform
- Provenance and licence tracking

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- A USD scene imports with materials

## Evidence that proves it

- Import report

## Where we are

- **Stock Godot 4.7.2:** glTF, FBX, Basis, KTX.
- **Ours:** Poly Haven manifest with licences (merged).
- **Gap to 100:** USD.

## How it gets built

- **Engine or add-on:** GDExtension.
- **Depends on:** none

Next steps, in order:

1. USD importer survey
