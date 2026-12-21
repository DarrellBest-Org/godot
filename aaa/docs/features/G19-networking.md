# G19 Networking

**Rating: 25 / 100.** Goal: 100. Multiplayer.

**Rating basis:** Stock credit: high-level multiplayer, ENet, WebRTC. CONA's netcode is game code. Nothing in the fork.

## What 100 looks like

Iris replication in Unreal; rollback in fighting games.

## Sub-features a 100 requires

1. Replication with relevancy
2. Prediction and rollback
3. Dedicated server tools
4. Bandwidth reports

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- 8 players, 1,000 replicated objects at NET 64 kbit/s or less per client (to build).

## Evidence that proves it

- Bandwidth graph

## Where we are

- **Stock Godot 4.7.2:** High-level multiplayer, ENet, WebRTC.
- **Ours:** Nothing in the fork.
- **Gap to 100:** Scale and prediction.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** none

Next steps, in order:

1. Survey before building
