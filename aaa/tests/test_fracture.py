"""Voronoi fracture and AaaFractureBody (addons/aaa_destruction): geometry invariants, headless physics, and render."""

from __future__ import annotations

import json
import os
from pathlib import Path
from typing import Any

import numpy as np
import pytest
from PIL import Image

from aaa_platform.config import Settings
from aaa_platform.service import Platform

WALL = (4.0, 3.0, 0.3)
WALL_VOLUME = WALL[0] * WALL[1] * WALL[2]  # 3.6 m^3
WALL_AREA = 2.0 * (WALL[0] * WALL[1] + WALL[0] * WALL[2] + WALL[1] * WALL[2])  # 28.2 m^2
WALL_DENSITY = 2400.0  # kg/m^3


def _build_json(
    settings: Settings, script: str, prefix: str, args: list[str] | None = None, *, rendered: bool = False
) -> dict[str, Any]:
    lines = Platform(settings).build(script, args, rendered=rendered)["lines"]
    line = next(line for line in lines if line.startswith(prefix))
    data: dict[str, Any] = json.loads(line.removeprefix(prefix))
    return data


def _print_timing(label: str, timing: dict[str, Any]) -> None:
    if "cut_40_flat_ms" in timing:
        print(
            f"{label} cutting (ms): 40 flat={timing['cut_40_flat_ms']:.1f}, relief={timing['cut_40_relief_ms']:.1f} | "
            f"120 flat={timing['cut_120_flat_ms']:.1f}, relief={timing['cut_120_relief_ms']:.1f}"
        )
    for key in ("p0_n40", "p0_n120", "p1_n40", "p1_n120"):
        row = timing[key]
        worst = ", ".join(f"{v:.1f}" for v in row["worst"])
        print(
            f"{label} {key}: call={row['call_ms']:.2f} ms, pieces_after={row['pieces_after_ms']:.1f} ms, "
            f"median={row['median']:.2f} ms, worst5=[{worst}] ms "
            f"(frames={row['frames']}, foot_rubble={row['foot_drawn']})"
        )


