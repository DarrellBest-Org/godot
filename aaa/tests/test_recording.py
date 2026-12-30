"""Motion recordings: frames to clip and contact sheet, argument checks, and a real recorded run."""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import time
from pathlib import Path
from types import SimpleNamespace
from typing import Any

import numpy as np
import pytest
from PIL import Image
from scipy.io import wavfile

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


def test_a_recorded_run_and_a_long_soak_get_longer_for_their_steps(
    settings: Settings, monkeypatch: pytest.MonkeyPatch
) -> None:
    """A recording draws every frame, however slow: the pool's route ran into the limit of a plain run."""
    godot = Godot(settings)
    limits: list[float] = []

    def fake_run(command: list[str], **options: Any) -> process.Completed:
        limits.append(options["timeout"])
        raise AaaError("timeout", "stopped by the test")

    monkeypatch.setattr(godot, "ensure_imported", lambda: False)
    monkeypatch.setattr(godot, "_game_command", lambda *args: ["godot"])  # so it runs without a Godot installed
    monkeypatch.setattr(process, "run", fake_run)
    for options in (
        {},
        {"record_fps": 30},
        {"record_fps": 30, "timeout": 60.0},
        {"smoke_seconds": 1200.0, "perf_seconds": 20.0},
    ):
        with pytest.raises(AaaError):
            godot.playtest(shots=False, **options)
    assert limits == [1800.0, 3600.0, 60.0, 3020.0], "a soak gets its own time on top"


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


def test_samples_are_grouped_per_clip_frame_and_never_across_a_cut() -> None:
    played = [{"shot": "a", "drawn": n} for n in range(30, 35)] + [{"shot": "b", "drawn": n} for n in range(50, 54)]
    assert recording.sample_groups(played, 4) == [[30, 31, 32, 33], [50, 51, 52, 53]]
    assert recording.sample_groups(played[:3], 4) == [[30, 31, 32]], "a shot shorter than a clip frame still shows"


def test_a_clip_frame_is_the_mean_light_of_its_open_samples_with_its_own_sound(tmp_path: Path) -> None:
    movie = tmp_path / "movie"
    movie.mkdir()
    for index, grey in enumerate([9, 255, 0, 70, 70, 200, 200, 33]):
        Image.new("RGB", (8, 6), (grey, grey, grey)).save(movie / f"frame{index:08d}.png")
    step = 100  # audio samples per drawn frame; each frame's sound is its number
    wavfile.write(movie / "frame.wav", 48000, np.repeat(np.arange(8, dtype=np.int32), step))
    out = tmp_path / "averaged"
    # Half the shutter of four samples: two are averaged. The last group is short, and the run ends inside it.
    assert recording.accumulate(movie, [[1, 2, 3, 4], [3, 4, 5, 6], [7]], 180.0, 4, out) == 2
    greys = [int(np.asarray(Image.open(frame))[0, 0, 0]) for frame in recording.frames_in(out)]
    assert greys == [188, 70, 33], "half white, half black is 188 in light (128 would be a mean of sRGB values)"
    sound = wavfile.read(out / "frame.wav")[1]
    assert sound[::step].tolist() == [1, 2, 3, 4, 3, 4, 5, 6, 7, 0, 0, 0]


def test_averaging_equal_frames_changes_no_value(tmp_path: Path) -> None:
    movie = tmp_path / "movie"
    movie.mkdir()
    ramp = np.repeat(np.arange(256, dtype=np.uint8)[np.newaxis, :, np.newaxis], 3, axis=2)
    for index in range(3):
        Image.fromarray(ramp).save(movie / f"frame{index:08d}.png")
    recording.accumulate(movie, [[0, 1, 2]], 360.0, 3, tmp_path / "averaged")
    with Image.open(recording.frames_in(tmp_path / "averaged")[0]) as image:
        assert np.array_equal(np.asarray(image), ramp)


@pytest.mark.parametrize(
    ("kwargs", "says"),
    [
        ({"record_fps": 30}, "needs camera_path"),
        ({"camera_path": ""}, "record_fps"),
        ({"camera_path": "", "record_fps": 30, "camera_samples": 65}, "1 to 64"),
        ({"camera_path": "", "record_fps": 30, "camera_samples": 0}, "1 to 64"),
        ({"camera_path": "", "record_fps": 30, "camera_shutter": 0.0}, "360"),
        ({"camera_path": "", "record_fps": 24, "camera_samples": 32}, "nearest that works is 25"),
        ({"camera_path": "", "record_fps": 23, "camera_samples": 8}, "no count works"),
        ({"camera_path": "", "record_fps": 30, "camera_samples": 1, "camera_fstop": 2.8}, "needs camera_samples"),
        ({"camera_path": "", "record_fps": 30, "camera_fstop": 0.1}, "0.5 to 64"),
        ({"camera_path": "", "record_fps": 30, "camera_samples": 10, "camera_fstop": 2.8}, "too few"),
    ],
)
def test_samples_that_cannot_work_are_refused(settings: Settings, kwargs: dict[str, Any], says: str) -> None:
    with pytest.raises(AaaError, match=says) as error:
        Godot(settings).playtest(**{"camera_samples": 16, **kwargs})
    assert error.value.code == "bad_args"


