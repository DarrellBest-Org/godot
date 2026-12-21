# R15 Light cookies and IES profiles (added 2026-12-21)

**Rating: 20 / 100.** Goal: 100. Light patterns: a flashlight's rings, a street lamp's real distribution.

**Rating basis:** Stock projector textures on spot and omni lights; no IES. Nothing built in the fork.

## What 100 looks like

Every major engine imports IES profiles and supports cookies on all light types; lighting artists use manufacturer IES files.

## Sub-features a 100 requires

1. IES import to a 2D or cube profile texture
2. Cookies on spot, omni and area lights
3. Fixture library of real IES files with licences
4. Profiles in the bake (R2)

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Lit floor pattern within 10% of the IES candela values at 9 sample points (harness probe, to build).
- PASS-MS increase 0.1 ms or less per 100 lights.

## Evidence that proves it

- Floor captures under three IES files

## Where we are

- **Stock Godot 4.7.2:** Projector textures on spot and omni lights.
- **Ours:** Nothing (CONA's flashlight has a cookie).
- **Gap to 100:** IES import, fixture library.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [R16](R16-many-lights.md)

Next steps, in order:

1. IES importer
2. Fixture library
