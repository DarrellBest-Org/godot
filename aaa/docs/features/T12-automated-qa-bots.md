# T12 Automated QA bots (added 2026-12-21)

**Rating: 35 / 100.** Goal: 100. Bots that play and find bugs.

**Rating basis:** Our routes and seeded defects (merged) find known faults; no exploration.

## What 100 looks like

Exploration bots at EA and Ubisoft.

## Sub-features a 100 requires

1. Scripted routes
2. Exploratory agents
3. Stuck and fall detection

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Exploration finds 90% or more of 20 seeded defects (holes, stuck spots, falls) in 30 min (pytest).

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
