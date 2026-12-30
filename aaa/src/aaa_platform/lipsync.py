"""Audio-to-viseme lip sync using NumPy only (G25, step 1).

Produces 60 fps coarticulated viseme curves for ``AaaLipSync`` from a WAV file:

- **Audio-only mode**: voice activity, energy, zero-crossing rate, spectral flux/centroid/flatness,
  16-band mel energies, voicing autocorrelation and Levinson-Durbin LPC formants (F1, F2, F3) drive
  a documented 12-viseme acoustic classifier decoded with Viterbi smoothing.
- **Text-aligned mode** (``text`` provided): English letter-to-viseme rules map the transcript to a
  viseme sequence, then monotonic Dynamic Time Warping (DTW) aligns that sequence to the per-frame
  acoustic costs.
- **Articulatory shaping**: smooth neighbour overlap (coarticulation), mandatory full lip closure on
  bilabials (``PP``: p, b, m), and a bidirectional Lipschitz jaw-speed limit (``MAX_JAW_SPEED``
  normalized jaw units per second) so the mandible never moves faster than a real jaw.
"""

from __future__ import annotations

import json
import math
import re
import struct
from pathlib import Path
from typing import Any

import numpy as np

from aaa_platform.errors import AaaError

VERSION = 1
DEFAULT_FPS = 60
## Biomechanical peak jaw rate (normalized jawOpen units/s): ~125 ms for a full 0..1 stroke.
MAX_JAW_SPEED = 8.0
## Input safety bounds for WAV decoding (prevents OOM on crafted headers or huge files).
MAX_WAV_BYTES = 256 * 1024 * 1024
MIN_SAMPLE_RATE = 4_000
MAX_SAMPLE_RATE = 384_000
MAX_CHANNELS = 16

## 12 viseme classes matching AaaLipSync's ARKit mapping table.
VISEMES: tuple[str, ...] = (
    "sil",  # 0  silence / rest
    "PP",  # 1  bilabials: p, b, m (full lip closure)
    "FF",  # 2  labiodentals: f, v
    "TH",  # 3  dental fricatives: th
    "DD",  # 4  alveolar stops, nasals and laterals: t, d, n, l
    "KK",  # 5  velars and glottal: k, g, ng, h
    "CH",  # 6  postalveolars: ch, j, sh, zh
    "SS",  # 7  sibilants: s, z
    "RR",  # 8  rhotic approximant: r
    "AA",  # 9  open vowels: a, ah, ae, aw
    "EE",  # 10 front spread vowels: ee, ih, eh, ay, y
    "OO",  # 11 back rounded vowels: oo, oh, uh, ow, w
)
VISEME_INDEX: dict[str, int] = {name: i for i, name in enumerate(VISEMES)}

## Jaw opening per viseme (identical to AaaLipSync.DEFAULT_VISEME_MAP["jawOpen"]).
VISEME_JAW: np.ndarray = np.array(
    [0.0, 0.0, 0.08, 0.15, 0.25, 0.35, 0.18, 0.10, 0.22, 0.75, 0.22, 0.28],
    dtype=np.float64,
)

## Ordered English letter-to-viseme rules (longest match first; context-sensitive rules handled inline).
_MULTI_RULES: tuple[tuple[str, tuple[str, ...]], ...] = (
    ("tion", ("CH", "AA", "DD")),
    ("sion", ("CH", "AA", "DD")),
    ("ough", ("OO",)),
    ("eigh", ("EE",)),
    ("igh", ("AA", "EE")),
    ("tch", ("CH",)),
    ("dge", ("CH",)),
    ("sch", ("SS", "KK")),
    ("air", ("EE", "RR")),
    ("ear", ("EE", "RR")),
    ("eer", ("EE", "RR")),
    ("oor", ("OO", "RR")),
    ("our", ("AA", "OO", "RR")),
    ("ch", ("CH",)),
    ("sh", ("CH",)),
    ("zh", ("CH",)),
    ("th", ("TH",)),
    ("ph", ("FF",)),
    ("wh", ("OO",)),
    ("qu", ("KK", "OO")),
    ("ck", ("KK",)),
    ("ng", ("KK",)),
    ("kn", ("DD",)),
    ("wr", ("RR",)),
    ("mb", ("PP",)),
    ("ee", ("EE",)),
    ("ea", ("EE",)),
    ("ie", ("EE",)),
    ("ei", ("EE",)),
    ("ai", ("EE",)),
    ("ay", ("EE",)),
    ("ey", ("EE",)),
    ("oo", ("OO",)),
    ("oa", ("OO",)),
    ("oe", ("OO",)),
    ("ow", ("OO",)),
    ("ou", ("AA", "OO")),
    ("oi", ("OO", "EE")),
    ("oy", ("OO", "EE")),
    ("aw", ("AA",)),
    ("au", ("AA",)),
    ("ar", ("AA", "RR")),
    ("or", ("OO", "RR")),
    ("er", ("RR",)),
    ("ir", ("RR",)),
    ("ur", ("RR",)),
)

