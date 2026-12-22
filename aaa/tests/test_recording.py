"""Motion recordings: frames to clip and contact sheet, argument checks, and a real recorded run."""

from __future__ import annotations

import os
import shutil
import subprocess
from pathlib import Path
from typing import Any

import pytest
from PIL import Image

from aaa_platform import process, recording
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.godot import Godot
from aaa_platform.service import Platform


def _frames(folder: Path, count: int, size: tuple[int, int] = (321, 181)) -> None:
    """Odd sizes on purpose: H.264 needs even ones, which the encoder pads to."""
    folder.mkdir(parents=True)
    for index in range(count):
        Image.new("RGB", size, (index * 8 % 256, 40, 200 - index)).save(folder / f"frame{index:08d}.png")


def test_a_recorded_run_gets_longer_for_its_steps(settings: Settings, monkeypatch: pytest.MonkeyPatch) -> None:
    """A recording draws every frame, however slow: the pool's route ran into the 900 s a plain run gets."""
    godot = Godot(settings)
    limits: list[float] = []

    def fake_run(command: list[str], **options: Any) -> process.Completed:
        limits.append(options["timeout"])
        raise AaaError("timeout", "stopped by the test")

    monkeypatch.setattr(godot, "ensure_imported", lambda: False)
    monkeypatch.setattr(godot, "_game_command", lambda *args: ["godot"])  # so it runs without a Godot installed
    monkeypatch.setattr(process, "run", fake_run)
    for options in ({}, {"record_fps": 30}, {"record_fps": 30, "timeout": 60.0}):
        with pytest.raises(AaaError):
            godot.playtest(shots=False, **options)
    assert limits == [900.0, 3600.0, 60.0]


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
        capture_output=True, text=True, check=True, encoding="utf-8",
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
    assert Path(recorded["sheet"]).is_file() and recorded["partial"] is False
    assert "peak_dbfs" in recorded["loudness"], "Movie Maker's audio is measured before the frames go"
    if shutil.which("ffmpeg"):
        assert Path(recorded["clip"]).is_file() and recorded["frames_folder"] is None


@pytest.mark.godot
@pytest.mark.render
def test_the_pool_route_mix_meets_the_loudness_target() -> None:
    # The pool's walkthrough route, footsteps, room tone and reverb, recorded by Movie Maker: -24 LUFS within
    # 2 LU and no sample over -1 dBFS (loudness.py's defaults). Before the Master trim it read -14.91 LUFS, peaks
    # at 0 dBFS: the step samples peak at -1.1 dBFS (ffmpeg volumedetect), the tile set plays them at -4 dB, and
    # Godot's near-field gain adds its +3 dB cap (unit_size 4 at 1.65 m), then reverb and room tone on top.
    report = Platform().playtest(
        shots=False,
        route="walkthrough",
        scene="res://slices/pool/pool.tscn",
        resolution=(640, 360),
        record_fps=30,
        keep_frames=False,
    )
    assert report["status"] == "pass", report
    loudness = report["recording"]["loudness"]
    print("POOL MIX", loudness["integrated_lufs"], loudness["peak_dbfs"])
    assert loudness["ok"], loudness


@pytest.mark.skipif(shutil.which("ffmpeg") is None, reason="needs ffmpeg for the sheet-only path to matter")
@pytest.mark.parametrize("tool", ["failing", "missing"])
def test_a_broken_ffmpeg_keeps_the_frames_and_says_why(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, tool: str
) -> None:
    fake = tmp_path / ("ffmpeg.cmd" if os.name == "nt" else "ffmpeg")  # Windows runs a .cmd, not a #! script
    if tool == "failing" and os.name == "nt":
        fake.write_text("@echo encoder exploded 1>&2\r\n@exit /b 3\r\n", encoding="utf-8")
    elif tool == "failing":
        fake.write_text("#!/bin/sh\necho 'encoder exploded' >&2\nexit 3\n", encoding="utf-8")
        fake.chmod(0o755)
    monkeypatch.setenv("AAA_FFMPEG", str(fake))
    folder = tmp_path / "movie"
    _frames(folder, 4)
    report = recording.finish(folder, 10)
    assert report["clip"] is None
    assert ("encoder exploded" if tool == "failing" else "cannot run ffmpeg") in report["reason"]
    assert report["frames_folder"] == str(folder) and len(recording.frames_in(folder)) == 4


