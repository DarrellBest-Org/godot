"""Height-field geometry-clipmap terrain (R14, addons/aaa_terrain): pure arithmetic proofs (bilinear heights/normals,
clipmap snapping, morph band separation, zero-crack seam agreement, triangle/draw-call counts, non-inversion) plus
Godot verification of streaming, 16-bit PNG / EXR import, rectangle edits + undo, HeightMapShape3D collision (< 1 mm),
and a 40 m/s drive over 4 x 4 km."""

from __future__ import annotations

import json
import math
import re
from pathlib import Path
from typing import Any

import pytest

from aaa_platform.config import Settings
from aaa_platform.service import Platform

ADDON_DIR = Path(__file__).resolve().parents[1] / "game" / "addons" / "aaa_terrain"
SLICE_DIR = Path(__file__).resolve().parents[1] / "game" / "slices" / "terrain"
PROJECT_GODOT = Path(__file__).resolve().parents[1] / "game" / "project.godot"

# --- independent hand arithmetic (no Godot) -------------------------------------------------------------------------


def _hand_bilinear(h00: float, h10: float, h01: float, h11: float, fx: float, fz: float) -> float:
    return (1.0 - fz) * ((1.0 - fx) * h00 + fx * h10) + fz * ((1.0 - fx) * h01 + fx * h11)


def _hand_normal(
    h00: float, h10: float, h01: float, h11: float, fx: float, fz: float, cell_size: float = 1.0
) -> tuple[float, float, float]:
    dh_dx = ((1.0 - fz) * (h10 - h00) + fz * (h11 - h01)) / cell_size
    dh_dz = ((1.0 - fx) * (h01 - h00) + fx * (h11 - h10)) / cell_size
    inv = 1.0 / math.sqrt(dh_dx * dh_dx + 1.0 + dh_dz * dh_dz)
    return (-dh_dx * inv, inv, -dh_dz * inv)


def _snapped_origin(cam: float, patch_world: float) -> float:
    snap = 2.0 * patch_world
    return math.floor(cam / snap) * snap


def _morph_vertex(
    wx: float, wz: float, cam_x: float, cam_z: float, step_m: float, patch_cells: int, morph_enabled: bool
) -> tuple[float, float]:
    gx = round(wx / step_m)
    gz = round(wz / step_m)
    fx = gx - 2.0 * math.floor(gx * 0.5)
    fz = gz - 2.0 * math.floor(gz * 0.5)
    pw = step_m * patch_cells
    cheb = max(abs(wx - cam_x), abs(wz - cam_z))
    alpha = max(0.0, min(1.0, (cheb - 3.1 * pw) / (0.8 * pw))) if morph_enabled else 0.0
    return (wx - alpha * fx * step_m, wz - alpha * fz * step_m)


def test_clipmap_snapping_and_zero_crack_seams() -> None:
    """Independently verifies that nested 10x10 patch rings have delta in {0, 1}, disjoint morph bands
    (inner <= 3 P_l < 3.1 P_l, outer >= 4 P_l > 3.9 P_l), and exact 0.0 m crack across every seam edge."""
    patch_cells = 8
    levels = 8
    cameras = [
        (0.0, 0.0),
        (-13.7, 44.2),
        (1024.0, 2048.0),
        (2047.99, 2048.01),
        (3999.5, 12.1),
        (-256.0, -512.0),
    ]
    for cx, cz in cameras:
        step = 1.0
        for level in range(levels - 1):
            pw = patch_cells * step
            pw_next = 2.0 * pw
            ox = _snapped_origin(cx, pw)
            oz = _snapped_origin(cz, pw)
            ox_next = _snapped_origin(cx, pw_next)
            oz_next = _snapped_origin(cz, pw_next)
            dx = round((ox - ox_next) / pw_next)
            dz = round((oz - oz_next) / pw_next)
            assert dx in (0, 1) and dz in (0, 1)

            x0, x1 = ox - 4.0 * pw, ox + 6.0 * pw
            z0, z1 = oz - 4.0 * pw, oz + 6.0 * pw
            # Outer boundary of level l == inner cutout boundary of level l + 1.
            assert x0 == pytest.approx(ox_next + (dx - 2) * pw_next)
            assert x1 == pytest.approx(ox_next + (dx + 3) * pw_next)
            assert z0 == pytest.approx(oz_next + (dz - 2) * pw_next)
            assert z1 == pytest.approx(oz_next + (dz + 3) * pw_next)

            for k in range(10 * patch_cells + 1):
                for px, pz in (
                    (x0 + k * step, z0),
                    (x0 + k * step, z1),
                    (x0, z0 + k * step),
                    (x1, z0 + k * step),
                ):
                    cheb = max(abs(px - cx), abs(pz - cz))
                    assert cheb >= 4.0 * pw - 1e-9, "outer edge must have alpha = 1"
                    assert cheb <= 3.0 * pw_next + 1e-9, "inner edge of coarse ring must have alpha = 0"
                    mf = _morph_vertex(px, pz, cx, cz, step, patch_cells, True)
                    c_step = 2.0 * step
                    vx = math.floor(round(px / step) * 0.5) * c_step
                    vz = math.floor(round(pz / step) * 0.5) * c_step
                    mc = _morph_vertex(vx, vz, cx, cz, c_step, patch_cells, level + 1 < levels - 1)
                    assert math.hypot(mf[0] - mc[0], mf[1] - mc[1]) == pytest.approx(0.0, abs=1e-9)
            step *= 2.0


