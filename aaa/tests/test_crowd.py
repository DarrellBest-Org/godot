"""Feature G20 (step 1): VAT baking, crowd VAT shader, packed-array threaded crowd sim, AaaCrowd and plaza render."""

from __future__ import annotations

import json
import os
from pathlib import Path

import numpy as np
import pytest
from PIL import Image

from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform


@pytest.mark.godot
def test_crowd_vat_simulation_and_handover(settings: Settings) -> None:
    lines = Platform(settings).build("res://addons/aaa_crowd/crowd_check.gd")["lines"]
    # Dropping a sim while a worker step is queued must not emit null-instance or script errors.
    joined = "\n".join(lines)
    assert "null instance" not in joined.lower(), joined
    assert "SCRIPT ERROR" not in joined, joined
    report = json.loads(next(line for line in lines if line.startswith("BUILD CROWD "))[len("BUILD CROWD ") :])

    # 1. Multi-surface VAT bake, 10-frame skinning on both surfaces, seam, determinism, and BaseMaterial3D carryover.
    vat = report["vat"]
    assert vat["format_half"] is True and vat["vertex_count"] == 20 and vat["surface_offsets"] == [0, 10]
    assert vat["clip_count"] == 2 and vat["frames_checked"] == 10
    assert vat["max_pos_err_surf0_mm"] < 1.0 and vat["max_pos_err_surf1_mm"] < 1.0
    assert vat["max_pos_err_skel_mm"] < 1.0 and vat["max_nrm_err"] < 0.01
    assert vat["seam_interp_err_mm"] < 1.0
    assert abs(vat["seam_step_m"] - vat["mean_interior_step_m"]) < 0.15 * vat["mean_interior_step_m"]
    assert vat["hash_a"] == vat["hash_b"]
    assert "vertex count" in vat["err_vertices"].lower() and "texture size" in vat["err_texture"].lower()

    mats = vat["materials"]
    assert mats["surface_materials"] == 2 and mats["offsets"] == [0, 10]
    assert mats["m0_tint"] == pytest.approx([0.85, 0.15, 0.15], abs=1e-3)
    assert mats["m1_tint"] == pytest.approx([0.15, 0.35, 0.90], abs=1e-3)
    assert mats["m0_roughness"] == pytest.approx(0.6, abs=1e-3)
    assert mats["m1_roughness"] == pytest.approx(0.35, abs=1e-3)
    assert mats["m0_metallic"] == pytest.approx(0.1, abs=1e-3) and mats["m1_metallic"] == pytest.approx(0.2, abs=1e-3)
    assert mats["m0_has_albedo_tex"] is True and mats["m0_normal_map"] is True and mats["m1_normal_map"] is False

    # 2. 1,000-agent crossing (600 steps) + WorkerThreadPool async equivalence and main-thread timing.
    sim = report["sim"]
    assert sim["agents"] == 1000 and sim["steps"] == 600
    assert sim["overlap_5cm_fraction"] < 0.005, (sim["overlap_5cm_steps"], sim["overlap_5cm_fraction"])
    assert sim["obstacle_penetrations"] == 0 and sim["nan_count"] == 0
    # Head-on streams carry a few walkers backwards for a while (at most 1 %), and everyone gets through in the end.
    assert sim["positive_progress"] >= 990, sim
    assert sim["held"] == [], sim["held"]
    assert sim["hash_a"] == sim["hash_b"] != sim["hash_other"]
    assert sim["max_stride_rel_err"] < 0.05 and sim["max_integrated_stride_err"] < 0.05
    assert report["order_max_err_mm"] < 0.1

    async_rep = report["async"]
    assert async_rep["async_hash"] == async_rep["sync_hash"], "WorkerThreadPool steps must match direct step()"
    assert async_rep["interp_mid_ok"] is True, "main thread must blend between the last two finished states"
    assert async_rep["async_main"]["steps_completed"] >= 1, async_rep["async_main"]
    assert report["drop_queued"]["rounds"] == 20 and report["drop_queued"]["mem_delta_mb"] < 8.0, report["drop_queued"]
    print(
        f"crowd_sim 1000x600: step_ms mean={sim['step_ms_mean']:.2f} p95={sim['step_ms_p95']:.2f} "
        f"max={sim['step_ms_max']:.2f} overlap_5cm={sim['overlap_5cm_fraction'] * 100:.4f}% "
        f"min_progress={sim['min_progress_m']:.2f}m behind_their_start={1000 - sim['positive_progress']} "
        f"held_after_{sim['steps_later']}={len(sim['held'])}"
    )
    print(
        f"main_thread 1000 agents (60 frames @ 60 Hz): "
        f"sync mean={async_rep['sync_main']['mean']:.2f}ms p95={async_rep['sync_main']['p95']:.2f}ms | "
        f"async mean={async_rep['async_main']['mean']:.2f}ms p95={async_rep['async_main']['p95']:.2f}ms "
        f"(steps={async_rep['async_main']['steps_completed']})"
    )

    # 3. AaaCrowd body types, tint/height, distance LOD and handover < 1 mm.
    crowd = report["crowd"]
    assert crowd["body0_visible"] == 6 and crowd["body1_visible"] == 6
    assert crowd["inst0_height"] == pytest.approx(0.88, abs=1e-4)
    assert crowd["inst0_tint"] == pytest.approx([0.3, 0.6, 0.9], abs=1e-4)
    assert crowd["visible_during_handover"] == 11 and crowd["visible_after_takeback"] == 12
    assert crowd["handover_pos_err_mm"] < 1.0 and crowd["handover_heading_err_rad"] < 1e-3
    assert crowd["takeback_pos_err_mm"] < 1.0 and crowd["takeback_heading_err_rad"] < 1e-3
    assert crowd["lod_visible"] == 2 and crowd["lod_slowed"] == 1 and crowd["lod_hidden"] == 1
    assert crowd["lod_total_refreshed_8ticks"] == 10 and crowd["lod_speed_ratio"] == pytest.approx(0.5, abs=0.02)


