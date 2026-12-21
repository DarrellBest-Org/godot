# R15 Light cookies and IES profiles (added 2026-12-21)

**Rating: 30 / 100.** Goal: 100. Light patterns: a flashlight's rings, a street lamp's real distribution.

## What 100 looks like

Every modern engine ships IES profiles and cookies on all light types; real fixtures use manufacturer IES files.

## Sub-features a 100 requires

- IES profiles on spot, point and area lights
- Cookies (projector textures) on every light type
- Library of real fixtures

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- Lamp pool on the ground matches the IES file within 10%
- No cost increase over 0.1 ms per 100 lights

## Evidence that proves it

- Floor captures under three IES files

## Where we are

- **Stock Godot 4.7.2:** Projector textures on spot and omni lights; no IES import.
- **Ours:** Nothing in the fork; CONA's flashlight has a cookie.
- **Gap to 100:** IES import and a fixture library.

## How it gets built

- **Engine or add-on:** Add-on (IES to cookie texture) first.
- **Depends on:** [R16](R16-many-lights.md)

Next steps, in order:

1. IES importer that writes projector textures
2. Fixture library
