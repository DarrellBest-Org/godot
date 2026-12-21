# T12 Automated QA bots (added 2026-12-21)

**Rating: 35 / 100.** Goal: 100. Bots that play and find bugs.

## What 100 looks like

Exploration bots at EA and Ubisoft.

## Sub-features a 100 requires

- Scripted routes
- Exploratory agents
- Stuck and fall detection

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- A bot finds a seeded hole in the floor

## Evidence that proves it

- Bot report

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** Routes and seeded defects (merged).
- **Gap to 100:** Exploration.

## How it gets built

- **Engine or add-on:** Tools.
- **Depends on:** [T1](T1-agent-control-cli-and-mcp.md)

Next steps, in order:

1. Exploratory agent runs