@pytest.mark.godot
def test_crowd_doorways_and_rooms(settings: Settings) -> None:
    lines = Platform(settings).build("res://addons/aaa_crowd/crowd_check.gd", ["doors"])["lines"]
    joined = "\n".join(lines)
    assert "null instance" not in joined.lower() and "SCRIPT ERROR" not in joined, joined
    marker = "BUILD CROWDDOORS "
    report = json.loads(next(line for line in lines if line.startswith(marker))[len(marker) :])

    assert report["explicit_door_id"] == 0 and report["explicit_door_count"] == 1
    assert report["hash_includes_door"] is True
    assert report["async_eq"] is True, "door simulation must match bit-for-bit on WorkerThreadPool"
    assert report["door_order_max_err_mm"] < 0.1, report["door_order_max_err_mm"]

    # Stated time budgets (seconds) per scenario for 0.9, 1.2 and 1.6 m doors over 5 seeds each.
    budgets = {"10_one_way": 45.0, "1v1": 35.0, "5v5": 60.0, "20v20": 150.0}
    print("\ndoorway times across 5 seeds (min / mean / max s, overlap_5cm, pens):")
    for width in ("0.9", "1.2", "1.6"):
        for case, limit_s in budgets.items():
            row = report["matrix"][width][case]
            print(
                f"  w={width}m {case:10s}: {row['min_sec']:5.1f} / {row['mean_sec']:5.1f} / {row['max_sec']:5.1f}s "
                f"not_crossed={row['not_crossed']} pens={row['obs_pens']} ov={row['max_overlap_5cm'] * 100:.4f}%"
            )
            assert row["seeds"] == 5 and row["door_count"] == 1
            assert row["not_crossed"] == 0, (width, case, row)
            assert row["obs_pens"] == 0 and row["nans"] == 0, (width, case, row)
            assert row["max_sec"] <= limit_s, (width, case, row)
            assert row["max_overlap_5cm"] < 0.005, (width, case, row)

    for label, key, expected_doors, limit_s in (
        ("two_doors 1.2m 20v20", "two_doors_1.2", 2, 100.0),
        ("room 1.2m 25v25", "room_25v25_1.2", 1, 160.0),
        ("room 0.9m 25v25", "room_25v25_0.9", 1, 160.0),
    ):
        row = report[key]
        print(
            f"  {label:20s}: {row['min_sec']:5.1f} / {row['mean_sec']:5.1f} / {row['max_sec']:5.1f}s "
            f"not_crossed={row['not_crossed']} pens={row['obs_pens']} ov={row['max_overlap_5cm'] * 100:.4f}%"
        )
        assert row["seeds"] == 5 and row["door_count"] == expected_doors
        assert row["not_crossed"] == 0 and row["obs_pens"] == 0 and row["nans"] == 0, (label, row)
        assert row["max_sec"] <= limit_s, (label, row)
        assert row["max_overlap_5cm"] < 0.005, (label, row)
    assert report["two_doors_1.2"]["both_doors_used"] is True


@pytest.mark.godot
@pytest.mark.parametrize(("mode", "expected"), [("bad_vertices", "vertex count"), ("bad_texture", "texture size")])
def test_vat_bake_rejects_over_limit_meshes(settings: Settings, mode: str, expected: str) -> None:
    with pytest.raises(AaaError) as refused:
        Platform(settings).build("res://addons/aaa_crowd/crowd_check.gd", [mode])
    assert expected in json.dumps(refused.value.to_dict()).lower()