def test_a_truncated_last_frame_still_gives_a_report(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(recording, "ffmpeg", lambda: None)
    folder = tmp_path / "movie"
    _frames(folder, 3)
    last = recording.frames_in(folder)[-1]
    last.write_bytes(last.read_bytes()[:40])  # what a crash mid-write leaves
    report = recording.finish(folder, 10, complete=False)
    assert report["partial"] is True and report["frames"] == 3
    assert report["sheet"] is None and report["sheet_error"]


def test_a_frame_pil_cannot_decode_still_gives_a_report(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(recording, "ffmpeg", lambda: None)

    def broken(*_: object, **__: object) -> Path:
        raise ValueError("unknown raw mode")

    monkeypatch.setattr(recording, "contact_sheet", broken)
    folder = tmp_path / "movie"
    _frames(folder, 2)
    report = recording.finish(folder, 10)
    assert report["sheet"] is None and "unknown raw mode" in report["sheet_error"]


def _probe(clip: Path, stream: str, entries: str) -> list[str]:
    out = subprocess.run(
        ["ffprobe", "-v", "error", "-count_frames", "-select_streams", stream, "-show_entries", entries,
         "-of", "csv=p=0", str(clip)],
        capture_output=True, text=True, check=True, encoding="utf-8",
    )  # fmt: skip
    return out.stdout.strip().split(",")


@pytest.mark.skipif(shutil.which("ffmpeg") is None, reason="needs ffmpeg")
@pytest.mark.parametrize("sound", [True, False])
def test_a_clip_of_chosen_frames_holds_those_frames_and_their_sound(tmp_path: Path, sound: bool) -> None:
    import wave

    folder = tmp_path / "movie"
    _frames(folder, 30)
    if sound:  # 3 s of a square wave, as Movie Maker's frame.wav beside the frames
        with wave.open(str(folder / "frame.wav"), "wb") as wav:
            wav.setnchannels(1)
            wav.setsampwidth(2)
            wav.setframerate(8000)
            wav.writeframes(b"".join((b"\x00\x20" if n // 20 % 2 else b"\x00\xe0") for n in range(24000)))
    only = [*range(20, 25), *range(5, 10), 7, 99, -1]  # out of order, one twice, two that were never recorded
    assert recording.runs_of(only) == [(-1, -1), (5, 9), (20, 24), (99, 99)]
    report = recording.finish(folder, 10, keep_frames=True, only=only)
    assert report["frames"] == 10 and report["seconds"] == 1.0 and report["frames_recorded"] == 30
    clip = Path(report["clip"])
    assert _probe(clip, "v:0", "stream=nb_read_frames") == ["10"]
    if sound:
        assert float(_probe(clip, "a:0", "stream=duration")[0]) == pytest.approx(1.0, abs=0.1)
    else:
        assert _probe(clip, "a:0", "stream=duration") == [""]
    # The clip's frames are frames 5 to 9 then 20 to 24: the first is frame 5's colour, the sixth frame 20's.
    for number, source in ((0, 5), (5, 20)):
        still = tmp_path / f"still{number}.png"
        subprocess.run(
            [
                "ffmpeg",
                "-v",
                "error",
                "-y",
                "-i",
                str(clip),
                "-vf",
                rf"select=eq(n\,{number})",
                "-frames:v",
                "1",
                still,
            ],
            check=True,
        )
        with Image.open(still) as image:
            red, _, blue = image.convert("RGB").getpixel((100, 100))
        assert abs(red - source * 8) <= 6 and abs(blue - (200 - source)) <= 6, (number, red, blue)
    with Image.open(report["sheet"]) as sheet:  # 8 of the 10 chosen frames
        assert sheet.size[0] == 4 * recording.SHEET_WIDTH
    assert (
        recording.finish(folder, 10, keep_frames=True, only=[99])["reason"]
        == "none of the frames asked for was recorded"
    )


def test_pre_roll_needs_a_camera_path_and_a_sane_count(settings: Settings) -> None:
    for kwargs in (
        {"camera_preroll": 30},
        {"camera_preroll": -1, "camera_path": ""},
        {"camera_preroll": 601, "camera_path": ""},
    ):
        with pytest.raises(AaaError) as error:
            Platform(settings).playtest(shots=False, route=None, **kwargs)
        assert error.value.code == "bad_args"


def test_the_recording_size_setting_lasts_only_for_the_run(tmp_path: Path) -> None:
    from aaa_platform.godot import movie_size

    override = tmp_path / "override.cfg"
    with movie_size(tmp_path, (3840, 2160)):
        text = override.read_text(encoding="utf-8")
        assert "window/size/window_width_override=3840" in text and "window/size/window_height_override=2160" in text
    assert not override.exists()
    # A machine's own override file keeps its lines during the run and is back as it was after, also after an error.
    own = b"[threading]\n\nworker_pool/max_threads=16\n"
    override.write_bytes(own)
    with pytest.raises(RuntimeError), movie_size(tmp_path, (640, 360)):
        assert override.read_bytes().startswith(own) and b"window_width_override=640" in override.read_bytes()
        raise RuntimeError("the run failed")
    assert override.read_bytes() == own
