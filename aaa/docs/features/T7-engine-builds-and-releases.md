# T7 Engine builds and releases

**Rating: 25 / 100.** Goal: 100. Building and shipping our own Godot.

**Rating basis:** Our build scripts and workflow (merged). Local custom 4.7.2 .NET editors have since been exercised, including `ce658197e` in feature verification. These are not a verified, released multi-platform editor and matching export-template matrix. The rating is unchanged pending [#442](https://github.com/DarrellBest-Org/godot/issues/442).

## What 100 looks like

Every engine commit built for every platform and installed for the team.

## Sub-features a 100 requires

1. CI builds for Linux, Windows, macOS with .NET
2. Published releases
3. Installed on Thor

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- A tag builds Linux, Windows and macOS editors with exit code 0 (workflow run).
- The installed editor opens CONA headless and prints SMOKE OK (CONA smoke).

For the current [#442](https://github.com/DarrellBest-Org/godot/issues/442) milestone, first verify the pinned custom editor and matching templates on authorized local machines, including a clean C# import/export/launch smoke and exact artifact receipts. This does not replace the above full release and downstream smoke criteria.

## Evidence that proves it

- Workflow run link, smoke log
- For the current milestone: pinned source/build and artifact manifest, platform-specific smoke logs, reviewed release receipt when published.

## Where we are

- **Stock Godot 4.7.2:** Official binaries only.
- **Ours:** `build.sh`, `install.sh`, workflow builds `aaa/4.7` (PR 26, merged). Actions are off. `build.sh` also
  runs on a Windows machine from Git Bash with MSVC, and refuses a checkout too deep for MSVC's path limit
  (`claude/windows-engine-build`; ENGINE.md "On Windows").
- **Gap to 100:** Reproducible local/custom builds across supported platforms and matching templates, tested install/launch and reviewed release. Local custom builds exist but that matrix and published release are not yet established.

## How it gets built

- **Engine or add-on:** Tools.
- **Depends on:** none

Next steps, in order:

1. Complete [#442](https://github.com/DarrellBest-Org/godot/issues/442): pin custom source/build/template provenance and verify the supported build matrix on authorized local machines. No paid hosted CI.
2. Verify test installs and matching exports, then review release artifacts before publication or changing active installations.
