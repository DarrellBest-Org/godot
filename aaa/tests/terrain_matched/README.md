# R14 / PR #309: real City terrain comparison (not merge approval)

**Newer: [31 December 2026](city-2026-12-31/README.md)**, with steep and coastal ground, City's real materials, collision and the whole game, on the terrain as it is now. What
follows is about the terrain before that and its first streaming fixes; its hold list is answered there.

This isolated diagnostic uses the actual City of No Angels C# TerrainView, TerrainPatchTree, TerrainLod, HeightField and MeshJobs, using the existing optimized compiled City assembly from checkout 789ac6cf5f7d56a2b6a021c560e48ccfc0c48325. Its build timestamp postdates the checkout commit. Candidate original head: 10c4f769f109c7e96b01a9fc0323b6c119b97321. Custom Godot 4.7.2 Mono binary: ce658197e. Native rendering: RTX PRO 6000 Blackwell, driver 595.112.07, Vulkan Forward+.

## Reproduce

Set GODOT_BIN (pinned custom Mono executable), DOTNET_ROOT (local .NET 8 SDK with cached Godot.NET.Sdk 4.7.2), CITY_BIN (existing compiled City output directory, including StayBelow.dll and StayBelow.Sim.dll), and CITY_TERRAIN_DIR (hydrated City godot/world/tiles). Run ./run.sh paced OUTPUT_DIR with exclusive native 2560×1440 display/GPU access. The fixture copies only the small terrain addon into a disposable temporary project; no City source/binaries/terrain assets are included. For older ref comparisons set TERRAIN_ADDON to the small addon extracted from the desired commit, without duplicating the engine. ./run.sh uncapped OUTPUT_DIR runs a stress route; ./run.sh headless OUTPUT_DIR runs CPU-only. No hosted CI. Python summarize.py reads each per-frame JSON from OUTPUT_DIR. All original runs are in raw-metrics.json.gz and summary.json, not best-of selections.

## Method

Four adjacent actual 2001×2001 baked 1 m grids (tiles x0z0, x1z0, x0z1, x1z1) cover 4×4 km = 16 km². All 8,004 shared seam samples match exactly (0 mm). SHA256 and independent fidelity samples are in fidelity.json. Actual City quadtree uses 100 m chunks, step sizes 1/2/5/10/25/50 with distance bands 150/400/900/2000/5000 m, skirts and original mesh jobs. Clipmap uses 100-cell streaming tiles, patch_cells=32 (rather than default 8), 850/930 m load/unload radius, 255 slots and original vertex/morph/streaming code. Same inputs/route/view and unshaded elevation contour material; candidate fragment and render mode only are replaced in the scratch project. Production material performance not compared.

1,800 frames, x = 1450 + 0.6×frame m, z = 1740 + 60×sin(0.003×frame) m, camera 6 m above exact City height, looking toward +42/+43 m. At 60 FPS this is roughly 36 m/s and crosses a City tile boundary. Warm start and ABBA order. Both collision systems off (City sim triangle sampling differs from candidate optional HeightMapShape3D), no sea mask, buildings, shadows, physics, actors or floating-origin shift. Same route at uncapped FPS is stress only, not a physical drive. Captures at 300/900/1500, exclude those and next frame for readback/encoding: 1794 scored rendered frames/run. Stopwatch between successive _Process entries, not just terrain.step(). GPU/CPU render values are viewport timers; RSS includes runtime/JIT/allocator; VRAM engine-accounted. Stale process monitor retained raw but not used. Baseline cpuStep is not an equivalent metric.

## Original candidate compared to City

Uncapped actual viewport 2510×1371 (window manager clamped):

|Run|Frame median ms|p95|p99|max|>25 ms|Draws median|Tris median|GPU median ms|
|---|---:|---:|---:|---:|---:|---:|---:|---:|
|A City|.410|.582|.774|10.376|0|43|513196|.062|
|B clipmap|.780|1.027|1.288|13.353|0|1|745472|.076|
|C clipmap|.682|.953|1.208|13.333|0|1|745472|.076|
|D City|.406|.576|.714|10.396|0|43|512160|.062|

Exact 2560×1440 at 60 FPS cap:

