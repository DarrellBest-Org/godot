"""Motion recordings: Godot's Movie Maker writes every frame (and the mixed audio) at a fixed frame rate, so a
clip shows what a player would see whatever the machine's speed. Here the frames become an H.264 clip and a
contact sheet, a single image an agent can look at to judge motion without playing video.
"""

from __future__ import annotations

import os
import shutil
import subprocess
from pathlib import Path
from typing import Any

from PIL import Image, ImageDraw

from aaa_platform import loudness
from aaa_platform.errors import AaaError

FRAME_PATTERN = "frame%08d.png"
MAX_FPS = 120
SHEET_FRAMES = 8
SHEET_COLUMNS = 4
SHEET_WIDTH = 480  # each frame's width on the sheet


def check_fps(fps: int) -> int:
    if not 1 <= fps <= MAX_FPS:
        raise AaaError("bad_fps", f"Recording frame rate must be 1 to {MAX_FPS}.")
    return fps


def movie_args(folder: Path, fps: int) -> list[str]:
    """Godot arguments (before ``--``) that record every frame into ``folder`` at ``fps``. Movie Maker steps
    the game by exactly 1/fps per frame, so the result is the same on a slow software renderer and a GPU."""
    folder.mkdir(parents=True, exist_ok=True)
    return ["--write-movie", str(folder / "frame.png"), "--fixed-fps", str(check_fps(fps))]


def frames_in(folder: Path) -> list[Path]:
    return sorted(folder.glob("frame[0-9]*.png"))


def ffmpeg() -> str | None:
    return os.environ.get("AAA_FFMPEG") or shutil.which("ffmpeg")


def runs_of(numbers: list[int]) -> list[tuple[int, int]]:
    """Sorted frame numbers as runs of consecutive ones: [3, 4, 5, 9] is [(3, 5), (9, 9)]."""
    runs: list[tuple[int, int]] = []
    for number in sorted(set(numbers)):
        if runs and number == runs[-1][1] + 1:
            runs[-1] = (runs[-1][0], number)
        else:
            runs.append((number, number))
    return runs


def finish(
    folder: Path, fps: int, *, keep_frames: bool = False, complete: bool = True, only: list[int] | None = None
) -> dict[str, Any]:
    """Turns a Movie Maker folder into ``clip.mp4`` (with the game's audio) and ``sheet.png`` beside it, and
    measures the audio's loudness (``loudness``, see loudness.py) when Movie Maker wrote any.
    ``only``: the numbers of the frames the clip and the sheet are made of (a trailer without the run's warm-up
    and pre-roll frames); the audio is cut to the same frames. ``frames`` then counts those, ``frames_recorded`` all.
    Frames are deleted afterwards unless ``keep_frames``, or unless no clip could be made. ``complete`` False
    (the run failed, crashed or was stopped) marks the recording ``partial``. Never raises: a recording is
    evidence about a run and must not hide the run's own result."""
    frames = frames_in(folder)
    recorded = len(frames)
    runs: list[tuple[int, int]] | None = None
    if only is not None:
        runs = runs_of([number for number in only if 0 <= number < recorded])
        frames = [frames[number] for first, last in runs for number in range(first, last + 1)]
    report: dict[str, Any] = {
        "fps": fps,
        "frames": len(frames),
        "seconds": round(len(frames) / fps, 2),
        "clip": None,
        "sheet": None,
        "frames_folder": None,
        "partial": not complete,
    }
    if only is not None:
        report["frames_recorded"] = recorded
    if frames:
        try:
            with Image.open(frames[0]) as first:
                report["size"] = list(first.size)  # the clip's pixels: what Movie Maker recorded at
        except (OSError, ValueError):
            pass
    if not frames:
        report["reason"] = (
            "Movie Maker wrote no frames" if recorded == 0 else "none of the frames asked for was recorded"
        )
        return report
    try:
        report["sheet"] = str(contact_sheet(frames, fps, folder.parent / "sheet.png"))
    except (OSError, ValueError) as error:  # e.g. the last frame cut short when the game crashed
        report["sheet_error"] = str(error)
    audio = folder / "frame.wav"
    if audio.is_file():
        try:
            report["loudness"] = loudness.measure(audio)
        except AaaError as error:  # too short, unreadable: the recording still stands
            report["loudness"] = {"ok": False, "code": error.code, "message": error.message}
    clip = folder.parent / "clip.mp4"
    encoded = encode(folder, fps, clip, runs)
    if encoded is None:
        report["clip"] = str(clip)
    else:
        report["reason"] = encoded
    if only is not None and encoded is None and audio.is_file():
        try:  # the clip's own sound, not the whole run's with its warm-up and pre-roll
            report["loudness"] = loudness.measure(clip)
        except AaaError as error:
            report["loudness"] = {"ok": False, "code": error.code, "message": error.message}
    if only is not None and len(frames) != len(set(only)):
        report["cut_warning"] = f"{len(set(only)) - len(frames)} of the frames asked for were never recorded"
    if keep_frames or encoded is not None:
        report["frames_folder"] = str(folder)
    else:
        shutil.rmtree(folder)
    return report


