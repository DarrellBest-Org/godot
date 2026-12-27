# T7 Engine builds and releases

**Rating: 25 / 100.** Goal: 100. Building and shipping our own Godot.

**Rating basis:** Our build scripts and workflow (merged), but no build has run because Actions are off.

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

## Evidence that proves it

- Workflow run link, smoke log

## Where we are

- **Stock Godot 4.7.2:** Official binaries only.
- **Ours:** `build.sh`, `install.sh`, workflow builds `aaa/4.7` (PR 26, merged). Actions are off. `build.sh` also
  runs on a Windows machine from Git Bash with MSVC, and refuses a checkout too deep for MSVC's path limit
  (`claude/windows-engine-build`; ENGINE.md "On Windows").
- **Gap to 100:** Actions on, first release.

## How it gets built

- **Engine or add-on:** Tools.
- **Depends on:** none

Next steps, in order:

1. Owner turns Actions on
2. First build
