# T7 Engine builds and releases

**Rating: 25 / 100.** Goal: 100. Building and shipping our own Godot.

## What 100 looks like

Every engine commit built for every platform and installed for the team.

## Sub-features a 100 requires

- CI builds for Linux, Windows, macOS with .NET
- Published releases
- Installed on Thor

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- A tagged build installs on Thor and opens CONA

## Evidence that proves it

- Workflow run link, smoke log

## Where we are

- **Stock Godot 4.7.2:** Official binaries only.
- **Ours:** `build.sh`, `install.sh`, workflow builds `aaa/4.7` (PR 26, merged). Actions are off.
- **Gap to 100:** Actions on, first release.

## How it gets built

- **Engine or add-on:** Tools.
- **Depends on:** none

Next steps, in order:

1. Owner turns Actions on
2. First build
