# G19 Networking

**Rating: 45 / 100.** Goal: 100. Multiplayer.

**Rating basis:** Stock high-level multiplayer plus the G19 opt-in relevancy/delta replication, jitter interpolation and bandwidth reports (PR #306). Real eight-client ENet runs over a LAN and a private overlay network each converged all 8,000 pairs, including the custom-fork host over the overlay (50.99 kbit/s mean and 51.20 kbit/s peak snapshot payload; 4.19 ms mean server CPU tick). The custom 4.7.2 fork passes the synthetic eight-client/1,000-object suite, including 10% loss, ±35 ms jitter and duplicate packets; payload mean 50.14 and per-client peak 51.20 kbit/s, convergence 1.25 s after moving objects stop. Partial credit for replication and reporting; prediction/rollback, dedicated server tooling and total WAN wire cost remain unproven.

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

- 8 players, 1,000 replicated objects at NET 64 kbit/s or less per client (snapshot payload proven in the simulator; independent total-wire measurement remains outstanding).

## Evidence that proves it

- [Measured bandwidth graph](../images/net-bandwidth.svg): per-client payload mean and tick peak, per-type bandwidth time series, convergence and CPU cost. ENet tested on a LAN and private overlay network; WAN and total wire usage remain outstanding.

## Where we are

- **Stock Godot 4.7.2:** High-level multiplayer, ENet, WebRTC.
- **Ours:** G19 state replication and metrics in `addons/aaa_net`, with a deterministic simulator and ENet LAN harness.
- **Gap to 100:** Prediction/rollback, production dedicated server tools, total-wire and internet validation, deployment/security integration and in-game scale.

## How it gets built

- **Engine or add-on:** Add-on.
- **Depends on:** none

Next steps, in order:

1. Verify actual total wire bandwidth and convergence over real networks, then implement prediction/rollback and dedicated server tooling.
