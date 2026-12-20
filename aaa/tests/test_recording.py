"""Motion recordings: frames to clip and contact sheet, argument checks, and a real recorded run."""

from __future__ import annotations

import shutil
import subprocess
from pathlib import Path

import pytest
from PIL import Image

from aaa_platform import recording
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.godot import Godot
from aaa_platform.service import Platform


def _frames(folder: Path, count: int, size: tuple[int, int] = (321, 181)) -> None:
    """Odd sizes on purpose: H.264 needs even ones, which the encoder pads to."""
    folder.mkdir(parents=True)
    for index in range(count):
        Image.new("RGB", size, (index * 8 % 256, 40, 200 - index)).save(folder / f"frame{index:08d}.png")


def test_movie_maker_arguments_record_at_a_fixed_rate(tmp_path: Path) -> None:
    args = recording.movie_args(tmp_path / "movie", 15)
    assert args == ["--write-movie", str(tmp_path / "movie" / "frame.png"), "--fixed-fps", "15"]
    with pytest.raises(AaaError) as error:
        recording.movie_args(tmp_path / "movie", 0)
    assert error.value.code == "bad_fps"


@pytest.mark.skipif(shutil.which("ffmpeg") is None, reason="needs ffmpeg")
def test_frames_become_a_clip_and_a_sheet_and_are_removed(tmp_path: Path) -> None:
    folder = tmp_path / "movie"
    _frames(folder, 30)
    report = recording.finish(folder, 10)
    assert report["frames"] == 30 and report["seconds"] == 3.0
    clip = Path(report["clip"])
    assert clip.is_file() and not folder.exists() and report["frames_folder"] is None
    probe = subprocess.run(
        ["ffprobe", "-v", "error", "-count_frames", "-select_streams", "v:0", "-show_entries",
         "stream=nb_read_frames,width,height", "-of", "csv=p=0", str(clip)],
        capture_output=True, text=True, check=True,
    )  # fmt: skip
    width, height, frames = (int(v) for v in probe.stdout.strip().split(","))
    assert (width, height, frames) == (322, 182, 30)
    with Image.open(report["sheet"]) as sheet:
        assert sheet.size == (4 * recording.SHEET_WIDTH, 2 * round(181 * recording.SHEET_WIDTH / 321))


def test_without_ffmpeg_the_frames_are_kept(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(recording, "ffmpeg", lambda: None)
    folder = tmp_path / "movie"
    _frames(folder, 3)
    report = recording.finish(folder, 30)
    assert report["clip"] is None and "no ffmpeg" in report["reason"]
    assert report["frames_folder"] == str(folder) and len(recording.frames_in(folder)) == 3
    assert Path(report["sheet"]).is_file(), "the sheet needs no ffmpeg"


def test_an_empty_recording_says_so(tmp_path: Path) -> None:
    (tmp_path / "movie").mkdir()
    report = recording.finish(tmp_path / "movie", 30)
    assert report["frames"] == 0 and report["clip"] is None and report["reason"]


@pytest.mark.parametrize(
    ("kwargs", "code"),
    [({"headless": True}, "bad_args"), ({"perf_seconds": 5.0}, "bad_args"), ({"record_fps": 500}, "bad_fps")],
)
def test_a_recording_is_refused_before_godot_starts(settings: Settings, kwargs: dict[str, object], code: str) -> None:
    arguments: dict[str, object] = {"record_fps": 15, **kwargs}
    with pytest.raises(AaaError) as error:
        Godot(settings).playtest(**arguments)  # type: ignore[arg-type]
    assert error.value.code == code


@pytest.mark.godot
@pytest.mark.render
def test_a_recorded_run_gives_a_clip_and_a_sheet() -> None:
    report = Platform().playtest(
        shots=False, route=None, smoke_seconds=2, resolution=(640, 360), record_fps=10, keep_frames=False
    )
    assert report["status"] == "pass", report
    recorded = report["recording"]
    assert recorded["frames"] >= 20, recorded  # at least the 2 s smoke at 10 fps
    assert Path(recorded["sheet"]).is_file()
    if shutil.which("ffmpeg"):
        assert Path(recorded["clip"]).is_file() and recorded["frames_folder"] is None
