"""Rule-based procedural placement graph (addons/aaa_pcg): headless checks against independent maths and a
rendered before/after shot of a 60 m neglected street."""

from __future__ import annotations

import itertools
import json
import math
import os
import shutil
from pathlib import Path
from typing import Any

import numpy as np
import pytest
from PIL import Image

from aaa_platform.config import Settings
from aaa_platform.service import Platform

SCRIPT = "res://addons/aaa_pcg/pcg_check.gd"
STREET_SCRIPT = "res://addons/aaa_pcg/pcg_street_check.gd"


def _run_pcg(settings: Settings, args: list[str] | None = None) -> tuple[dict[str, Any], str]:
    result = Platform(settings).build(SCRIPT, args)
    payload = next(line for line in result["lines"] if line.startswith("BUILD PCG "))[len("BUILD PCG ") :]
    parsed: dict[str, Any] = json.loads(payload)
    log_text = Path(result["log"]).read_text(encoding="utf-8", errors="replace") if result.get("log") else ""
    return parsed, log_text


def _save_keep_pictures(src_dir: Path, names: tuple[str, ...]) -> Path | None:
    keep = os.environ.get("AAA_KEEP_PICTURES")
    if not keep:
        return None
    dest = Path(keep)
    dest.mkdir(parents=True, exist_ok=True)
    for name in names:
        shutil.copy2(src_dir / name, dest / name)
    return dest


def _hill_height(x: float, z: float) -> float:
    return 3.0 * math.sin(x * 0.15) * math.cos(z * 0.12)


def _hill_slope_deg(x: float, z: float) -> float:
    dhx = 0.45 * math.cos(x * 0.15) * math.cos(z * 0.12)
    dhz = -0.36 * math.sin(x * 0.15) * math.sin(z * 0.12)
    ny = 1.0 / math.sqrt(1.0 + dhx * dhx + dhz * dhz)
    return math.degrees(math.acos(ny))


def _in_l_polygon(x: float, z: float) -> bool:
    """Exact independent check for the concave L polygon [(5,5),(25,5),(25,15),(15,15),(15,30),(5,30)]."""
    return (5.0 <= x <= 25.0 and 5.0 <= z <= 15.0) or (5.0 <= x <= 15.0 and 15.0 <= z <= 30.0)


def _dist_to_polyline(x: float, z: float, segments: list[tuple[tuple[float, float], tuple[float, float]]]) -> float:
    best = math.inf
    for (ax, az), (bx, bz) in segments:
        abx, abz = bx - ax, bz - az
        l2 = abx * abx + abz * abz
        t = max(0.0, min(1.0, ((x - ax) * abx + (z - az) * abz) / l2)) if l2 > 0.0 else 0.0
        best = min(best, math.hypot(x - (ax + abx * t), z - (az + abz * t)))
    return best


