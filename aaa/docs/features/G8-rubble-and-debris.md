# G8 Rubble and debris

**Rating: 74 / 100.** Goal: 100. Dense clutter on the ground.

**Rating basis:** Our rubble fields (merged) and collision (PR 23, merged). Not in the bake, no GPU numbers. Re-scored 50 to 53 on 2026-12-21 when its PRs merged (no longer counted at 70%); the remaining gaps keep the rest of the credit out. 53 to 58 with the fragment kit (PR for `claude/rubble-kit`): fractured concrete, plaster, tile and brick pieces lying at rest, per-kind shading, scanned concrete lumps, soil banked at walls (`aaa_drift`) that the litter lies in, dirt and contact shade on every piece, in place of random-turned boxes scattered evenly in one flat colour. 58 to 62 with timber and tiled slabs on the heaps, the dust bed kept off the debris, a third of the triangles and a distant version of each heap (PR for `claude/heap-timber`). Still 62 with a `wetness` setting for debris and soil, a sunlit crest that keeps its colour, banks of debris along walls, and a quarter of the draw calls per heap: to be scored again on a GPU (PR for `claude/wet-debris`). Still 62 with the pool laid out nearer Afterlight's (PR for `claude/open-basin`): smaller, drier heaps against the walls and loose tile shards, plaster and brick over bare tile. Still 62 with soil and soaked debris at the reflectance of real mud, concrete and brick (PR for `claude/debris-albedo`). 62 to 66 with brick, stucco and plaster pieces made from scans, in real broken shapes with three levels of detail, on crushed mortar (PR for `claude/rubble-scans`). 66 to 68 with concrete and block up to 1.9 m, and all shapes of a set in one draw: 915 draws to 211 for 45,600 pieces (PR for `claude/rubble-concrete`). 68 to 70 with broken studs, joists, boards, plywood and framing (PR for `claude/rubble-timber`). 70 to 71 with clay roof tile (PR for `claude/rubble-rooftile`). 71 to 72 with dust and grit in the hollows, no piece hanging in the air and flaked wall paint (PR for `claude/rubble-fill`). 72 to 73 with splinters, crumbs, paper and rags on the heaps (PR for `claude/rubble-litter`). 73 to 74 with roof shingles, from scraps to pieces of the deck, so a wood house leaves a wood house's heap (PR for `claude/shingle-pieces`). Not in the pool yet.

## What 100 looks like

The Last of Us Part II and Afterlight: millions of fragments, culled and lit.

## Sub-features a 100 requires

1. Millions of fragments
2. Collision where it matters
3. In the bake
4. GPU culling
5. Deterministic placement
6. Pieces that read as what broke: fractured by material, lying at rest, dusty and settled

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- 1 million fragments at PASS-MS 2 ms or less at 1440p on RTX 3080.
- Player stands on a 0.7 m heap at 0.69 m or more (pytest, PR 23).

## Evidence that proves it

- Close and wide frames: [the wet banks beside Afterlight](../images/wet-debris-view5.jpg), [dry and wet](../images/wet-debris-dry-and-wet.jpg)
- Broken concrete close up, and the pool without its green light, before and after: [sheet](../images/broken-concrete.jpg)
- Soil and wet debris at real reflectances: [Afterlight, before, after](../images/debris-albedo.jpg), [the light on the heaps, everything grey](../images/debris-light-check.jpg)
- Open basin floor: [Afterlight, before and after in three views of the new hall](../images/open-basin.jpg)
- Rebar, sections and sheet: [in the pool and on a bare floor](../images/metal-debris.jpg)
- Paper, card, bags and cable in the pool: [Afterlight, before and after](../images/pool-litter.jpg)
- Scanned brick and stucco: [a real collapse, before and after](../images/scanned-rubble.jpg) (photo: M. Mehrain, NOAA/NGDC, public domain)
- Scanned concrete and block: [a real collapse, our heap, and the cost before and after](../images/scanned-concrete.jpg) (photo: Walter Mooney, USGS, public domain)
- Scanned timber in a mixed heap: [a real collapse and our heap](../images/scanned-timber.jpg) (photo: Walter Mooney, USGS, public domain)
- Scanned roof tile: [a real collapse and our heap](../images/scanned-rooftile.jpg) (photo: Walter Mooney, USGS, public domain)
- Splinters, paper and rags on the heap: [real collapses, before and after, and the heap in low sun beside Afterlight](../images/rubble-litter.jpg) (photos: Walter Mooney, USGS, public domain)
- A wood house's heap with its roof in it: [a real collapse, before and after](../images/rubble-shingle.jpg) (photo: Walter Mooney, USGS, public domain)
- Cost table

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** `aaa_rubble` (merged); collision (PR 23, merged); fragment kit, scanned lumps, dust bed and soil banks (`claude/rubble-kit`).
- **Gap to 100:** Bake, GPU numbers, scanned floor and wall tile (brick, stucco, plaster, concrete, block, timber and roof tile are scanned), finer litter between the pieces, more bag and box shapes (4 and 2), wet pieces that reflect what is round them.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** [R2](R2-baked-global-illumination.md), [G4](G4-occlusion-culling.md)

Next steps, in order:

1. Merge PR 23
2. Rubble in the bake
