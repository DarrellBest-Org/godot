# T6 Editor and asset validation

**Rating: 68 / 100.** Goal: 100. Catching broken assets before they ship.

**Rating basis:** The five checks in `aaa validate` now have a companion audit for disk and texture costs.
The audit groups duplicate content across LF and CRLF Git LFS pointers, estimates savings once per asset,
and keeps uncertain dynamic references separate from unused files. The 10,000-file test met the 20 s cold
and 3 s cached targets on Windows and Linux. This adds four points for measured asset triage.
The blockout checks in #304 add two points for validating the mesh, collision, UVs and editor-only export
boundary through a bake and reload. Texture ranges and validation on save remain open.

## What 100 looks like

Unreal's Data Validation and asset audit tools.

## Sub-features a 100 requires

1. Missing resources
2. Oversize textures
3. Unused files
4. Meshes without LODs
5. Material ranges

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- `aaa validate` runs in the gate with 0 errors on master (pytest).
- Seeded defects of each kind are caught (100% of the seeded set).

## Evidence that proves it

- Run `pytest -q -s tests/test_audit.py tests/test_validate.py` for the seeded checks, cache timings and pool savings.
- [Edit and bake a room](../COMMANDS.md#level-blockout-addonsaaa_blockout) or run
  `pytest -q -s tests/test_blockout.py`. On an i9-14900K with Godot 4.7.2 under WSL2, 50 edits of a
  319-face room measured 2.6275 ms median and 4.9 ms maximum in the corrected test. A previous run recorded
  a 19.673 ms outlier on the shared host. The desktop target is 5 ms per edit and the test ceiling is 10 ms.
  Check for intermittent stalls on the reference machine. In the two-source bake, all 324 collision triangles
  matched the rendered triangle count after reload and the lightmap UV check found zero overlaps.
- [Audit measurements and limits](https://github.com/DarrellBest-Org/godot/issues/375)

## Where we are

- **Stock Godot 4.7.2:** Import pipeline.
- **Ours:** `aaa validate`, `aaa audit` and the `audit_assets` MCP tool.
- **Gap to 100:** Texture and custom shader ranges, plus validation on save.

## How it gets built

- **Engine or add-on:** Tools.
- **Depends on:** none

Next steps, in order:

1. Material ranges in textures too (albedo maps' brightness), and in our own shaders' parameters
2. Validate on save in the editor (an add-on), as Unreal's Data Validation does
