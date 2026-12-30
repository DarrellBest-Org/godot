# G10 Animation

**Rating: 54 / 100.** Goal: 100. Moving characters.

**Rating basis:** Stock credit: AnimationTree, blend spaces and a full IK set. Step 1 (2026-12-23): motion matching in the engine (`MotionDatabase`, `MotionMatcher`) with path prediction, inertialization, root motion and a foot lock. Search 0.009 ms a character, 50 characters 0.65 ms a frame, planted feet slide 1.5 cm at most, path error 7.6 cm at 1 s. Flat ground only, 94 s of motion, not yet on a skinned character. No warping, physics layering, retargeting or compression.

The offline clip checks in #308 add four points for detecting planted-foot slide and penetration on a skeleton.
They also check open loops, joint limits and sudden jumps. Route measurements on uneven ground remain open.
The runtime matching assessment above is unchanged. Hit reactions are tracked separately in #310.

## What 100 looks like

Motion Matching (Unreal since 5.4, For Honor, The Last of Us Part II): pose search over a motion database every frame. [UE 5.8](https://www.unrealengine.com/en-US/news/unreal-engine-5-8-is-now-available) Control Rig Physics (beta) layers physics over animation; Control Rig Dynamics is about 5x faster than its old solver.

## Sub-features a 100 requires

1. Motion matching: pose database, feature vectors (trajectory, foot positions, velocities), KD-tree or brute force search. Target: search 0.2 ms or less per character.
2. Trajectory prediction from input with spring damping. Target: predicted vs actual path error 10 cm or less at 1 s.
3. Inertialization blending (Gears of War). Target: no foot pop at transitions (POP on foot bones).
4. Full-body IK with foot placement on slopes and stairs. Target: foot slide 2 cm or less on the route.
5. Root motion with warping (orientation, stride, distance matching). Target: stop within 5 cm of the target.
6. Physics layered over animation (ragdoll blend, hit reactions). Target: blend in 0.2 s or less.
7. Retargeting between skeletons. Target: one clip set drives 3 skeletons.
8. Animation compression. Target: 10:1 with error 1 mm or less.
9. Foot-slide and penetration tests in the harness.
10. Learned motion (G27) as a later step.

## Acceptance criteria and budgets

Each line names a metric from the [README's metric list](README.md#metrics) and the tool that measures it.
Hardware and presets are in [README](README.md#reference-hardware-and-frame-budget). A metric marked
"(to build)" needs its tool added first; building it is part of the feature.

- Foot slide 2 cm or less over the route (harness, to build).
- Motion matching search 0.2 ms or less per character, 50 characters at CPU-MS 10 ms or less.
- Path error 10 cm or less at 1 s.

## Evidence that proves it

- Locomotion video
- Foot-slide report from synthetic clips. The [clean walk](../images/foot_00_walk_clean.png) passes and the
  [2 cm slide](../images/foot_01_walk_slide_2cm.png) fails the 1.5 cm clip limit. This is stricter than the route target.
- Run `pytest -q -s tests/test_anim_audit.py`. On 2026-12-29, Godot 4.7.2 on an i9-14900K under WSL2 checked
  a 10 s walk sampled at 60 Hz in 12.2 ms for 15 bones and 48.7 ms for 65 bones. These are the fastest warm
  measurements. The desktop target is 2 s. The CI ceiling of 4 s allows for slower hosts.

## Where we are

- **Stock Godot 4.7.2:** AnimationTree, blend spaces, IK solvers (FABRIK, CCD, Jacobian), spring bones.
- **Ours:** `MotionDatabase` and `MotionMatcher` on `aaa/4.7`, measured by `tests/test_motion_matching.py`.

  ![A figure walking, turning, stopping and running by motion matching](../images/motion-matching.jpg)
- **Gap to 100:** Foot placement on slopes and stairs, warping, physics layering, retargeting, compression, route penetration checks and more recorded motion.

## How it gets built

- **Engine or add-on:** Engine C++ for motion matching; add-on for tests.
- **Depends on:** [G27](G27-ml-animation-and-deformers.md)

Next steps, in order:

1. Motion matching on a skinned character, with curved walks and mirrored clips
2. Foot placement on slopes and stairs
3. Stride and orientation warping
