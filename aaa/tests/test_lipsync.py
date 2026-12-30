"""Feature G25, step 1: audio-to-viseme lip sync (Python analyzer, CLI/MCP and Godot AaaLipSync runtime)."""

from __future__ import annotations

import json
import struct
import time
import zlib
import tracemalloc
from pathlib import Path

import numpy as np
import pytest

from aaa_platform import cli, lipsync
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

HEAD = "res://slices/portrait/head"
SR = 16_000


def _write_wav(
    path: Path, samples: np.ndarray, sample_rate: int = SR, *, fmt: str = "pcm16", channels: int = 1
) -> Path:
    """Writes a mono or stereo WAV file using stdlib struct + numpy only (no scipy)."""
    x = np.clip(samples, -1.0, 1.0)
    if channels == 2:
        x = np.stack([x, x], axis=1).reshape(-1)
    if fmt == "pcm16":
        audio_fmt, bits = 1, 16
        body = (x * 32767.0).astype("<i2").tobytes()
    elif fmt == "float32":
        audio_fmt, bits = 3, 32
        body = x.astype("<f4").tobytes()
    else:
        raise ValueError(fmt)
    byte_rate = sample_rate * channels * (bits // 8)
    block_align = channels * (bits // 8)
    fmt_chunk = struct.pack("<4sIHHIIHH", b"fmt ", 16, audio_fmt, channels, sample_rate, byte_rate, block_align, bits)
    data_chunk = struct.pack("<4sI", b"data", len(body)) + body
    riff = struct.pack("<4sI4s", b"RIFF", 4 + len(fmt_chunk) + len(data_chunk), b"WAVE")
    path.write_bytes(riff + fmt_chunk + data_chunk)
    return path


def _synth_vowel(
    duration: float,
    formants: tuple[float, float, float],
    *,
    f0: float = 125.0,
    amp: float = 0.75,
    sr: int = SR,
    bandwidths: tuple[float, float, float] = (75.0, 100.0, 130.0),
) -> np.ndarray:
    """Synthesizes a voiced vowel from known (F1, F2, F3) formants via time-domain damped resonators (FOF/Klatt)."""
    n = round(duration * sr)
    period = max(1, round(sr / f0))
    imp_len = min(round(0.035 * sr), n)
    t_imp = np.arange(imp_len, dtype=np.float64) / sr
    # Parallel formant impulse response (independent physical synthesis, not derived from LPC).
    gains = (1.0, 0.55, 0.25)
    pulse = np.zeros(imp_len, dtype=np.float64)
    for fk, bk, gk in zip(formants, bandwidths, gains, strict=True):
        pulse += gk * np.exp(-np.pi * bk * t_imp) * np.sin(2.0 * np.pi * fk * t_imp)
    pulse /= max(float(np.max(np.abs(pulse))), 1e-9)

    out = np.zeros(n, dtype=np.float64)
    for start in range(0, n, period):
        end = min(n, start + imp_len)
        out[start:end] += pulse[: end - start]
    fade = min(int(0.008 * sr), n // 4)
    if fade > 1:
        ramp = np.linspace(0.0, 1.0, fade)
        out[:fade] *= ramp
        out[-fade:] *= ramp[::-1]
    peak = max(float(np.max(np.abs(out))), 1e-9)
    return (out / peak) * amp


def _band_noise(duration: float, lo_hz: float, hi_hz: float, amp: float, seed: int, sr: int = SR) -> np.ndarray:
    """Band-limited white noise synthesized via exact FFT brick-wall filter."""
    n = max(1, round(duration * sr))
    rng = np.random.default_rng(seed)
    noise = rng.standard_normal(n)
    spec = np.fft.rfft(noise)
    freqs = np.fft.rfftfreq(n, 1.0 / sr)
    spec[(freqs < lo_hz) | (freqs > hi_hz)] = 0.0
    y = np.fft.irfft(spec, n=n)
    peak = max(float(np.max(np.abs(y))), 1e-9)
    return (y / peak) * amp


def _synth_stop(duration: float, burst_lo: float, burst_hi: float, seed: int, sr: int = SR) -> np.ndarray:
    """Plosive stop: silent occlusion followed by a short 22 ms release burst in [burst_lo, burst_hi] Hz."""
    n = round(duration * sr)
    burst_n = min(n, round(0.022 * sr))
    closure_n = max(0, n - burst_n)
    burst = _band_noise(burst_n / sr, burst_lo, burst_hi, amp=0.55, seed=seed, sr=sr)
    burst *= np.exp(-np.linspace(0.0, 2.5, burst.size))
    return np.concatenate([np.zeros(closure_n, dtype=np.float64), burst])


def _synth_murmur(duration: float, amp: float = 0.16, sr: int = SR) -> np.ndarray:
    """Voiced bilabial nasal murmur (/m/): low-frequency 260 Hz resonance, closed lips."""
    n = round(duration * sr)
    t = np.arange(n, dtype=np.float64) / sr
    sig = 0.7 * np.sin(2.0 * np.pi * 130.0 * t) + 0.3 * np.sin(2.0 * np.pi * 260.0 * t)
    return sig * amp


def _synth_sequence(
    spec: list[tuple[str, float]], *, sr: int = SR
) -> tuple[np.ndarray, list[tuple[str, float, float]]]:
    """Synthesizes a sequence of (viseme, duration_s) segments and returns (samples, [(viseme, start, end)])."""
    chunks: list[np.ndarray] = []
    truth: list[tuple[str, float, float]] = []
    cursor = 0.0
    for idx, (vis, dur) in enumerate(spec):
        if vis == "sil":
            seg = np.zeros(round(dur * sr), dtype=np.float64)
        elif vis == "AA":
            seg = _synth_vowel(dur, (730.0, 1090.0, 2440.0), sr=sr)
        elif vis == "EE":
            seg = _synth_vowel(dur, (270.0, 2290.0, 3010.0), sr=sr)
        elif vis == "OO":
            seg = _synth_vowel(dur, (300.0, 870.0, 2240.0), sr=sr)
        elif vis == "PP":
            seg = _synth_stop(dur, 500.0, 1300.0, seed=10 + idx, sr=sr)
        elif vis == "MM":
            seg = _synth_murmur(dur, sr=sr)
            vis = "PP"
        elif vis == "DD":
            seg = _synth_stop(dur, 2900.0, 4400.0, seed=40 + idx, sr=sr)
        elif vis == "KK":
            seg = _synth_stop(dur, 1850.0, 2450.0, seed=60 + idx, sr=sr)
        elif vis == "SS":
            seg = _band_noise(dur, 4600.0, 7200.0, amp=0.45, seed=80 + idx, sr=sr)
        elif vis == "CH":
            seg = _band_noise(dur, 2400.0, 3700.0, amp=0.45, seed=100 + idx, sr=sr)
        elif vis == "FF":
            seg = _band_noise(dur, 1600.0, 6200.0, amp=0.22, seed=120 + idx, sr=sr)
        else:
            raise ValueError(vis)
        actual_dur = seg.size / sr
        truth.append((vis, cursor, cursor + actual_dur))
        cursor += actual_dur
        chunks.append(seg)
    return np.concatenate(chunks), truth


def _dominant_viseme(payload: dict[str, object], t_sec: float) -> str:
    fps = int(payload["fps"])  # type: ignore[arg-type]
    frames = int(payload["frames"])  # type: ignore[arg-type]
    curves: dict[str, list[float]] = payload["curves"]  # type: ignore[assignment]
    f = max(0, min(frames - 1, round(t_sec * fps)))
    best_name, best_val = "sil", 0.25
    for name, vals in curves.items():
        if vals[f] > best_val:
            best_name, best_val = name, vals[f]
    return best_name


def _jaw_curve(payload: dict[str, object]) -> np.ndarray:
    frames = int(payload["frames"])  # type: ignore[arg-type]
    curves: dict[str, list[float]] = payload["curves"]  # type: ignore[assignment]
    jaw = np.zeros(frames, dtype=np.float64)
    for name, vals in curves.items():
        jaw += np.asarray(vals, dtype=np.float64) * lipsync.VISEME_JAW[lipsync.VISEME_INDEX[name]]
    return jaw


def test_audio_only_classifies_formant_vowels_bursts_and_silence_within_2_frames(tmp_path: Path) -> None:
    spec = [
        ("sil", 0.25),
        ("AA", 0.35),
        ("PP", 0.12),
        ("EE", 0.35),
        ("SS", 0.20),
        ("OO", 0.35),
        ("sil", 0.25),
    ]
    samples, truth = _synth_sequence(spec)
    wav = _write_wav(tmp_path / "synth.wav", samples)
    payload = lipsync.analyze(wav)

    assert payload["mode"] == "audio"
    assert payload["fps"] == 60
    assert len(payload["visemes"]) == 12

    # Every segment must have the right dominant viseme at its midpoint.
    for vis, start, end in truth:
        mid = 0.5 * (start + end)
        assert _dominant_viseme(payload, mid) == vis, (vis, start, end, _dominant_viseme(payload, mid))

    # Segment boundaries must agree within 2 frames at 60 fps (<= 33.4 ms).
    segs = payload["segments"]
    expected_non_sil = [(v, s, e) for v, s, e in truth if v != "sil"]
    assert [s["viseme"] for s in segs] == [v for v, _, _ in expected_non_sil], segs
    max_err_frames = 0.0
    for got, (vis, s, e) in zip(segs, expected_non_sil, strict=True):
        err_s = abs(got["start"] - s) * 60.0
        err_e = abs(got["end"] - e) * 60.0
        max_err_frames = max(max_err_frames, err_s, err_e)
        assert err_s <= 2.0 and err_e <= 2.0, (vis, got, (s, e), err_s, err_e)


def test_text_forced_alignment_dtw_matches_ground_truth_and_handles_g2p(tmp_path: Path) -> None:
    # "papa see boo": PP AA PP AA  [sil]  SS EE  [sil]  PP OO
    spec = [
        ("sil", 0.20),
        ("PP", 0.10),
        ("AA", 0.25),
        ("PP", 0.10),
        ("AA", 0.25),
        ("sil", 0.15),
        ("SS", 0.18),
        ("EE", 0.28),
        ("sil", 0.15),
        ("PP", 0.10),
        ("OO", 0.30),
        ("sil", 0.20),
    ]
    samples, truth = _synth_sequence(spec)
    wav = _write_wav(tmp_path / "papa_see_boo.wav", samples)
    payload = lipsync.analyze(wav, text="papa see boo")

    assert payload["mode"] == "aligned"
    expected_non_sil = [(v, s, e) for v, s, e in truth if v != "sil"]
    segs = payload["segments"]
    assert [s["viseme"] for s in segs] == [v for v, _, _ in expected_non_sil], segs
    for got, (vis, s, e) in zip(segs, expected_non_sil, strict=True):
        assert abs(got["start"] - s) * 60.0 <= 2.0, (vis, got, (s, e))
        assert abs(got["end"] - e) * 60.0 <= 2.0, (vis, got, (s, e))

    # G2P rules cover digraphs, silent final e and soft c/g.
    states, _ = lipsync.text_to_visemes("phone church city")
    names = [lipsync.VISEMES[i] for i in states if i != 0]
    assert names[:3] == ["FF", "OO", "DD"]  # phone -> FF OO DD (silent final e)
    assert "CH" in names and "SS" in names


def test_dtw_short_clip_with_long_transcript_does_not_collapse_to_silence(tmp_path: Path) -> None:
    """When mandatory transcript visemes exceed clip frame count, analyzer falls back instead of outputting all sil."""
    samples, _ = _synth_sequence([("AA", 0.12)])  # 7 frames @ 60 fps
    wav = _write_wav(tmp_path / "short_aa.wav", samples)
    payload = lipsync.analyze(wav, text="hello world how are you doing today")
    assert payload["mode"] == "audio"
    assert max(payload["curves"]["AA"]) > 0.50, payload["curves"]["AA"]

    # Direct _align_dtw guard also backtracks from the best reachable finite state instead of trailing sil.
    feat = lipsync.extract_features(samples, SR)
    cost = lipsync.acoustic_costs(feat)
    states, optional = lipsync.text_to_visemes("hello world how are you doing today")
    path = lipsync._align_dtw(cost, states, optional)
    assert np.any(path != 0), path


def test_sparse_60s_clip_is_not_gated_as_silence(tmp_path: Path) -> None:
    """A 60 s clip with > 98% silence and one short line at 58.4 s must still align PP and open AA cleanly."""
    samples, truth = _synth_sequence([("sil", 58.4), ("PP", 0.15), ("AA", 0.50), ("sil", 0.95)])
    wav = _write_wav(tmp_path / "sparse60.wav", samples)
    for text, expected_mode in (("pa", "aligned"), ("", "audio")):
        payload = lipsync.analyze(wav, text=text)
        assert payload["mode"] == expected_mode
        segs = payload["segments"]
        assert [s["viseme"] for s in segs] == ["PP", "AA"], (text, segs)
        for got, (vis, s, e) in zip(segs, truth[1:3], strict=True):
            assert abs(got["start"] - s) * 60.0 <= 2.0, (text, vis, got, (s, e))
            assert abs(got["end"] - e) * 60.0 <= 2.0, (text, vis, got, (s, e))
        jaw = _jaw_curve(payload)
        assert float(np.max(jaw)) > 0.65, (text, float(np.max(jaw)))


def test_coarticulation_bilabial_closure_and_jaw_speed_limit(tmp_path: Path) -> None:
    # Rapid alternating bilabials and open vowels ("papa mama") stress both lip closure and jaw speed.
    spec = [
        ("sil", 0.15),
        ("PP", 0.08),
        ("AA", 0.22),
        ("PP", 0.08),
        ("AA", 0.22),
        ("MM", 0.10),
        ("AA", 0.22),
        ("EE", 0.25),
        ("OO", 0.25),
        ("sil", 0.15),
    ]
    samples, truth = _synth_sequence(spec)
    wav = _write_wav(tmp_path / "rapid.wav", samples)
    payload = lipsync.analyze(wav, text="papa ma ee oo")
    fps = int(payload["fps"])
    curves: dict[str, list[float]] = payload["curves"]

    # 1. Coarticulation: adjacent vowels EE -> OO must overlap (both non-zero at the transition).
    ee_end = next(e for v, _, e in truth if v == "EE")
    trans_frame = round(ee_end * fps)
    window = range(max(0, trans_frame - 2), min(int(payload["frames"]), trans_frame + 3))
    assert any(curves["EE"][f] > 0.1 and curves["OO"][f] > 0.1 for f in window), "adjacent visemes must overlap"

    # 2. Bilabials (p, b, m): every PP segment must close lips completely (PP == 1.0, open vowels == 0.0).
    pp_segs = [s for s in payload["segments"] if s["viseme"] == "PP"]
    assert len(pp_segs) == 3, pp_segs
    for seg in pp_segs:
        f0 = round(seg["start"] * fps)
        f1 = max(f0 + 1, round(seg["end"] * fps))
        peak_f = f0 + int(np.argmax(curves["PP"][f0:f1]))
        assert curves["PP"][peak_f] >= 0.99, (seg, curves["PP"][peak_f])
        assert curves["AA"][peak_f] == 0.0 and curves["EE"][peak_f] == 0.0 and curves["OO"][peak_f] == 0.0

    # 3. Jaw speed limit: |djaw/dt| <= MAX_JAW_SPEED everywhere, while AA still opens cleanly.
    jaw = _jaw_curve(payload)
    max_speed = float(np.max(np.abs(np.diff(jaw)) * fps))
    assert max_speed <= lipsync.MAX_JAW_SPEED + 1e-3, max_speed
    assert float(np.max(jaw)) > 0.60, "jaw limiter must still let sustained AA open"


def test_cli_determinism_stereo_float_wav_and_bad_inputs(settings: Settings, tmp_path: Path) -> None:
    samples, _ = _synth_sequence([("sil", 0.2), ("PP", 0.1), ("AA", 0.3), ("sil", 0.2)], sr=48_000)
    wav = _write_wav(tmp_path / "stereo48.wav", samples, sample_rate=48_000, fmt="float32", channels=2)
    out_a = tmp_path / "a.visemes.json"
    out_b = tmp_path / "b.visemes.json"

    assert cli.main(["lipsync", str(wav), "--text", "pa", "-o", str(out_a)]) == 0
    assert cli.main(["lipsync", str(wav), "--text", "pa", "-o", str(out_b)]) == 0
    assert out_a.read_bytes() == out_b.read_bytes(), "same input must give byte-identical curves"
    parsed = json.loads(out_a.read_text(encoding="utf-8"))
    assert parsed["sample_rate"] == 48_000 and parsed["mode"] == "aligned"
    assert [s["viseme"] for s in parsed["segments"]] == ["PP", "AA"]

    bad = tmp_path / "corrupt.wav"
    bad.write_bytes(b"NOT_A_WAV_FILE")
    # Crafted WAV with absurd 100 MHz sample rate must be rejected before allocating analysis buffers.
    huge_sr = tmp_path / "huge_sr.wav"
    _write_wav(huge_sr, np.zeros(64, dtype=np.float64), sample_rate=100_000_000)
    platform = Platform(settings)
    for path, code in (
        (tmp_path / "missing.wav", "not_found"),
        (bad, "bad_audio"),
        (huge_sr, "bad_audio"),
    ):
        with pytest.raises(AaaError) as err:
            platform.lipsync(str(path), str(tmp_path / "x.json"))
        assert err.value.code == code
    with pytest.raises(AaaError):
        platform.lipsync("/etc/hostname", str(tmp_path / "x.json"))
    with pytest.raises(AaaError) as err:
        lipsync.analyze(wav, fps=5)
    assert err.value.code == "bad_argument"


def test_python_analyzer_60s_performance_and_memory_budget(tmp_path: Path) -> None:
    """Realistic 60 s clip (16 kHz, 3,600 frames): best of 3 passes for wall time and peak memory."""
    phrase = [("sil", 0.2), ("PP", 0.1), ("AA", 0.3), ("SS", 0.2), ("EE", 0.3), ("PP", 0.1), ("OO", 0.3)]
    samples, _ = _synth_sequence(phrase * 40)  # 60.0 s
    wav = _write_wav(tmp_path / "speech60.wav", samples)
    transcript = " ".join(["pa see boo"] * 40)

    audio_ms, audio_peak_b = float("inf"), 0
    aligned_ms, aligned_peak_b = float("inf"), 0
    res_audio: dict[str, object] = {}
    res_aligned: dict[str, object] = {}
    for _ in range(3):
        tracemalloc.start()
        t0 = time.perf_counter()
        res_audio = lipsync.analyze(wav)
        dt_a = (time.perf_counter() - t0) * 1000.0
        _, peak_a = tracemalloc.get_traced_memory()
        tracemalloc.stop()
        if dt_a < audio_ms:
            audio_ms, audio_peak_b = dt_a, peak_a

        tracemalloc.start()
        t1 = time.perf_counter()
        res_aligned = lipsync.analyze(wav, text=transcript)
        dt_b = (time.perf_counter() - t1) * 1000.0
        _, peak_b = tracemalloc.get_traced_memory()
        tracemalloc.stop()
        if dt_b < aligned_ms:
            aligned_ms, aligned_peak_b = dt_b, peak_b

    audio_mb = audio_peak_b / (1024 * 1024)
    aligned_mb = aligned_peak_b / (1024 * 1024)
    print(
        f"lipsync 60s (3600 frames, best of 3): audio={audio_ms:.1f}ms ({audio_mb:.1f}MB peak) | "
        f"aligned={aligned_ms:.1f}ms ({aligned_mb:.1f}MB peak)"
    )
    assert res_audio["frames"] == 3600 and res_aligned["frames"] == 3600
    assert audio_ms < 2500.0 and aligned_ms < 2500.0
    assert audio_mb < 80.0 and aligned_mb < 80.0


@pytest.mark.godot
def _rig_mouth_landmarks(folder: Path, weights: dict[str, float]) -> tuple[np.ndarray, np.ndarray]:
    """Resolve the packed shader rig lip landmarks before and after the reported pose."""
    meta = json.loads((folder / "head.json").read_text(encoding="utf-8"))
    data = (folder / "head.rig").read_bytes()
    magic, corners, vertices, count, length = struct.unpack("<4s4I", data[:20])
    body = zlib.decompress(data[20:])
    assert magic == b"ARG1" and len(body) == length
    cp = (corners + 4095) // 4096 * 4096
    vp = (vertices + 4095) // 4096 * 4096
    rest = np.frombuffer(body, dtype="<f4", count=vp * 4, offset=cp * 16).reshape(vp, 4)[:vertices, :3]
    moves = np.frombuffer(body, dtype="<f2", offset=(cp + vp) * 16).reshape(count, 2, vp, 4)
    marks = np.asarray(meta["landmarks"][48:68])
    nearest = np.argmin(((rest[None, :, :] - marks[:, None, :]) ** 2).sum(axis=2), axis=1)
    assert np.max(np.linalg.norm(rest[nearest] - marks, axis=1)) < 0.0001
    before = rest[nearest].astype(np.float64)
    after = before.copy()
    for name, weight in weights.items():
        if name in meta["expressions"]:
            after += weight * moves[meta["expressions"].index(name), 0, nearest, :3].astype(np.float64)
    return before, after


def test_godot_lipsync_runtime_drift_fallback_and_budget(settings: Settings, tmp_path: Path) -> None:
    # Verify no autoload was added for lip sync (free when unused).
    proj = (settings.project / "project.godot").read_text(encoding="utf-8")
    assert "lipsync" not in proj.lower()

    short_samples, _ = _synth_sequence(
        [("sil", 0.2), ("AA", 0.35), ("PP", 0.12), ("EE", 0.30), ("SS", 0.18), ("OO", 0.35), ("sil", 0.2)]
    )
    short_wav = _write_wav(tmp_path / "short.wav", short_samples)
    short_json = tmp_path / "short.visemes.json"
    lipsync.write_visemes(short_wav, short_json)

    # 60-second clip with a clear PP + AA marker at 58.5 s and 59.0 s to verify zero drift over 60 s.
    long_samples, _ = _synth_sequence([("sil", 58.4), ("PP", 0.15), ("AA", 0.50), ("sil", 0.95)])
    long_wav = _write_wav(tmp_path / "long60.wav", long_samples)
    long_json = tmp_path / "long60.visemes.json"
    lipsync.write_visemes(long_wav, long_json, text="pa")

    result = Platform(settings).build(
        "res://addons/aaa_character/lipsync_check.gd",
        [HEAD, str(short_json), str(long_json)],
    )
    joined = "\n".join(result["lines"])
    assert "SCRIPT ERROR" not in joined, joined
    report = json.loads(next(line for line in result["lines"] if line.startswith("BUILD LIPSYNC "))[14:])

    # 1. Idle: zero per-frame work when silent.
    assert report["idle"] == {"processing": False, "active": False, "has_speech": False}

    # 2. Baked playback on AaaHead: ARKit mapping, expression blending, bilabial closure, jaw speed limit.
    baked = report["baked"]
    assert baked["loaded"] is True and baked["is_fallback"] is False
    assert baked["max_jaw_speed"] <= lipsync.MAX_JAW_SPEED + 0.15, baked
    assert baked["user_smile_preserved"] == pytest.approx(0.6, abs=1e-3)
    aa_peak = baked["peaks"]["AA"]
    pp_peak = baked["peaks"]["PP"]
    oo_peak = baked["peaks"]["OO"]
    assert aa_peak.get("jawOpen", 0.0) > 0.55 and aa_peak.get("mouthSmile_L", 0.0) >= 0.6
    assert aa_peak.get("browInnerUp_L", 0.0) == pytest.approx(0.4, abs=1e-3)
    # Closure intent stays 1, but the packed head corrective cannot lift the lip on its own.
    assert baked["pp_intent"] >= 0.95 and pp_peak.get("jawOpen", 0.0) <= 0.05
    assert baked["max_unpaired_close"] <= 0.002
    assert baked["preserved_jaw"] == pytest.approx(0.6, abs=1e-3)
    for pose in (baked["pp_neutral"], baked["pp_over_open_jaw"]):
        assert pose.get("jawOpen", 0.0) <= 0.05
        assert pose.get("mouthClose", 0.0) <= pose.get("jawOpen", 0.0) + 0.002
        before, after = _rig_mouth_landmarks(settings.project / "slices/portrait/head", pose)
        # Inner-lip edges meet without implausible overlap; the rest scan has sub-mm mismatch.
        for upper, lower in ((13, 19), (14, 18), (15, 17)):
            gap = after[upper, 1] - after[lower, 1]
            assert abs(gap) < 0.002, (gap, pose)
        assert np.max(np.abs(after[7:11, 1] - before[7:11, 1])) < 0.002, pose
    assert oo_peak.get("mouthPucker", 0.0) > 0.50

    # 3. Pause & resume on AudioStreamPlayer3D (mouth holds still while paused, resumes in time),
    # monotonic clock clamp (never runs backwards on mix/latency jitter, allows backward seek), then clean stop.
    pc = report["pause_and_cut"]
    assert pc["play_ok"] is True and pc["pre_pause_jaw"] > 0.50, pc
    assert pc["paused_stream_paused"] is True, pc
    assert pc["paused_active"] is True and pc["paused_processing"] is True and pc["paused_has_speech"] is True, pc
    assert pc["paused_time"] == pytest.approx(pc["pre_pause_time"], abs=1e-3), pc
    assert pc["paused_min_time"] == pytest.approx(pc["pre_pause_time"], abs=1e-3), pc
    assert pc["paused_max_time"] == pytest.approx(pc["pre_pause_time"], abs=1e-3), pc
    assert pc["paused_jaw"] == pytest.approx(pc["pre_pause_jaw"], abs=1e-3), pc
    assert pc["resumed_active"] is True and pc["resumed_processing"] is True, pc
    assert pc["resume_reversals"] == 0, pc
    assert pc["resumed_time"] > pc["paused_time"] + 0.04, pc
    assert abs(pc["resumed_time"] - pc["resumed_clock_pos"]) < 0.05, pc
    assert pc["mono_t1"] == pytest.approx(0.399, abs=1e-3), pc
    assert pc["mono_t2_mix_reset"] == pytest.approx(0.399, abs=1e-3), pc
    assert pc["mono_t3_latency_bump"] == pytest.approx(0.399, abs=1e-3), pc
    assert pc["mono_t4_seek_back"] == pytest.approx(0.090, abs=1e-3), pc
    assert pc["after_cut_processing"] is False and pc["after_cut_active"] is False
    assert pc["after_cut_has_speech"] is False
    assert pc["after_cut_strengths"].get("jawOpen", 0.0) == 0.0
    assert pc["after_cut_strengths"].get("mouthSmile_L", 0.0) == pytest.approx(0.6, abs=1e-3)
    assert pc["after_cut_strengths"].get("browInnerUp_L", 0.0) == pytest.approx(0.4, abs=1e-3)

    # 4. Tree re-entry reconnects `finished` signal.
    assert report["reentry"] == {"reconnected": True, "stopped_on_finished": True}

    # 5. Freed `target` and `audio_player` produce no runtime errors and stop cleanly.
    assert report["freed_safety"] == {"active_after_free": False}

    # 6. 60-second clock sync via `_process(biased_delta)`: drift strictly < 1 frame (16.67 ms), late mix clamped
    # to the current mix buffer without stalling recovery, and late markers hit.
    drift = report["drift_60s"]
    assert drift["loaded"] is True
    assert drift["monotonic_reversals"] == 0, drift
    assert drift["max_clock_err_ms"] < 16.67, drift
    assert drift["late_mix_clamped_t"] == pytest.approx(30.005, abs=1e-3), drift
    assert drift["late_mix_recovered_t"] == pytest.approx(30.010, abs=1e-3), drift
    assert drift["late_pp_close"] >= 0.95 and drift["late_aa_jaw"] > 0.55, drift

    # 7. Live spectrum fallback via `_process()` + AudioEffectSpectrumAnalyzer on Master bus, plus band checks.
    live = report["live_fallback"]
    assert live["ok"] is True and live["is_fallback"] is True
    assert live["load_during_live"] is True and live["still_fallback_after_load"] is True
    assert live["bus_silent_jaw"] < 0.02 and live["bus_tone_jaw"] > 0.20, live
    assert live["bus_max_jaw_speed"] <= lipsync.MAX_JAW_SPEED + 0.25, live
    assert live["max_jaw_speed"] <= lipsync.MAX_JAW_SPEED + 0.15, live
    assert live["sibilant_stretch"] > 0.15 and live["after_stop_processing"] is False

    # 8. Generic MeshInstance3D target with custom mapping table preserves unmapped blend shapes (`eyeBlink_L`).
    generic = report["generic_mesh"]
    assert generic["aa_jaw_open"] > 0.65 and generic["pp_mouth_close"] >= 0.95
    assert generic["eye_blink_during"] == pytest.approx(0.85, abs=1e-3)
    assert generic["eye_blink_after_stop"] == pytest.approx(0.85, abs=1e-3)
    assert generic["after_stop_jaw"] == 0.0 and generic["after_stop_close"] == 0.0

    # 9. Efficiency budget: 12 simultaneous 60 s speakers + 48 silent drivers.
    perf = report["perf"]
    print(
        f"AaaLipSync 12 active (60s clips) + 48 silent: "
        f"mean={perf['frame_ms_mean']:.3f}ms p95={perf['frame_ms_p95']:.3f}ms max={perf['frame_ms_max']:.3f}ms | "
        f"mem={perf['load_mem_mb']:.2f}MB steady_delta={perf['steady_mem_delta_bytes']}B "
        f"peak_delta={perf['steady_peak_delta_bytes']}B obj_delta={perf['object_count_delta']}"
    )
    assert perf["silent_processing"] == 0
    assert perf["steady_mem_delta_bytes"] == 0, f"steady-state memory growth detected: {perf}"
    assert perf["object_count_delta"] == 0, f"per-frame object leak detected: {perf}"
    assert perf["frame_ms_p95"] <= 1.5, perf
    assert perf["load_mem_mb"] <= 6.0, perf


@pytest.mark.godot
@pytest.mark.parametrize(("mode", "expected"), [("bad_frames", "malformed"), ("bad_curve", "non-numeric")])
def test_godot_lipsync_rejects_malformed_viseme_data(settings: Settings, mode: str, expected: str) -> None:
    with pytest.raises(AaaError) as refused:
        Platform(settings).build("res://addons/aaa_character/lipsync_check.gd", [mode])
    assert expected in json.dumps(refused.value.to_dict()).lower()