def _fake_run(
    monkeypatch: pytest.MonkeyPatch, godot: Godot, commands: list[list[str]], cut_header: bool = False
) -> None:
    """A game that records two shots of 9 drawn frames each, 48000 Hz sound included, without a Godot."""

    def run(command: list[str], **options: Any) -> process.Completed:
        commands.append(command)
        artifacts = options["log"].parent
        for index in range(20):
            Image.new("RGB", (32, 18), (index, 40, 200)).save(artifacts / "movie" / f"frame{index:08d}.png")
        step = 48000 // 120
        sound = np.repeat(np.arange(20, dtype=np.int16), 0 if cut_header else step)
        wavfile.write(artifacts / "movie" / "frame.wav", 48000, sound)
        frames = [{"shot": "a" if n < 11 else "b", "drawn": n} for n in range(2, 20)]
        (artifacts / "camera_path.json").write_text(json.dumps({"frames": frames}), encoding="utf-8")
        return SimpleNamespace(ready_seconds=None)  # type: ignore[return-value]

    monkeypatch.setattr(godot, "ensure_imported", lambda: False)
    monkeypatch.setattr(godot, "_game_command", lambda *args: ["godot"])
    monkeypatch.setattr(godot, "_result", lambda *args: {"status": "pass", "exit_code": 1 if cut_header else 0})
    monkeypatch.setattr(process, "run", run)


SAMPLED: dict[str, Any] = {
    "shots": False, "camera_path": "", "camera_preroll": 5, "camera_samples": 4, "record_fps": 30,
    "resolution": (32, 18),
}  # fmt: skip


@pytest.mark.skipif(shutil.which("ffmpeg") is None, reason="needs ffmpeg")
def test_an_accumulated_run_averages_whole_clip_frames_and_scales_its_waits(
    settings: Settings, monkeypatch: pytest.MonkeyPatch
) -> None:
    godot, commands = Godot(settings), []  # type: ignore[var-annotated]
    _fake_run(monkeypatch, godot, commands)
    recorded = godot.playtest(**SAMPLED, camera_shutter=170.0, keep_frames=True)["recording"]
    assert {"--aaa-camera-preroll=20", "--aaa-warmup=120", "120"} <= set(commands[0])
    assert (recorded["fps"], recorded["frames"], recorded["frames_recorded"]) == (30, 4, 20)
    assert (recorded["samples_open"], recorded["shutter"]) == (2, 180.0)
    sound = wavfile.read(Path(recorded["frames_folder"]) / "frame.wav")[1]
    assert sound[::400].tolist() == [2, 3, 4, 5, 6, 7, 8, 9, 11, 12, 13, 14, 15, 16, 17, 18], (
        "no sound twice at the cut"
    )
    assert not Path(godot.playtest(**SAMPLED)["recording"]["clip"]).with_name("movie").exists()


@pytest.mark.parametrize("problem", [OSError(28, "No space left on device"), MemoryError("too large")])
def test_samples_that_could_not_be_averaged_are_kept(
    settings: Settings, monkeypatch: pytest.MonkeyPatch, problem: Exception
) -> None:
    godot = Godot(settings)
    _fake_run(monkeypatch, godot, [])

    def broken(*args: Any) -> int:
        raise problem

    monkeypatch.setattr(recording, "accumulate", broken)
    recorded = godot.playtest(**SAMPLED)["recording"]
    assert "could not be averaged" in recorded["cut_warning"] and recorded["fps"] == 120
    assert len(recording.frames_in(Path(recorded["frames_folder"]))) == 20


@pytest.mark.skipif(shutil.which("ffmpeg") is None, reason="needs ffmpeg")
def test_a_crash_before_the_sound_was_finished_gives_a_silent_clip_and_keeps_the_samples(
    settings: Settings, monkeypatch: pytest.MonkeyPatch
) -> None:
    godot = Godot(settings)
    _fake_run(monkeypatch, godot, [], cut_header=True)
    recorded = godot.playtest(**SAMPLED)["recording"]
    assert recorded["partial"] and Path(recorded["clip"]).stat().st_size > 500, recorded
    assert len(recording.frames_in(Path(recorded["samples_folder"]))) == 20