|Run|Frame median ms|p95|p99|max|>25 ms|Draws median|Tris median|GPU median ms|
|---|---:|---:|---:|---:|---:|---:|---:|---:|
|E City|16.666|16.687|16.706|16.729|0|42|509704|.063|
|F clipmap|16.666|16.686|16.703|17.296|0|1|745472|.078|
|G clipmap|16.666|16.686|16.700|24.707|0|1|745472|.077|
|H City|16.666|16.686|16.705|16.732|0|42|509704|.064|

One draw vs 42 is not a speedup. Both hit 60 FPS; uncapped clipmap slower with higher triangles/memory. Paced video memory 131.553 vs 209.504 MiB median, RSS roughly 873 vs 1297 MiB; renderer CPU median .085–.090 to .065–.067 ms, GPU median .063–.064 to .077–.078 ms. Candidate direct step median .291–.309, p95 .520–.543 ms.

Actual paired captures terrain-pr309-comparison.png show closely matching contour geometry on relatively flat city corridor: all three RGB-channel mean absolute differences <.024/255. Limited visual evidence only. Quality sampling: 50,000 deterministic points, unloaded 128-cell overview at 31.25 m pitch has p95 .572 m, p99 1.712 m, max 5.908 m vs exact City surface. Regular 10 m grid p95 .213/p99 .560 m; 25 m grid .483/1.404 m. These are input/reference regular grid errors, not actual visible mesh errors. Bilinear vs City triangle p95 2.36 mm, p99 6.97 mm, max 270.6 mm. Default patch=8 only near fine radius ~32–48 m vs City's 150 m; using default geometry would sacrifice near fidelity.

## Bounded optimization and exact-head proof

Original step redundantly scans farthest resident after unload scanning and scans unavailable candidates even when all async slots are occupied. Reuse exact farthest for unchanged camera and membership (invalidate on insertion/evict/reset); skip impossible async dispatch only when no edited tiles. Initial prototype used float32 intermediate comparison and changed a tie; stronger independent brute-force test caught this. Corrected version compares full-precision distances then packs result once, preserving first-match tie order.

Prototype I/J GPU runs (NOT final corrected code): uncapped CPU step median .187/p95 .437 ms, frame median .560/p95 .828; paced step .205/.343 and exact pixel-identical three paired candidate captures. Same triangles/VRAM, but one paced frame 25.333 ms, so no clean acceptance. Corrected exact implementation tested separately headless (64×64 dummy viewport, CPU step metrics ONLY):

|Run|Candidate|step median ms|p95|p99|max|
|---|---|---:|---:|---:|---:|
|K|original|.278|.572|.802|1.258|
|L|corrected|.175|.350|.529|.840|
|M|corrected|.213|.387|.585|2.439|
|N|original|.301|.573|.820|2.797|

Candidate-relative p95 improves 32–39%, but this does not prove native performance of corrected code nor a baseline win. Actual original-material headless regression passes 10 existing assertions including slot exhaustion, resize, edits, async movement and collision; new farthest cache parity across repeat/camera move/eviction/reset exact tie passes. Original-material rendered regression on final corrected revision still pending; production shader unchanged.

## Hold acceptance

Need matched steep/hilly terrain and material, explicit visible mesh-error budget, City collision/triangle parity, full-game driving on custom engine, paired native CPU/GPU/VRAM/hitches and a meaningful improvement without visual fidelity regression. Do not claim standalone best-of timings or one draw call prove a speedup. No score change.

## Budgeted teleport unloads (CPU-only)
The resident scan already calculates exact distance, so reuse that float64 value when selecting the farthest expired tile instead of recalculating it for each eviction. Swap/pop ordering is unchanged (including tied distances). An independent regression compares removal membership and recycled slot order against the previous distance scan across four saturated teleports.

Headless custom ce658197e, synthetic 160×160 tiles of 8 cells, 255 occupied slots, budget 16, 12 teleports per run; A/B/B/A current vs candidate. Median step 3.287 / 2.492 / 2.492 / 3.351 ms (24–26% faster in this specifically high-unload case). Max 3.319 / 2.532 / 2.546 / 3.675 ms. All removals and load/unload counts matched. Raw samples in unload-benchmark.json. No claim of a full-frame, ordinary driving or GPU speedup. To reproduce, extract only aaa/game/addons/aaa_terrain from the base and candidate into separate temporary minimal Godot projects, copy unload_bench.gd as a project-root script, use renderer/rendering_method=gl_compatibility, headless editor import then headless --script res://unload_bench.gd, alternating variants. This does not use the City or native game assets.