def test_clipmap_triangles_draw_calls_and_non_inversion() -> None:
    """Verifies closed-form triangle count and that none of the 8 fine triangles in a 2x2 cell invert for any alpha."""
    patch_cells, levels = 8, 8
    max_instances = 100 + (levels - 1) * 75
    tris_per_patch = patch_cells * patch_cells * 2
    assert max_instances == 625
    assert max_instances * tris_per_patch == 80_000
    # Min reach of outermost level >= 4096 m from any corner of a 4 x 4 km terrain.
    assert 4 * patch_cells * (1 << (levels - 1)) == 4096

    # Check signed 2D area of all 8 triangles inside [0, 2]^2 across varied vertex alpha values in [0, 1].
    samples = (0.0, 0.25, 0.5, 0.875, 1.0)
    for ab in samples:
        for ad in samples:
            for ae in samples:
                for af in samples:
                    for ah in samples:
                        verts = {
                            "A": (0.0, 0.0),
                            "B": (1.0 - ab, 0.0),
                            "C": (2.0, 0.0),
                            "D": (0.0, 1.0 - ad),
                            "E": (1.0 - ae, 1.0 - ae),
                            "F": (2.0, 1.0 - af),
                            "G": (0.0, 2.0),
                            "H": (1.0 - ah, 2.0),
                            "I": (2.0, 2.0),
                        }
                        for p0, p1, p2 in (
                            ("A", "B", "E"),
                            ("A", "E", "D"),
                            ("B", "C", "F"),
                            ("B", "F", "E"),
                            ("D", "E", "H"),
                            ("D", "H", "G"),
                            ("E", "F", "I"),
                            ("E", "I", "H"),
                        ):
                            x0, z0 = verts[p0]
                            x1, z1 = verts[p1]
                            x2, z2 = verts[p2]
                            area2 = (x1 - x0) * (z2 - z0) - (z1 - z0) * (x2 - x0)
                            assert area2 >= -1e-12


def test_addon_wiring_and_no_autoload() -> None:
    """Verifies shader uniforms match terrain.gd parameters, example scene exists, and no autoload was added."""
    shader = (ADDON_DIR / "shaders" / "terrain.gdshader").read_text(encoding="utf-8")
    terrain_gd = (ADDON_DIR / "terrain.gd").read_text(encoding="utf-8")
    uniforms = set(re.findall(r"uniform\s+\w+\s+(\w+)", shader))
    pushed = set(re.findall(r'set_shader_parameter\(&"(\w+)"', terrain_gd))
    assert pushed <= uniforms, f"pushed unknown uniforms: {pushed - uniforms}"
    assert "aaa_terrain" not in PROJECT_GODOT.read_text(encoding="utf-8")
    assert (SLICE_DIR / "terrain.tscn").is_file() and (SLICE_DIR / "terrain_demo.gd").is_file()


# --- Godot headless verification & 40 m/s benchmark -----------------------------------------------------------------


@pytest.fixture(scope="module")
def report(tmp_path_factory: pytest.TempPathFactory) -> dict[str, Any]:
    out = tmp_path_factory.mktemp("terrain")
    with pytest.MonkeyPatch.context() as patch:
        patch.setenv("AAA_ROOT", str(Path(__file__).resolve().parents[1]))
        patch.setenv("AAA_ARTIFACTS", str(out))
        platform = Platform(Settings.load())
    lines = platform.build("res://addons/aaa_terrain/terrain_check.gd", [str(out)])["lines"]
    marker = "BUILD TERRAIN "
    parsed: dict[str, Any] = json.loads(next(line for line in lines if line.startswith(marker))[len(marker) :])
    print(json.dumps(parsed, indent=2))
    return parsed


@pytest.mark.godot
def test_bilinear_heights_and_normals_match_hand_math(report: dict[str, Any]) -> None:
    b = report["bilinear"]
    assert [b["grid_3_5"], b["grid_4_5"], b["grid_3_6"], b["grid_4_6"]] == pytest.approx([1.0, 3.0, 5.0, 9.0])
    assert b["sub_325_575"] == pytest.approx(_hand_bilinear(1.0, 3.0, 5.0, 9.0, 0.25, 0.75), abs=1e-5)
    assert b["sub_350_550"] == pytest.approx(_hand_bilinear(1.0, 3.0, 5.0, 9.0, 0.5, 0.5), abs=1e-5)
    assert b["normal_mid"] == pytest.approx(list(_hand_normal(1.0, 3.0, 5.0, 9.0, 0.5, 0.5)), abs=1e-4)
    assert b["normal_sub"] == pytest.approx(list(_hand_normal(1.0, 3.0, 5.0, 9.0, 0.25, 0.75)), abs=1e-4)
    assert b["border_plane_h"] == pytest.approx(0.3 * 16.25 - 0.5 * 10.75 + 2.0, abs=1e-5)
    plane_n = (-0.3, 1.0, 0.5)
    plen = math.sqrt(sum(c * c for c in plane_n))
    assert b["border_plane_n"] == pytest.approx([c / plen for c in plane_n], abs=1e-4)
    assert b["oob_is_nan"]


