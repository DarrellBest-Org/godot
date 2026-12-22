# G5 Texture streaming

**Rating: 62 / 100.** Goal: 100. Loading only the mip levels the camera needs.

**Rating basis:** Steps 1, 2 and 3a (PRs #83, #93 and #115, merged into `aaa/4.7`): mip streaming within a fixed budget,
background loads, budget reporting and GPU feedback work and are tested. Shaders report the detail they really sample, so
a shader that magnifies its texture is now identical to full resolution (SSIM 0.739 with the estimate). In a yard of 99 4K
textures, texture memory fell from 2,144 MiB to 836-964 MiB on a walk, with no pixel in six still views more than 3/255 off
full resolution. Every number comes from software Vulkan.

40 to 46 (2026-12-22, engine PR 115 on `aaa/4.7`, reviewed by a second agent who rebuilt and re-ran it): step 3a. Texture arrays stream like 2D textures and a drop in detail is a GPU copy (`RenderingDevice::texture_copy_mipmaps`) instead of a second file read. Eight 4-layer 4096x4096 arrays at a 128 MiB budget: 360.5 MiB with streaming off, 47.6 MiB street view and 55.6 MiB close view with GPU feedback, pixels identical (reproduced by the reviewer, also with the safe and separate render thread). Held at 46: the D3D12 copy-box change was not compiled by anyone, lightmaps and virtual textures are missing, mips still change without a fade (step 3b), no GPU timings.

46 to 50 (2026-12-22, engine PR 125 on `aaa/4.7`, reviewed by a second agent who rebuilt and re-ran it): step 3b. Detail fades in
over 0.2 s instead of popping, and fades out before a tight budget takes it away. After a camera jump to a brick wall, the
biggest mean change between two frames fell from 7.0 to 1.7 of 255, and the settled picture is identical. An exported game with
baked shaders compiles no material shaders at start (10 without baking). Held at 50: no virtual textures or lightmaps, no GPU
timings, D3D12 and Metal never run.

50 to 58 (2026-12-22, engine PR 142 on `aaa/4.7`, reviewed by a second agent who rebuilt and re-ran it): step 4. Virtual
textures: large textures load only the 128x128 pages on screen, in any material, without a new import. A ground with three 16K
maps at 1440p: 683 MiB fully loaded, 63 MiB virtual, 43 MiB with whole mips at a 64 MiB budget. In a close-up the virtual ground
differs from full resolution by 1.9 of 255 on average, whole mips by 7.7. 32 kinds of texture lookups look the same as without it
(67 of 67 checks). The picture is final about 20 frames after a camera jump, counted by the author on a software renderer.
Held at 58: decals are not virtual, tiled 4K walls gain only 2 to 4 times, no GPU timings, slanted surfaces with anisotropic
filtering not checked on a GPU, D3D12 and Metal never run, CONA not measured.

58 to 62 (2026-12-22, engine PR 196 on `aaa/4.7`; proposed by the author, for the reviewer to confirm): textures embedded in
imported models stream too (`PortableCompressedTexture2D`, `gltf/embedded_image_handling=2`), with no new import. Those are 2.0 of
the 2.7 GB of image textures on a CONA street. CONA at LOW with the detail a 1440p screen needs: a furnished shop holds 1,915
instead of 3,604 MB of textures, a street 1,950 instead of 3,845, all video memory about 3.5 GB. One frozen frame, streamed and
at full size, differs by 2 of 255 at most. Pictures taken right after 4 m and 12 m jumps match the settled ones. Held at 62: LOW
at a low resolution says little about 4 GB at 1440p HIGH, no GPU timings, no virtual decals, D3D12 and Metal never run.

## What 100 looks like

Mip streaming in every AAA engine; virtual texturing in Unreal and id Tech; neural texture compression next (R20).

## Sub-features a 100 requires

1. Mip streaming with a memory budget
2. GPU feedback for residency
3. Virtual textures for terrain and decals
4. Async upload
5. Budget reporting

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- CONA city VRAM 4 GB or less at 1440p HIGH (`--perf`).
- Mip settled within 0.5 s of a camera jump (frames counted in a harness test).

## Evidence that proves it

- Memory graph
- Blur test frames

## Where we are

- **Stock Godot 4.7.2:** None; every texture fully resident.
- **Ours:** Imported 2D textures, texture arrays and textures embedded in imported models stream (Forward+ and Mobile, off by default). Settings are under
  `rendering/textures/streaming/`. Forward+ measures what it needs on the GPU and fades mips; Mobile, XR and reflection probes estimate it.
  In Forward+, textures from `virtual_texture_size` pixels up load pages instead of whole mips (0, the default, turns that off).
- **Not streamed:** textures embedded in text scenes, images imported without mipmaps, cubemaps, 3D textures, lightmaps. Texture arrays,
  decals and UI are never virtual.
- **Gap to 100:** Virtual decals, and proof on a real GPU
  (settle time, frame cost, CONA's 4 GB target).

**Testing with virtual textures on:** `virtual.sh` is the check for them. The older mip checks (`checks.sh`) read which mips are
loaded, and a virtual texture has no such mips, so their mip lines report FAIL by design when `virtual_texture_size` is at or
below the size of the test yard's 4K textures. Run them with it at 0 or 8192, where all 76 pass.

## How it gets built

- **Engine or add-on:** Engine C++.
- **Depends on:** [T13](T13-memory-and-load-budgets.md)

Next steps, in order:

1. GPU timings on Thor, and CONA at 1440p HIGH
2. Virtual decals
3. Lightmaps: measured and put off. The pool's whole lightmap is 4.25 MiB. Worth it once a scene has 4096 atlases (64 MiB each)