def encode(folder: Path, fps: int, clip: Path, runs: list[tuple[int, int]] | None = None) -> str | None:
    """Encodes the frames (and audio, if Movie Maker wrote it) to H.264 in an mp4. Returns why it could not,
    or None on success. ``runs``: only these frames (first and last number of each run), joined end to end, with
    the audio of the same times."""
    tool = ffmpeg()
    if tool is None:
        return "no ffmpeg: install it or set AAA_FFMPEG; the frames are kept"
    audio = folder / "frame.wav"
    command = [tool, "-hide_banner", "-loglevel", "error", "-y", "-framerate", str(fps)]
    command += ["-i", str(folder / FRAME_PATTERN)]
    has_audio = audio.is_file()
    if has_audio:
        command += ["-i", str(audio), "-c:a", "aac", "-shortest"]
    # Even dimensions and yuv420p: what every player and browser accepts.
    pad = "pad=ceil(iw/2)*2:ceil(ih/2)*2"
    if runs is None:
        command += ["-vf", pad]
    else:
        # Each run trimmed out of the picture and the sound by frame number and by time, then joined.
        graph = []
        for index, (first, last) in enumerate(runs):
            graph.append(f"[0:v]trim=start_frame={first}:end_frame={last + 1},setpts=PTS-STARTPTS[v{index}]")
            if has_audio:
                graph.append(
                    f"[1:a]atrim=start={first / fps:.6f}:end={(last + 1) / fps:.6f},asetpts=PTS-STARTPTS[a{index}]"
                )
        parts = "".join(f"[v{index}]" + (f"[a{index}]" if has_audio else "") for index in range(len(runs)))
        graph.append(
            f"{parts}concat=n={len(runs)}:v=1:a={1 if has_audio else 0}[joined]" + ("[sound]" if has_audio else "")
        )
        graph.append(f"[joined]{pad}[picture]")
        command += ["-filter_complex", ";".join(graph), "-map", "[picture]"]
        command += ["-map", "[sound]"] if has_audio else []
    command += ["-c:v", "libx264", "-preset", "veryfast", "-crf", "20"]
    command += ["-pix_fmt", "yuv420p", "-movflags", "+faststart", str(clip)]
    try:
        result = subprocess.run(
            command, capture_output=True, text=True, timeout=1800, check=False, encoding="utf-8", errors="replace"
        )
    except subprocess.TimeoutExpired:
        return "ffmpeg took over 30 minutes and was stopped; the frames are kept"
    except OSError as error:  # AAA_FFMPEG names something that is not there or cannot run
        return f"cannot run ffmpeg ({tool}): {error}; the frames are kept"
    if result.returncode != 0 or not clip.is_file():
        return f"ffmpeg failed: {result.stderr.strip()[-500:]}"
    return None


def contact_sheet(frames: list[Path], fps: int, out: Path, count: int = SHEET_FRAMES) -> Path:
    """Evenly spaced frames in a grid, each labeled with its time, first to last."""
    count = min(count, len(frames))
    picks = [round(i * (len(frames) - 1) / max(count - 1, 1)) for i in range(count)]
    tiles: list[Image.Image] = []
    for pick in picks:
        with Image.open(frames[pick]) as image:
            frame = image.convert("RGB")
        height = round(frame.height * SHEET_WIDTH / frame.width)
        tiles.append(frame.resize((SHEET_WIDTH, height), Image.Resampling.BILINEAR))
    columns = min(SHEET_COLUMNS, count)
    rows = -(-count // columns)
    tile_height = tiles[0].height
    sheet = Image.new("RGB", (columns * SHEET_WIDTH, rows * tile_height), "black")
    draw = ImageDraw.Draw(sheet)
    for index, (tile, pick) in enumerate(zip(tiles, picks, strict=True)):
        x, y = (index % columns) * SHEET_WIDTH, (index // columns) * tile_height
        sheet.paste(tile, (x, y))
        label = f"{pick / fps:6.2f} s"
        draw.rectangle((x, y, x + 70, y + 16), fill="black")
        draw.text((x + 4, y + 2), label, fill="white")
    sheet.save(out)
    return out
