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


def _merge_boxes_py(
    boxes: list[tuple[float, float, float, float]], gap: float = 1e-4
) -> list[tuple[float, float, float, float]]:
    """Independent reference 2D AABB fixed-point merger to cross-check the GDScript merging geometry."""
    result: list[tuple[float, float, float, float]] = []
    for box in boxes:
        x0, z0, x1, z1 = box
        changed = True
        while changed:
            changed = False
            for idx in range(len(result) - 1, -1, -1):
                ox0, oz0, ox1, oz1 = result[idx]
                if not (x0 - gap >= ox1 or x1 + gap <= ox0 or z0 - gap >= oz1 or z1 + gap <= oz0):
                    x0, z0 = min(x0, ox0), min(z0, oz0)
                    x1, z1 = max(x1, ox1), max(z1, oz1)
                    result.pop(idx)
                    changed = True
        result.append((x0, z0, x1, z1))
    return result


def test_addon_structure_game_agnostic_and_zero_autoload() -> None:
    """Verifies addon layout, zero autoload cost when unused, game-agnostic code, and COMMANDS.md docs."""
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
    assert "set_process(false)" in nav_src
    assert "bake_from_source_geometry_data_async" in nav_src
    assert "func mark_dirty(" in nav_src
    assert "func make_top_view_camera(" in nav_src

    commands_md = (ROOT / "docs" / "COMMANDS.md").read_text(encoding="utf-8")
    assert "addons/aaa_nav" in commands_md and "AaaNavTiles" in commands_md


def test_tile_grid_and_dirty_box_merge_invariants() -> None:
    """Independently checks tile cell bounds and 50-box fixed-point AABB merging math."""
    origin_x, origin_z, tile_size = -24.0, -24.0, 16.0

    def to_cell(x: float, z: float) -> tuple[int, int]:
        return (math.floor((x - origin_x) / tile_size), math.floor((z - origin_z) / tile_size))

    # Exact 48 m x 48 m arena with 16 m tiles yields 3 x 3 = 9 tiles with center (1, 1) on [-8, +8]^2.
    min_c = to_cell(-24.0, -24.0)
    max_c = to_cell(24.0 - 1e-4, 24.0 - 1e-4)
    assert min_c == (0, 0) and max_c == (2, 2)
    assert to_cell(0.0, 0.0) == (1, 1)
    assert to_cell(-14.0, 0.0) == (0, 1)
    assert to_cell(14.0, 0.0) == (2, 1)

    # 50 boxes in 2 disjoint clusters (30 + 20) inside tiles (0, 0) and (2, 2) merge into exact 2 boxes.
    boxes: list[tuple[float, float, float, float]] = []
    for i in range(30):
        x0, z0 = -18.0 + i * 0.12, -18.0 + (i % 5) * 0.2
        boxes.append((x0 - 0.75, z0 - 0.75, x0 + 0.8 + 0.75, z0 + 0.8 + 0.75))
    for i in range(20):
        x0, z0 = 14.0 + i * 0.12, 14.0 + (i % 4) * 0.2
        boxes.append((x0 - 0.75, z0 - 0.75, x0 + 0.8 + 0.75, z0 + 0.8 + 0.75))
    merged = _merge_boxes_py(boxes)
    assert len(merged) == 2
    touched = {to_cell(b[0], b[1]) for b in merged} | {to_cell(b[2] - 1e-4, b[3] - 1e-4) for b in merged}
    assert touched == {(0, 0), (2, 2)}


@pytest.mark.godot
def test_nav_tiles_destruction_blocking_merge_and_safety(settings: Settings) -> None:
    """Runs headless nav_check.gd and checks destruction, blocking, untouched tiles, 50-box merge, free mid-bake,
    determinism, debug overlay, idle cost, and CPU/tile/memory limits."""
    lines, report = _run_nav_check(settings)
    joined = "\n".join(lines)
    assert "SCRIPT ERROR" not in joined, joined
    assert "null instance" not in joined.lower(), joined

    # 1. Pure AABB merge check.
    mu = report["merge_unit"]
    assert mu["one_cluster_count"] == 1 and mu["one_cluster_exact"] is True, mu
    assert mu["two_clusters_count"] == 2 and mu["two_clusters_exact"] is True, mu

    # 2. Arena setup, idle zero-cost, and wall-break -> path opens -> untouched tiles unchanged.
    arena = report["arena"]
    assert arena["tile_count"] == 9 and arena["all_tiles_baked"] is True, arena
    assert arena["watched_fracture_count"] == 1, arena
    assert arena["idle_initial"] is True, "idle AaaNavTiles must disable _process and allocate no debug nodes"
    assert arena["reachable_before"] is False and arena["final_x_before"] < -0.1, arena

    assert arena["wall_spawned"] > 0
    assert arena["reachable_after_break"] is True, arena
    assert arena["final_x_after_break"] > 13.0 and arena["map_path_end_x_after_break"] > 13.0, arena
    assert arena["path_points_after_break"] >= 2 and abs(arena["crossing_z"]) < 2.5, arena
    assert arena["changed_after_break"] == ["1,1"], arena
    assert arena["untouched_after_break"] == 8, "all 8 untouched tiles must keep their exact NavigationMesh"
    assert arena["idle_after_break"] is True, arena

    # 3. Blocking the hole takes the path away again; untouched tiles still hold their original meshes.
    assert arena["reachable_after_block"] is False and arena["final_x_after_block"] < -0.5, arena
    assert arena["changed_after_block"] == ["1,1"] and arena["center_rebuilds_after_block"] == 3, arena
    assert arena["untouched_after_block"] == 8, arena
    assert arena["idle_after_block"] is True, arena

    # 4. 50 dirty boxes in one frame merge into 2 clusters and rebuild only tiles (0, 0) and (2, 2).
    assert arena["merge50_raw_boxes"] == 50 and arena["merge50_merged_boxes"] == 2, arena
    assert arena["merge50_changed_cells"] == ["0,0", "2,2"], arena
    assert arena["merge50_untouched"] == 7, arena
    assert arena["idle_after_50"] is True, arena

    # 5. Debug overlay and top-view camera.
    assert arena["debug_nodes_on"] == 11 and arena["debug_nodes_off"] == 0 and arena["top_cam_ok"] is True, arena

    # 6. Freeing AaaNavTiles mid-bake (both queue_free and immediate free) is safe with zero orphan leaks.
    mid = report["free_mid_bake"]
    assert mid["rounds"] == 6 and mid["seen_in_flight"] >= 1, mid
    assert mid["orphans_delta"] == 0 and mid["mem_delta_bytes"] < MEMORY_LIMIT_BYTES, mid

    # 7. Determinism.
    det = report["determinism"]
    assert det["equal"] is True and len(det["hash_a"]) == 64, det

    # 8. Cost limits (2x desktop headroom: tile <= 100 ms, main thread <= 1.0 ms, memory < 16 MB).
    tile_ms = float(report["tile_ms"])
    cpu_ms = float(report["cpu_ms"])
    mem_bytes = int(report["memory_bytes"])
    print(
        f"aaa_nav 16m tile: tile_ms={tile_ms:.2f} (limit {TILE_LIMIT_MS:.0f}), "
        f"cpu_ms={cpu_ms:.3f} (limit {MAIN_THREAD_LIMIT_MS:.1f}), "
        f"memory={mem_bytes / 1048576.0:.2f} MB"
    )
    assert tile_ms <= TILE_LIMIT_MS * 2.0, report
    assert cpu_ms <= MAIN_THREAD_LIMIT_MS * 2.0, report
    assert mem_bytes < MEMORY_LIMIT_BYTES, report
