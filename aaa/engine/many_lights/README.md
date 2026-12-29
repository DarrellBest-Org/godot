# Many lights checks (R16)

Test scenes for `rendering/ray_tracing/many_lights/enabled` on the engine branch `aaa/4.7`. They need a GPU with ray
queries, or Mesa's lavapipe.

```bash
SCENE=street MODES=off,ml,ref OUT=/tmp/ml ./run.sh <godot editor binary> 1280x720
python3 measure.py /tmp/ml/street_ref.png /tmp/ml/street_off.png /tmp/ml/street_ml.png
SCENE=street MODES=ml FRAMES=36 MOVE=8 SPEED=0 OUT=/tmp/ml ./run.sh <godot editor binary> 640x360
python3 measure.py stability "/tmp/ml/street_ml_0*.png"
```

- `SCENE`: `street` (`LIGHTS`, 500 by default), `hall` (247 area lights), `unit` (light and material types), `bulbs` (lights
  inside of meshes with each cull mode), `models` (diffuse models, reversed shadow faces).
- `MODES`: `off` (shadow maps), `ml`, `mlraw` (not denoised), `ref` (`REF` rays per pixel, 64), and `offnoshadow`, `mlnoshadow`.
- `FRAMES` before the picture, then `MOVE` more, each saved. `SPEED` of the camera, `WALK=1` for the people, `FLICKER=1`.
- `SUBDIV=5` gives every quadrant of the shadow atlas 256 shadows. `STRESS=1` runs fog, TAA, FSR2, resizing and more.
- `measure.py` needs `numpy`, `pillow`, `scipy` and `flip-evaluator`.
