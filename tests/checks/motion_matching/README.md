# Motion matching check

Walks a character over a course with `MotionMatcher` and measures its feet and its path. The unit tests
(`--test --test-case="*Motion*"`) hold the same limits; these scripts are for looking at the motion and for timing it.
Run them here, with the editor binary as `godot`. `measure.py` needs NumPy, and Matplotlib for `--plot`.

```bash
godot --headless --fixed-fps 60 --path . --script course.gd -- locked.json              # the fixed course
godot --headless --fixed-fps 60 --path . --script course.gd -- loose.json foot_lock=0   # any property can be set
godot --headless --fixed-fps 60 --path . --script course.gd -- random.json seed=1       # 25 random legs
python3 measure.py locked.json random.json                      # exit code 1 when a limit is missed
python3 measure.py --plot feet.png locked.json loose.json
godot --path . --resolution 960x540 --fixed-fps 60 --write-movie course.avi --script film.gd -- course.json
godot --headless --fixed-fps 60 --path . --script bench.gd -- 50                        # time of 50 characters
```

| Limit | Value |
|---|---|
| Slide: the farthest a planted toe gets from where it was planted | 2 cm |
| Path error: where the character is, against where `predict(1.0)` said it would be 1 s before | 10 cm |

A foot counts as planted when the recording has it on the ground and the toe is within 2 cm of its height at rest,
whatever the foot lock thinks. The path error leaves out every second in which the input changed: no prediction can know
that beforehand, and across such a change it reaches metres.

## Data

`tests/data/motion_matching` is made by `convert.gd` from 42 clips (94 s) of the Microsoft Rocketbox avatar library, MIT
licence, <https://github.com/microsoft/Microsoft-Rocketbox>. For a larger library, convert all of its animations (two
hours) and give the result to `bench.gd`.