_SINGLE_RULES: dict[str, tuple[str, ...]] = {
    "p": ("PP",),
    "b": ("PP",),
    "m": ("PP",),
    "f": ("FF",),
    "v": ("FF",),
    "t": ("DD",),
    "d": ("DD",),
    "n": ("DD",),
    "l": ("DD",),
    "k": ("KK",),
    "g": ("KK",),
    "h": ("KK",),
    "q": ("KK",),
    "j": ("CH",),
    "s": ("SS",),
    "z": ("SS",),
    "x": ("KK", "SS"),
    "r": ("RR",),
    "a": ("AA",),
    "e": ("EE",),
    "i": ("EE",),
    "y": ("EE",),
    "o": ("OO",),
    "u": ("OO",),
    "w": ("OO",),
}


def read_wav(path: Path) -> tuple[int, np.ndarray]:
    """Reads a PCM (8/16/24/32-bit) or IEEE float32 WAV file into mono float64 samples in [-1, 1]."""
    if not path.is_file():
        raise AaaError("not_found", f"{path} does not exist.")
    file_size = path.stat().st_size
    if file_size > MAX_WAV_BYTES:
        raise AaaError("bad_audio", f"{path.name} is {file_size} bytes, exceeding the {MAX_WAV_BYTES}-byte limit.")
    raw = path.read_bytes()
    if len(raw) < 44 or raw[:4] != b"RIFF" or raw[8:12] != b"WAVE":
        raise AaaError("bad_audio", f"{path.name} is not a RIFF/WAVE file.")

    fmt_code = 0
    channels = 0
    sample_rate = 0
    bits = 0
    pcm: bytes | None = None
    pos = 12
    while pos + 8 <= len(raw):
        chunk_id = raw[pos : pos + 4]
        chunk_size = struct.unpack_from("<I", raw, pos + 4)[0]
        payload = raw[pos + 8 : pos + 8 + chunk_size]
        pos += 8 + chunk_size + (chunk_size & 1)
        if chunk_id == b"fmt " and len(payload) >= 16:
            fmt_code, channels, sample_rate, _, _, bits = struct.unpack_from("<HHIIHH", payload, 0)
            if fmt_code == 0xFFFE and len(payload) >= 26:
                fmt_code = struct.unpack_from("<H", payload, 24)[0]
        elif chunk_id == b"data":
            pcm = payload

    if pcm is None or not (1 <= channels <= MAX_CHANNELS) or not (MIN_SAMPLE_RATE <= sample_rate <= MAX_SAMPLE_RATE):
        raise AaaError(
            "bad_audio",
            f"{path.name} has invalid WAV metadata (channels={channels}, sample_rate={sample_rate}).",
        )

    frame_bytes = channels * (bits // 8)
    if frame_bytes < 1 or len(pcm) < frame_bytes:
        raise AaaError("bad_audio", f"{path.name} contains no audio samples.")
    pcm = pcm[: (len(pcm) // frame_bytes) * frame_bytes]

    if fmt_code == 1 and bits == 8:
        samples = (np.frombuffer(pcm, dtype=np.uint8).astype(np.float64) - 128.0) / 128.0
    elif fmt_code == 1 and bits == 16:
        samples = np.frombuffer(pcm, dtype="<i2").astype(np.float64) / 32768.0
    elif fmt_code == 1 and bits == 24:
        b = np.frombuffer(pcm, dtype=np.uint8).reshape(-1, 3)
        ints = (b[:, 0].astype(np.int32) << 8) | (b[:, 1].astype(np.int32) << 16) | (b[:, 2].astype(np.int32) << 24)
        samples = ints.astype(np.float64) / 2147483648.0
    elif fmt_code == 1 and bits == 32:
        samples = np.frombuffer(pcm, dtype="<i4").astype(np.float64) / 2147483648.0
    elif fmt_code == 3 and bits == 32:
        samples = np.frombuffer(pcm, dtype="<f4").astype(np.float64)
    else:
        raise AaaError("bad_audio", f"{path.name} uses unsupported WAV format={fmt_code}, bits={bits}.")

    mono = samples.reshape(-1, channels).mean(axis=1)
    return int(sample_rate), np.nan_to_num(mono, nan=0.0, posinf=1.0, neginf=-1.0)


def text_to_visemes(text: str) -> tuple[list[int], list[bool]]:
    """Maps English text to a sequence of viseme indices and an optional-state mask (for pauses).

    Uses rule-based English grapheme-to-viseme conversion with multi-letter rules, soft ``c``/``g``,
    and silent final ``e``. Consecutive identical visemes within a word collapse into one state, and
    an optional ``sil`` sits between words and at both ends so DTW can align real pauses.
    """
    tokens = re.findall(r"[A-Za-z']+|[.,!?;:\-]+", text.lower())
    states: list[int] = [0]  # optional leading silence
    optional: list[bool] = [True]

    for token in tokens:
        if not token[0].isalpha():
            if states[-1] != 0:
                states.append(0)
                optional.append(True)
            continue
        word_visemes = _word_to_visemes(token.replace("'", ""))
        if not word_visemes:
            continue
        if states[-1] != 0:
            states.append(0)
            optional.append(True)
        for v in word_visemes:
            idx = VISEME_INDEX[v]
            if states[-1] != idx:
                states.append(idx)
                optional.append(False)

    if states[-1] != 0:
        states.append(0)
        optional.append(True)
    return states, optional


def _word_to_visemes(word: str) -> list[str]:
    out: list[str] = []
    i = 0
    n = len(word)
    while i < n:
        # Silent final 'e' on multi-syllable/CVC words (not "be", "me", "the", "see").
        if i == n - 1 and word[i] == "e" and n >= 3 and any(c in "aeiouy" for c in word[:-1]):
            break
        matched = False
        for pat, vis in _MULTI_RULES:
            if word.startswith(pat, i):
                out.extend(vis)
                i += len(pat)
                matched = True
                break
        if matched:
            continue
        ch = word[i]
        nxt = word[i + 1] if i + 1 < n else ""
        if ch == "c":
            out.append("SS" if nxt in "eiy" else "KK")
        elif ch == "g" and nxt in "eiy":
            out.append("CH")
        elif ch in _SINGLE_RULES:
            out.extend(_SINGLE_RULES[ch])
        i += 1
    return out


def _mel_filterbank(n_fft: int, sample_rate: int, n_mels: int = 16) -> np.ndarray:
    f_min, f_max = 80.0, min(7800.0, 0.49 * sample_rate)
    m_min = 2595.0 * math.log10(1.0 + f_min / 700.0)
    m_max = 2595.0 * math.log10(1.0 + f_max / 700.0)
    mels = np.linspace(m_min, m_max, n_mels + 2)
    hz = 700.0 * (10.0 ** (mels / 2595.0) - 1.0)
    freqs = np.fft.rfftfreq(n_fft, 1.0 / sample_rate)
    fb = np.zeros((n_mels, freqs.size), dtype=np.float64)
    for m in range(n_mels):
        left, center, right = hz[m], hz[m + 1], hz[m + 2]
        up = (freqs - left) / max(center - left, 1e-6)
        down = (right - freqs) / max(right - center, 1e-6)
        fb[m] = np.maximum(0.0, np.minimum(up, down))
    return fb


def _lpc_formants(power_pre: np.ndarray, sample_rate: int, n_fft: int) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    """Vectorized Levinson-Durbin LPC formant tracker (F1, F2, F3 in Hz) on the 0..4500 Hz band."""
    n_frames = power_pre.shape[0]
    k_cut = min(n_fft // 2, max(16, round(4500.0 * n_fft / sample_rate)))
    sr_eff = 2.0 * k_cut * sample_rate / n_fft
    order = 12
    ac = np.fft.irfft(power_pre[:, : k_cut + 1], n=2 * k_cut, axis=1)[:, : order + 1].astype(np.float64)
    ac[:, 0] = ac[:, 0] * 1.0002 + 1e-12

    a = np.zeros((n_frames, order + 1), dtype=np.float64)
    a[:, 0] = 1.0
    err = ac[:, 0].copy()
    for k in range(1, order + 1):
        acc = ac[:, k].copy()
        if k > 1:
            acc += np.sum(a[:, 1:k] * ac[:, k - 1 : 0 : -1], axis=1)
        refl = np.clip(-acc / np.maximum(err, 1e-12), -0.99, 0.99)
        if k > 1:
            a[:, 1:k] = a[:, 1:k] + refl[:, None] * a[:, k - 1 : 0 : -1]
        a[:, k] = refl
        err *= np.maximum(1.0 - refl * refl, 1e-6)

    spec_n = 256
    env = 1.0 / (np.abs(np.fft.rfft(a, n=spec_n, axis=1)) + 1e-6)
    freqs = np.fft.rfftfreq(spec_n, 1.0 / sr_eff)
    lo = int(np.searchsorted(freqs, 180.0))
    hi = int(np.searchsorted(freqs, 3800.0))
    peaks = (env[:, 1:-1] > env[:, :-2]) & (env[:, 1:-1] > env[:, 2:])

    f1 = np.full(n_frames, 500.0, dtype=np.float64)
    f2 = np.full(n_frames, 1500.0, dtype=np.float64)
    f3 = np.full(n_frames, 2500.0, dtype=np.float64)
    start_bin = max(lo - 1, 0)
    end_bin = max(hi - 1, 1)
    for i in range(n_frames):
        idx = np.flatnonzero(peaks[i, start_bin:end_bin]) + max(lo, 1)
        if idx.size == 0:
            continue
        f_list = freqs[idx]
        if f_list.size >= 1:
            f1[i] = float(f_list[0])
        if f_list.size >= 2:
            f2[i] = float(f_list[1])
        if f_list.size >= 3:
            f3[i] = float(f_list[2])
    return f1, f2, f3


def extract_features(samples: np.ndarray, sample_rate: int, fps: int = DEFAULT_FPS) -> dict[str, np.ndarray]:
    """Extracts per-frame acoustic features at ``fps`` Hz (window 25 ms Hann, centered at ``i / fps``).

    Processed in 512-frame blocks in float32 to keep peak memory small even on minute-long clips.
    """
    duration = samples.size / sample_rate
    n_frames = max(1, round(duration * fps))
    win_len = max(64, round(0.025 * sample_rate))
    if win_len % 2 == 1:
        win_len += 1
    n_fft = 1 << (win_len - 1).bit_length()
    half = win_len // 2

    samples_f32 = samples.astype(np.float32, copy=False)
    padded = np.pad(samples_f32, (half, half), mode="constant")
    # Gentle pre-emphasis (~450 Hz corner) lifts F2/F3 without erasing low F1 (250..350 Hz on /u/, /i/).
    alpha = np.float32(math.exp(-2.0 * math.pi * 450.0 / sample_rate))
    pre = np.empty_like(samples_f32)
    pre[0] = samples_f32[0]
    pre[1:] = samples_f32[1:] - alpha * samples_f32[:-1]
    pre_pad = np.pad(pre, (half, half), mode="constant")
    del pre

    centers = np.clip(np.round(np.arange(n_frames) * (sample_rate / fps)).astype(np.int32), 0, max(samples.size - 1, 0))
    offsets = np.arange(win_len, dtype=np.int32)
    window = np.hanning(win_len).astype(np.float32)

    freqs = np.fft.rfftfreq(n_fft, 1.0 / sample_rate)
    speech_mask = (freqs >= 80.0) & (freqs <= min(7800.0, 0.49 * sample_rate))
    f_sp = freqs[speech_mask].astype(np.float32)
    m_low = (freqs >= 80.0) & (freqs < 950.0)
    m_mid = (freqs >= 950.0) & (freqs < 2600.0)
    m_high = (freqs >= 2600.0) & (freqs < 4200.0)
    m_sib = (freqs >= 4200.0) & (freqs < 7900.0)
    mel_fb = _mel_filterbank(n_fft, sample_rate, n_mels=16).astype(np.float32)
    lag_lo = max(2, int(sample_rate / 350.0))
    lag_hi = min(win_len // 2, int(sample_rate / 85.0))
    # Gentle square-root Hann-window compensation: restores pitch-lag voicing without boosting short noise bursts.
    win_spec = np.fft.rfft(window.astype(np.float64), n=n_fft)
    win_ac = np.fft.irfft(win_spec.real * win_spec.real + win_spec.imag * win_spec.imag, n=n_fft)
    win_ac_norm = np.sqrt(np.maximum(win_ac[lag_lo:lag_hi] / max(float(win_ac[0]), 1e-12), 0.35))

    rms = np.empty(n_frames, dtype=np.float64)
    zcr_hz = np.empty(n_frames, dtype=np.float64)
    voicing = np.zeros(n_frames, dtype=np.float64)
    centroid = np.empty(n_frames, dtype=np.float64)
    flatness = np.empty(n_frames, dtype=np.float64)
    low_r = np.zeros(n_frames, dtype=np.float64)
    mid_r = np.zeros(n_frames, dtype=np.float64)
    high_r = np.zeros(n_frames, dtype=np.float64)
    sib_r = np.zeros(n_frames, dtype=np.float64)
    log_mel = np.empty((n_frames, 16), dtype=np.float64)
    f1 = np.empty(n_frames, dtype=np.float64)
    f2 = np.empty(n_frames, dtype=np.float64)
    f3 = np.empty(n_frames, dtype=np.float64)

    block = 512
    for b0 in range(0, n_frames, block):
        b1 = min(n_frames, b0 + block)
        idx = centers[b0:b1, None] + offsets[None, :]
        frames = padded[idx]
        rms[b0:b1] = np.sqrt(np.mean(frames * frames, axis=1, dtype=np.float64) + 1e-18)
        signs = frames >= 0.0
        zcr_hz[b0:b1] = 0.5 * sample_rate * np.mean(signs[:, 1:] != signs[:, :-1], axis=1)

        spec = np.fft.rfft(frames * window[None, :], n=n_fft, axis=1)
        power = (spec.real * spec.real + spec.imag * spec.imag).astype(np.float32) + np.float32(1e-18)
        if lag_hi > lag_lo:
            ac_full = np.fft.irfft(power, n=n_fft, axis=1)
            norm_ac = (ac_full[:, lag_lo:lag_hi] / np.maximum(ac_full[:, :1], 1e-12)) / win_ac_norm[None, :]
            voicing[b0:b1] = np.clip(np.max(norm_ac, axis=1), 0.0, 1.0)

        p_sp = power[:, speech_mask]
        p_sum = np.sum(p_sp, axis=1, dtype=np.float64) + 1e-18
        centroid[b0:b1] = np.sum(p_sp * f_sp[None, :], axis=1, dtype=np.float64) / p_sum
        flatness[b0:b1] = np.exp(np.mean(np.log(p_sp.astype(np.float64) + 1e-18), axis=1)) / (
            np.mean(p_sp, axis=1, dtype=np.float64) + 1e-18
        )
        if np.any(m_low):
            low_r[b0:b1] = np.sum(power[:, m_low], axis=1, dtype=np.float64) / p_sum
        if np.any(m_mid):
            mid_r[b0:b1] = np.sum(power[:, m_mid], axis=1, dtype=np.float64) / p_sum
        if np.any(m_high):
            high_r[b0:b1] = np.sum(power[:, m_high], axis=1, dtype=np.float64) / p_sum
        if np.any(m_sib):
            sib_r[b0:b1] = np.sum(power[:, m_sib], axis=1, dtype=np.float64) / p_sum
        log_mel[b0:b1] = np.log((power @ mel_fb.T).astype(np.float64) + 1e-12)

        pre_frames = pre_pad[idx] * window[None, :]
        spec_pre = np.fft.rfft(pre_frames, n=n_fft, axis=1)
        power_pre = (spec_pre.real * spec_pre.real + spec_pre.imag * spec_pre.imag).astype(np.float32) + np.float32(
            1e-18
        )
        f1[b0:b1], f2[b0:b1], f3[b0:b1] = _lpc_formants(power_pre, sample_rate, n_fft)

    db = 20.0 * np.log10(rms + 1e-9)
    flux = np.zeros(n_frames, dtype=np.float64)
    if n_frames > 1:
        flux[1:] = np.mean(np.maximum(0.0, log_mel[1:] - log_mel[:-1]), axis=1)

    # Compute speech peak from audible frames (> -50 dBFS), not across the whole file, so sparse clips
    # (e.g. one short line inside a 60 s cutscene track with > 98% silence) are never gated out as silence.
    audible = db[db > -50.0]
    if audible.size > 0:
        peak_db = float(np.percentile(audible, 98)) if audible.size > 4 else float(np.max(audible))
    else:
        peak_db = float(np.max(db))
    noise_db = min(float(np.percentile(db, 10)), peak_db - 18.0)
    vad_thresh = max(-50.0, noise_db + 10.0, peak_db - 34.0)
    active = (db > vad_thresh) & (peak_db > -50.0)

    return {
        "rms": rms,
        "db": db,
        "active": active.astype(np.float64),
        "zcr_hz": zcr_hz,
        "voicing": voicing,
        "centroid": centroid,
        "flatness": flatness,
        "low_r": low_r,
        "mid_r": mid_r,
        "high_r": high_r,
        "sib_r": sib_r,
        "flux": flux,
        "f1": f1,
        "f2": f2,
        "f3": f3,
        "log_mel": log_mel,
        "vad_thresh": np.array([vad_thresh, peak_db], dtype=np.float64),
    }


def _formant_dist(f1: np.ndarray, f2: np.ndarray, r1: float, r2: float) -> np.ndarray:
    d1 = np.log2(np.maximum(f1, 80.0) / r1) / 0.35
    d2 = np.log2(np.maximum(f2, 200.0) / r2) / 0.35
    return np.asarray(np.sqrt(d1 * d1 + d2 * d2), dtype=np.float64)


def acoustic_costs(feat: dict[str, np.ndarray]) -> np.ndarray:
    """Computes per-frame negative-log-like acoustic cost matrix of shape ``(n_frames, 12)``.

    Lower cost means a stronger match for that viseme class. Shared by both the audio-only Viterbi
    classifier and the text-guided DTW forced aligner.
    """
    db = feat["db"]
    n = db.size
    active = feat["active"] > 0.5
    voicing = feat["voicing"]
    zcr = feat["zcr_hz"]
    cent = feat["centroid"]
    flat = feat["flatness"]
    low_r, mid_r, high_r, sib_r = feat["low_r"], feat["mid_r"], feat["high_r"], feat["sib_r"]
    flux = feat["flux"]
    f1, f2, f3 = feat["f1"], feat["f2"], feat["f3"]
    vad_thresh, peak_db = float(feat["vad_thresh"][0]), float(feat["vad_thresh"][1])

    cost = np.full((n, len(VISEMES)), 5.0, dtype=np.float64)

    # 0: sil
    cost[:, 0] = np.where(active, 3.8 + 0.12 * np.maximum(0.0, db - vad_thresh), 0.25)

    # Plosive bursts (unvoiced transient onset after low-energy dip) and their preceding closures.
    prev_min = db.copy()
    if n > 1:
        prev_min[1:] = np.minimum(prev_min[1:], db[:-1])
    if n > 2:
        prev_min[2:] = np.minimum(prev_min[2:], db[:-2])
    jump_db = db - prev_min
    # Exclude vowel ramp-ins from silence: a signal ramping up into the same vowel shifts all log-mel
    # bands uniformly (low std of inter-frame log-mel diff), whereas a plosive burst has a different
    # spectrum from the following vowel (high std across mel bands).
    log_mel = feat["log_mel"]
    vowel_ramp_in = np.zeros(n, dtype=bool)
    if n > 2:
        next_voiced = np.maximum(voicing[1:-1], voicing[2:]) > 0.55
        mel_shape_diff = np.std(log_mel[1:-1] - log_mel[:-2], axis=1)
        vowel_ramp_in[:-2] = next_voiced & (db[1:-1] > db[:-2] + 3.0) & (mel_shape_diff < 1.2)
    is_burst = active & (db > peak_db - 20.0) & (jump_db > 7.5) & (flux > 0.8) & (voicing < 0.65) & ~vowel_ramp_in

    # Identify closure frames up to 5 frames (~83 ms) before a burst, plus 1 release tail frame if unvoiced.
    closure_class = np.full(n, -1, dtype=np.int32)
    for raw_t in np.flatnonzero(is_burst):
        t = int(raw_t)
        if cent[t] < 1750.0:
            cls = VISEME_INDEX["PP"]
        elif cent[t] > 2650.0:
            cls = VISEME_INDEX["DD"]
        else:
            cls = VISEME_INDEX["KK"]
        closure_class[t] = cls
        if t + 1 < n and active[t + 1] and voicing[t + 1] < 0.45 and abs(cent[t + 1] - cent[t]) < 900.0:
            closure_class[t + 1] = cls
        for back in range(1, min(6, t + 1)):
            if not active[t - back] or db[t - back] < peak_db - 18.0:
                closure_class[t - back] = cls
            else:
                break

    # Stop costs on bursts, closures and bilabial nasal murmurs (/m/).
    is_murmur = active & (voicing > 0.55) & (cent < 480.0) & (low_r > 0.85) & (db < peak_db - 4.0)
    for cls_name in ("PP", "DD", "KK"):
        idx = VISEME_INDEX[cls_name]
        # Weak closure frames remain cheap for stops (especially helpful for DTW alignment).
        cost[:, idx] = np.where(~active, 1.35, 3.6)
        cost[:, idx] = np.where(closure_class == idx, 0.20, cost[:, idx])
        other_stop = (closure_class >= 0) & (closure_class != idx)
        cost[:, idx] = np.where(other_stop, 1.6, cost[:, idx])
    cost[:, VISEME_INDEX["PP"]] = np.where(is_murmur, 0.45, cost[:, VISEME_INDEX["PP"]])

    # Fricatives: SS (> 4 kHz), CH (2.2..4.2 kHz), FF (broadband), TH (weak broadband).
    unvoiced = active & ((voicing < 0.50) | (zcr > 2200.0) | ((high_r + sib_r) > 0.45))
    ss_score = np.where(
        unvoiced,
        0.25 + 2.5 * np.maximum(0.0, 0.40 - sib_r) + np.maximum(0.0, 3800.0 - cent) / 1400.0,
        5.0,
    )
    ch_score = np.where(
        unvoiced,
        0.35 + 2.5 * np.maximum(0.0, 0.35 - high_r) + np.abs(cent - 3000.0) / 1500.0,
        5.0,
    )
    ff_score = np.where(
        unvoiced,
        0.75 + np.maximum(0.0, 0.12 - flat) * 4.0 + np.abs(cent - 3200.0) / 3500.0,
        5.0,
    )
    th_score = np.where(unvoiced, ff_score + 0.25, 5.0)
    cost[:, VISEME_INDEX["SS"]] = ss_score
    cost[:, VISEME_INDEX["CH"]] = ch_score
    cost[:, VISEME_INDEX["FF"]] = ff_score
    cost[:, VISEME_INDEX["TH"]] = th_score

    # Voiced vowels and rhotic approximant by Peterson-Barney (F1, F2, F3) formant prototypes.
    voiced = active & ~is_burst & ((voicing >= 0.35) | ((low_r + mid_r) > 0.55)) & (sib_r < 0.35)
    d_aa = np.minimum(_formant_dist(f1, f2, 730.0, 1120.0), _formant_dist(f1, f2, 660.0, 1680.0))
    d_ee = np.minimum(_formant_dist(f1, f2, 280.0, 2260.0), _formant_dist(f1, f2, 510.0, 1850.0))
    d_oo = np.minimum(_formant_dist(f1, f2, 310.0, 870.0), _formant_dist(f1, f2, 460.0, 920.0))
    d_rr = _formant_dist(f1, f2, 440.0, 1320.0) + np.where(f3 < 2050.0, 0.0, 1.4)

    cost[:, VISEME_INDEX["AA"]] = np.where(voiced, 0.25 + d_aa, 4.8)
    cost[:, VISEME_INDEX["EE"]] = np.where(voiced, 0.25 + d_ee, 4.8)
    cost[:, VISEME_INDEX["OO"]] = np.where(voiced, 0.25 + d_oo, 4.8)
    cost[:, VISEME_INDEX["RR"]] = np.where(voiced, 0.35 + d_rr, 4.8)
    # Voiced alveolar sonorants (/n, l/) when low F1 and mid F2 without low F3.
    d_nl = _formant_dist(f1, f2, 300.0, 1450.0) + 0.55
    cost[:, VISEME_INDEX["DD"]] = np.minimum(cost[:, VISEME_INDEX["DD"]], np.where(voiced, d_nl, 5.0))

    return cost


def _decode_viterbi(cost: np.ndarray) -> np.ndarray:
    """12-state Viterbi smoothing for audio-only classification (preserves short plosive stops)."""
    n_frames, n_cls = cost.shape
    trans = np.full((n_cls, n_cls), 0.55, dtype=np.float64)
    np.fill_diagonal(trans, 0.0)
    # Short stops transition easily so 2-3 frame bursts/closures are not smoothed away.
    for stop in (VISEME_INDEX["PP"], VISEME_INDEX["DD"], VISEME_INDEX["KK"]):
        trans[:, stop] = 0.28
        trans[stop, :] = 0.28
        trans[stop, stop] = 0.0

    dp = np.empty((n_frames, n_cls), dtype=np.float64)
    back = np.empty((n_frames, n_cls), dtype=np.int32)
    dp[0] = cost[0]
    back[0] = 0
    for t in range(1, n_frames):
        scores = dp[t - 1][:, None] + trans
        best = np.argmin(scores, axis=0)
        back[t] = best
        dp[t] = scores[best, np.arange(n_cls)] + cost[t]

    path = np.empty(n_frames, dtype=np.int32)
    path[-1] = int(np.argmin(dp[-1]))
    for t in range(n_frames - 2, -1, -1):
        path[t] = back[t + 1, path[t + 1]]
    return path


def _align_dtw(cost: np.ndarray, states: list[int], optional: list[bool]) -> np.ndarray:
    """Monotonic DTW forced alignment of ``states`` against per-frame ``cost`` matrix (vectorized)."""
    n_frames = cost.shape[0]
    m = len(states)
    state_arr = np.array(states, dtype=np.int32)
    obs = cost[:, state_arr].astype(np.float32, copy=False)  # (n_frames, m)

    inf = np.float32(1e12)
    prev = np.full(m, inf, dtype=np.float32)
    back = np.zeros((n_frames, m), dtype=np.int16 if m < 32767 else np.int32)

    prev[0] = obs[0, 0]
    if m > 1 and optional[0]:
        prev[1] = obs[0, 1]

    step_pen = np.float32(0.08)
    idx_all = np.arange(m, dtype=np.int32)
    skip_dst = np.array([s for s in range(2, m) if optional[s - 1]], dtype=np.int32)
    skip_src = skip_dst - 2
    adv = np.empty(m, dtype=np.float32)
    adv[0] = inf

    for t in range(1, n_frames):
        best_cost = prev.copy()
        best_src = idx_all.copy()

        # Candidate 1: advance s - 1 -> s.
        adv[1:] = prev[:-1] + step_pen
        take_adv = adv < best_cost
        best_cost = np.where(take_adv, adv, best_cost)
        best_src = np.where(take_adv, np.maximum(idx_all - 1, 0), best_src)

        # Candidate 2: skip optional silence s - 2 -> s (vectorized).
        if skip_dst.size > 0:
            cand = prev[skip_src] + step_pen
            take_skip = cand < best_cost[skip_dst]
            if np.any(take_skip):
                dst_hit = skip_dst[take_skip]
                best_cost[dst_hit] = cand[take_skip]
                best_src[dst_hit] = skip_src[take_skip]

        prev = best_cost + obs[t]
        back[t] = best_src

    end_state = m - 1
    if m > 1 and optional[-1] and prev[m - 2] < prev[m - 1]:
        end_state = m - 2
    if prev[end_state] >= inf * 0.5:
        # Unreachable terminal state (e.g. transcript longer than clip): backtrack from best reachable state.
        end_state = int(np.argmin(prev))

    state_path = np.empty(n_frames, dtype=np.int32)
    state_path[-1] = end_state
    for t in range(n_frames - 2, -1, -1):
        state_path[t] = int(back[t + 1, state_path[t + 1]])
    return state_arr[state_path]


def shape_curves(
    path: np.ndarray,
    fps: int = DEFAULT_FPS,
    *,
    max_jaw_speed: float = MAX_JAW_SPEED,
) -> np.ndarray:
    """Converts a discrete per-frame viseme path into coarticulated curves with physical constraints.

    1. **Coarticulation**: raises a smooth raised-cosine overlap (~83 ms window) so adjacent visemes
       anticipate and carry over into their neighbours.
    2. **Bilabial closure**: every ``PP`` segment reaches full ``1.0`` closure at its core and
       suppresses competing open-lip shapes proportionally by ``1 - PP``.
    3. **Jaw speed limit**: bidirectional minimum Lipschitz projection ensures the implied jaw
       opening ``sum_v W[t, v] * VISEME_JAW[v]`` satisfies ``|djaw/dt| <= max_jaw_speed`` everywhere
       while keeping exact ``0.0`` jaw at bilabial closures.
    """
    n_frames = path.size
    n_cls = len(VISEMES)
    pp = VISEME_INDEX["PP"]

    raw = np.zeros((n_frames, n_cls), dtype=np.float64)
    raw[np.arange(n_frames), path] = 1.0

    # 1. Coarticulation overlap kernel (raised cosine, radius ~3 frames = 50 ms each side at 60 fps).
    radius = max(1, round(0.045 * fps))
    k_grid = np.linspace(-1.0, 1.0, 2 * radius + 1)
    kernel = 0.5 * (1.0 + np.cos(math.pi * k_grid * 0.85))
    kernel /= kernel.sum()

    curves = np.zeros_like(raw)
    for v in range(1, n_cls):
        if np.any(raw[:, v] > 0.0):
            curves[:, v] = np.convolve(raw[:, v], kernel, mode="same")

    # Rescale non-PP peaks slightly so sustained visemes reach ~1.0 cleanly despite edge smoothing.
    for v in range(1, n_cls):
        if v != pp:
            curves[:, v] = np.clip(curves[:, v] * 1.08, 0.0, 1.0)

    # 2. Mandatory full bilabial closure on every PP segment (p, b, m).
    is_pp = path == pp
    if np.any(is_pp):
        edges = np.diff(np.pad(is_pp.astype(np.int8), (1, 1)))
        starts = np.flatnonzero(edges == 1)
        ends = np.flatnonzero(edges == -1)
        for s, e in zip(starts, ends, strict=True):
            mid = (int(s) + int(e)) // 2
            curves[s:e, pp] = np.maximum(curves[s:e, pp], 0.92)
            curves[mid, pp] = 1.0
            if mid > s:
                curves[mid - 1, pp] = 1.0
        # Suppress competing open-mouth shapes as lips press closed.
        gate = 1.0 - curves[:, pp]
        for v in range(1, n_cls):
            if v != pp:
                curves[:, v] *= gate

    # 3. Bidirectional Lipschitz jaw speed limiter: |jaw[t] - jaw[t-1]| <= max_jaw_speed / fps.
    # Leave a tiny margin (0.01 / fps) so 4-decimal JSON serialization never pushes a step past the limit.
    jaw_raw = curves @ VISEME_JAW
    max_step = max(1e-6, (max_jaw_speed - 0.01) / float(fps))
    jaw = jaw_raw.copy()
    for t in range(1, n_frames):
        if jaw[t] > jaw[t - 1] + max_step:
            jaw[t] = jaw[t - 1] + max_step
    for t in range(n_frames - 2, -1, -1):
        if jaw[t] > jaw[t + 1] + max_step:
            jaw[t] = jaw[t + 1] + max_step

    # Scale jaw-bearing visemes proportionally where jaw_raw exceeded the speed-limited jaw.
    jaw_mask = VISEME_JAW > 0.0
    ratio = np.where(jaw_raw > 1e-6, np.minimum(1.0, jaw / np.maximum(jaw_raw, 1e-9)), 1.0)
    curves[:, jaw_mask] *= ratio[:, None]

    # Silence curve is the residual closed neutral pose.
    active_sum = np.sum(curves[:, 1:], axis=1)
    curves[:, 0] = np.clip(1.0 - active_sum, 0.0, 1.0)
    return curves


def _segments_from_path(path: np.ndarray, fps: int) -> list[dict[str, Any]]:
    segments: list[dict[str, Any]] = []
    if path.size == 0:
        return segments
    start = 0
    for i in range(1, path.size + 1):
        if i == path.size or path[i] != path[start]:
            vis = VISEMES[int(path[start])]
            if vis != "sil":
                segments.append(
                    {
                        "viseme": vis,
                        "start": round(start / fps, 4),
                        "end": round(i / fps, 4),
                    }
                )
            start = i
    return segments


def analyze(
    wav_path: Path,
    *,
    text: str = "",
    fps: int = DEFAULT_FPS,
    max_jaw_speed: float = MAX_JAW_SPEED,
) -> dict[str, Any]:
    """Analyzes a WAV file (optionally with transcript ``text``) and returns the viseme payload."""
    if fps < 10 or fps > 240:
        raise AaaError("bad_argument", f"fps must be between 10 and 240, got {fps}.")
    if max_jaw_speed <= 0.0:
        raise AaaError("bad_argument", f"max_jaw_speed must be positive, got {max_jaw_speed}.")

    sample_rate, samples = read_wav(wav_path)
    feat = extract_features(samples, sample_rate, fps=fps)
    cost = acoustic_costs(feat)

    cleaned_text = text.strip()
    if cleaned_text:
        states, optional = text_to_visemes(cleaned_text)
        mandatory = sum(1 for opt in optional if not opt)
        if len(states) > 1 and mandatory <= cost.shape[0]:
            path = _align_dtw(cost, states, optional)
            mode = "aligned"
        else:
            path = _decode_viterbi(cost)
            mode = "audio"
    else:
        path = _decode_viterbi(cost)
        mode = "audio"

    curves = shape_curves(path, fps=fps, max_jaw_speed=max_jaw_speed)
    segments = _segments_from_path(path, fps=fps)
    n_frames = curves.shape[0]
    curve_map: dict[str, list[float]] = {}
    for idx, name in enumerate(VISEMES):
        if idx == 0:
            continue
        col = np.round(curves[:, idx], 4)
        curve_map[name] = [0.0 if v < 0.0005 else float(v) for v in col]

    return {
        "version": VERSION,
        "fps": fps,
        "duration": round(samples.size / sample_rate, 4),
        "sample_rate": sample_rate,
        "mode": mode,
        "max_jaw_speed": max_jaw_speed,
        "visemes": list(VISEMES),
        "frames": n_frames,
        "segments": segments,
        "curves": curve_map,
    }


def write_visemes(
    wav_path: Path,
    out_path: Path,
    *,
    text: str = "",
    fps: int = DEFAULT_FPS,
    max_jaw_speed: float = MAX_JAW_SPEED,
) -> dict[str, Any]:
    """Runs ``analyze`` and writes ``out_path`` (``.visemes.json``), returning a compact summary."""
    payload = analyze(wav_path, text=text, fps=fps, max_jaw_speed=max_jaw_speed)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(json.dumps(payload, separators=(",", ":")), encoding="utf-8")
    return {
        "ok": True,
        "file": str(out_path),
        "mode": payload["mode"],
        "duration": payload["duration"],
        "fps": payload["fps"],
        "frames": payload["frames"],
        "visemes": payload["visemes"],
        "segment_count": len(payload["segments"]),
    }