def test_keep_pictures_copies_files_only_when_env_is_set(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    src = tmp_path / "src"
    src.mkdir()
    for name, body in (("before.png", b"a"), ("after.png", b"b")):
        (src / name).write_bytes(body)
    monkeypatch.delenv("AAA_KEEP_PICTURES", raising=False)
    assert _save_keep_pictures(src, ("before.png", "after.png")) is None
    dest = tmp_path / "kept"
    monkeypatch.setenv("AAA_KEEP_PICTURES", str(dest))
    assert _save_keep_pictures(src, ("before.png", "after.png")) == dest
    assert (dest / "before.png").read_bytes() == b"a" and (dest / "after.png").read_bytes() == b"b"


def _wall_distance(x: float, z: float, outline: list[tuple[float, float]]) -> float:
    return _dist_to_polyline(x, z, list(itertools.pairwise([*outline, outline[0]])))


def _assert_footprints(found: dict[str, Any]) -> None:
    """An L (0..20 x 0..10 and 0..8 x 0..24), a house touching its east wall, the L mirrored at x = -5, and a spike."""
    outlines = [[(x, z) for x, z in outline] for outline in found["outlines"]]
    places = {}
    for part in ("WALLS", "OUTER_CORNERS", "INNER_CORNERS", "ENTRANCES"):
        assert found[part]["tiled_same"] and found[part]["unique"], part
        rows = found[part]["points"]
        places[part] = {(round(x, 3), round(z, 3)): (round(ax, 3), round(az, 3)) for x, _y, z, ax, az in rows}
        for x, y, z, ahead_x, ahead_z in rows:
            assert y == pytest.approx(_hill_height(x, z), abs=1e-3)
            near = min(_wall_distance(x, z, outline) for outline in outlines)
            farther = min(_wall_distance(x + 0.1 * ahead_x, z + 0.1 * ahead_z, outline) for outline in outlines)
            if part == "WALLS":
                assert near == pytest.approx(0.4, abs=1e-3) and farther == pytest.approx(0.5, abs=1e-3), (x, z)
            assert near >= 0.4 - 1e-3, (part, x, z)

    # The L's south wall is 20 m: from 1 m to 19 m every 2 m, but none within 1.5 m of the entrance in the middle.
    south = [1.0, 3.0, 5.0, 7.0, 13.0, 15.0, 17.0, 19.0]
    walls = places["WALLS"]
    assert sorted(x for x, z in walls if z == -0.4 and x < 20) == [-10 - x for x in reversed(south)] + south
    # Its east wall is inside the neighbour, whose own west wall is free only where it sticks out.
    between = {at: walls[at] for at in walls if 19 < at[0] < 21}
    assert between == {(19.6, -1.0): (-1.0, 0.0), (19.6, 11.0): (-1.0, 0.0)}
    # 12 m of the L's inner wall face +z, and both directions of drawing give the mirror image.
    assert [walls[at] for at in walls if at[1] == 10.4 and 8 < at[0] < 20] == [(0.0, 1.0)] * 6
    of_l = {at for at in walls if 0 - 1 < at[0] < 19.5 and at[1] < 25}
    assert {(round(-10 - x, 3), z) for x, z in of_l} == {at for at in walls if -30 <= at[0] < -9 + 1e-6}

    half = round(math.sqrt(0.5), 3)
    assert places["INNER_CORNERS"] == {(8.4, 10.4): (half, half), (-18.4, 10.4): (-half, half)}
    corners = places["OUTER_CORNERS"]
    assert corners[(-0.4, -0.4)] == (-half, -half) and corners[(8.4, 24.4)] == (half, half)
    assert (20.4, -0.4) not in corners and (20.4, 10.4) not in corners, "inside the neighbour"
    # The spike's 5.7 degree tip: along its bisector, no farther than four offsets.
    tip = [at for at in corners if 37 < at[0] < 40]
    assert len(tip) == 1 and math.hypot(tip[0][0] - 40, tip[0][1]) == pytest.approx(1.6, abs=2e-3)
    assert set(places["ENTRANCES"]) == {(8.5, -0.4), (11.5, -0.4), (-18.5, -0.4), (-21.5, -0.4)}
    assert set(places["ENTRANCES"].values()) <= {(0.0, -1.0), (-0.0, -1.0)}

    cases = {label: [[round(x, 3), round(z, 3)] for x, z in case["points"]] for label, case in found["cases"].items()}
    assert all(case["tiled_same"] for case in found["cases"].values()), found["cases"]
    assert cases["door_by_corner"] == [[7.0, -0.5]], "the other side would be past the end of the wall"
    assert sorted(cases["two_doors"]) == [[3.5, -0.5], [8.0, -0.5]], "not in front of the other door"
    # Between houses 0.6 m apart there is no room; each has three walls of 10 m left, with 3 points each.
    assert len(cases["narrow_gap"]) == 18 and not [x for x, _z in cases["narrow_gap"] if 10 < x < 10.6]
    assert sorted(cases["terrace"]) == [[-0.5, -0.5], [-0.5, 8.5], [20.5, -0.5], [20.5, 8.5]], "one flat front"
    front = sorted(x for x, z in cases["door_at_vertex"] if z == -0.5)
    assert front == [0.0, 2.0, 4.0, 6.0, 14.0, 16.0, 18.0, 20.0], "one wall of 20 m, though it has a vertex half-way"
    assert len(cases["tower_36"]) == 12, "25.1 m all the way round, every 2 m"
    assert all(math.hypot(x, z) == pytest.approx(4.5, abs=0.03) for x, z in cases["tower_36"])
    assert len(cases["tower_24"]) == 24
    assert len(cases["far"]) == 2 * 10 + 2 * 5, "100 km from the origin"

    errors = found["errors"]
    assert all("entrances[0]" in error for error in errors[:3]), errors
    assert "repeats vertex 3" in errors[3] and "offset" in errors[4], errors


@pytest.mark.godot
def test_pcg_graph_rules_determinism_cells_edits_and_1km2_district(settings: Settings) -> None:
    report, log_text = _run_pcg(settings, ["seed=42"])

    # 1. Validation errors: cycle, missing input, wrong port type and wrong node Resource type all name the node.
    errors = report["errors"]
    assert not errors["cycle"]["ok"] and "cycle_a" in errors["cycle"]["error"] and "Cycle" in errors["cycle"]["error"]
    miss_err = errors["missing"]["error"]
    assert not errors["missing"]["ok"] and "slope_bad" in miss_err and "ghost_src" in miss_err
    port_err = errors["wrong_port"]["error"]
    assert not errors["wrong_port"]["ok"] and "after_sink" in port_err and "mesh_sink" in port_err
    assert not errors["wrong_node"]["ok"] and "bad_box" in errors["wrong_node"]["error"]

    # 2. Ground interface: flat plane, Callable (finite-difference normal), and physics raycast on a 20 deg ramp.
    ground = report["ground"]
    assert ground["flat"][0] == pytest.approx(2.5) and np.allclose(ground["flat"][1], [0.0, 1.0, 0.0], atol=1e-5)
    assert ground["callable_fd"][0] == pytest.approx(_hill_height(4.0, 6.0), abs=1e-4)
    dhx = 0.45 * math.cos(4.0 * 0.15) * math.cos(6.0 * 0.12)
    dhz = -0.36 * math.sin(4.0 * 0.15) * math.sin(6.0 * 0.12)
    expected_n = np.array([-dhx, 1.0, -dhz]) / math.sqrt(1.0 + dhx * dhx + dhz * dhz)
    assert np.allclose(ground["callable_fd"][1], expected_n, atol=1e-3)
    rad20 = math.radians(20.0)
    ramp_n = [0.0, math.cos(rad20), math.sin(rad20)]
    for key, z_pos in (("physics_a", 0.0), ("physics_b", 3.0)):
        expected_y = 5.0 + (0.1 - z_pos * math.sin(rad20)) / math.cos(rad20)
        assert ground[key][0] == pytest.approx(expected_y, abs=5e-3), (key, ground[key])
        assert np.allclose(ground[key][1], ramp_n, atol=5e-3), (key, ground[key])
    assert ground["physics_miss"] is True

    # 3. Poisson disk: minimum distance holds over all pairs, with realistic packing density.
    pois = np.asarray(report["poisson"]["points"], dtype=np.float64)
    min_d = float(report["poisson"]["min_distance"])
    assert len(pois) >= 120, f"expected dense Poisson packing over 40x40 m, got {len(pois)}"
    diffs = pois[:, None, :] - pois[None, :, :]
    dists = np.hypot(diffs[..., 0], diffs[..., 1])
    np.fill_diagonal(dists, np.inf)
    assert float(dists.min()) >= min_d - 1e-4

    # 4. Slope, height, concave polygon, path distance, point distance, noise and density filters by independent maths.
    filt = report["filters"]
    all_pts = [(pid, float(x), float(y), float(z)) for pid, x, y, z in filt["all"]]
    assert len(all_pts) == 400
    all_ids = {pid for pid, *_ in all_pts}
    assert set(filt["slope"]) == {pid for pid, x, _y, z in all_pts if 8.0 <= _hill_slope_deg(x, z) <= 20.0}
    assert set(filt["height"]) == {pid for pid, _x, y, _z in all_pts if -1.0 <= y <= 1.5}
    expected_in = {pid for pid, x, _y, z in all_pts if _in_l_polygon(x, z)}
    assert set(filt["poly_in"]) == expected_in and set(filt["poly_out"]) == all_ids - expected_in
    segs = [((2.0, 20.0), (20.0, 20.0)), ((20.0, 20.0), (20.0, 38.0))]
    assert set(filt["path"]) == {pid for pid, x, _y, z in all_pts if 3.0 <= _dist_to_polyline(x, z, segs) <= 10.0}
    anchors = np.asarray(filt["anchors"], dtype=np.float64)
    expected_away = {
        pid for pid, x, _y, z in all_pts if float(np.hypot(anchors[:, 0] - x, anchors[:, 1] - z).min()) >= 4.0
    }
    assert set(filt["away"]) == expected_away
    assert 0 < filt["noise_count"] < len(all_pts) and 0 < filt["density_count"] < len(all_pts)

    # 5. Curve3D source (offset & BOTH sides) + Transform (align to normal, yaw, scale, offset).
    ct = report["curve_transform"]
    assert ct["count"] == 10
    expected_coords = {(sx, 2.5, -5.0 * k) for k in range(5) for sx in (-2.0, 2.0)}
    actual_coords = {(round(p[0], 3), round(p[1], 3), round(p[2], 3)) for p in ct["coords"]}
    assert actual_coords == expected_coords
    rad25 = math.radians(25.0)
    assert np.allclose(ct["basis_y"], [0.0, math.cos(rad25), math.sin(rad25)], atol=1e-4)
    assert np.allclose(ct["basis_z"], [1.0, 0.0, 0.0], atol=1e-4)
    assert np.allclose(ct["scale"], [2.0, 2.0, 2.0], atol=1e-4)

    _assert_footprints(report["footprints"])

    # 6. Merge + self-pruning by footprint radius with priority: no pair overlaps, high priority survives, exact.
    pm = report["prune_merge"]
    kept = pm["kept"]
    assert pm["inexact"] is False and len(kept) > pm["hi_count"] > 0
    kept_hi = [p for p in kept if p[3] == 10.0]
    assert len(kept_hi) == pm["hi_count"], "non-overlapping high-priority points all survive"
    for i, (x1, z1, r1, _p1) in enumerate(kept):
        for x2, z2, r2, _p2 in kept[:i]:
            assert math.hypot(x1 - x2, z1 - z2) >= (r1 + r2) - 1e-4

    # 7. Inexact self-pruning fallback: monotonic 16-point chain sets inexact=True, names node, emits one warning.
    chain = report["inexact_chain"]
    assert chain["ok"] is True and chain["inexact"] is True and chain["inexact_nodes"] == ["chain_prune"]
    chain_xs = sorted(float(x) for x in chain["xs"])
    assert len(chain_xs) == 8 and all(b - a >= 1.2 - 1e-4 for a, b in itertools.pairwise(chain_xs))
    warning_hits = [line for line in log_text.splitlines() if "exceeded round budget" in line and "chain_prune" in line]
    assert len(warning_hits) == 1, f"expected exactly one warning for chain_prune, got {warning_hits}"

    # 8. canonical_order handles > 2,097,151 indices (no 21-bit limit) plus multi-chunk secondary tie-breaks.
    lim = report["canonical_limit"]
    assert lim["n"] == 2_097_153
    assert lim["first"] == 2_097_152 and lim["second"] == 2_097_151 and lim["last"] == 0
    assert lim["monotonic"] is True and lim["sum_ok"] is True and lim["ties_ok"] is True

    # 9. World cells near origin and at two far coordinates across 5 seeds with uneven cells and border points.
    cells = report["cells"]
    assert cells["whole_count"] > 100 and not cells["whole_inexact"]
    assert cells["grid2_count"] == cells["whole_count"] and cells["grid2_hash"] == cells["whole_hash"]
    assert cells["grid3_count"] == cells["whole_count"] and cells["grid3_hash"] == cells["whole_hash"]
    assert not cells["grid2_inexact"] and not cells["grid3_inexact"]

    far_cases = report["far_cells"]["cases"]
    assert len(far_cases) == 10  # 2 far offsets x 5 seeds
    for case in far_cases:
        assert case["whole_count"] > 100, case
        assert case["tiled_count"] == case["whole_count"] and case["hash_match"] is True, case
        assert case["seam_hits"] == 1, f"point on float32 border must land in exactly one cell: {case}"
        assert case["inexact"] is False, case

    # 10. Adding an unrelated node (before and after) leaves the others' points unchanged.
    unrel = report["unrelated"]
    assert unrel["extra_count"] > 0 and unrel["inexact"] is False
    assert unrel["after_count"] == unrel["before_count"] and unrel["after_hash"] == unrel["before_hash"]

    # 11. Manual edits survive changed parameters, and cross-cell moves show up once in the new cell only.
    ed = report["edits"]
    assert ed["inexact"] is False and ed["del_in_r1"] is False and ed["del_in_r2"] is False
    assert np.allclose(ed["mov_r1"], ed["mov_expected"], atol=1e-5)
    assert np.allclose(ed["mov_r2"], ed["mov_expected"], atol=1e-5)
    assert np.allclose(ed["add_r1"], ed["add_expected"], atol=1e-5)
    assert np.allclose(ed["add_r2"], ed["add_expected"], atol=1e-5)
    assert not np.allclose(ed["keep_r1"], ed["keep_r2"], atol=1e-4), "parameter change moved untouched points"

    mc = report["moved_cells"]
    assert mc["inexact"] is False and mc["in_old"] is False and mc["away_in_whole"] is False
    assert mc["new_occurrences"] == 1 and np.allclose(mc["new_xform"], mc["expected_xform"], atol=1e-5)
    assert mc["union_count"] == mc["whole_count"] and mc["hash_match"] is True
    assert mc["multi_in_a"] is True and mc["multi_in_b"] is False and mc["multi_hash_match"] is True

    # 12. Weighted choice within 3 sigma, plus MultiMesh and Scene spawning.
    ws = report["weights_spawn"]
    total = int(ws["total"])
    counts = [int(c) for c in ws["counts"]]
    assert ws["inexact"] is False and total == 2500 and sum(counts) == total
    assert ws["mm_nodes"] == 3 and ws["mm_instances"] == total
    for count, prob in zip(counts, (0.1, 0.3, 0.6), strict=True):
        expected = total * prob
        sigma = math.sqrt(total * prob * (1.0 - prob))
        assert abs(count - expected) <= 3.0 * sigma, (count, expected, sigma)
    expected_scenes = {(5.0, 0.0, 5.0), (15.0, 0.0, 5.0), (5.0, 0.0, 15.0), (15.0, 0.0, 15.0)}
    assert {(round(p[0], 3), round(p[1], 3), round(p[2], 3)) for p in ws["scene_origins"]} == expected_scenes

    # 13. 1 km^2 street-like graph of >= 100,000 points: identical SHA-256 across 3 runs (time reported as info).
    district = report["district"]
    assert district["inexact"] is False and report["seed_inexact"] is False
    assert len(district["hashes"]) == 3 and len(set(district["hashes"])) == 1
    assert all(int(c) >= 100_000 for c in district["counts"]), district["counts"]
    print(
        f"1 km^2 district: {district['counts'][0]} points, sha256={district['hashes'][0][:16]}..., "
        f"times={district['seconds']} s"
    )

    # 14. Cross-process determinism: same seed in a second process gives identical SHA-256; another seed differs.
    same_seed, _ = _run_pcg(settings, ["hash_only", "seed=42"])
    other_seed, _ = _run_pcg(settings, ["hash_only", "seed=43"])
    assert same_seed["inexact"] is False and other_seed["inexact"] is False
    assert same_seed["seed_hash"] == report["seed_hash"]
    assert other_seed["seed_hash"] != report["seed_hash"]


@pytest.mark.godot
@pytest.mark.render
def test_pcg_neglected_street_before_and_after_picture(settings: Settings, tmp_path: Path) -> None:
    lines = Platform(settings).build(STREET_SCRIPT, [str(tmp_path)], rendered=True)["lines"]
    payload = next(line for line in lines if line.startswith("BUILD PCG_STREET "))[len("BUILD PCG_STREET ") :]
    summary: dict[str, Any] = json.loads(payload)
    assert summary["inexact"] is False
    assert summary["on_road_middle"] == 0 and float(summary["min_abs_x"]) >= 3.5, summary

    counts = summary["counts"]
    sides = summary["sides"]
    ranges = summary["abs_x_ranges"]
    # Kerb strip: lamp posts and bins along both sides (3.5..5.7 m from centre).
    assert counts["lamps_out"] >= 6 and all(s > 0 for s in sides["lamps_out"]), summary
    assert counts["bins_out"] >= 4 and all(s > 0 for s in sides["bins_out"]), summary
    for key in ("lamps_out", "bins_out"):
        assert ranges[key][0] >= 3.5 and ranges[key][1] <= 5.7, (key, ranges[key])
    # Verge strip: ferns, nettles, weeds and grass along both verges (5.4..7.7 m).
    verge_total = counts["ferns_out"] + counts["nettles_out"] + counts["weeds_out"] + counts["grass_out"]
    assert verge_total >= 150 and counts["ferns_out"] >= 20 and counts["weeds_out"] >= 40, summary
    for key in ("ferns_out", "nettles_out", "weeds_out", "grass_out"):
        assert all(s > 0 for s in sides[key]), (key, sides[key])
        assert ranges[key][0] >= 5.4 and ranges[key][1] <= 7.7, (key, ranges[key])
    # Wall strip: rubble hugging both walls (6.3..7.7 m).
    rubble_total = counts["rubble_rocks_out"] + counts["rubble_frags_out"]
    assert rubble_total >= 60, summary
    for key in ("rubble_rocks_out", "rubble_frags_out"):
        assert all(s > 0 for s in sides[key]), (key, sides[key])
        assert ranges[key][0] >= 6.3 and ranges[key][1] <= 7.7, (key, ranges[key])

    before_path = tmp_path / "before.png"
    after_path = tmp_path / "after.png"
    before = np.asarray(Image.open(before_path).convert("RGB"), dtype=np.float32)
    after = np.asarray(Image.open(after_path).convert("RGB"), dtype=np.float32)
    assert before.shape == (720, 1280, 3) and after.shape == (720, 1280, 3)
    diff_share = float((np.abs(after - before).max(axis=2) > 12.0).mean())
    assert diff_share > 0.05, f"expected dressed street to differ visually from empty street, diff={diff_share:.4f}"
    _save_keep_pictures(tmp_path, ("before.png", "after.png"))
    print(f"street picture: {before_path} -> {after_path} (diff={diff_share:.3f}, counts={counts})")


@pytest.mark.godot
def test_tiles_made_on_worker_threads_round_a_walk_equal_the_graph_in_one_go(settings: Settings) -> None:
    result = Platform(settings).build("res://addons/aaa_pcg/pcg_source_check.gd")
    line = next(line for line in result["lines"] if line.startswith("BUILD PCG_SOURCE "))
    report = json.loads(line.removeprefix("BUILD PCG_SOURCE "))

    walk = report["walk"]
    assert walk["settled"] and walk["error"] == "" and not walk["on_main"] and walk["threads"] >= 1, walk
    # What is loaded: at least every cell within 60 m of where the walk ended, and nothing beyond 75 m of it.
    (x, z), side = walk["focus"], walk["cell"]
    away = {
        (cx, cz): math.hypot(max(cx * side - x, 0, x - (cx + 1) * side), max(cz * side - z, 0, z - (cz + 1) * side))
        for cx in range(-20, 40)
        for cz in range(-20, 20)
    }
    loaded = {(cx, cz) for cx, cz in walk["loaded"]}
    assert {cell for cell, metres in away.items() if metres < 60 - 4} <= loaded  # it plans anew every 4 m
    assert all(away[cell] <= 75 + 4 for cell in loaded)
    assert walk["same"] and walk["count"] == walk["whole_count"] == walk["drawn"] > 500, walk
    assert walk["worst_offset"] < 1e-3 and walk["jobs_when_freed"] > 0, walk

    edits = report["edits"]
    assert edits["settled"] and edits["same"] and edits["first_gone"] and edits["second_there"], edits
    assert edits["moved_settled"] and edits["moved_same"] and edits["pooled"] > 0, edits
    assert edits["swapped_settled"] and edits["swapped_same"] and edits["pooled_after"] == 0, edits
    errors = report["errors"]
    assert "pois" in errors["graph"] and not errors["graph_has"] and "more than 0 m" in errors["size"], errors
    assert "physics ground" in errors["physics"], errors
    print(
        f"walk: {walk['count']} points in {walk['cells']} cells, {walk['threads']} threads, "
        f"{walk['main_thread_ms_a_cell']:.1f} ms a cell on the main thread, {walk['stats']}"
    )
