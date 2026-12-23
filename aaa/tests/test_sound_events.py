"""Sound events, priority voice pool, ducking and timeline debug view (G17, addons/aaa_audio/)."""

from __future__ import annotations

import json
import math
from dataclasses import replace
from pathlib import Path
from typing import Any

import numpy as np
import pytest
from PIL import Image
from scipy.io import wavfile

from aaa_platform.config import Settings
from aaa_platform.service import Platform

ROOT = Path(__file__).resolve().parents[1]
BUDGET_MS_2020_DESKTOP = 0.3
TEST_LIMIT_MS = BUDGET_MS_2020_DESKTOP * 2.0  # shared rule: 2x the 2020 desktop limit for slower CI hosts


def _expected_physical_handles(
    requests: list[dict[str, Any]],
    *,
    max_voices: int,
    per_event_cap: int,
) -> set[int]:
    """Independent matroid oracle: highest (priority, seq) feasible set under global and per-event limits."""
    ranked = sorted(requests, key=lambda r: (int(r["priority"]), int(r["seq"])), reverse=True)
    chosen: set[int] = set()
    per_event: dict[str, int] = {}
    for req in ranked:
        if len(chosen) >= max_voices:
            break
        ev = str(req["event"])
        if per_event.get(ev, 0) >= per_event_cap:
            continue
        chosen.add(int(req["handle"]))
        per_event[ev] = per_event.get(ev, 0) + 1
    return chosen


def _analytical_duck_db(
    t: float,
    *,
    duck_db: float,
    attack_sec: float,
    release_at: float,
    hold_sec: float,
    release_sec: float,
) -> float:
    """Independent piecewise-linear-in-dB ducking envelope for a trigger active on [0, release_at]."""
    if t <= 0.0:
        return 0.0
    if t <= release_at:
        return duck_db if attack_sec <= 0.0 else max(duck_db, duck_db * min(t / attack_sec, 1.0))
    level_at_rel = duck_db if attack_sec <= 0.0 else max(duck_db, duck_db * min(release_at / attack_sec, 1.0))
    after_hold = t - release_at - hold_sec
    if after_hold <= 0.0:
        return level_at_rel
    if release_sec <= 0.0:
        return 0.0
    rate = abs(duck_db) / release_sec
    return min(0.0, level_at_rel + rate * after_hold)


def _synth_wav_np(
    duration_sec: float,
    freq_hz: float,
    amplitude: float,
    *,
    sample_rate: int = 48_000,
    fade_in_sec: float = 0.005,
    fade_out_sec: float = 0.005,
    harmonic_mix: float = 0.0,
) -> np.ndarray:
    """Exact numpy equivalent of `_make_wav` in sound_events_check.gd for independent loudness calibration."""
    n_frames = max(round(duration_sec * sample_rate), 2)
    i = np.arange(n_frames, dtype=np.float64)
    env = np.ones(n_frames, dtype=np.float64)
    fi = round(fade_in_sec * sample_rate)
    fo = round(fade_out_sec * sample_rate)
    if fi > 0:
        env[:fi] = i[:fi] / float(fi)
    if fo > 0:
        tail = (n_frames - 1 - i[n_frames - fo :]) / float(fo)
        env[n_frames - fo :] = np.minimum(env[n_frames - fo :], tail)
    w1 = 2.0 * math.pi * freq_hz / sample_rate
    sig = np.sin(w1 * i)
    if harmonic_mix > 0.0:
        sig = sig + harmonic_mix * (0.45 * np.sin(1.5 * w1 * i) + 0.30 * np.sin(2.0 * w1 * i))
    norm = 1.0 / (1.0 + harmonic_mix * 0.75)
    return sig * (amplitude * norm) * env


# --- pure-Python independent oracle & calibration checks (no Godot) -------------------------------------------------


def test_matroid_voice_limit_oracle() -> None:
    reqs = [
        {"handle": 1, "event": "a", "priority": 90, "seq": 1},
        {"handle": 2, "event": "a", "priority": 85, "seq": 2},
        {"handle": 3, "event": "a", "priority": 80, "seq": 3},
        {"handle": 4, "event": "b", "priority": 70, "seq": 4},
        {"handle": 5, "event": "b", "priority": 70, "seq": 5},
    ]
    assert _expected_physical_handles(reqs, max_voices=3, per_event_cap=2) == {1, 2, 5}


