# G29 Abilities, attributes and effects

**Rating: 45 / 100.** Goal: 100.

**Rating basis:** 15 points for reversible attribute changes, 15 for effect lifetimes, tags and ability
costs, and 15 for local replay, restore and inspection. Network prediction, editor authoring and
consistent performance at scale remain open.

## What 100 looks like

Use Unreal Engine's Gameplay Ability System as the comparison. Designers can author and inspect a
chain of effects. A player can interrupt it, reconnect or load a save and see the same result.

## Sub-features a 100 requires

1. Compute attributes from base values and active modifiers. Removing modifiers in any order restores the base.
2. Resolve costs, cooldowns, tags, cancellation and timed effects on a simulation clock.
3. Preserve event order, active effects and remaining durations on restore and replay.
4. Inspect active state, author effects visually and reconcile predictions with an authoritative peer.

## Acceptance criteria and budgets

For a Ryzen 9 9950X3D and separately on Steam Deck, simulate 1,000 owners with five effects each for
120 ticks. Target at most 1 ms for both mean and p95 tick time, zero steady memory growth and no
processing on idle owners. Report p99, maximum and wake counts too. The 2 ms regression guard
is for slower test machines. Compare final values, tags and tick counts across frame rates and a long step.

## Evidence that proves it

Run `pytest -q tests/test_abilities.py` from `aaa/` with Godot 4.7.2. Inspect the `BUILD ABILITIES`
report from `abilities_check.gd` for clock invariance, removal order, restore and replay equality,
reentrant callbacks, freed owners and timing distribution. For networking, also compare two peers
after packet loss and a reconnect.

## Where we are

For shared recordings, disable automatic processing and manually step every owner on the same clock,
including idle owners. The event sink requires ordered timestamps. A single step processes at most
4,096 due events and carries any remaining time to the next step. Replay reports an incomplete step
instead of dispatching an event ahead of its clock.

The [tests](../../tests/test_abilities.py) cover the local simulation and event replay. A cooperative
simulation in one process does not establish network correctness. Track the remaining work in #379.

## How it gets built

The [GDScript add-on](../../game/addons/aaa_abilities/) uses Godot nodes, resources and signals.
No engine C++ or global autoload is required. Peer reconciliation depends on G19.
