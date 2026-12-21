# AAA feature specs

One file per feature. Each file covers:

- what 100 looks like, naming the shipped engines and games that set the bar
- the sub-features a 100 needs
- acceptance criteria, with budgets on named hardware
- the evidence that proves it
- where stock Godot 4.7.2 and our work stand
- whether it needs engine C++ on `aaa/4.7` or can be an add-on
- what it depends on

**The goal is 100 on every feature, the agent tooling included** (owner, 2026-12-21).

Rated 2026-12-21: **77 features, overall 33 of 100** (rendering 30, post 43, geometry and systems 29, tools 39).

The earlier catalog had 52 features at 40. The overall score dropped because 25 new features were added at the 2026
bar, and most of them start near 0. Seven existing features were also re-rated against the 2026 bar:

| Feature | Old | New |
|---|---|---|
| R1 | 68 | 60 |
| R3 | 30 | 28 |
| R6 | 52 | 50 |
| R10 | 52 | 50 |
| P1 | 60 | 55 |
| P2 | 45 | 40 |
| G10 | 50 | 45 |

## How ratings work

- **0** means nobody has worked on it.
- **100** means fully built, as good as the best shipped engines, and proven within budget on the reference
  hardware.
- Open PRs count at about 70% of their value until merged.
- A feature with no real-GPU measurement is capped at 70.
- A PR that changes a rating edits the table in `AGENTS.md` and the feature's file, and its evidence justifies the
  change.

## Reference hardware and frame budget