def test_analytical_ducking_envelope() -> None:
    kw = {"duck_db": -12.0, "attack_sec": 0.10, "release_at": 0.20, "hold_sec": 0.20, "release_sec": 0.40}
    assert _analytical_duck_db(0.05, **kw) == pytest.approx(-6.0, abs=1e-6)
    assert _analytical_duck_db(0.15, **kw) == pytest.approx(-12.0, abs=1e-6)
    assert _analytical_duck_db(0.30, **kw) == pytest.approx(-12.0, abs=1e-6)
    assert _analytical_duck_db(0.60, **kw) == pytest.approx(-6.0, abs=1e-6)
    assert _analytical_duck_db(0.90, **kw) == pytest.approx(0.0, abs=1e-6)


def test_reference_mix_loudness_calibration(settings: Settings, tmp_path: Path) -> None:
    """Independently verifies that the 6 s mix levels in sound_events_check.gd meet -23 +/- 1 LUFS."""
    sr = 48_000
    total = int(6.0 * sr)
    mix = np.zeros(total, dtype=np.float64)
    master = 10.0 ** (-9.0 / 20.0)

    # Ambient pad: 0.30 s intro + 5.15 s loop + 0.40 s outro at -3 dB, ducked -12 dB by the 1.10 s alert at t=1.85 s.
    pad_gain = 10.0 ** (-3.0 / 20.0) * master
    intro = _synth_wav_np(0.30, 220.0, 0.42, fade_in_sec=0.25, fade_out_sec=0.0, harmonic_mix=0.5)
    body = _synth_wav_np(1.00, 220.0, 0.42, fade_in_sec=0.0, fade_out_sec=0.0, harmonic_mix=0.5)
    outro = _synth_wav_np(0.40, 220.0, 0.42, fade_in_sec=0.0, fade_out_sec=0.35, harmonic_mix=0.5)
    pad = np.zeros(total, dtype=np.float64)
    pad[: len(intro)] = intro
    loop_end = int(5.45 * sr)
    pos = len(intro)
    while pos < loop_end:
        chunk = min(len(body), loop_end - pos)
        pad[pos : pos + chunk] = body[:chunk]
        pos += chunk
    pad[loop_end : min(total, loop_end + len(outro))] = outro[: min(len(outro), total - loop_end)]

    t_axis = np.arange(total, dtype=np.float64) / sr
    duck_curve = np.array(
        [
            10.0
            ** (
                _analytical_duck_db(
                    float(t) - 1.85,
                    duck_db=-12.0,
                    attack_sec=0.08,
                    release_at=1.10,
                    hold_sec=0.15,
                    release_sec=0.45,
                )
                / 20.0
            )
            for t in t_axis[::480]
        ]
    )
    duck_full = np.repeat(duck_curve, 480)[:total]
    mix += pad * pad_gain * duck_full

    # Alert cue at t=1.85 s (-6 dB) and chimes (-8 dB).
    alert = _synth_wav_np(1.10, 660.0, 0.34, fade_in_sec=0.03, fade_out_sec=0.15, harmonic_mix=0.25)
    a0 = int(1.85 * sr)
    mix[a0 : a0 + len(alert)] += alert * (10.0 ** (-6.0 / 20.0) * master)
    chime = _synth_wav_np(0.45, 588.25, 0.32, fade_in_sec=0.01, fade_out_sec=0.38, harmonic_mix=0.3)
    for t_c in (0.5, 1.1, 1.9, 2.0, 2.1, 3.6, 4.3, 4.9):
        c0 = int(t_c * sr)
        n = min(len(chime), total - c0)
        mix[c0 : c0 + n] += chime[:n] * (10.0 ** (-8.0 / 20.0) * master)

    stereo = np.stack([mix, mix], axis=1)
    wav_path = tmp_path / "cal_mix.wav"
    wavfile.write(wav_path, sr, np.clip(np.round(stereo * 32767.0), -32768, 32767).astype(np.int16))
    report = Platform(settings).loudness(str(wav_path), target=-23.0, tolerance=1.0, peak_ceiling=-1.0)
    assert report["ok"], report
    assert -24.0 <= report["integrated_lufs"] <= -22.0, report


# --- headless Godot verification (`sound_events_check.gd`) ----------------------------------------------------------


