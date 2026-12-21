# G19 Networking

**Rating: 30 / 100.** Goal: 100. Multiplayer.

## What 100 looks like

Iris replication in Unreal, rollback in fighting games.

## Sub-features a 100 requires

- Replication with relevancy
- Prediction and rollback
- Dedicated server tools

## Acceptance criteria and budgets

All numbers on the reference hardware in [README](README.md#reference-hardware-and-frame-budget), at the stated
preset, from `aaa playtest --route --perf` unless the line says otherwise.

- 8 players, 1,000 replicated objects under 64 kbit/s per client

## Evidence that proves it

- Bandwidth graph

## Where we are

- **Stock Godot 4.7.2:** High-level multiplayer, ENet, WebRTC.
- **Ours:** Nothing in the fork; CONA has its own sim netcode over Steam.
- **Gap to 100:** Everything at scale.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** none

Next steps, in order:

1. Survey before building
