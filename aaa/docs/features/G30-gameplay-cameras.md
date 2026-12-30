# G30 Gameplay cameras

**Rating: 35 / 100.** Goal: 100.

**Rating basis:** 10 points for built-in camera and spring-arm capabilities and 25 for the add-on's
verified follow/orbit rigs, priority and interruption handling, wall avoidance, repeatable shake and
bounded CPU work. Real rendered gameplay across varied geometry and input devices remains open.

## What 100 looks like

A production third-person camera with responsive framing, interruption-safe cuts and blends, and
predictable obstacle recovery in real levels, comparable to the virtual-camera workflows of Unreal
and Unity Cinemachine.

## Sub-features a 100 requires

1. Follow and orbit rigs with stable input, zoom, look-ahead and shoulder framing.
2. Priority-based stack with smooth, interruptible transitions and safe handover on freed targets.
3. Reliable wall avoidance, near-plane clearance and recovery across representative level geometry.
4. Repeatable procedural shake with accessibility intensity controls.
5. Developer diagnostics, production tuning, camera collision and performance evidence on reference hardware.

## Acceptance criteria and budgets

The add-on targets 0.05 ms camera CPU time, at most one shape cast per active frame and zero
per-frame GDScript allocations in steady driving. Check frame-rate invariance, interruption and
deletion, narrow corridors, near-wall starts and zero work when idle. Validate both visual framing
and whole-frame performance in representative real scenes.

## Evidence that proves it

From `aaa/`, run `pytest -q tests/test_gameplay_camera.py` using the selected custom engine.
The harness emits `BUILD CAMERA` with timing and memory, corridor clearance, blend and
interruption, pause and registration, and seeded shake checks. Record an actual gameplay
route separately to verify camera motion and wall clearance visually.

## Where we are

- **Stock Godot:** Camera3D, SpringArm3D, physics queries and interpolation primitives.
- **Ours:** `AaaCameraBrain`, follow/orbit rigs, one reusable sphere cast plus a zero-radius
  overlap guard, deterministic shake, and optional debug drawing. The brain steps only relevant
  rigs; disabled or empty stacks do no per-frame work.
- **Measured (PR #292, 2026-12-30):** eight tests passed on Thor using custom Godot 4.7.2 Mono
  (`ce658197e`, integrated code `b55ea37cc332`). 1,000 synthetic corridors / 18,000 steps
  yielded zero inside-wall positions and zero near clips; maximum one shape cast per step,
  minimum measured clearance 0.2149 m. Across 2,000 performance frames median/p95 was
  0.009/0.014 ms, with 24,864 bytes reported memory and zero steady memory growth.
  Across clocks the maximum position difference was 0.0114 cm, angle difference 0 degrees.
  Tests additionally cover interrupted blends, rig deletion, repeatable shake, pause, reentry,
  debug teardown and independent instances. These are synthetic CPU checks, not production
  whole-frame GPU or playability evidence.
- **Gap to 100:** Real-level gameplay and controller tuning, broader collision configurations,
  and reference hardware whole-frame evidence.

## How it gets built

- **Engine or add-on:** [GDScript add-on](../../game/addons/aaa_camera/).
- **Depends on:** [G13](G13-physics.md), [G24](G24-input-and-haptics.md), [T5](T5-profiling-and-performance-gates.md).

Next: capture a rendered route through narrow and open spaces, switching follow/orbit rigs and
interleaving obstruction recovery. Verify frame-time and camera continuity alongside the visuals.

### Native debug visual proof

RTX PRO 6000, Forward+, 360 rendered frames: moving capsule in an actual collision corridor, follow-to-orbit switch, trauma shake. 195 frames obstructed and corrected, one maximum shape cast per frame, 20 blend frames. [Debug camera clip](../images/g30-gameplay-camera-proof.mp4) shows following, pull-in and orbit; not production art. Reproduce with `godot --path game --fixed-fps 60 --write-movie FILE.avi --script res://addons/aaa_camera/camera_visual_check.gd`.