@pytest.fixture(scope="module")
def sound_events_report(tmp_path_factory: pytest.TempPathFactory) -> tuple[Path, dict[str, Any]]:
    work_dir = tmp_path_factory.mktemp("aaa_sound_events")
    settings = replace(Settings.load(), root=ROOT, project=ROOT / "game", artifacts=work_dir / "artifacts")
    lines = Platform(settings).build("res://addons/aaa_audio/sound_events_check.gd", [str(work_dir)])["lines"]
    marker = "BUILD SOUNDEVENTS "
    line = next(entry for entry in lines if entry.startswith(marker))
    return work_dir, dict(json.loads(line[len(marker) :]))


@pytest.mark.godot
def test_200_requests_hold_limits_and_keep_most_important(sound_events_report: tuple[Path, dict[str, Any]]) -> None:
    _, rep = sound_events_report
    lim = rep["limits_200"]
    assert lim["physical_count"] == 16 and lim["active_count"] == 200 and lim["virtual_count"] == 184, lim
    assert lim["players_created_during_play"] == 0, lim
    for ev_name, count in lim["per_event_counts"].items():
        assert count <= lim["per_event_cap"], (ev_name, count)
    expected = _expected_physical_handles(
        lim["requests"], max_voices=lim["max_voices"], per_event_cap=lim["per_event_cap"]
    )
    assert set(lim["physical_handles"]) == expected


@pytest.mark.godot
def test_virtual_voice_rejoins_within_20ms_at_30_and_144_fps(sound_events_report: tuple[Path, dict[str, Any]]) -> None:
    _, rep = sound_events_report
    for key in ("fps_30", "fps_144"):
        vr = rep["virtual_rejoin"][key]
        assert vr["phase_at_start"] == 1, (key, vr)  # PHASE_INTRO
        assert vr["phase_before_evict"] == 2, (key, vr)  # PHASE_BODY
        assert vr["virtual_after_block"] and vr["physical_after_rejoin"], (key, vr)
        expected = math.fmod(vr["t_elapsed"] * 1.25 - 0.20, 1.00)
        if expected < 0.0:
            expected += 1.0
        assert abs(vr["playhead"] - expected) * 1000.0 < 20.0, (key, vr, expected)
        assert abs(vr["last_seek"] - expected) * 1000.0 < 20.0, (key, vr, expected)
        assert vr["error_ms"] < 20.0 and vr["seek_error_ms"] < 20.0, (key, vr)
        assert vr["phase_in_outro"] == 3 and vr["finished_after_outro"], (key, vr)

    extra = rep["virtual_extra"]
    assert extra["was_virtual"] and extra["expired_while_virtual"], extra
    assert extra["far_is_virtual"] and extra["near_is_physical"] and extra["rejoin_3d_err_ms"] < 20.0, extra


@pytest.mark.godot
def test_layers_no_repeats_and_seed_determinism(sound_events_report: tuple[Path, dict[str, Any]]) -> None:
    _, rep = sound_events_report
    det = rep["determinism_layers"]
    assert det["same_seed_exact"] and det["diff_seed_differs"], det
    run_a = det["run_a"]
    assert len(run_a) == 30
    takes_0 = [item["t0"] for item in run_a]
    takes_1 = [item["t1"] for item in run_a]
    # Layer 0 has no_repeat_window = 2: no take repeats within the previous 2 plays.
    for i in range(len(takes_0)):
        recent = takes_0[max(0, i - 2) : i]
        assert takes_0[i] not in recent, (i, takes_0)
    # Layer 1 has no_repeat_window = 1: never the same take twice in a row.
    for i in range(1, len(takes_1)):
        assert takes_1[i] != takes_1[i - 1], (i, takes_1)
    assert len({item["p0"] for item in run_a}) > 1 and len({item["v0"] for item in run_a}) > 1
    assert det["l0_at_002"] == 2 and det["l1_at_002"] == 0 and det["l1_at_008"] == 2