| Machine | Role | Status |
|---|---|---|
| NVIDIA RTX 3080 (walkingcorpses' Windows 11 PC) | The measured reference today | Pool numbers in PRs 7, 10, 16, 17, 25 |
| Thor (owner's Linux dev machine) | Main reference | No run yet; record its GPU model here at the first perf run |
| Steam Deck | Minimum spec (CONA aims for Steam Deck Verified) | Never run |

ML features (DLSS 5, neural texture compression, FSR ML) need RTX 40/50 or Radeon RX 9000 cards. None is in our
loop, so those features cannot be proven yet.

The target is 1440p output at 60 fps at HIGH on the RTX 3080, with 14 ms of GPU time. The rest of the 16.6 ms frame
is headroom. Steam Deck targets 800p at 30 fps at LOW.

Feature specs refer to this per-pass GPU budget (HIGH, RTX 3080):

| Pass | Budget (ms) |
|---|---|
| Geometry, depth, visibility | 3.0 |
| Shadows | 2.0 |
| Direct lighting (many lights) | 1.5 |
| Global illumination | 2.5 |
| Reflections | 1.0 |
| Volumetrics and fog | 1.0 |
| Transparency, particles, water | 1.0 |
| Post, AA and upscaling | 1.5 |
| Headroom | 0.5 |
| **Total** | **14.0** |

## Index

### Rendering and lighting (average 30)

| ID | Feature | Rating | Built in |
|---|---|---|---|
| R1 | [Core renderer](R1-core-renderer.md) | 60 | Engine C++ on `aaa/4 |
| R2 | [Baked global illumination](R2-baked-global-illumination.md) | 62 | Both |
| R3 | [Dynamic global illumination](R3-dynamic-global-illumination.md) | 28 | Engine C++ on `aaa/4 |
| R4 | [Probe GI volumes](R4-probe-gi-volumes.md) | 22 | Engine C++ for runtime relight; placement tooling as an add-on |
| R5 | [Shadows](R5-shadows.md) | 50 | Engine C++ |
| R6 | [Reflections](R6-reflections.md) | 50 | Engine C++ (oblique near plane, RT); probe tooling as an add-on |
| R7 | [Hardware ray tracing](R7-hardware-ray-tracing.md) | 5 | Engine C++ |
| R8 | [Volumetric fog and light shafts](R8-volumetric-fog-and-light-shafts.md) | 55 | Engine C++ for the froxel changes |
| R9 | [Sky, atmosphere and clouds](R9-sky-atmosphere-and-clouds.md) | 30 | Add-on (sky shader and compute) first; engine only if shadows need it |
| R10 | [Materials and shaders](R10-materials-and-shaders.md) | 50 | Add-on first (shader library); engine C++ only for new shading models |
| R11 | [Decals](R11-decals.md) | 55 | Add-on |
| R12 | [Subsurface scattering](R12-subsurface-scattering.md) | 25 | Engine C++ |
| R13 | [Water](R13-water.md) | 22 | Add-on |
| R14 | [Terrain](R14-terrain.md) | 12 | Add-on, or a maintained third-party add-on adopted |
| R15 | [Light cookies and IES profiles](R15-light-cookies-and-ies-profiles.md) (new) | 30 | Add-on (IES to cookie texture) first |
| R16 | [Many lights](R16-many-lights.md) (new) | 35 | Engine C++ |
| R17 | [Transparency, glass and refraction](R17-transparency-glass-and-refraction.md) (new) | 35 | Engine C++ |
| R18 | [Weather and wet surfaces](R18-weather-and-wet-surfaces.md) (new) | 15 | Add-on |
| R19 | [Real-time path tracing](R19-real-time-path-tracing.md) (new) | 0 | Engine C++ |
| R20 | [Neural rendering](R20-neural-rendering.md) (new) | 0 | Engine C++ plus vendor SDKs |
| R21 | [Tessellation and displacement](R21-tessellation-and-displacement.md) (new) | 5 | Engine C++ |
| R22 | [Volumetric effects](R22-volumetric-effects.md) (new) | 10 | Engine C++ |

### Post, camera and image quality (average 43)

| ID | Feature | Rating | Built in |
|---|---|---|---|
| P1 | [Anti-aliasing](P1-anti-aliasing.md) | 55 | Engine C++ |
| P2 | [Upscaling and frame generation](P2-upscaling-and-frame-generation.md) | 40 | GDExtension per vendor SDK, engine C++ hooks where needed |
| P3 | [Tonemapping and grading](P3-tonemapping-and-grading.md) | 66 | Add-on |
| P4 | [Auto exposure](P4-auto-exposure.md) | 50 | Add-on |
| P5 | [Depth of field](P5-depth-of-field.md) | 55 | Add-on first |
| P6 | [Motion blur](P6-motion-blur.md) | 35 | Add-on |
| P7 | [Lens effects](P7-lens-effects.md) | 45 | Add-on |
| P8 | [HDR display output](P8-hdr-display-output.md) | 35 | Add-on |
| P9 | [High resolution and 4K](P9-high-resolution-and-4k.md) | 60 | Add-on |
| P10 | [Shader compile stutter](P10-shader-compile-stutter.md) | 65 | Add-on (test) and export settings |
| P11 | [Denoising](P11-denoising.md) (new) | 0 | Engine C++ plus vendor SDKs |
| P12 | [Variable rate shading](P12-variable-rate-shading.md) (new) | 10 | Engine C++ |

### Geometry, worlds, content and gameplay systems (average 29)

| ID | Feature | Rating | Built in |
|---|---|---|---|
| G1 | [Mesh LOD and visibility ranges](G1-mesh-lod-and-visibility-ranges.md) | 55 | Add-on |
| G2 | [Impostors and far detail](G2-impostors-and-far-detail.md) | 40 | Add-on |
| G3 | [Virtual geometry](G3-virtual-geometry.md) | 0 | Engine C++, the largest engine job on the list |
| G4 | [Occlusion culling](G4-occlusion-culling.md) | 42 | Engine C++ |
| G5 | [Texture streaming](G5-texture-streaming.md) | 0 | Engine C++ |
| G6 | [Large worlds and streaming](G6-large-worlds-and-streaming.md) | 25 | Add-on first; engine C++ for loading priorities |
| G7 | [Procedural assets (Blender kits)](G7-procedural-assets-blender-kits.md) | 55 | Add-on and tools |
| G8 | [Rubble and debris](G8-rubble-and-debris.md) | 50 | Add-on |
| G9 | [Vegetation and foliage](G9-vegetation-and-foliage.md) | 30 | Add-on |
| G10 | [Animation](G10-animation.md) | 45 | Engine C++ or GDExtension for motion matching |
| G11 | [Characters and digital humans](G11-characters-and-digital-humans.md) | 5 | Engine C++ and add-ons; RigLogic is MIT now |
| G12 | [Cloth and hair simulation](G12-cloth-and-hair-simulation.md) | 12 | Engine C++ or GDExtension |
| G13 | [Physics](G13-physics.md) | 58 | Add-on for tests |
| G14 | [Destruction](G14-destruction.md) | 12 | Add-on first, engine if needed |
| G15 | [Navigation and AI](G15-navigation-and-ai.md) | 38 | Add-on |
| G16 | [VFX](G16-vfx.md) | 42 | Add-on |
| G17 | [Audio](G17-audio.md) | 42 | Add-on; Steam Audio GDExtension |
| G18 | [Cinematics](G18-cinematics.md) | 30 | Add-on |
| G19 | [Networking](G19-networking.md) | 30 | Add-on |
| G20 | [Crowds and mass entities](G20-crowds-and-mass-entities.md) (new) | 5 | Add-on |
| G21 | [Save and world state](G21-save-and-world-state.md) (new) | 25 | Add-on |
| G22 | [Localization and accessibility](G22-localization-and-accessibility.md) (new) | 50 | Add-on |
| G23 | [UI framework](G23-ui-framework.md) (new) | 60 | Add-on |
| G24 | [Input and haptics](G24-input-and-haptics.md) (new) | 45 | GDExtension |
| G25 | [Facial animation and performance capture](G25-facial-animation-and-performance-capture.md) (new) | 0 | Add-on and tools |
| G26 | [Procedural content generation in the engine](G26-procedural-content-generation-in-the-engine.md) (new) | 10 | Add-on |
| G27 | [ML animation and deformers](G27-ml-animation-and-deformers.md) (new) | 0 | GDExtension |
| G28 | [AI-driven characters](G28-ai-driven-characters.md) (new) | 0 | GDExtension |

### Tools, pipeline and the agent platform (average 39)

| ID | Feature | Rating | Built in |
|---|---|---|---|
| T1 | [Agent control (CLI and MCP)](T1-agent-control-cli-and-mcp.md) | 68 | Add-on and tools |
| T2 | [Visual testing and baselines](T2-visual-testing-and-baselines.md) | 58 | Tools |
| T3 | [Lighting reference](T3-lighting-reference.md) | 65 | Tools; in-engine needs R19 |
| T4 | [Lighting A/B](T4-lighting-a-b.md) | 45 | Tools |
| T5 | [Profiling and performance gates](T5-profiling-and-performance-gates.md) | 45 | Tools |
| T6 | [Editor and asset validation](T6-editor-and-asset-validation.md) | 55 | Tools |
| T7 | [Engine builds and releases](T7-engine-builds-and-releases.md) | 25 | Tools |
| T8 | [Engine (C++) changes](T8-engine-c-changes.md) | 3 | Engine C++ |
| T9 | [Platforms](T9-platforms.md) | 55 | Tools |
| T10 | [Asset pipeline and interchange](T10-asset-pipeline-and-interchange.md) (new) | 50 | GDExtension |
| T11 | [Crash reporting and telemetry](T11-crash-reporting-and-telemetry.md) (new) | 10 | Add-on |
| T12 | [Automated QA bots](T12-automated-qa-bots.md) (new) | 35 | Tools |
| T13 | [Memory and load budgets](T13-memory-and-load-budgets.md) (new) | 25 | Tools |
| T14 | [Generative content pipeline](T14-generative-content-pipeline.md) (new) | 20 | Tools |
| T15 | [Collaboration and version control](T15-collaboration-and-version-control.md) (new) | 30 | Tools |

## Sources (opened 2026-12-21)

- [Unreal Engine 5.8 is now available](https://www.unrealengine.com/en-US/news/unreal-engine-5-8-is-now-available) (2026-06-23): MegaLights production-ready, Lumen Lite, Mesh Terrain, PVE, MetaHuman Collections, Dataflow, Chaos Cloth, Movie Render Graph, MCP plugin, Sandboxes.
- [Unreal Engine 5.7 is now available](https://www.unrealengine.com/news/unreal-engine-5-7-is-now-available) (2025-11-12): PCG and Substrate production-ready, Nanite Foliage, MegaLights beta, AI assistant.
- [Unreal Engine 5.6 is now available](https://www.unrealengine.com/en-US/news/unreal-engine-5-6-is-now-available): hardware-RT Lumen at 60 fps, Fast Geometry Streaming, MetaHuman Creator in engine.
- [DLSS 5, ACE and RTX Kit 2026.3](https://developer.nvidia.com/blog/whats-new-for-game-developers-dlss-5-with-3d-guided-neural-rendering-nvidia-ace-updates-and-new-rtx-kit-capabilities) (2026-09-22): 3D-guided neural rendering, neural texture compression, RTX Mega Geometry 2.0, ReSTIR PT.
- [DLSS 4.5](https://developer.nvidia.com/blog/nvidia-dlss-4-5-delivers-super-resolution-upgrades-and-new-dynamic-multi-frame-generation) (2026-01-14): second-generation transformer super resolution, dynamic multi frame generation.
- [AMD FSR Redstone for developers](https://gpuopen.com/learn/amd-fsr-redstone-developers-neural-rendering/) (2025-12-10): ML upscaling, ML frame generation, Ray Regeneration, Radiance Caching.
- [How id Software used neural rendering and path tracing in Doom: The Dark Ages](https://developer.nvidia.com/blog/how-id-software-used-neural-rendering-and-path-tracing-in-doom-the-dark-ages) (2025-09-30).
- [SIGGRAPH 2026 Advances in Real-Time Rendering](https://advances.realtimerendering.com/s2026/): ORCA path-tracing cache (EA SEED), PSSR (Sony), variable rate ray tracing (Infinity Ward), Smolder volumetrics (IO Interactive), adaptive tessellation (Meta).
- [Godot 4.7 release](https://godotengine.org/releases/4.7/): HDR output, AreaLight3D, clearcoat, gyro aiming.
- [What's new in Unity 6.4](https://docs.unity3d.com/6000.4/Documentation/Manual/WhatsNewUnity64.html): LOD preview, PSO tracing and warming.
- [Building Afterlight with Astra](https://developers.openai.com/blog/building-afterlight-with-astra): the look bar.

Older features named in the specs (Nanite, Lumen, Motion Matching, ML Deformer, MetaSounds, Virtual Shadow Maps)
come from earlier Unreal releases and studio talks. Their sources were not re-opened today.
