# R15 Light cookies and IES profiles (added 2026-12-21)

**Rating: 41 / 100.** Goal: 100. Light patterns: a flashlight's rings, a street lamp's real distribution.

**Rating basis:** IES files (LM-63, Type C, every header year and symmetry) become projector images for spot and omni lights, and the lit floor matches the candela values within 10% at 9 points for both light types, on software Vulkan. No area lights, no fixture library, no profiles in the bake, no GPU cost measured. 40 to 41 (2026-12-26): Types A and B (headlamps, floodlights) are read too, checked against directions worked out by rotation; no manufacturer's file of either type was tried.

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

- Lit floor pattern within 10% of the IES candela values at 9 sample points (`tests/test_ies.py`).
- PASS-MS increase 0.1 ms or less per 100 lights.

## Evidence that proves it

- Floor captures under three IES files

## Where we are

- **Stock Godot 4.7.2:** Projector textures on spot and omni lights.
- **Ours:** `aaa ies` (importer, lumens, beam and field angle, projector images) and `AaaIesLight` (applies a profile to a SpotLight3D or OmniLight3D).
- **Gap to 100:** Fixture library of real files with licences, area lights, profiles in the bake (R2), pass cost for 100 lights on the reference GPU, a manufacturer's Type A and B file (which way V and H point).

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [R16](R16-many-lights.md)

Next steps, in order:

1. Fixture library: real manufacturers' files with their licences (street, office, wall, flood)
2. Pass cost for 100 lights with profiles on the RTX 3080
3. Profiles in the lightmap bake