@pytest.mark.godot
def test_ducking_curve_recovery_and_bus_cleanup(sound_events_report: tuple[Path, dict[str, Any]]) -> None:
    _, rep = sound_events_report
    kw = {"duck_db": -12.0, "attack_sec": 0.10, "release_at": 0.20, "hold_sec": 0.20, "release_sec": 0.40}
    for key in ("fps_30", "fps_144"):
        d = rep["ducking"][key]
        assert not d["active_at_end"] and d["vol_preserved"], (key, d)
        if d["base_fx_count"] >= 0:
            assert d["fx_during"] == d["base_fx_count"] + 1 and d["fx_after"] == d["base_fx_count"], (key, d)
        for sample_key, sample in d["samples"].items():
            expected_db = _analytical_duck_db(float(sample["t"]), **kw)
            # At 30 fps the release trigger aligns to a frame edge (+/- 1 frame = 33 ms).
            tol_db = 1.5 if key == "fps_30" else 0.4
            assert abs(float(sample["db"]) - expected_db) <= tol_db, (key, sample_key, sample, expected_db)
        assert abs(float(d["samples"]["0.90"]["db"])) < 0.01, (key, d["samples"]["0.90"])


@pytest.mark.godot
def test_recorded_mix_loudness_and_voice_timeline_picture(sound_events_report: tuple[Path, dict[str, Any]]) -> None:
    work_dir, rep = sound_events_report
    mix = rep["mix_and_timeline"]
    assert mix["wav_ok"] and mix["png_ok"], mix
    assert mix["hum_went_virtual"] and mix["hum_rejoined"], mix
    assert mix["min_duck_db"] <= -11.5, mix
    assert mix["frames_captured"] == pytest.approx(6 * 48_000, abs=2_000)

    wav_path = Path(mix["wav_path"])
    assert wav_path.is_file()
    settings = replace(Settings.load(), root=ROOT, project=ROOT / "game", artifacts=work_dir)
    loud = Platform(settings).loudness(str(wav_path), target=-23.0, tolerance=1.0, peak_ceiling=-1.0)
    assert loud["ok"], loud
    assert -24.0 <= loud["integrated_lufs"] <= -22.0 and loud["peak_dbfs"] <= -1.0, loud

    png_path = Path(mix["png_path"])
    assert png_path.is_file()
    with Image.open(png_path) as img:
        assert img.size == (960, 360)
        pixels = np.asarray(img.convert("RGB"))
    # Verify non-blank debug view containing distinct green (physical), violet (virtual) and orange (ducking) pixels.
    green_px = int(np.sum((pixels[:, :, 1] > 180) & (pixels[:, :, 0] < 90)))
    violet_px = int(np.sum((pixels[:, :, 0] > 140) & (pixels[:, :, 2] > 190) & (pixels[:, :, 1] < 110)))
    orange_px = int(np.sum((pixels[:, :, 0] > 220) & (pixels[:, :, 1] > 120) & (pixels[:, :, 2] < 70)))
    assert green_px > 500 and violet_px > 50 and orange_px > 50, (green_px, violet_px, orange_px)


@pytest.mark.godot
def test_500_voices_64_playing_budget_and_no_runtime_players(sound_events_report: tuple[Path, dict[str, Any]]) -> None:
    _, rep = sound_events_report
    perf = rep["perf_500"]
    assert rep["cpu_ms"] == perf["p95_ms"] and rep["memory_bytes"] == perf["mem_delta_bytes"]
    assert perf["requested"] == 500 and perf["playing"] == 64 and perf["active"] == 500, perf
    assert perf["players_created_during_play"] == 0 and perf["children_before"] == perf["children_after"], perf
    assert perf["loop_mem_delta_bytes"] < 65_536, perf
    assert perf["p95_ms"] <= TEST_LIMIT_MS, f"p95 {perf['p95_ms']:.3f} ms exceeds {TEST_LIMIT_MS:.2f} ms limit"
    assert not perf["idle_processing"] and perf["active_after_stop"] == 0 and perf["physical_after_stop"] == 0, perf
    print(
        f"voice_pool 500 req / 64 playing: median={perf['median_ms']:.3f} ms "
        f"p95={perf['p95_ms']:.3f} ms max={perf['max_ms']:.3f} ms "
        f"mem={perf['mem_delta_bytes'] / (1024 * 1024):.3f} MB loop_alloc={perf['loop_mem_delta_bytes']} B"
    )


@pytest.mark.godot
def test_robustness_lifecycle_nan_reentrancy_and_two_instances(
    sound_events_report: tuple[Path, dict[str, Any]],
) -> None:
    _, rep = sound_events_report
    rob = rep["robustness"]
    for key, val in rob.items():
        if key == "processing_out_of_tree":
            assert val is False, (key, rob)
        else:
            assert val is True, (key, rob)