@pytest.mark.godot
def test_clipmap_zero_cracks_snapping_and_counts(report: dict[str, Any]) -> None:
    c = report["clipmap"]
    assert c["draw_calls"] == 1 and c["shared_meshes"] == 1
    assert c["levels"] == 8 and c["max_instances"] == 625 and c["max_triangles"] == 80_000
    assert 0 < c["visible_instances"] <= c["max_instances"]
    assert c["triangles"] == c["visible_instances"] * 128
    assert not c["tiny_move_updated"] and c["big_move_updated"]
    assert c["max_seam_crack_m"] == pytest.approx(0.0, abs=1e-6)
    assert c["min_outer_alpha"] == pytest.approx(1.0) and c["max_inner_alpha"] == pytest.approx(0.0)


@pytest.mark.godot
def test_import_16bit_png_and_exr_with_scale(report: dict[str, Any]) -> None:
    imp = report["import"]
    assert imp["png_err"] == 0 and imp["exr_save_err"] == 0 and imp["exr_err"] == 0
    expected_png = [v / 65535.0 * 655.35 - 10.0 for v in (0, 1000, 1001, 32768, 65535)]
    assert imp["png_samples"] == pytest.approx(expected_png, abs=1e-4)
    assert imp["png_samples"][2] - imp["png_samples"][1] == pytest.approx(0.01, abs=1e-4), "must preserve 16-bit step"
    expected_exr = [-0.5 * 20 + 5, 0.25 * 20 + 5, 1.75 * 20 + 5, 4.125 * 20 + 5, (0.25 + 2.0) * 20 + 5]
    assert imp["exr_samples"] == pytest.approx(expected_exr, abs=1e-4)


@pytest.mark.godot
def test_rectangle_edits_touch_only_concerned_tiles_and_undo(report: dict[str, Any]) -> None:
    e = report["edits"]
    assert e["raise_tiles"] == [[1, 1]] and e["other_unchanged"]
    assert e["raise_after"] - e["raise_before"] == pytest.approx(5.0, abs=1e-5)
    assert e["raise_undone"] == pytest.approx(e["raise_before"], abs=1e-5)
    assert e["stamp_tiles"] == [[1, 1], [2, 1]]
    assert e["stamp_delta"] == pytest.approx(5.0, abs=1e-5) and e["stamp_undone"]
    assert e["flatten_after"] == pytest.approx(22.5, abs=1e-5) and e["flatten_undone"]
    # Smoothing a +9 m spike at center of 3x3 average reduces it by 8/9 * 9 = 8 m -> +1 m above base.
    assert e["smooth_before"] - e["smooth_after"] == pytest.approx(8.0, abs=1e-4) and e["smooth_undone"]
    assert e["paint_tiles"] == [[1, 1]]
    assert e["paint_layer5"] == pytest.approx(0.8, abs=0.01)
    assert e["paint_sum"] == pytest.approx(1.0, abs=0.01) and e["paint_undone_err"] < 1e-4
    assert e["hole_on"] and e["hole_nan"] and not e["hole_off"]


@pytest.mark.godot
def test_localized_collision_within_1mm_and_holes(report: dict[str, Any]) -> None:
    col = report["collision"]
    assert col["col_no_body"] == 0 and 1 <= col["col_with_body"] <= 16
    assert 1 <= col["col_after_move"] <= 16 and col["col_after_remove"] == 0
    assert col["ray_hits"] == col["ray_total"]
    assert col["max_error_mm"] < 1.0, f"collision deviated by {col['max_error_mm']} mm"
    assert not col["hole_ray_hit"] and col["undone_ray_hit"]


@pytest.mark.godot
def test_40ms_drive_budget_cpu_memory_and_example_scene(report: dict[str, Any]) -> None:
    d = report["drive_40ms"]
    assert d["distance_m"] > 1500.0
    assert d["peak_loads_in_frame"] <= d["budget"] and d["peak_unloads_in_frame"] <= d["budget"]
    assert d["total_loads"] > 40 and d["total_unloads"] > 30, "tiles must stream in and drop during the drive"
    assert d["peak_loaded_tiles"] <= 128 and d["collision_tiles"] <= 16
    assert d["idle_median_ms"] < 0.2
    assert d["drive_median_ms"] < 2.0
    assert d["cpu_tile_mb"] + d["gpu_pool_mb"] < 64.0
    ex = report["example_scene"]
    assert ex["loaded"] and ex["size_x"] == 4096.0 and ex["size_z"] == 4096.0
    assert ex["draw_calls"] == 1 and ex["hole_present"] and ex["collision_tiles"] >= 1
    assert report["orphans_added"] == 0
