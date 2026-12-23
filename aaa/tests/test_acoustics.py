"""Room acoustics, portal propagation, wall occlusion and recorded one-wall A/B (G17, addons/aaa_audio)."""

from __future__ import annotations

import itertools
import json
import math
import shutil
from pathlib import Path
from typing import Any

import numpy as np
import pytest

from aaa_platform.config import Settings
from aaa_platform.service import Platform

GAME_DIR = Path(__file__).resolve().parents[1] / "game"
ADDONS = GAME_DIR / "addons"
BANDS_HZ = (125.0, 250.0, 500.0, 1000.0, 2000.0, 4000.0)
# Independent textbook reference tables for hand verification (Harris; Everest & Pohlmann; Egan; Beranek & Ver).
REF_ALPHA = {
    "tile": (0.01, 0.01, 0.01, 0.01, 0.02, 0.02),
    "carpet": (0.08, 0.24, 0.57, 0.69, 0.71, 0.73),
    "plaster": (0.02, 0.02, 0.03, 0.04, 0.04, 0.05),
    "ceiling_tile": (0.50, 0.70, 0.75, 0.85, 0.85, 0.80),
    "water": (0.01, 0.01, 0.01, 0.01, 0.02, 0.02),
    "concrete": (0.01, 0.01, 0.02, 0.02, 0.02, 0.03),
}


def _hand_sabine_eyring(volume_m3: float, areas: dict[str, float]) -> tuple[list[float], list[float]]:
    total_area = sum(areas.values())
    sabine, eyring = [], []
    for k in range(6):
        eq_abs = sum(area * REF_ALPHA[mat][k] for mat, area in areas.items())
        sabine.append(min(30.0, 0.161 * volume_m3 / eq_abs))
        alpha_bar = eq_abs / total_area
        eyring.append(min(30.0, 0.161 * volume_m3 / (-total_area * math.log(1.0 - alpha_bar))))
    return sabine, eyring


def _hand_mass_law(freq_hz: float, mass_kg_m2: float) -> float:
    x = math.pi * freq_hz * mass_kg_m2 / 413.3
    x2 = x * x
    return max(0.0, 10.0 * math.log10(1.0 + x2) - 5.0 * (x2 / (1.0 + x2)))


def _hand_broadband_tl(mass_kg_m2: float) -> float:
    taus = [10.0 ** (-_hand_mass_law(f, mass_kg_m2) / 10.0) for f in BANDS_HZ]
    return -10.0 * math.log10(sum(taus) / len(taus))


def _angle_deg(a: list[float], b: list[float]) -> float:
    va, vb = np.asarray(a, dtype=float), np.asarray(b, dtype=float)
    cos_t = float(np.clip(np.dot(va, vb) / (np.linalg.norm(va) * np.linalg.norm(vb)), -1.0, 1.0))
    return math.degrees(math.acos(cos_t))


def _audio_project(folder: Path, monkeypatch: pytest.MonkeyPatch) -> Platform:
    """Minimal self-contained Godot project with only the audio and harness addons (no LFS assets)."""
    folder.mkdir()
    for addon in ("aaa_harness", "aaa_core", "aaa_render", "aaa_audio"):
        shutil.copytree(ADDONS / addon, folder / "addons" / addon)
    shutil.copy2(GAME_DIR / "default_bus_layout.tres", folder / "default_bus_layout.tres")
    (folder / "project.godot").write_text(AB_PROJECT, encoding="utf-8")
    (folder / "ab.gd").write_text(AB_SCRIPT, encoding="utf-8")
    for name, flag in (("open", "false"), ("wall", "true")):
        (folder / f"{name}.tscn").write_text(
            '[gd_scene format=3]\n[ext_resource type="Script" path="res://ab.gd" id="1"]\n'
            f'[node name="Main" type="Node3D"]\nscript = ExtResource("1")\nwith_wall = {flag}\n',
            encoding="utf-8",
        )
    monkeypatch.setenv("AAA_PROJECT", str(folder))
    return Platform(Settings.load())


