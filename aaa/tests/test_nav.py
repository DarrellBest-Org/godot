"""Tiled dynamic navmesh rebuilds on destruction (G15: addons/aaa_nav/nav_tiles.gd)."""

from __future__ import annotations

import json
import math
from pathlib import Path
from typing import Any

import pytest

from aaa_platform.config import Settings
from aaa_platform.service import Platform

ROOT = Path(__file__).resolve().parents[1]
ADDON_DIR = ROOT / "game" / "addons" / "aaa_nav"
NAV_TILES_GD = ADDON_DIR / "nav_tiles.gd"
NAV_CHECK_GD = ADDON_DIR / "nav_check.gd"

# Desktop 2020 single-core limits from the G15 task spec; CI/test assertions allow 2x headroom.
TILE_LIMIT_MS = 50.0
MAIN_THREAD_LIMIT_MS = 0.5
MEMORY_LIMIT_BYTES = 16 * 1024 * 1024


def _run_nav_check(settings: Settings) -> tuple[list[str], dict[str, Any]]:
    lines = Platform(settings).build("res://addons/aaa_nav/nav_check.gd")["lines"]
    line = next(entry for entry in lines if entry.startswith("BUILD NAV "))
    return lines, dict(json.loads(line[len("BUILD NAV ") :]))


def test_addon_structure_game_agnostic_and_zero_autoload() -> None:
    """Verifies addon layout, zero autoload cost when unused, spatial query path, and COMMANDS.md docs."""
    assert NAV_TILES_GD.is_file() and NAV_CHECK_GD.is_file()
    project_cfg = (ROOT / "game" / "project.godot").read_text(encoding="utf-8")
    assert "aaa_nav" not in project_cfg, "aaa_nav must not register an autoload or run when unused"

    for path in (NAV_TILES_GD, NAV_CHECK_GD):
        src = path.read_text(encoding="utf-8")
        low = src.lower()
        assert "city-of-no-angels" not in low and "cona" not in low, path
        assert "TODO" not in src and "FIXME" not in src, path

    nav_src = NAV_TILES_GD.read_text(encoding="utf-8")
    assert "class_name AaaNavTiles" in nav_src
    assert "func _enter_tree()" in nav_src
    assert "intersect_shape(" in nav_src
    assert "bake_from_source_geometry_data_async" in nav_src
    assert "func mark_dirty(" in nav_src
    assert "func make_top_view_camera(" in nav_src

    commands_md = (ROOT / "docs" / "COMMANDS.md").read_text(encoding="utf-8")
    assert "addons/aaa_nav" in commands_md and "AaaNavTiles" in commands_md


def test_arena_tile_geometry_math() -> None:
    """Independently verifies the analytic 48 m x 48 m / 16 m tile coordinates used by nav_check.gd."""
    origin_x, origin_z, tile_size = -24.0, -24.0, 16.0

    def to_cell(x: float, z: float) -> tuple[int, int]:
        return (math.floor((x - origin_x) / tile_size), math.floor((z - origin_z) / tile_size))

    assert to_cell(-24.0, -24.0) == (0, 0)
    assert to_cell(24.0 - 1e-4, 24.0 - 1e-4) == (2, 2)
    assert to_cell(0.0, 0.0) == (1, 1)
    assert to_cell(-14.0, 0.0) == (0, 1)
    assert to_cell(14.0, 0.0) == (2, 1)


