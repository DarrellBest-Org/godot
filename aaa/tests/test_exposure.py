"""AaaAutoExposure (addons/aaa_render/auto_exposure.gd), measured on exposure_check.gd's stages: the exposure it
applied is the wall's linear value in the frame over the wall's own linear value, in stops."""

from __future__ import annotations

import json
import math
from pathlib import Path

import numpy as np
import pytest
from PIL import Image

from aaa_platform.config import Settings
from aaa_platform.service import Platform

WALL = (slice(160, 250), slice(10, 100))  # lower left: wall only, away from the window (upper right)


def _stops(picture: Path, wall_level: float) -> float:
    """The exposure applied to the wall, in stops, from the 8-bit sRGB frame."""
    srgb = np.asarray(Image.open(picture).convert("RGB"), np.float64)[WALL][..., 1].mean() / 255.0
    return _applied(srgb, wall_level)


def _applied(srgb: float, wall_level: float) -> float:
    """The exposure, in stops, that shows a wall of this linear brightness at this sRGB value (0 to 1)."""
    linear = srgb / 12.92 if srgb <= 0.04045 else ((srgb + 0.055) / 1.055) ** 2.4
    return math.log2(linear / wall_level)


@pytest.mark.godot
@pytest.mark.render
def test_auto_exposure_meters_past_windows_clamps_eases_and_snaps(settings: Settings, tmp_path: Path) -> None:
    lines = Platform(settings).build("res://addons/aaa_render/exposure_check.gd", [str(tmp_path)], rendered=True)[
        "lines"
    ]
    report = json.loads(next(line for line in lines if line.startswith("BUILD EXPOSURE "))[len("BUILD EXPOSURE ") :])
    mid, dark = report["mid"], report["dark"]
    stops = {
        stage: _stops(tmp_path / f"{stage}.png", dark if stage in ("dark", "jump") else mid)
        for stage in report["stages"]
    }

    # The key's own brightness gets no correction (8-bit sRGB resolves about 0.03 stops here).
    assert abs(stops["mid"]) < 0.06, stops
    window = np.asarray(Image.open(tmp_path / "window.png").convert("L"), np.float64)
    assert window[40:80, 180:220].mean() > 250, "the window is in the window frame"
    # A window 50x the wall on 12 % of the frame barely moves the exposure: the meter leaves it out.
    assert abs(stops["window"] - stops["mid"]) < 0.1, stops
    # Two stops under the key: brightened, but only by the clamp's 1.5.
    assert abs(stops["dark"] - 1.5) < 0.06, stops
    # The wall back at the key without moving: one frame later the exposure is still well up (easing), and settled
    # 6 s later (speed 1: e^-6 of the gap left).
    assert stops["step_1"] > 0.5 and abs(stops["step_settled"]) < 0.06, stops
    # A jump with a darker wall in the same frame: snapped to the clamp at once, not eased.
    assert abs(stops["jump"] - 1.5) < 0.06, stops
    # Held: the mid wall and a camera jump, yet the exposure stays at the +1.5 it had; released, the next jump snaps.
    assert abs(stops["held"] - 1.5) < 0.06 and abs(stops["released"]) < 0.06, stops
    # The readout agrees with the frames: applied stops, the metered log2 luminance of the wall (scene light) and
    # the target the clamp allows.
    readouts = report["readouts"]
    print(json.dumps(readouts))
    for stage, applied, wall, target in [
        ("mid", 0.0, mid, 0.0),
        ("jump", 1.5, dark, 1.5),
        ("held", 1.5, mid, 0.0),
        ("released", 0.0, mid, 0.0),
    ]:
        readout = readouts[stage]
        assert readout["fresh"], (stage, readout)  # served this stage's request, not an older one
        assert abs(readout["exposure_stops"] - applied) < 0.02, (stage, readout)
        assert abs(readout["exposure_stops"] - stops[stage]) < 0.06, (stage, readout, stops[stage])
        assert abs(readout["metered_log2"] - math.log2(wall)) < 0.05, (stage, readout)
        assert abs(readout["target_stops"] - target) < 0.02, (stage, readout)
    assert readouts["held"]["hold"] and not readouts["released"]["hold"]
    # Held through a resize, an MSAA change and a 3D scale change, which all make the viewport drop its buffers: still
    # +1.5 with the mid wall in view (target 0). Not held, a resize is no jump: the exposure eases on from where it was.
    for stage in ("held_before", "held_resized", "held_msaa", "held_scaled"):
        assert readouts[stage]["fresh"] and abs(readouts[stage]["exposure_stops"] - 1.5) < 0.02, (
            stage,
            readouts[stage],
        )
        assert abs(readouts[stage]["target_stops"]) < 0.02, (stage, readouts[stage])
    assert abs(stops["held_resized"] - stops["held_before"]) < 0.06, stops
    assert stops["easing_resized"] > 0.5 and readouts["easing_resized"]["exposure_stops"] > 0.5, stops
    # Held from the first frame: metered once (the dark wall, +1.5), then kept when the mid wall came back.
    assert abs(readouts["held_first"]["exposure_stops"] - 1.5) < 0.02, readouts["held_first"]
    # Engine.time_scale 0 stops the easing (2 s of it would close 86 % of the gap).
    stopped = [readouts[stage]["exposure_stops"] for stage in ("stopped_start", "stopped_end")]
    assert stopped[0] > 0.5 and stopped[1] == pytest.approx(stopped[0], abs=1e-4), stopped
    # Six viewports came and went: only the last one's state may be left (dropped when the next one shows up).
    assert report["targets_kept"] <= 1, report["targets_kept"]
    # Godot's own auto exposure, same scenes: the window darkens the wall by more than a stop.
    stock_shift = stops["stock_window"] - stops["stock_mid"]
    assert stock_shift < -1.0, stops
    print(json.dumps({stage: round(value, 3) for stage, value in stops.items()}))


