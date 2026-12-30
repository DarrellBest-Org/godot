"""Motion recordings: Godot's Movie Maker writes every frame (and the mixed audio) at a fixed frame rate, so a
clip shows what a player would see whatever the machine's speed. Here the frames become an H.264 clip and a
contact sheet, a single image an agent can look at to judge motion without playing video.
"""

from __future__ import annotations

import os
import shutil
import subprocess
import threading
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Any

import numpy as np
from PIL import Image, ImageDraw
from scipy.io import wavfile

from aaa_platform import loudness
from aaa_platform.errors import AaaError

FRAME_PATTERN = "frame%08d.png"
MAX_FPS = 120
AVERAGED_AT_ONCE = min(4, os.cpu_count() or 1)  # clip frames
MAX_SAMPLES = 64  # frames drawn per frame of an accumulated clip
# Movie Maker's audio rate. shortcut: Godot's default, not the project's editor/movie_writer/mix_rate; read that when a
# project sets another one (its sound could then run up to 1 % short of an accumulated clip).
MIX_RATE = 48000
SHEET_FRAMES = 8
SHEET_COLUMNS = 4
SHEET_WIDTH = 480  # each frame's width on the sheet


def check_fps(fps: int) -> int:
    if not 1 <= fps <= MAX_FPS:
        raise AaaError("bad_fps", f"Recording frame rate must be 1 to {MAX_FPS}.")
    return fps


def check_samples(fps: int, samples: int, shutter: float) -> None:
    """Refuses an accumulation that cannot work. Movie Maker writes a whole number of audio samples per drawn frame,
    so the sound would run short of the picture when the drawn rate does not divide the mix rate."""
    if not 1 <= samples <= MAX_SAMPLES:
        raise AaaError("bad_args", f"camera_samples is 1 to {MAX_SAMPLES} frames drawn per frame of the clip.")
    if not 0 < shutter <= 360:
        raise AaaError("bad_args", "camera_shutter is above 0 and at most 360 degrees.")
    if samples > 1 and MIX_RATE % (fps * samples):
        fits = [n for n in range(2, MAX_SAMPLES + 1) if MIX_RATE % (fps * n) == 0]
        near = f"the nearest that works is {min(fits, key=lambda n: abs(n - samples))}" if fits else "no count works"
        raise AaaError(
            "bad_args", f"{samples} samples at {fps} fps do not divide the {MIX_RATE} Hz sound evenly: {near}."
        )


def movie_args(folder: Path, fps: int, samples: int = 1) -> list[str]:
    """Godot arguments (before ``--``) that record every frame into ``folder`` at ``fps`` (times ``samples``, for
    ``accumulate``). Movie Maker steps the game by exactly that time per frame, so the result is the same on a slow
    software renderer and a GPU."""
    folder.mkdir(parents=True, exist_ok=True)
    return ["--write-movie", str(folder / "frame.png"), "--fixed-fps", str(check_fps(fps) * samples)]


def frames_in(folder: Path) -> list[Path]:
    return sorted(folder.glob("frame[0-9]*.png"))


def frames_drawn(folder: Path) -> int:
    """How many frames a run drew, also when ``Averager`` has deleted the first ones: the last one's number tells."""
    frames = frames_in(folder)
    return int(frames[-1].stem.removeprefix("frame")) + 1 if frames else 0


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


