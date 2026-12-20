"""Loudness measurement (ITU-R BS.1770 via pyloudnorm) on signals whose loudness is known."""

from __future__ import annotations

import shutil
import subprocess
from pathlib import Path

import numpy as np
import pytest
from scipy.io import wavfile

from aaa_platform import cli
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

RATE = 48_000


def _sine(path: Path, peak_dbfs: float, seconds: float = 10.0, dtype: str = "int16") -> Path:
    """A 1 kHz sine at the same level in both channels (the EBU Tech 3341 calibration signal)."""
    t = np.arange(int(RATE * seconds)) / RATE
    wave = 10 ** (peak_dbfs / 20) * np.sin(2 * np.pi * 1000 * t)
    stereo = np.stack([wave, wave], axis=1)
    data = (stereo * 32767).astype(np.int16) if dtype == "int16" else stereo.astype(np.float32)
    wavfile.write(path, RATE, data)
    return path


def test_the_calibration_sine_reads_its_own_level(settings: Settings, tmp_path: Path) -> None:
    # EBU Tech 3341 test 1: a stereo 1 kHz sine at -23 dBFS reads -23 LUFS.
    report = Platform(settings).loudness(str(_sine(tmp_path / "cal.wav", -23.0)), target=-23.0, tolerance=0.5)
    assert report["integrated_lufs"] == pytest.approx(-23.0, abs=0.1)
    assert report["short_term_max_lufs"] == pytest.approx(-23.0, abs=0.1)
    assert report["peak_dbfs"] == pytest.approx(-23.0, abs=0.05)
    assert report["ok"] and report["problems"] == [] and report["channels"] == 2


def test_float_wavs_read_the_same_and_6_db_is_6_lu(settings: Settings, tmp_path: Path) -> None:
    platform = Platform(settings)
    loud = platform.loudness(str(_sine(tmp_path / "a.wav", -18.0, dtype="float32")))
    quiet = platform.loudness(str(_sine(tmp_path / "b.wav", -24.0)))
    assert loud["integrated_lufs"] - quiet["integrated_lufs"] == pytest.approx(6.0, abs=0.1)


def test_verdicts_name_what_is_wrong(settings: Settings, tmp_path: Path) -> None:
    platform = Platform(settings)
    hot = platform.loudness(str(_sine(tmp_path / "hot.wav", -0.1)))
    assert not hot["ok"]
    assert any(p.startswith("too loud") for p in hot["problems"])
    assert any(p.startswith("peaks at") for p in hot["problems"])
    quiet = platform.loudness(str(_sine(tmp_path / "quiet.wav", -40.0)))
    assert [p.split(":")[0] for p in quiet["problems"]] == ["too quiet"]
    silent_path = tmp_path / "silent.wav"
    wavfile.write(silent_path, RATE, np.zeros((RATE * 2, 2), dtype=np.int16))
    silent = platform.loudness(str(silent_path))
    assert silent["integrated_lufs"] is None and silent["peak_dbfs"] is None
    assert silent["problems"] == ["silent: nothing above the -70 LUFS gate"]
    assert cli.main(["loudness", str(tmp_path / "hot.wav")]) == 1
    assert cli.main(["loudness", str(tmp_path / "hot.wav"), "--target", "-1", "--peak-ceiling", "0"]) == 0


def test_bad_inputs_are_refused(settings: Settings, tmp_path: Path) -> None:
    platform = Platform(settings)
    short = tmp_path / "short.wav"
    wavfile.write(short, RATE, np.zeros((RATE // 10, 2), dtype=np.int16))
    for path, code in ((short, "too_short"), (tmp_path / "missing.wav", "not_found")):
        with pytest.raises(AaaError) as error:
            platform.loudness(str(path))
        assert error.value.code == code
    with pytest.raises(AaaError):
        platform.loudness("/etc/hostname")  # outside the read scope
    with pytest.raises(AaaError):
        platform.loudness(str(_sine(tmp_path / "x.wav", -24.0)), tolerance=-1)


@pytest.mark.skipif(shutil.which("ffmpeg") is None, reason="needs ffmpeg to make and decode an mp4")
def test_a_clip_is_measured_through_ffmpeg(settings: Settings, tmp_path: Path) -> None:
    wav = _sine(tmp_path / "s.wav", -24.0, seconds=5)
    clip = tmp_path / "clip.mp4"
    video = ["-f", "lavfi", "-i", "color=black:s=64x64:d=5"]
    encode = ["-c:v", "libx264", "-c:a", "aac", "-shortest"]
    subprocess.run(["ffmpeg", "-loglevel", "error", "-y", *video, "-i", str(wav), *encode, str(clip)], check=True)
    report = Platform(settings).loudness(str(clip))
    assert report["integrated_lufs"] == pytest.approx(-24.0, abs=0.5), "AAC keeps the level"
    silent_video = tmp_path / "video.mp4"
    subprocess.run(
        ["ffmpeg", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "color=black:s=64x64:d=1", str(silent_video)],
        check=True,
    )
    with pytest.raises(AaaError) as error:
        Platform(settings).loudness(str(silent_video))
    assert error.value.code == "no_audio"