@pytest.mark.godot
def test_nav_tiles_destruction_blocking_merge_and_safety(settings: Settings) -> None:
    """Runs headless nav_check.gd and checks destruction, frozen held chunks, blocking, untouched tiles,
    50-box merge, O(tile) spatial culling over 400 static bodies, lifecycle/re-enter/sync-cancel/region-free/
    non-finite-AABB regressions, free mid-bake, determinism, debug overlay, idle cost, and CPU/tile/memory limits."""
    lines, report = _run_nav_check(settings)
    joined = "\n".join(lines)
    assert "SCRIPT ERROR" not in joined, joined
    assert "null instance" not in joined.lower(), joined

    # 1. Pure GDScript AABB merge and 3D convex hull triangulation checks.
    mu = report["merge_unit"]
    assert mu["one_cluster_count"] == 1 and mu["one_cluster_exact"] is True, mu
    assert mu["two_clusters_count"] == 2 and mu["two_clusters_exact"] is True, mu
    hu = report["hull_unit"]
    assert hu["cube_tris"] == 12 and hu["cube_volume"] == pytest.approx(1.0, abs=1e-4), hu
    assert hu["wedge_tris"] == 8 and hu["wedge_volume"] == pytest.approx(0.5, abs=1e-4), hu
    assert hu["prism_tris"] == 20 and hu["prism_volume"] == pytest.approx(0.75, abs=1e-4), hu

    # 1b. Region, polygon, and edge-connection diagnostics: arena without any wall vs arena with wall broken away.
    rdiag = report["region_diag"]
    for key in ("no_wall", "wall_gone"):
        case = rdiag[key]
        msg = json.dumps(case, sort_keys=True)
        assert case["all_same_map"] is True and case["all_edge_connections"] is True, msg
        assert case["all_non_empty"] is True and len(case["regions"]) == 9, msg
        assert case["center"]["polys"] > 0 and case["center"]["connections_count"] >= 4, msg
        assert case["path_end_x"] > 13.0, msg
    assert rdiag["wall_gone"]["center"]["rebuild_count"] == 2, json.dumps(rdiag["wall_gone"], sort_keys=True)

    # 2. Arena setup, idle zero-cost, and wall-break -> path opens -> untouched tiles keep exact NavigationMesh.
    arena = report["arena"]
    assert arena["tile_count"] == 9 and arena["all_tiles_baked"] is True, arena
    assert arena["watched_fracture_count"] == 1 and arena["idle_initial"] is True, arena
    assert arena["reachable_before"] is False and arena["final_x_before"] < -0.1, arena

    assert arena["wall_spawned"] > 0
    assert arena["reachable_after_break"] is True, arena
    assert arena["final_x_after_break"] > 13.0 and arena["map_path_end_x_after_break"] > 13.0, arena
    assert arena["path_points_after_break"] >= 2 and abs(arena["crossing_z"]) < 2.5, arena
    assert arena["changed_after_break"] == ["1,1"] and arena["untouched_after_break"] == 8, arena
    assert arena["idle_after_break"] is True, arena

    # 3. Blocking the hole takes the path away again; untouched tiles still hold their original meshes.
    assert arena["reachable_after_block"] is False and arena["final_x_after_block"] < -0.5, arena
    assert arena["changed_after_block"] == ["1,1"] and arena["center_rebuilds_after_block"] == 3, arena
    assert arena["untouched_after_block"] == 8 and arena["idle_after_block"] is True, arena

    # 4. 50 dirty boxes in one frame merge into 2 clusters and rebuild only tiles (0, 0) and (2, 2).
    assert arena["merge50_raw_boxes"] == 50 and arena["merge50_merged_boxes"] == 2, arena
    assert arena["merge50_changed_cells"] == ["0,0", "2,2"] and arena["merge50_untouched"] == 7, arena
    assert arena["idle_after_50"] is True, arena

    # 5. Debug overlay and top-view camera.
    assert arena["debug_nodes_on"] == 11 and arena["debug_nodes_off"] == 0 and arena["top_cam_ok"] is True, arena

    # 6. Partial break (`hold_radius = 3.2`): hole opens (> 1.75 m physical clearance) while frozen held flanks block.
    held = report["held_chunks"]
    held_json = json.dumps(held, sort_keys=True)
    assert held["held_count"] > 0 and held["physical_hole_width_m"] > 1.75, held_json
    assert held["center_rebuilds"] == 2 and held["center_iter_after"] > held["center_iter_before"], held_json
    assert held["hole_end_x"] > 13.0 and abs(held["hole_crossing_z"]) < 3.4, held_json
    assert held["flank_end_x"] > 3.0 and abs(held["flank_crossing_z"]) < 3.4, (
        "frozen held chunks at z=4.8 must force path to detour through the central hole: " + held_json
    )

    # 7. Fault 3: O(colliders in tile) spatial query ignores 400 distant static bodies.
    cluttered = report["cluttered"]
    assert cluttered["world_static_bodies"] >= 400, cluttered
    assert 0 < cluttered["parsed_bodies"] < 32, cluttered
    assert float(cluttered["main_ms"]) <= MAIN_THREAD_LIMIT_MS * 2.0, cluttered
    assert float(cluttered["tile_ms"]) <= TILE_LIMIT_MS * 2.0, cluttered

    # 8. Faults 1, 2, 4, 5, 6 regressions.
    edge = report["edge_cases"]
    assert edge["nan_rejected"] and edge["inf_rejected"] and edge["huge_rejected"], edge
    assert edge["debug_with_preenabled"] == 2, edge
    assert edge["busy_spin_in_flight"] == 1 and edge["busy_spin_queued"] == 8, edge
    assert edge["busy_spin_processing"] is False, "must disable _process while waiting for worker slots"
    assert edge["watched_after_reenter"] == 1 and edge["tile0_unwedged"] and edge["center_rebuilt_after_reenter"], edge
    assert edge["had_in_flight_before_sync"] is True, edge
    assert edge["stale_overwrites"] == 0 and edge["sync_counts_kept"] == 9 and edge["sync_idle_ok"] is True, edge
    assert edge["invalid_dirty_ignored"] is True and edge["huge_tile_count"] == 9, edge
    assert float(edge["huge_flush_ms"]) < 10.0, edge
    assert edge["region_freed_ok"] is True, edge

    # 9. Freeing AaaNavTiles mid-bake (both queue_free and immediate free) is safe with zero orphan leaks.
    mid = report["free_mid_bake"]
    assert mid["rounds"] == 6 and mid["seen_in_flight"] >= 1, mid
    assert mid["orphans_delta"] == 0 and mid["mem_delta_bytes"] < MEMORY_LIMIT_BYTES, mid

    # 10. Determinism.
    det = report["determinism"]
    assert det["equal"] is True and len(det["hash_a"]) == 64, det

    # 11. Cost limits (2x desktop headroom: tile <= 100 ms, main thread <= 1.0 ms, memory < 16 MB).
    tile_ms = float(report["tile_ms"])
    cpu_ms = float(report["cpu_ms"])
    mem_bytes = int(report["memory_bytes"])
    print(
        f"aaa_nav 16m tile (incl. 400-body world): tile_ms={tile_ms:.2f} (limit {TILE_LIMIT_MS:.0f}), "
        f"cpu_ms={cpu_ms:.3f} (limit {MAIN_THREAD_LIMIT_MS:.1f}), "
        f"parsed={cluttered['parsed_bodies']}/{cluttered['world_static_bodies']}, "
        f"memory={mem_bytes / 1048576.0:.2f} MB"
    )
    assert tile_ms <= TILE_LIMIT_MS * 2.0, report
    assert cpu_ms <= MAIN_THREAD_LIMIT_MS * 2.0, report
    assert mem_bytes < MEMORY_LIMIT_BYTES, report
