"""Loudness of a game's mix, measured the way broadcast and game audio teams measure it (ITU-R BS.1770 via
pyloudnorm), so "set levels by ear" has a number to check against.

Defaults follow the Audio Engineering Society Game Audio / IESD mix reference levels for console and PC games
(ASWG-R001): integrated loudness -24 LUFS within 2 LU, peaks at or below -1 dBFS. Mobile games aim higher (-18);
pass another target. The peak here is the sample peak, not an oversampled true peak, so it can read slightly
below a true-peak meter.
"""

from __future__ import annotations

import math
import shutil
import subprocess
import tempfile
from pathlib import Path
from typing import Any

import numpy as np
import pyloudnorm
from scipy.io import wavfile

from aaa_platform.errors import AaaError

DEFAULT_TARGET = -24.0  # LUFS, console and PC
DEFAULT_TOLERANCE = 2.0  # LU either side
DEFAULT_PEAK_CEILING = -1.0  # dBFS
SHORT_TERM_SECONDS = 3.0  # BS.1770 / EBU R 128 short-term window
SILENCE = -70.0  # LUFS: the absolute gate; nothing louder was played


def measure(
    path: Path,
    *,
    target: float = DEFAULT_TARGET,
    tolerance: float = DEFAULT_TOLERANCE,
    peak_ceiling: float = DEFAULT_PEAK_CEILING,
) -> dict[str, Any]:
    """Integrated and loudest short-term loudness, sample peak and a verdict for a WAV file, or any file ffmpeg
    can decode (a recording's clip.mp4)."""
    if tolerance < 0:
        raise AaaError("bad_argument", "tolerance must be 0 or more.")
    rate, samples = _read(path)
    seconds = samples.shape[0] / rate
    report: dict[str, Any] = {
        "file": str(path),
        "seconds": round(seconds, 2),
        "channels": samples.shape[1],
        "target_lufs": target,
        "tolerance_lu": tolerance,
        "peak_ceiling_dbfs": peak_ceiling,
    }
    if seconds < 0.4:  # one BS.1770 gating block
        raise AaaError("too_short", f"{path.name} is {seconds:.2f} s; loudness needs at least 0.4 s.")
    meter = pyloudnorm.Meter(rate)
    integrated = _finite(meter.integrated_loudness(samples))
    peak = float(np.abs(samples).max())
    report["integrated_lufs"] = integrated
    report["short_term_max_lufs"] = _short_term_max(meter, samples, rate)
    report["peak_dbfs"] = round(20 * math.log10(peak), 2) if peak > 0 else None
    problems = []
    if integrated is None:
        problems.append("silent: nothing above the -70 LUFS gate")
    else:
        if integrated > target + tolerance:
            problems.append(f"too loud: {integrated} LUFS is over {target + tolerance}")
        if integrated < target - tolerance:
            problems.append(f"too quiet: {integrated} LUFS is under {target - tolerance}")
    if report["peak_dbfs"] is not None and report["peak_dbfs"] > peak_ceiling:
        problems.append(f"peaks at {report['peak_dbfs']} dBFS, over the {peak_ceiling} dBFS ceiling (risk of clipping)")
    report["problems"] = problems
    report["ok"] = not problems
    return report


def _read(path: Path) -> tuple[int, np.ndarray]:
    if not path.is_file():
        raise AaaError("not_found", f"{path} does not exist.")
    if path.suffix.lower() == ".wav":
        return _read_wav(path)
    tool = shutil.which("ffmpeg")
    if tool is None:
        raise AaaError("missing_tool", "Measuring anything but a WAV needs ffmpeg on PATH.")
    with tempfile.TemporaryDirectory() as scratch:
        wav = Path(scratch) / "audio.wav"
        command = [tool, "-hide_banner", "-loglevel", "error", "-y", "-i", str(path), "-vn", "-c:a", "pcm_s16le"]
        result = subprocess.run(
            [*command, str(wav)],
            capture_output=True,
            text=True,
            timeout=600,
            check=False,
            encoding="utf-8",
            errors="replace",
        )
        if result.returncode != 0 or not wav.is_file():
            raise AaaError("no_audio", f"{path.name} has no audio ffmpeg can decode.", tail=result.stderr[-500:])
        return _read_wav(wav)


def _read_wav(path: Path) -> tuple[int, np.ndarray]:
    try:
        rate, data = wavfile.read(path)
    except ValueError as error:
        raise AaaError("bad_audio", f"{path.name} is not a WAV file scipy can read: {error}") from error
    if data.dtype == np.uint8:  # 8-bit WAV is unsigned, centered on 128
        samples = (data.astype(np.float64) - 128.0) / 128.0
    elif np.issubdtype(data.dtype, np.integer):
        samples = data.astype(np.float64) / -float(np.iinfo(data.dtype).min)
    else:
        samples = data.astype(np.float64)
    if samples.ndim == 1:
        samples = samples[:, np.newaxis]
    return int(rate), samples


def _short_term_max(meter: pyloudnorm.Meter, samples: np.ndarray, rate: int) -> float | None:
    """The loudest 3 s window, stepped by 1 s: the moments a player hears as too loud. Each window is measured
    with the integrated meter, so its quietest blocks are gated out; on a steady mix this equals BS.1770
    short-term loudness, on a spiky one it reads a little high, which errs toward flagging."""
    window = int(SHORT_TERM_SECONDS * rate)
    if samples.shape[0] < window:
        return None
    loudest = None
    for start in range(0, samples.shape[0] - window + 1, rate):
        value = _finite(meter.integrated_loudness(samples[start : start + window]))
        if value is not None and (loudest is None or value > loudest):
            loudest = value
    return loudest


def _finite(value: float) -> float | None:
    return round(float(value), 2) if math.isfinite(value) and value > SILENCE else None
