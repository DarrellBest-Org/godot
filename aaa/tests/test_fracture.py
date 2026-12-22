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


@pytest.mark.godot
def test_voronoi_fracture_and_body_physics(settings: Settings) -> None:
    report = _build_json(settings, "res://addons/aaa_destruction/fracture_check.gd", "BUILD FRACTURE ")
    # Informational timing only, never a pass/fail gate.
    print(f"Voronoi 200 chunks of 4 x 3 x 0.3 m wall: {report['fracture_200_ms']:.1f} ms")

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


@pytest.mark.godot
@pytest.mark.render
def test_fracture_renders_intact_hit_and_settled(settings: Settings, tmp_path: Path) -> None:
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

    imgs = {
        name: np.asarray(Image.open(out_dir / f"{name}.png").convert("RGB"), dtype=np.float32)
        for name in ("intact", "held", "hit", "settled")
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
        f"Fracture pictures: {out_dir} | intact vs held mean diff: full={full_diff:.3f}/255, wall={wall_diff:.3f}/255"
    )
    assert full_diff < 3.0 and wall_diff < 5.0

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

    # After settling: broken pieces lie on the foreground floor (including visibly lighter raw-concrete inner faces).
    floor_intact = crop(imgs["intact"], stats["floor_rect"])
    floor_settled = crop(imgs["settled"], stats["floor_rect"])
    floor_changed = float((np.abs(floor_settled - floor_intact).mean(axis=2) > 15.0).mean())
    bright_on_floor = float((floor_settled.mean(axis=2) > floor_intact.mean(axis=2) + 35.0).mean())
    print(f"Floor debris: changed={floor_changed:.2%}, bright={bright_on_floor:.2%}, pieces={stats['floor_pieces']}")
    assert floor_changed > 0.05 and bright_on_floor > 0.01 and stats["floor_pieces"] >= 10, (
        f"floor debris: changed={floor_changed:.2%}, bright={bright_on_floor:.2%}, pieces={stats['floor_pieces']}"
    )

    # Mid-flight frame differs from both intact and settled.
    assert float(np.abs(imgs["hit"] - imgs["intact"]).mean()) > 3.0
    assert float(np.abs(imgs["hit"] - imgs["settled"]).mean()) > 2.0