def sample_groups(played: list[dict[str, Any]], samples: int) -> list[list[int]]:
    """The drawn frames of each clip frame: ``samples`` at a time, never across a cut. What is left at a shot's end,
    less than a clip frame, is dropped: it would be a sharper frame, and its sound would run into the next shot. A
    shot shorter than one clip frame keeps what it has. ``played``: camera_path.json's ``frames``."""
    groups: list[list[int]] = []
    shots: list[list[int]] = []
    shot = None
    for frame in played:
        if frame["shot"] != shot:
            shots.append([])
            shot = frame["shot"]
        shots[-1].append(int(frame["drawn"]))
    for drawn in shots:
        whole = max(len(drawn) // samples, 1)
        groups += [drawn[index * samples : (index + 1) * samples] for index in range(whole)]
    return groups


def _to_light() -> np.ndarray:
    """Light (0 to 1) of each 8-bit sRGB value."""
    value = np.arange(256) / 255.0
    return np.where(value <= 0.04045, value / 12.92, ((value + 0.055) / 1.055) ** 2.4).astype(np.float32)


def _to_srgb() -> np.ndarray:
    """The 8-bit sRGB value of each of 65536 steps of light: under 0.06 of a value per step, also in the darks."""
    light = np.arange(65536) / 65535.0
    value = np.where(light <= 0.0031308, light * 12.92, 1.055 * light ** (1 / 2.4) - 0.055)
    return np.rint(value * 255.0).astype(np.uint8)


def _expose(folder: Path, numbers: list[int], file: Path, stop: threading.Event | None = None) -> None:
    """The mean light of the drawn frames ``numbers`` as one picture (about 0.4 GB while a 4K one is summed).
    ``stop`` ends it between two samples with InterruptedError."""
    light, srgb = _to_light(), _to_srgb()
    total: np.ndarray | None = None
    for number in numbers:
        if stop is not None and stop.is_set():
            raise InterruptedError("the run ended")
        with Image.open(folder / (FRAME_PATTERN % number)) as image:
            exposure = light[np.asarray(image.convert("RGB"))]
        total = exposure if total is None else total + exposure
    assert total is not None
    picture = srgb[np.rint(total / len(numbers) * 65535.0).astype(np.uint16)]
    Image.fromarray(picture).save(file, compress_level=1)


def open_samples(samples: int, shutter: float) -> int:
    """How many of a clip frame's samples are drawn while the shutter is open: at least one."""
    return max(1, round(samples * shutter / 360))


def accumulate(folder: Path, groups: list[list[int]], shutter: float, samples: int, out: Path, done: int = 0) -> int:
    """A Movie Maker folder drawn at ``samples`` times the clip's rate made into one at the clip's rate, in ``out``.
    Each clip frame is the mean light of the drawn frames that fall while the shutter is open (``shutter`` degrees of
    360, from the frame's start; at least one), as film exposes it, so everything that moves is blurred along its true
    path. The sound is that of the clip frames' full times. Returns how many drawn frames each clip frame averages.
    ``done``: the first clip frames, which ``Averager`` made while the run drew (their samples may be gone).

    The mean is of the finished picture, after tonemapping: a lamp brighter than white streaks dimmer than on film."""
    is_open = open_samples(samples, shutter)
    out.mkdir(parents=True, exist_ok=True)

    def expose(index: int) -> None:
        _expose(folder, groups[index][:is_open], out / (FRAME_PATTERN % index))

    # Decoding and numpy let go of the interpreter.
    with ThreadPoolExecutor(max_workers=AVERAGED_AT_ONCE) as pool:
        list(pool.map(expose, range(done, len(groups))))
    audio = folder / "frame.wav"
    if audio.is_file() and groups:
        rate, sound = wavfile.read(audio)
        step = len(sound) // frames_drawn(folder)  # audio samples per drawn frame
        if step == 0:  # the game died before Movie Maker wrote the sound's length: a silent clip, not an empty one
            return is_open
        parts = [sound[group[0] * step : (group[0] + samples) * step] for group in groups]
        joined = np.concatenate(parts)
        missing = len(groups) * samples * step - len(joined)  # the run ended inside the last clip frame: silence
        padding = [(0, missing)] + [(0, 0)] * (joined.ndim - 1)
        wavfile.write(out / "frame.wav", rate, np.pad(joined, padding))
    return is_open


class Averager:
    """Averages an accumulated recording while the game still draws it, and deletes the samples it has used (unless
    ``keep``), so the disk does not hold the whole run's. Frames drawn before the path (warm-up,
    pre-roll) go with the next clip frame made, frames drawn after it stay until the run ends.
    ``with`` runs it in a thread.

    ``notes`` is the harness's camera_frames.txt: a line "number shot" for each frame of the path, as it is drawn.
    A clip frame is made once a later frame's file exists, because Movie Maker writes them one after the other. What
    is left when the run ends is for ``accumulate(..., done=self.done)``."""

    def __init__(self, folder: Path, notes: Path, samples: int, shutter: float, out: Path, keep: bool) -> None:
        self.folder, self.notes, self.out, self.keep = folder, notes, out, keep
        self.samples, self.is_open = samples, open_samples(samples, shutter)
        self.done = 0  # clip frames made so far: the first ones, without gaps
        self._used = 0  # drawn frames below this number are not needed any more
        self._deleted = 0  # and those below this one are gone
        self._stop = threading.Event()
        self._thread = threading.Thread(target=self._work, name="averager", daemon=True)

    def __enter__(self) -> Averager:
        self._thread.start()
        return self

    def __exit__(self, *_: object) -> None:
        self._stop.set()
        self._thread.join()

    def played(self) -> list[dict[str, Any]]:
        """The path's frames noted so far, as ``sample_groups`` takes them."""
        if not self.notes.is_file():
            return []
        lines = self.notes.read_text(encoding="utf-8", errors="replace").split("\n")[
            :-1
        ]  # the last may be half written
        return [{"drawn": int(number), "shot": shot} for number, _, shot in (line.partition(" ") for line in lines)]

    def _work(self) -> None:
        while not self._stop.wait(0.5):
            try:
                self.step()
            except (OSError, ValueError, MemoryError):
                continue  # a file a virus scanner holds passes; what does not (a full disk) the run's end reports

    def step(self) -> None:
        """Makes every clip frame whose samples are all on disk."""
        self._free()  # what was locked, or made before a failure, the last time
        groups = sample_groups(self.played(), self.samples)
        if groups and len(groups[-1]) < self.samples:
            groups.pop()  # still being drawn, or a very short last shot: the end of the run knows which
        ready = [group for group in groups[self.done :] if (self.folder / (FRAME_PATTERN % (group[-1] + 1))).is_file()]
        self.out.mkdir(parents=True, exist_ok=True)
        for first in range(0, len(ready), AVERAGED_AT_ONCE):
            batch = ready[first : first + AVERAGED_AT_ONCE]
            files = [self.out / (FRAME_PATTERN % (self.done + index)) for index in range(len(batch))]
            with ThreadPoolExecutor(max_workers=AVERAGED_AT_ONCE) as pool:
                opened = [group[: self.is_open] for group in batch]
                made = pool.map(_expose, [self.folder] * len(batch), opened, files, [self._stop] * len(batch))
                for group, _ in zip(batch, made, strict=True):  # up to the first that fails, which raises here
                    self.done += 1
                    self._used = group[-1] + 1
            self._free()

    def _free(self) -> None:
        while not self.keep and self._deleted < self._used:
            (self.folder / (FRAME_PATTERN % self._deleted)).unlink(missing_ok=True)
            self._deleted += 1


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