@pytest.mark.godot
def test_acoustics_reverb_propagation_smoothing_and_budget(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    platform = _audio_project(tmp_path / "acoustics_check", monkeypatch)
    lines = platform.build("res://addons/aaa_audio/propagation_check.gd")["lines"]
    report: dict[str, Any] = json.loads(
        next(line for line in lines if line.startswith("BUILD ACOUSTICS "))[len("BUILD ACOUSTICS ") :]
    )

    # 1. Sabine and Eyring RT60 of known rooms + early-reflection delay + AudioEffectReverb mapping.
    rev = report["reverb"]
    pool_areas = {"water": 180.0, "tile": 684.0, "concrete": 288.0}
    pool_sab, pool_eyr = _hand_sabine_eyring(24.0 * 8.0 * 12.0, pool_areas)
    office_areas = {"carpet": 30.0, "ceiling_tile": 30.0, "plaster": 66.0}
    off_sab, off_eyr = _hand_sabine_eyring(6.0 * 3.0 * 5.0, office_areas)
    assert rev["pool_sabine"] == pytest.approx(pool_sab, rel=1e-3)
    assert rev["pool_eyring"] == pytest.approx(pool_eyr, rel=1e-3)
    assert rev["office_sabine"] == pytest.approx(off_sab, rel=1e-3)
    assert rev["office_eyring"] == pytest.approx(off_eyr, rel=1e-3)
    assert all(e < s for e, s in zip(rev["office_eyring"], rev["office_sabine"], strict=True))
    # Tiled pool hall rings for seconds; carpeted office does not.
    assert rev["pool_eyring"][3] > 3.0 and rev["office_eyring"][3] < 0.35
    assert rev["pool_early_ms"] == pytest.approx((4.0 * 2304.0 / 1152.0) / 343.2 * 1000.0, rel=1e-3)
    assert rev["office_early_ms"] == pytest.approx((4.0 * 90.0 / 126.0) / 343.2 * 1000.0, rel=1e-3)
    assert rev["pool_reverb"]["room_size"] > 0.85 and rev["office_reverb"]["room_size"] < 0.15
    assert rev["pool_reverb"]["damping"] < 0.25 and rev["office_reverb"]["damping"] > 0.50
    assert rev["pool_reverb"]["wet"] > rev["office_reverb"]["wet"] * 3.0
    assert rev["pool_reverb"]["predelay_msec"] > rev["office_reverb"]["predelay_msec"]

    # 2. Field-incidence mass law (+6.02 dB per mass or frequency doubling) and one-wall loss >= 6 dB.
    ml = report["mass_law"]
    assert ml["m20_1k"] - ml["m10_1k"] == pytest.approx(6.02, abs=0.05)
    assert ml["m10_2k"] - ml["m10_1k"] == pytest.approx(6.02, abs=0.05)
    assert ml["drywall_tl"] == pytest.approx([_hand_mass_law(f, 10.5) for f in BANDS_HZ], abs=0.05)
    assert ml["concrete_tl"] == pytest.approx([_hand_mass_law(f, 345.0) for f in BANDS_HZ], abs=0.05)
    for mat, mass in (("drywall", 10.5), ("concrete", 345.0)):
        wall = report["one_wall"][mat]
        expected_db = _hand_broadband_tl(mass)
        assert wall["direct_wall_count"] == 1
        assert wall["loss_db"] >= 6.0 and wall["loss_db"] == pytest.approx(expected_db, abs=0.1)
        assert wall["volume_db"] == pytest.approx(-expected_db, abs=0.1)
        assert wall["cutoff_hz"] < 1500.0

    # 3. Shortest way through three rooms (two offset doorways, jambs at z=+1.5 and z=-1.5).
    three = report["three_rooms"]
    expected_len = math.hypot(3.0, 1.5) + math.hypot(6.0, 3.0) + math.hypot(3.0, 1.5)
    expected_bend = 2.0 * 12.0 * math.sqrt((1.0 - 0.6) / 2.0)  # two equal bends, cos(theta) = 0.6
    expected_dir = [-3.0 / math.hypot(3.0, 1.5), 0.0, -1.5 / math.hypot(3.0, 1.5)]
    assert three["portal_count"] == 2
    assert three["path_length_m"] == pytest.approx(expected_len, abs=0.02)
    assert three["virtual_dist_m"] == pytest.approx(expected_len, abs=0.02)
    assert three["loss_db"] == pytest.approx(expected_bend, abs=0.15)
    assert _angle_deg(three["virtual_dir"], expected_dir) < 1.0
    assert three["cutoff_hz"] < 2500.0

    # 4. Direction points toward the doorway, not the source behind the concrete wall.
    door = report["doorway_direction"]
    to_jamb = [-4.0, 0.0, 5.5]  # from listener (4, 1.1, 0) to doorway jamb (0, 1.1, 5.5)
    to_source = [-1.0, 0.0, 0.0]
    assert _angle_deg(door["direction"], to_jamb) < 1.0
    assert _angle_deg(door["direction"], to_source) > 50.0
    assert door["distance_m"] == pytest.approx(2.0 * math.hypot(4.0, 5.5), abs=0.05)

    # 5. Door closing: monotonic loss rise (0 -> ~3 dB -> ~10 dB -> wood mass law) and low-pass drop.
    sweep = report["door_closing"]["sweep"]
    losses = [row["loss_db"] for row in sweep]
    assert losses[0] == pytest.approx(0.0, abs=0.05)
    assert losses[1] == pytest.approx(-10.0 * math.log10(0.5), abs=0.15)
    assert losses[2] == pytest.approx(-10.0 * math.log10(0.1), abs=0.25)
    assert losses[3] == pytest.approx(_hand_broadband_tl(26.0), abs=0.15)
    assert sweep[0]["cutoff_hz"] > 19000.0 and sweep[3]["cutoff_hz"] < 1200.0

    # 6. Cross-fade between two openings of equal length without a jump at the midpoint.
    samples = report["crossfade"]["samples"]
    mid = next(s for s in samples if abs(s["z"]) < 1e-6)
    assert mid["secondary_weight"] == pytest.approx(0.5, abs=1e-4)
    assert samples[0]["dir"][2] > 0.25 and samples[-1]["dir"][2] < -0.25
    step_angles = [_angle_deg(a["dir"], b["dir"]) for a, b in itertools.pairwise(samples)]
    assert max(step_angles) < 16.0, step_angles

    # 7. Smoothing without jumps when a door slams and forces a path switch.
    sm = report["smoothing"]
    frames = sm["frames"]
    first_jump = _angle_deg(sm["before_dir"], frames[0]["dir"])
    total_turn = _angle_deg(sm["before_dir"], frames[-1]["target_dir"])
    assert total_turn > 35.0 and first_jump < total_turn * 0.25
    frame_turns = [_angle_deg(a["dir"], b["dir"]) for a, b in itertools.pairwise(frames)]
    assert max(frame_turns) < total_turn * 0.25
    assert _angle_deg(frames[-1]["dir"], frames[-1]["target_dir"]) < 0.2
    assert abs(frames[-1]["loss_db"] - frames[-1]["target_loss_db"]) < 0.1

    # 8. Budget (<= N updated per frame), zero per-frame allocation, debug mesh, external_solver hook.
    bad = report["budget_alloc_debug"]
    assert bad["per_frame"] == [4, 4, 4, 4, 4] and bad["all_inited"] is True
    assert bad["object_delta_200_frames"] == 0, bad
    assert bad["memory_delta_200_frames"] == 0, bad
    assert bad["mean_usec_per_frame"] < 2000.0, bad
    assert bad["debug_surfaces"] == 1
    assert bad["ext_loss_db"] == pytest.approx(18.0, abs=0.05)
    assert bad["ext_cutoff_hz"] == pytest.approx(1200.0, abs=1.0)
    print(
        f"ACOUSTICS SUMMARY: pool_eyr_1k={rev['pool_eyring'][3]:.2f}s (hand {pool_eyr[3]:.2f}s), "
        f"office_eyr_1k={rev['office_eyring'][3]:.3f}s (hand {off_eyr[3]:.3f}s), "
        f"pool_er={rev['pool_early_ms']:.2f}ms, office_er={rev['office_early_ms']:.2f}ms, "
        f"drywall={report['one_wall']['drywall']['loss_db']:.2f}dB (hand {_hand_broadband_tl(10.5):.2f}dB), "
        f"concrete={report['one_wall']['concrete']['loss_db']:.2f}dB (hand {_hand_broadband_tl(345.0):.2f}dB), "
        f"3room_len={three['path_length_m']:.3f}m (hand {expected_len:.3f}m), "
        f"3room_bend={three['loss_db']:.2f}dB (hand {expected_bend:.2f}dB), "
        f"door_err={_angle_deg(door['direction'], to_jamb):.2f}deg "
        f"(vs src {_angle_deg(door['direction'], to_source):.1f}deg), "
        f"cost_mean={bad['mean_usec_per_frame']:.1f}us/f max={bad['max_usec_per_frame']}us/f "
        f"obj_delta={bad['object_delta_200_frames']} mem_delta={bad['memory_delta_200_frames']}"
    )


AB_PROJECT = """config_version=5
[application]
config/name="acoustics_ab"
run/main_scene="res://open.tscn"
[autoload]
Harness="*res://addons/aaa_harness/harness.gd"
[rendering]
renderer/rendering_method="forward_plus"
[shader_globals]
aaa_surface_filter={
"type": "float",
"value": 1.0
}
"""

AB_SCRIPT = """extends Node3D
const AudioZone := preload("res://addons/aaa_audio/audio_zone.gd")
const SoundPropagation := preload("res://addons/aaa_audio/sound_propagation.gd")
@export var with_wall := false

func _ready() -> void:
	var cam := Camera3D.new()
	cam.position = Vector3(0.0, 1.5, 2.0)
	add_child(cam)
	cam.current = true
	if with_wall:
		for cfg in [["A", -2.0], ["B", 2.0]]:
			var z := Node3D.new()
			z.name = cfg[0]
			z.set_script(AudioZone)
			z.position = Vector3(0.0, 1.5, cfg[1])
			z.set(&"size", Vector3(6.0, 3.0, 4.0))
			z.set(&"wall_material", "drywall")
			add_child(z)
	else:
		var z := Node3D.new()
		z.name = "OneRoom"
		z.set_script(AudioZone)
		z.position = Vector3(0.0, 1.5, 0.0)
		z.set(&"size", Vector3(6.0, 3.0, 8.0))
		add_child(z)
	var wav := AudioStreamWAV.new()
	wav.format = AudioStreamWAV.FORMAT_16_BITS
	wav.mix_rate = 48000
	wav.loop_mode = AudioStreamWAV.LOOP_FORWARD
	wav.loop_end = 48000
	var pcm := PackedByteArray()
	pcm.resize(48000 * 2)
	for i in 48000:
		var t := float(i) / 48000.0
		var s := 0.25 * sin(TAU * 400.0 * t) + 0.25 * sin(TAU * 2500.0 * t)
		pcm.encode_s16(i * 2, int(clampf(s, -1.0, 1.0) * 32767.0))
	wav.data = pcm
	var player := AudioStreamPlayer3D.new()
	player.position = Vector3(0.0, 1.5, -2.0)
	player.unit_size = 4.0
	player.attenuation_filter_cutoff_hz = 20500.0
	player.stream = wav
	add_child(player)
	var prop := Node3D.new()
	prop.set_script(SoundPropagation)
	prop.set(&"smoothing_seconds", 0.0)
	add_child(prop)
	prop.call(&"step", 0.0, cam.global_position)
	player.play()
"""


@pytest.mark.godot
@pytest.mark.render
def test_recorded_one_wall_ab_meets_attenuation_criterion(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """Records open-room (A) vs one-drywall-wall (B) with Movie Maker and measures the mixed dB drop."""
    platform = _audio_project(tmp_path / "acoustics_ab", monkeypatch)

    rep_open = platform.godot.playtest(
        shots=False, route=None, smoke_seconds=1.2, scene="res://open.tscn", resolution=(160, 90), record_fps=10
    )
    rep_wall = platform.godot.playtest(
        shots=False, route=None, smoke_seconds=1.2, scene="res://wall.tscn", resolution=(160, 90), record_fps=10
    )
    assert rep_open["status"] == "pass" and rep_wall["status"] == "pass", (rep_open, rep_wall)
    loud_open = rep_open["recording"]["loudness"]
    loud_wall = rep_wall["recording"]["loudness"]
    lufs_drop = loud_open["integrated_lufs"] - loud_wall["integrated_lufs"]
    peak_drop = loud_open["peak_dbfs"] - loud_wall["peak_dbfs"]
    expected_db = _hand_broadband_tl(10.5)
    print(
        f"ONE-WALL A/B: open={loud_open['integrated_lufs']} LUFS ({loud_open['peak_dbfs']} dBFS), "
        f"wall={loud_wall['integrated_lufs']} LUFS ({loud_wall['peak_dbfs']} dBFS), "
        f"drop={lufs_drop:.2f} LU / {peak_drop:.2f} dB (hand mass-law={expected_db:.2f} dB)"
    )
    assert lufs_drop >= 6.0 and peak_drop >= 6.0, (loud_open, loud_wall)
    assert lufs_drop >= expected_db - 2.0, (lufs_drop, expected_db)
