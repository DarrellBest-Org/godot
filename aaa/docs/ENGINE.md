# Building and installing the engine

The platform's own Godot: the .NET editor and export templates, built from an upstream engine ref
(godotengine/godot, today `4.7.2-stable`, the release CONA ships on) for Linux, Windows and macOS. The fork
carries no upstream tags, so CI checks the engine out from upstream. The steps are in `engine/build.sh`;
GitHub Actions (`.github/workflows/aaa_engine.yml`) and a local machine run the same script.

## Why a pinned ref

The fork's master is upstream's 4.9-dev. CONA ships on 4.7.2 .NET, so the editor is built from the
`4.7.2-stable` tag until a move is tested on CONA. Engine patches (milestone 5) will go on a branch cut from
that tag; the workflow takes any ref.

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
