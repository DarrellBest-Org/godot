# R5 Shadows

**Rating: 56 / 100.** Goal: 100. Shadows from the sun and local lights.

**Rating basis:** Stock credit: cascaded shadow maps, PCSS-style soft shadows and contact shadows are solid; we have built nothing. No virtual or cached shadows. 45 to 48 (2026-12-22): stained glass casts real coloured light (sub-feature 8): it shades surfaces, lead bars and objects block it, and it softens with distance. Colour and energy are within 5% of the expected value in the test room; in the pool, four of five patches are within 10% of Cycles and one is 17% off. One fixed sun and window set, and the GPU cost is not measured, so no more credit. 48 to 56 (2026-12-22): fork PR 120 (`aaa/4.7`, reviewed by a second agent) traces the sun's shadow in opaque surfaces: sharp at the contact, softer with distance (sub-feature 4, sun only), cut out by leaves (7, partial), with no distance limit (9, partial). A penumbra that should be 0.180 m wide measures 0.189 m. Held back by noise in motion (error 0.19 against a long average while the camera turns, 0.02 when still), sun light only, no comparison with Cycles, and no GPU timings.

## What 100 looks like

Unreal's Virtual Shadow Maps: one 16k virtual page table per light, only visible pages rendered and cached between frames, sharp at any distance. Ray-traced soft shadows in id Tech 8 and Cyberpunk 2077; MegaLights in UE 5.8 for many shadowed area lights.

## Sub-features a 100 requires

1. Virtual shadow maps for the sun: page table, page marking from the depth buffer, render only visible pages (UE VSM). Target: shadow texel 1 cm or less within 10 m (measured with a texel test pattern).
2. Page caching for static geometry: invalidate only pages that changed. Target: shadow PASS-MS 1 ms or less on a static scene.
3. Local-light virtual shadows (spot and point). Target: 100 shadowed lights at PASS-MS 2 ms or less.
4. Ray-traced shadows with area-light penumbras (R7). Target: STOPS 0.3 or less vs Cycles in penumbra regions.
5. Contact shadows (screen-space) on all lights. Target: no visible gap under props (SSIM 0.97 or higher vs Cycles crop).
6. Dynamic objects shadowed over baked light without double-darkening (Afterlight item 9). Target: STOPS 0.2 or less vs Cycles in the overlap.
7. Foliage and alpha-tested shadows without aliasing (opacity micro-maps on RT). Target: TSTAB 0.97 or higher in a tree shadow.
8. Translucent and coloured shadows (stained glass). Target: tint within 10% of Cycles.
9. Distance-field or far shadows for kilometres of city. Target: buildings shadow 2 km away.
10. Temporal filtering against shimmer. Target: TSTAB 0.98 or higher while walking.

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Shadow PASS-MS 2 ms or less at 1440p HIGH on RTX 3080.
- TSTAB 0.98 or higher on the walk route (to build).
- STOPS 0.2 or less vs Cycles in dynamic-over-baked overlap regions (`aaa reference`).
- Texel test: 1 cm or less within 10 m (harness pattern scene, to build).

## Evidence that proves it

- Near and far crops
- Walk video
- Cost table

## Where we are

- **Stock Godot 4.7.2:** Cascaded shadow maps, soft shadows, AreaLight3D shadows (4.7). No contact shadows: screen-space ones for directional lights are on this fork's master (`rendering/lights_and_shadows/contact_shadow/enabled`), not in 4.7.2 or `aaa/4.7`.
- **Ours:** `AaaStainedGlass`: coloured, shadowed sunlight through stained glass (lights carrying a photograph of the windows).
- **Ours (PR 120):** `rendering/ray_tracing/sun_shadows` (on by default when ray tracing is on): one ray per pixel towards the sun disc (`light_angular_distance`), denoised over 32 frames and a spatial filter. Shadow maps are still drawn for transparent surfaces, fog, reflection probes and other lights, so its cost comes on top of theirs for now. [Pool, shadow map vs ray traced](../images/rt-step3-pool-view3.jpg), [close up](../images/rt-step3-pool-view3-crop.jpg).
- **Ours:** `AaaContactShadows` (sub-feature 5, partial): screen-space contact shadows for a directional, omni or spot light as a post effect, and `AaaShadowTuning` for the sun's bias and blur. On the contact test scene, 11.8 m away, the error under 2 cm slats against a 16384 shadow map falls from 0.091 to 0.042 (0.034 with both); stones and feet gain little or nothing from the effect and more from the tuning. One light per effect, the light's share of a pixel is estimated, no Cycles comparison, no GPU timings. On a scene of real assets (railing, fence, ladder, crate, chairs, plants) the add-on changes the error against a 16384 shadow map by nothing (0.0435 to 0.0438) while `AaaShadowTuning` alone cuts it to 0.0197, and the fork master's engine contact shadows, at every length, thickness and blur tried, make it worse (0.044 to 0.064). So tune the shadow map first; the add-on is for thin lips. [Side by side](../images/contact-shadows.jpg), [limits and numbers](../COMMANDS.md#contact-shadows-aaacontactshadows).
- **Thor GPU (2026-12-23, iGPU, 960x540):** add-on +1.0 ms on real assets, +0.8 ms on the synthetic scene; the engine's pass +3.1 ms at length 2 and moves the shadows further from a 16k shadow map than having none (0.0611 against 0.0386). Both stay off by default; the add-on is for thin lips only.
- **Gap to 100:** Contact shadows inside the lighting pass for every light (backport master's), virtual or cached shadows, ray traced shadows for spot, point and area lights, steady shadows in motion, dynamic-over-baked, GPU timings.

## How it gets built

- **Engine or add-on:** Engine C++.
- **Depends on:** [R1](R1-core-renderer.md), [R7](R7-hardware-ray-tracing.md)

Next steps, in order:

1. Dynamic-over-baked shadow
2. Static shadow caching
3. Virtual shadow pages for the sun