@pytest.mark.godot
def test_voronoi_fracture_and_body_physics(settings: Settings, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.delenv("AAA_RUBBLE_SCALE", raising=False)  # full-density foot rubble for honest timing
    report = _build_json(settings, "res://addons/aaa_destruction/fracture_check.gd", "BUILD FRACTURE ")
    # Informational timings only, never pass/fail gates.
    print(f"Voronoi 200 chunks of 4 x 3 x 0.3 m wall: {report['fracture_200_ms']:.1f} ms")
    timing_h = report["timing_headless"]
    _print_timing("HEADLESS", timing_h)
    for key in ("p0_n40", "p0_n120", "p1_n40", "p1_n120"):
        assert timing_h[key]["broken"] and timing_h[key]["pieces_after_ms"] > 0.0
        assert timing_h[key]["foot_drawn"] > 0

    wall = report["wall"]
    assert wall["chunk_count"] == 200
    assert abs(wall["volume_sum"] - WALL_VOLUME) / WALL_VOLUME < 0.001
    assert wall["reported_volume_max_err"] < 1e-4
    assert wall["non_manifold_edges"] == 0 and wall["degenerate_triangles"] == 0
    assert wall["max_concavity"] < 5e-4
    assert wall["flipped_normals"] == 0 and wall["min_normal_dot"] > 0.99
    assert abs(wall["outer_area"] - WALL_AREA) / WALL_AREA < 0.001
    assert wall["inner_area"] > 0.0 and wall["front_uv_max_err"] < 1e-4

    sampling = report["sampling"]
    assert sampling["strict_overlap"] == 0 and sampling["uncovered"] == 0
    assert sampling["exact_one"] >= int(sampling["samples"] * 0.995)

    assert report["digest_a"] == report["digest_b"]
    assert report["digest_a"] != report["digest_other"]

    for key in ("planes_input", "mesh_input"):
        entry = report[key]
        assert entry["chunks"] == 32 and entry["non_manifold_edges"] == 0
        assert abs(entry["volume_sum"] - WALL_VOLUME) / WALL_VOLUME < 0.001

    tiny = report["tiny_cube"]
    tiny_vol = 0.02**3
    assert tiny["chunks"] == 20 and tiny["non_manifold_edges"] == 0 and tiny["flipped_normals"] == 0
    assert abs(tiny["volume_sum"] - tiny_vol) / tiny_vol < 0.001
    assert tiny["max_concavity"] < 5e-5

    degen = report["degenerate"]
    assert degen["chunks"] == 8 and abs(degen["volume_sum"] - 1.0) < 0.001
    assert degen["non_manifold_edges"] == 0 and degen["flipped_normals"] == 0 and degen["max_concavity"] < 5e-4

    clustered = report["clustered"]
    assert clustered["chunks"] == 200 and clustered["non_manifold_edges"] == 0
    assert abs(clustered["volume_sum"] - WALL_VOLUME) / WALL_VOLUME < 0.001
    assert clustered["near_count"] > 20 and clustered["far_count"] > 10
    assert clustered["near_mean_volume"] < clustered["far_mean_volume"] * 0.5

    physics = report["physics"]
    assert physics["intact_before"] and not physics["intact_after"]
    assert physics["spawned"] == 60 and physics["live_after"] == 60
    assert physics["signal"]["fired"] == 1 and physics["signal"]["count"] == 60
    assert physics["moved"] >= 30 and physics["max_displacement"] > 0.2
    expected_mass = WALL_VOLUME * WALL_DENSITY
    assert abs(physics["total_mass"] - expected_mass) / expected_mass < 0.001
    assert physics["lowest_y"] > -0.1 and physics["nan_count"] == 0

    hold = report["hold_radius"]
    assert hold["fixed_count"] > 0 and hold["fixed_max_move"] < 1e-4 and hold["loose_moved"] > 0

    expiry = report["small_expiry"]
    assert expiry["spawned"] == 30 and expiry["remaining"] < expiry["spawned"]

    cap = report["live_cap"]
    assert cap["after_first"] == 40 and cap["after_second"] == cap["cap"] and cap["tree_bodies"] == cap["cap"]
    assert cap["first_wall_remaining"] < 40 and cap["second_wall_remaining"] == 40

    held_cap = report["held_vs_cap"]
    assert held_cap["expected_held"] > held_cap["cap"]
    assert held_cap["kept_held"] == held_cap["expected_held"], "held pieces must never be retired by the live cap"
    assert held_cap["kept_loose"] <= held_cap["cap"] and held_cap["live_body_count"] <= held_cap["cap"]

    reparent = report["reparent"]
    assert reparent["before_detach"] == 30 and reparent["while_detached"] == 0 and reparent["after_reattach"] == 30
    assert reparent["after_expiry"] < 30, "small pieces must still expire after reparenting"
    assert reparent["capped_live"] == 12 and reparent["wall_cap_chunks"] <= 12

    rot = report["rotated"]
    assert rot["bounds_err"] < 1e-3, f"rotated chunks drifted from intact box corners: {rot['bounds_err']} m"
    assert rot["momentum_dot"] > 0.99 and rot["momentum_rel_err"] < 0.05
    assert rot["mean_dir_dot"] > 0.85

    # Step 2: displaced concrete cut-face relief, watertight neighbour fit (< 0.1 mm), controlled triangles.
    relief = report["relief"]
    print(
        f"Relieved 120-chunk wall: {relief['total_triangles']} triangles "
        f"({relief['mean_triangles_per_chunk']:.1f}/chunk, max {relief['max_triangles_per_chunk']}), "
        f"max neighbour gap: {relief['max_neighbour_gap_m'] * 1000.0:.4f} mm"
    )
    assert relief["chunks"] == 120
    assert relief["parallel_digest"] == relief["serial_digest"], "parallel group task must match single-threaded digest"
    assert abs(relief["volume_sum"] - WALL_VOLUME) / WALL_VOLUME < 0.001
    assert relief["non_manifold_edges"] == 0 and relief["degenerate_triangles"] == 0
    assert relief["max_outer_disp_m"] < 1e-5, f"outer wall edge displaced by {relief['max_outer_disp_m']} m"
    assert relief["max_inner_disp_m"] > 0.005 and relief["mean_inner_disp_m"] > 0.002
    assert relief["unmatched_inner_triangles"] == 0
    assert relief["max_neighbour_gap_m"] < 1e-4, (
        f"neighbour cut gap {relief['max_neighbour_gap_m'] * 1000.0:.3f} mm > 0.1 mm"
    )
    assert relief["total_triangles"] <= 60_000, f"triangle count out of hand: {relief['total_triangles']}"
    assert relief["max_hull_points"] <= 48, "collision hull must stay the simple convex polytope"

    # Step 2: settling/freezing, headless GPUParticles off, wall-foot rubble, and rubble-heap support.
    settling = report["settling"]
    assert settling["settled"] >= 20, f"expected fallen chunks to settle and freeze, got {settling['settled']}"
    assert settling["settled_max_speed"] < 1e-4
    assert settling["live_after_settle"] < settling["chunks"]
    assert settling["dust_bursts"] >= 1 and settling["landing_puffs"] >= 1
    assert settling["gpu_particles_headless"] == 0, "GPUParticles3D must stay off when headless"
    assert settling["foot_rubble_present"] and settling["foot_rubble_drawn"] > 0
    assert settling["foot_rubble_concrete"] > 0

    for mode in ("with_collision", "height_only"):
        heap = report["rubble_heap"][mode]
        assert heap["on_heap"] >= 4 and heap["settled_on_heap"] >= 4, f"heap {mode}: {heap}"
        assert heap["mean_y"] > 0.45, f"chunks sank through {mode} heap: mean_y={heap['mean_y']}"
        assert heap["max_sink_m"] < 0.08, f"chunks sank too deep into {mode} heap: {heap['max_sink_m']} m"

    # Global settled cap (oldest retired first across walls; held pieces untouched) and support-removal wake.
    scap = report["settled_cap"]
    assert scap["after_a_global"] == scap["cap"] and scap["after_a_wall"] == scap["cap"]
    assert scap["after_b_global"] == scap["cap"]
    assert scap["after_b_wall_a"] < scap["cap"] and scap["after_b_wall_b"] > 0
    assert scap["held_before"] > 0 and scap["held_after"] == scap["held_before"]

    for mode in ("expiry", "cap"):
        wake = report["support_wake"][mode]
        assert wake["settled_before"] == 2 and wake["y_before"] > 0.48, f"support_wake {mode}: {wake}"
        assert wake["bottom_left"] < 2 and wake["woke_count"] == 2, f"support_wake {mode}: {wake}"
        assert wake["drop_m"] > 0.25 and wake["y_after"] < 0.30 and wake["resettled"] == 2, (
            f"support_wake {mode}: {wake}"
        )

    # A pile prepared off the main thread is the pile the rubble kit builds itself.
    for pile in report["prepared_rubble"]:
        assert pile["prepared"] == pile["generated"]
        assert pile["generated"]["drawn"] > 100 and pile["generated"]["collision_hulls"] > 0

    # A pile freed while its collision is still being built leaves nothing behind.
    unfinished = report["unfinished_rubble"]
    assert unfinished["shapes_built"] > 0, unfinished
    assert unfinished["nodes_left"] == 0, unfinished

    # Step 2: lazy preparation (100 walls), immediate reaction, spread-out building, informational memory & frame time.
    mem = report["memory_100_walls"]
    print(
        f"100 walls static memory: eager={mem['mem_eager_delta_mb']:.2f} MB vs "
        f"lazy={mem['mem_lazy_delta_mb']:.2f} MB | "
        f"longest break frame={mem['max_break_frame_ms']:.2f} ms over {mem['build_frames']} build frames "
        f"({mem['frames_to_break']} frames to break, {mem['broken_wall_triangles']} tris)"
    )
    assert mem["untouched_prepared_total"] == 0 and mem["untouched_live_total"] == 0
    assert mem["untouched_intact_count"] == mem["wall_count"]
    assert mem["immediate_return"] == 0 and mem["immediate_preparing"] and not mem["immediate_broken"]
    assert mem["immediate_decal"] and mem["immediate_reactions"] == 1
    assert mem["build_frames"] >= 2, f"mesh/shape building must spread across frames, got {mem['build_frames']}"
    assert mem["broken_signal"]["fired"] == 1 and mem["broken_signal"]["count"] == 40
    assert mem["other_99_prepared_after_break"] == 0
    assert mem["eager_prepared_total"] == mem["wall_count"] * 40
    assert mem["instant_spawned"] == 40 and mem["instant_broken"]
    assert mem["mem_lazy_delta_mb"] < mem["mem_eager_delta_mb"] * 0.25


@pytest.mark.godot
@pytest.mark.render
def test_fracture_renders_intact_hit_and_settled(
    settings: Settings, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.delenv("AAA_RUBBLE_SCALE", raising=False)  # full-density wall-foot rubble in the fracture pictures
    out_dir = tmp_path / "fracture_pictures"
    stats = _build_json(
        settings,
        "res://addons/aaa_destruction/fracture_render_check.gd",
        "BUILD FRACTURE_RENDER ",
        [str(out_dir)],
        rendered=True,
    )
    keep = os.environ.get("AAA_KEEP_PICTURES")
    if keep:
        keep_dir = Path(keep)
        keep_dir.mkdir(parents=True, exist_ok=True)
        for png in sorted(out_dir.glob("*.png")):
            (keep_dir / png.name).write_bytes(png.read_bytes())

    assert stats["prewarm_leaked"] == 0, f"prewarm leaked {stats['prewarm_leaked']} nodes"
    print(f"RENDERED prewarm: {stats['prewarm_ms']:.1f} ms (leaked={stats['prewarm_leaked']})")
    timing_r = stats["timing_rendered"]
    _print_timing("RENDERED", timing_r)
    for key in ("p0_n40", "p0_n120", "p1_n40", "p1_n120"):
        assert timing_r[key]["broken"] and timing_r[key]["pieces_after_ms"] > 0.0
        assert timing_r[key]["foot_drawn"] > 0

    imgs = {
        name: np.asarray(Image.open(out_dir / f"{name}.png").convert("RGB"), dtype=np.float32)
        for name in ("intact", "held", "hit", "settled", "edge")
    }
    for name, arr in imgs.items():
        assert arr.shape == (720, 1280, 3), f"{name}.png must be 1280x720"

    def crop(arr: np.ndarray, rect: list[int]) -> np.ndarray:
        x0, y0, x1, y1 = rect
        return arr[y0 : y1 + 1, x0 : x1 + 1]

    # Before the hit: fractured wall held in place matches the intact wall except along the cracks.
    full_diff = float(np.abs(imgs["held"] - imgs["intact"]).mean())
    wall_diff = float(np.abs(crop(imgs["held"], stats["wall_rect"]) - crop(imgs["intact"], stats["wall_rect"])).mean())
    print(
        f"Fracture pictures: {out_dir} | tris={stats['total_triangles']}, settled={stats['settled']}, "
        f"foot_rubble={stats['foot_rubble_drawn']}, edge_dist={stats['edge_distance_m']:.2f} m | "
        f"intact vs held mean diff: full={full_diff:.3f}/255, wall={wall_diff:.3f}/255"
    )
    assert full_diff < 3.0 and wall_diff < 5.0
    assert stats["settled"] >= 10 and stats["foot_rubble_drawn"] > 0
    assert 0.8 <= stats["edge_distance_m"] <= 1.25

    # After the hit: blue sky shows through the hole where the wall stood.
    sky_ref = crop(imgs["intact"], stats["sky_ref_rect"]).mean(axis=(0, 1))
    assert sky_ref[2] > sky_ref[0] + 20.0, f"expected blue sky reference, got {sky_ref}"
    hole_intact = crop(imgs["intact"], stats["hole_sky_rect"])
    hole_settled = crop(imgs["settled"], stats["hole_sky_rect"])
    intact_sky_share = float((np.abs(hole_intact - sky_ref).mean(axis=2) < 35.0).mean())
    settled_sky_share = float((np.abs(hole_settled - sky_ref).mean(axis=2) < 35.0).mean())
    print(f"Hole sky share: intact={intact_sky_share:.2%}, settled={settled_sky_share:.2%}")
    assert intact_sky_share < 0.05 and settled_sky_share > 0.35, (
        f"sky through hole: intact={intact_sky_share:.2%}, settled={settled_sky_share:.2%}"
    )

    # After settling: broken pieces and matching foot rubble lie on the foreground floor.
    floor_intact = crop(imgs["intact"], stats["floor_rect"])
    floor_settled = crop(imgs["settled"], stats["floor_rect"])
    floor_changed = float((np.abs(floor_settled - floor_intact).mean(axis=2) > 15.0).mean())
    bright_on_floor = float((floor_settled.mean(axis=2) > floor_intact.mean(axis=2) + 25.0).mean())
    print(f"Floor debris: changed={floor_changed:.2%}, bright={bright_on_floor:.2%}, pieces={stats['floor_pieces']}")
    assert floor_changed > 0.05 and bright_on_floor > 0.01 and stats["floor_pieces"] >= 10, (
        f"floor debris: changed={floor_changed:.2%}, bright={bright_on_floor:.2%}, pieces={stats['floor_pieces']}"
    )

    # Close-up broken edge (~1 m) has real micro-relief and texture variance, not a flat polygon.
    edge_crop = crop(imgs["edge"], stats["edge_rect"])
    edge_grad = float(np.abs(np.diff(edge_crop, axis=1)).mean() + np.abs(np.diff(edge_crop, axis=0)).mean())
    print(f"Edge close-up gradient: {edge_grad:.2f}/255")
    assert edge_grad > 4.0, f"edge close-up looks too flat: gradient={edge_grad:.2f}/255"

    # Mid-flight frame differs from both intact and settled.
    assert float(np.abs(imgs["hit"] - imgs["intact"]).mean()) > 3.0
    assert float(np.abs(imgs["hit"] - imgs["settled"]).mean()) > 2.0