@pytest.mark.godot
@pytest.mark.render
def test_crowd_vat_shader_renders_blends_and_normalizes_non_uniform_scale(settings: Settings, tmp_path: Path) -> None:
    lines = Platform(settings).build("res://addons/aaa_crowd/crowd_check.gd", ["render", str(tmp_path)], rendered=True)[
        "lines"
    ]
    marker = "BUILD CROWDRENDER "
    files = json.loads(next(line for line in lines if line.startswith(marker))[len(marker) :])["files"]
    imgs = {name: np.asarray(Image.open(path).convert("RGB"), dtype=np.float32) / 255.0 for name, path in files.items()}

    assert imgs["rest"].max() > 0.2
    assert np.abs(imgs["rest"] - imgs["swing_peak"]).mean() > 0.005
    assert np.abs(imgs["seam_before"] - imgs["seam_after"]).max() < 0.03
    assert np.abs(imgs["crossfade"] - imgs["swing_peak"]).mean() > 0.002
    assert np.abs(imgs["crossfade"] - imgs["bend_end"]).mean() > 0.002

    def upper_mean(img: np.ndarray) -> float:
        lit = img[:64]
        mask = lit.mean(axis=-1) > 0.05
        assert mask.any()
        return float(lit[mask].mean())

    assert upper_mean(imgs["non_uniform_rot"]) > upper_mean(imgs["uniform_rot"]) + 0.04

    # Two-surface skinned strip through AaaCrowd: lower surface stays red, upper surface stays blue, both deform.
    ms_rest, ms_peak = imgs["multisurf_rest"], imgs["multisurf_peak"]
    lower_mask = ms_rest[64:].mean(axis=-1) > 0.05
    upper_mask = ms_rest[:64].mean(axis=-1) > 0.05
    assert lower_mask.any() and upper_mask.any(), "both surfaces must render visibly"
    lower_rgb = ms_rest[64:][lower_mask].mean(axis=0)
    upper_rgb = ms_rest[:64][upper_mask].mean(axis=0)
    assert lower_rgb[0] > lower_rgb[2] * 2.0, ("surface 0 should keep red colour", lower_rgb.tolist())
    assert upper_rgb[2] > upper_rgb[0] * 2.0, ("surface 1 should keep blue colour", upper_rgb.tolist())
    assert np.abs(ms_rest[64:] - ms_peak[64:]).mean() > 0.002, "surface 0 must deform"
    assert np.abs(ms_rest[:64] - ms_peak[:64]).mean() > 0.005, "surface 1 must deform using its own vertex offset"


@pytest.mark.godot
@pytest.mark.render
def test_crowd_plaza_picture_and_foot_slide(settings: Settings, tmp_path: Path) -> None:
    keep = os.environ.get("AAA_KEEP_PICTURES", "").strip()
    out_dir = Path(keep) if keep else tmp_path
    out_dir.mkdir(parents=True, exist_ok=True)
    lines = Platform(settings).build("res://addons/aaa_crowd/crowd_check.gd", ["plaza", str(out_dir)], rendered=True)[
        "lines"
    ]
    marker = "BUILD CROWDPLAZA "
    report = json.loads(next(line for line in lines if line.startswith(marker))[len(marker) :])

    assert report["walkers"] == 300 and report["bone_count"] == 15 and report["body_types"] == 3
    assert report["distinct_phase_bins"] >= 20 and report["phase_std"] > 0.2, "walkers must not share one phase"
    assert report["max_arm_x_m"] < 0.42, ("arms must hang at sides, not T-pose", report["max_arm_x_m"])
    assert report["ankle_z_range_m"] > 0.55, ("legs must stride through walk cycle", report["ankle_z_range_m"])
    assert report["sampled_agents"] == 10 and report["max_foot_slide_m"] < 0.02, report["sampled_slides_m"]
    print(
        f"plaza 300 walkers (15-bone capsules): max_foot_slide={report['max_foot_slide_m'] * 100:.2f}cm "
        f"phase_bins={report['distinct_phase_bins']}/30 phase_std={report['phase_std']:.3f}"
    )

    for name in ("plaza_overview", "plaza_closeup"):
        path = Path(report["files"][name])
        assert path.is_file(), path
        img = Image.open(path).convert("RGB")
        assert img.size == (1280, 720), img.size
        arr = np.asarray(img, dtype=np.float32) / 255.0
        assert arr.mean() > 0.1 and arr.std() > 0.08, (name, arr.mean(), arr.std())