def test_averaging_during_the_run_gives_the_same_clip_and_frees_the_disk(tmp_path: Path) -> None:
    whole, movie, out = tmp_path / "whole", tmp_path / "movie", tmp_path / "averaged"
    whole.mkdir()
    movie.mkdir()
    # Drawn: 3 frames of warm-up, shot a (9 frames), 2 of pre-roll, shot "b two" (6), 1 after the path.
    played = [{"shot": "a", "drawn": n} for n in range(3, 12)] + [{"shot": "b two", "drawn": n} for n in range(14, 20)]
    pictures = np.random.default_rng(1).integers(0, 256, (21, 6, 8, 3), dtype=np.uint8)
    sound = np.repeat(np.arange(21, dtype=np.int16), 100)
    notes = tmp_path / "camera_frames.txt"
    averager = recording.Averager(movie, notes, 4, 180.0, out, keep=False)
    averager.step()  # nothing noted yet
    most = 0
    for number, picture in enumerate(pictures):  # as the game does: the note first, then the file
        with notes.open("a", encoding="utf-8", newline="\n") as file:
            file.writelines(f"{frame['drawn']} {frame['shot']}\n" for frame in played if frame["drawn"] == number)
        for folder in (whole, movie):
            Image.fromarray(picture).save(folder / f"frame{number:08d}.png")
        averager.step()
        most = max(most, len(recording.frames_in(movie)))
    assert averager.done == 3 and averager.played() == played
    assert most <= 8, "never the whole run on disk"
    assert [int(frame.stem[5:]) for frame in recording.frames_in(movie)] == [18, 19, 20]
    for folder in (whole, movie):
        wavfile.write(folder / "frame.wav", 48000, sound)
    groups = recording.sample_groups(played, 4)
    recording.accumulate(whole, groups, 180.0, 4, tmp_path / "after")
    recording.accumulate(movie, groups, 180.0, 4, out, averager.done)
    names = [file.name for file in sorted((tmp_path / "after").iterdir())]
    assert len(names) == 4 and names == [file.name for file in sorted(out.iterdir())]
    assert all((out / name).read_bytes() == (tmp_path / "after" / name).read_bytes() for name in names)


@pytest.mark.skipif(shutil.which("ffmpeg") is None, reason="needs ffmpeg")
@pytest.mark.parametrize("ends", ["well", "crash", "broken sample"])
def test_a_run_keeps_the_clip_frames_it_averaged_however_it_ends(
    settings: Settings, monkeypatch: pytest.MonkeyPatch, ends: str
) -> None:
    godot = Godot(settings)
    _fake_run(monkeypatch, godot, [])
    record = process.run

    def run(command: list[str], **options: Any) -> process.Completed:
        result = record(command, **options)  # two shots of 9 frames: clip frames of 2-5, 6-9, 11-14 and 15-18
        artifacts = options["log"].parent
        if ends == "broken sample":
            (artifacts / "movie" / "frame00000015.png").write_bytes(b"cut short")
        lines = [f"{n} {'a' if n < 11 else 'b'}\n" for n in range(2, 20)]
        (artifacts / "camera_frames.txt").write_text("".join(lines), encoding="utf-8", newline="\n")
        wanted = 4 if ends == "well" else 3
        deadline = time.monotonic() + 20
        while (artifacts / "movie" / f"frame{[9, 14, 18][wanted - 2]:08d}.png").exists():
            assert time.monotonic() < deadline, "the samples were never used"
            time.sleep(0.05)
        if ends == "crash":
            (artifacts / "movie" / "frame00000019.png").unlink()
            raise AaaError("crashed", "The game crashed.")
        return result

    monkeypatch.setattr(process, "run", run)
    if ends == "crash":
        with pytest.raises(AaaError) as error:
            godot.playtest(**SAMPLED)
        recorded = error.value.details["recording"]
    else:
        recorded = godot.playtest(**SAMPLED)["recording"]
    assert recorded["fps"] == 30 and Path(recorded["clip"]).stat().st_size > 500, recorded
    assert recorded["partial"] == (ends != "well")
    assert recorded["frames"] == 4 if ends == "well" else recorded["frames"] >= 3
    assert ("cut_warning" in recorded) == (ends == "broken sample")
    assert "samples_folder" in recorded or ends == "well"
    if ends == "broken sample":  # the frames made keep their sound
        assert recorded["samples_open"] == 2 and _probe(Path(recorded["clip"]), "a:0", "stream=codec_name")


def test_a_sample_that_is_locked_for_a_moment_does_not_end_the_averaging(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    movie = tmp_path / "movie"
    movie.mkdir()
    for number in range(14):
        Image.new("RGB", (8, 6)).save(movie / f"frame{number:08d}.png")
    notes = tmp_path / "camera_frames.txt"
    notes.write_text("".join(f"{number} a\n" for number in range(1, 13)), encoding="utf-8")
    delete, refused = Path.unlink, []

    def locked(self: Path, missing_ok: bool = False) -> None:
        if self.name == "frame00000006.png" and len(refused) < 2:
            refused.append(self)
            raise PermissionError(13, "used by another process")
        delete(self, missing_ok=missing_ok)

    monkeypatch.setattr(Path, "unlink", locked)
    with recording.Averager(movie, notes, 4, 360.0, tmp_path / "averaged", keep=False) as averager:
        deadline = time.monotonic() + 20
        while len(recording.frames_in(movie)) > 1 and time.monotonic() < deadline:
            time.sleep(0.05)
    assert len(refused) == 2 and averager.done == 3
    assert [frame.name for frame in recording.frames_in(movie)] == ["frame00000013.png"]
