# T12 Automated QA bots (added 2026-12-21)

**Rating: 68 / 100.** Goal: 100. Bots that play and find bugs.

**Rating basis:** Scripted routes now have an exploratory agent. In the nine-room test it found all 20
seeded faults in 251.8 seconds of game time, replayed every report and raised no false alarms on the clean
level. That clears the 90% target within 30 minutes. The score still leaves room for full game routes,
interactive obstacles and reference hardware runs. See the [coverage map](../images/explorer-coverage.png)
and the [measured results](https://github.com/DarrellBest-Org/godot/issues/380).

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

- Run `pytest -q -s tests/test_explore.py` for the seeded report, clean run and reproduction checks.

## Where we are

- **Stock Godot 4.7.2:** None.
- **Ours:** Scripted routes and `aaa explore` with coverage maps and replay positions.
- **Gap to 100:** More varied levels, doors, lifts and real game input.

## How it gets built

- **Engine or add-on:** Tools.
- **Depends on:** [T1](T1-agent-control-cli-and-mcp.md)

Next steps, in order:

1. Exercise levels with doors and lifts.
2. Measure a complete game route on reference hardware.
