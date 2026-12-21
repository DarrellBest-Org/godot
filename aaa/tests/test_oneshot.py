"""One-shot scatter (addons/aaa_audio/one_shot_scatter.gd): the drips and creaks a place makes on its own."""

from __future__ import annotations

import itertools
import json
import wave
from pathlib import Path

import numpy as np
import pytest

from aaa_platform.config import Settings
from aaa_platform.service import Platform


@pytest.mark.godot
def test_a_scatter_plays_at_random_times_takes_and_places_and_repeats_with_its_seed(settings: Settings) -> None:
    # one_shot_check.gd steps a drip scatter (a 3 x 1 x 2 m box at (1, 2, -3), 1-3 s apart) through 60 s twice.
    lines = Platform(settings).build("res://addons/aaa_audio/one_shot_check.gd", ["60", "1"])["lines"]
    report = json.loads(next(line for line in lines if line.startswith("BUILD ONESHOT "))[len("BUILD ONESHOT ") :])
    plays, again = report["runs"]
    assert plays == again, "the same seed gives the same times, takes and places"
    times = [play["time"] for play in plays]
    gaps = [b - a for a, b in itertools.pairwise([0.0, *times])]
    assert 20 <= len(plays) <= 60 and min(gaps) >= 1.0 - 0.05 and max(gaps) <= 3.0 + 0.05, gaps
    assert all(a["take"] != b["take"] for a, b in itertools.pairwise(plays)), "never the same take twice in a row"
    assert len({play["take"] for play in plays}) == 6 and all(play["take"] >= 0 for play in plays)
    for play in plays:
        for axis, (centre, size) in enumerate(zip(report["centre"], report["box"], strict=True)):
            assert abs(play["position"][axis] - centre) <= size / 2 + 1e-4, play
    assert len({round(play["pitch"], 4) for play in plays}) > 1, "takes vary in pitch"


def test_the_takes_are_48_khz_mono_16_bit_and_peak_at_minus_3_dbfs() -> None:
    folder = Path(__file__).resolve().parents[1] / "game" / "audio" / "oneshots"
    takes = sorted(folder.glob("*.wav"))
    assert [take.stem for take in takes] == [f"creak_{i:02d}" for i in range(1, 5)] + [
        f"drip_{i:02d}" for i in range(1, 7)
    ]
    for take in takes:
        with wave.open(str(take)) as audio:
            assert (audio.getframerate(), audio.getnchannels(), audio.getsampwidth()) == (48_000, 1, 2), take
            samples = np.frombuffer(audio.readframes(audio.getnframes()), "<i2") / 32767
        assert 0.3 <= len(samples) / 48_000 <= 1.5, take
        assert 20 * np.log10(np.abs(samples).max()) == pytest.approx(-3.0, abs=0.1), take