@pytest.mark.godot
@pytest.mark.render
@pytest.mark.parametrize("mode", ["threshold", "corridor"])
def test_exposure_eases_across_a_threshold_without_pops_or_oscillation(
    settings: Settings, tmp_path: Path, mode: str
) -> None:
    """Threshold flicker: a camera walks from a dark wall to a lit one with a jittering step (some steps go
    backwards, all are shorter than snap_distance), then hovers on the edge, on the effect's default settings.

    mode "corridor" is the pool's real jump: a wall 6.2 stops under the key (its corridor) to one at the key (its hall)
    with the pool's clamp of 2.5 stops, so the exposure falls 2.5 stops, over twice what the default clamps allow in
    "threshold", and the dark side's target sits on the clamp (it does not follow the camera's jitter).

    The bound on one frame's change comes from the easing. The gap to the target closes by 1 - e^(-speed * seconds) a
    frame, and the gap is never more than the two walls are apart (2.4 stops), so no frame may move the exposure by
    more than 2.4 * (1 - e^(-speed * seconds)): at speed 1.5, 0.059 stops for a 1/60 s frame. The check keeps frames
    under two physics ticks (1/30 s), so 0.117 stops is the most any frame may move on any machine; a snap would
    move up to 2.4. The slack of 0.005 stops is for the meter (its fixed-point log sums) and the clock's rounding.
    """
    slack = 0.005
    lines = Platform(settings).build(
        "res://addons/aaa_render/exposure_check.gd", [str(tmp_path), mode], rendered=True
    )["lines"]
    report = json.loads(next(line for line in lines if line.startswith("BUILD THRESHOLD "))[len("BUILD THRESHOLD ") :])
    frames, speed, gap = report["frames"], report["speed"], report["gap"]
    start, end = report["start"], report["end"]
    assert all(frame["fresh"] for frame in frames), "every frame has its own readout"
    x, seconds, stops, target = (np.array([f[name] for f in frames]) for name in ("x", "seconds", "stops", "target"))
    steps, change = np.diff(x), np.diff(stops)
    closes = 1.0 - np.exp(-speed * seconds[1:])  # share of the gap each frame may close
    walked = report["walk"] + report["settle"]
    hover = len(frames) - report["hover"]

    # The run is what it says: a jittering walk, never a camera jump, from one wall's target to the other's.
    assert np.abs(steps).max() < report["snap_distance"] and (steps[: report["walk"]] < 0).sum() >= 5
    assert abs(stops[0] - start) < 0.02 and abs(target[0] - start) < 0.02, (stops[0], target[0])
    assert abs(target[walked - 1] - end) < 0.02, target[walked - 1]
    # The picture's centre shows the exposure the readout reports, frame by frame.
    clear = (np.abs(x) > 0.2) & (np.array([f["srgb"] for f in frames]) < 0.97)  # on one wall, not clipped white
    shown = np.array([_applied(f["srgb"], report["lit"] if f["x"] > 0 else report["dark"]) for f in frames])
    assert np.abs(shown - stops)[clear].max() < 0.06, np.abs(shown - stops)[clear].max()

    # 1. No pop: each frame within what the easing allows for its time step, and within the two-tick maximum.
    longest = 2.0 / report["ticks_per_second"]
    assert seconds[1:].max() <= longest + 1e-6, seconds.max()
    most = gap * (1.0 - math.exp(-speed * longest))
    worst = int(np.argmax(np.abs(change)))
    walk = np.abs(change[: walked - 1])
    print(
        f"largest change {np.abs(change[worst]):.4f} stops in {seconds[worst + 1] * 1000:.1f} ms (frame {worst + 1}, "
        f"bound {gap * closes[worst]:.4f}, any frame {most:.4f}); median frame {np.median(seconds) * 1000:.1f} ms; "
        f"closest to its bound {(walk / (gap * closes[: walked - 1] + slack)).max():.2f}"
    )
    assert (np.abs(change) <= gap * closes + slack).all(), (worst, change[worst], gap * closes[worst])
    assert np.abs(change).max() <= most + slack

    # 2. No oscillation: once the lit wall fills the view for good, the exposure only falls toward its target,
    # though the camera keeps jittering.
    past = int(np.flatnonzero(np.abs(target[:walked] - target[walked - 1]) > 0.01)[-1]) + 1
    after = change[past : walked - 1]
    print(
        f"past the threshold from frame {past} at {stops[past]:.3f} stops; largest rise after it {after.max():.6f}; "
        f"end {stops[walked - 1]:.4f}, target {target[walked - 1]:.4f}, {seconds[past + 1 : walked].sum():.2f} s later"
    )
    assert stops[past] - target[past] > 1.0, "most of the easing is still to come, so the next check says something"
    assert after.max() <= 1e-4, after.max()

    # 3. It arrives.
    assert abs(stops[walked - 1] - target[walked - 1]) < 0.1, (stops[walked - 1], target[walked - 1])

    # Hovering on the edge flips the target every frame; the exposure must average it, not follow it.
    flips, late = target[hover:], stops[-60:]
    swing, ripple = float(np.ptp(flips)), float(np.ptp(late))
    print(f"hover: target swings {swing:.3f} stops a frame, the exposure {ripple:.4f} over the last 60 frames")
    if mode == "threshold":
        assert swing > 0.3, swing
    else:
        # Hovering stays under snap_distance (so 0.9 m either side), and the 6-stop-dark corridor half weighs so little
        # in the meter that the target stays on the clamp: nothing to flip, and the exposure must not move.
        assert swing < 0.05, swing
    assert ripple < 0.1, (ripple, swing)


@pytest.mark.godot
@pytest.mark.render
def test_exposure_hud_draws_the_readout_into_the_frame(settings: Settings) -> None:
    # --aaa-exposure-hud (aaa playtest --exposure-hud) draws each AaaAutoExposure's readout at the bottom-left of the
    # frame, so recordings show it: the same view with and without it differs there and nowhere else.
    def view_2(overrides: list[str]) -> np.ndarray:
        report = Platform(settings).godot.playtest(
            route=None, resolution=(640, 360), overrides=overrides, scene="res://slices/pool/pool.tscn"
        )
        assert report["status"] == "pass", report
        shot = Path(report["artifacts"]) / "shots" / "view_2_sunlight.png"
        return np.asarray(Image.open(shot).convert("L"), np.float64)

    plain, hud = view_2([]), view_2(["--aaa-exposure-hud"])
    corner = np.abs(hud - plain)[-60:, :320]
    rest = np.abs(hud - plain)[:-80, :]
    print(f"corner mean diff {corner.mean():.2f}, rest {rest.mean():.3f}")
    assert corner.mean() > 3.0 and (corner > 100).sum() > 200, "readout text in the bottom-left corner"
    assert rest.mean() < 0.5, "nothing else changes"
