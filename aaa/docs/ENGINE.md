# Building and installing the engine

The platform's own Godot: the .NET editor and export templates, built from an upstream engine ref
(godotengine/godot, today `4.7.2-stable`, the release CONA ships on) for Linux, Windows and macOS. The fork
carries no upstream tags, so CI checks the engine out from upstream. The steps are in `engine/build.sh`;
GitHub Actions (`.github/workflows/aaa_engine.yml`) and a local machine run the same script.

## Why a pinned ref

The fork's master is upstream's 4.9-dev. CONA ships on 4.7.2 .NET, so the editor is built from the
`4.7.2-stable` tag until a move is tested on CONA. Engine patches are on `aaa/4.7`, a branch
cut from that tag; the workflow takes any ref.

## Current build status (2026-12-31)

Local engine builds from the custom `aaa/4.7` branch have been exercised, including the custom
4.7.2 .NET build `ce658197e` used in feature-specific native verification and the merged native
limb-solver engine revision [`03575a443e`](https://github.com/DarrellBest-Org/godot/commit/03575a443e9c41b554e6afd7532c32e5eb23e8f4).
That is not evidence of a reproducible published multi-platform editor and matching export-template release.
For in-project acceptance use the pinned custom build, not an unmodified upstream tag or stock editor.
[#442](https://github.com/DarrellBest-Org/godot/issues/442) tracks verified source/binary/template provenance,
local build matrix, test installation and export/launch smoke. Use authorized existing local builds;
paid hosted CI, release publication and active installation changes are not part of the current
verification task. The upstream-ref workflow and local-build instructions below describe available
mechanics, not an instruction to publish or deploy.

## In GitHub Actions

Needs Actions enabled on the fork (Settings, Actions, General). Then either:

- Actions tab, "AAA engine builds", Run workflow (ref, templates on or off): zips land as run artifacts for
  2 days, or
- push a tag `aaa-engine-<engine ref>-<n>` (e.g. `aaa-engine-4.7.2-stable-1`) on a commit that has
  `aaa/engine/`: that engine ref is built and published as a GitHub prerelease with SHA256 sums. Publishing
  deletes every older `aaa-engine-*` release and its tag, so only the newest build is kept; workflow artifacts
  expire after 2 days.

Upstream's own CI (the "GHA" workflow) also lives in the fork and would build every platform on every push once
Actions is enabled. Upstream gave it an off switch: add the repository variable `DISABLE_GODOT_CI` = `true`
(Settings, Secrets and variables, Actions, Variables).

The builds are unsigned. On macOS clear the quarantine flag after unzipping: `xattr -cr <folder>`. macOS export
templates are not packaged into `macos.zip` yet (no game ships on macOS).
The macOS editor needs macOS 14 or later: it links a pinned MoltenVK 1.4.2 built for macOS 14
(`aaa/engine/install_moltenvk_macos.sh`, sha256-checked). Windows builds install the Direct3D 12 SDK; both
install ANGLE when it can be fetched.

## On a machine

```bash
python3 -m pip install scons            # plus a C++ toolchain and the .NET 8 SDK
git -C ~/godot worktree add --detach ~/engine-4.7.2 4.7.2-stable
aaa/engine/build.sh ~/engine-4.7.2 linuxbsd ~/engine-out            # add --editor-only to skip templates
aaa/engine/install.sh ~/engine-out/godot-4.7.2-stable-linuxbsd-dotnet   # or the release .zip
```

`install.sh` makes a self-contained install (settings and export templates beside the editor, `._sc_`) in
`~/tools/godot-aaa/` and points `~/tools/godot-aaa/godot` at it. Use that path as `AAA_GODOT` for the platform
tools and as `GODOT` for CONA's scripts. A stock Godot stays untouched.

On the cloud container (4 cores, no LTO) the Linux editor takes about 35 minutes; templates add two more builds.

### On Windows

Run `build.sh` from Git Bash with the Visual Studio Build Tools (C++ workload) installed; SCons finds MSVC by
itself, no developer prompt needed. Three things stop a Windows build that CI never meets:

- **Keep the checkout shallow**, e.g. `C:\src\engine-4.7.2`. MSVC's `cl.exe` cannot write an object file whose
  full path passes 259 characters, even with Windows long paths on, and stops with the unhelpful
  `fatal error C1083: Cannot open compiler generated file: '': Invalid argument`. SCons writes objects under
  `bin\obj` with the suffix `.windows.template_release.x86_64.obj` for release templates and
  `.windows.editor.x86_64.obj` for the editor. The `.mono` tag applies to executable names only.
  The preflight uses the shorter suffix for `--editor-only` and skips nested Git checkouts.
  `build.sh` now refuses a checkout that is too deep before downloading anything
  (`aaa/engine/check_windows_paths.py`, which prints how much shallower it must be). A `subst` drive does not
  help: the build resolves it back to the real path. Clone with `git -c core.longpaths=true clone ...`: the
  fork's own test baselines have paths git cannot check out otherwise.
- **`python3` may be the Microsoft Store stub**, which only prints "Python was not found". `build.sh` takes the
  first of `python3` and `python` that runs, and runs SCons as `python -m SCons` when pip left no `scons` on PATH.
- The SDKs come from the engine's own scripts, which `build.sh` runs: AccessKit and Direct3D 12 (the build fails
  without Direct3D 12), ANGLE when it can be fetched.

## Where our engine differs from stock on purpose

Fixes on `aaa/4.7` that change a picture stock Godot draws. Check each one when the engine moves to a newer Godot: an
upstream merge must not undo it.

- **A sky's light follows the background energy and the camera exposure once.** Stock 4.7.2 applies both twice to sky
  ambient light, sky reflections and the light of a half-resolution sky pass, and the energy twice to the lightmapper's
  sky and SDFGI too: `background_energy_multiplier` 2 gives 4 times the light. Upstream has the camera
  exposure half as [issue 125139](https://github.com/godotengine/godot/issues/125139), closed as not planned, and its fix
  [125140](https://github.com/godotengine/godot/pull/125140) was not merged. In our engine the sky's radiance map leaves
  the energy out, and everything that reads the map multiplies by the current energy, so light also follows an energy
  raised from 0 ([issue 111214](https://github.com/godotengine/godot/issues/111214)). In the Compatibility renderer the
  energy now scales the sky in linear light, as [110911](https://github.com/godotengine/godot/pull/110911) does upstream.
  Guard: `tests/test_sky_energy.py`. A game that must look the same on both engines keeps the multiplier at 1 and dims
  or brightens the sky in its material.
- **A plain-colour sky lights with the colour it shows.** Stock 4.7.2 gives SDFGI the environment's background colour
  (`BG_COLOR`) as if the sRGB value were linear light, though the visible sky, the ambient light and the clear colour are
  all converted. A mid grey-blue sky then lights a room about 1 stop too brightly and with the wrong tint
  ([#511](https://github.com/DarrellBest-Org/godot/issues/511)). Our engine converts it, for `ProbeGIVolume` and the final
  gather too, so an SDFGI scene with a plain-colour sky is darker than in stock. Sky materials and the clear colour are
  not affected. Guard: `tests/test_plain_sky.py`. Picture: `docs/images/plain-sky.jpg`. A game that wants the old light
  raises the background energy.
