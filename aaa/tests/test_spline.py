"""Curves, spline meshes, scatter props and ground following (addons/aaa_spline/: G26, G6)."""

from __future__ import annotations

import json
import math
from dataclasses import replace
from pathlib import Path
from typing import Any

import pytest

from aaa_platform.config import Settings
from aaa_platform.service import Platform

ROOT = Path(__file__).resolve().parents[1]
ADDON_DIR = ROOT / "game" / "addons" / "aaa_spline"
SCRIPT = "res://addons/aaa_spline/spline_check.gd"
# Limit: 1 km of fence in 50 ms on one 2020 desktop core; test allows 2x for slower CI hardware.
FENCE_1KM_LIMIT_MS = 50.0
FENCE_1KM_TEST_CAP_MS = FENCE_1KM_LIMIT_MS * 2.0


def _run_spline_check(settings: Settings) -> dict[str, Any]:
    result = Platform(settings).build(SCRIPT)
    lines: list[str] = result["lines"]
    line = next(entry for entry in lines if entry.startswith("BUILD SPLINE "))
    return dict(json.loads(line[len("BUILD SPLINE ") :]))


@pytest.fixture(scope="module")
def spline_report(tmp_path_factory: pytest.TempPathFactory) -> dict[str, Any]:
    work_dir = tmp_path_factory.mktemp("aaa_spline")
    settings = replace(Settings.load(), root=ROOT, project=ROOT / "game", artifacts=work_dir / "artifacts")
    return _run_spline_check(settings)


def test_addon_files_tabs_and_contract() -> None:
    expected = ("spline_mesh.gd", "spline_scatter.gd", "ground_follow.gd", "plugin.gd", "plugin.cfg", "spline_check.gd")
    for name in expected:
        assert (ADDON_DIR / name).is_file(), f"missing {name}"
    cfg = (ADDON_DIR / "plugin.cfg").read_text(encoding="utf-8")
    assert 'script="plugin.gd"' in cfg
    for name in ("spline_mesh.gd", "spline_scatter.gd", "ground_follow.gd", "plugin.gd", "spline_check.gd"):
        src = (ADDON_DIR / name).read_text(encoding="utf-8")
        for lineno, line in enumerate(src.splitlines(), 1):
            if line and line[0] == " ":
                raise AssertionError(f"{name}:{lineno}: leading space indentation (must use tabs)")
        assert "func(" not in src, f"{name}: avoid capturing lambdas in GDScript"


def test_rmf_double_reflection_and_closure_math() -> None:
    """Independently verifies Wang et al. (2008) double-reflection RMF on vertical and twisted 3D loops."""

    def dot(a: tuple[float, float, float], b: tuple[float, float, float]) -> float:
        return a[0] * b[0] + a[1] * b[1] + a[2] * b[2]

    def cross(a: tuple[float, float, float], b: tuple[float, float, float]) -> tuple[float, float, float]:
        return (a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0])

    def sub(a: tuple[float, float, float], b: tuple[float, float, float]) -> tuple[float, float, float]:
        return (a[0] - b[0], a[1] - b[1], a[2] - b[2])

    def norm(a: tuple[float, float, float]) -> tuple[float, float, float]:
        length = math.sqrt(dot(a, a))
        return (a[0] / length, a[1] / length, a[2] / length)

    def rmf_step(
        p0: tuple[float, float, float],
        t0: tuple[float, float, float],
        r0: tuple[float, float, float],
        p1: tuple[float, float, float],
        t1: tuple[float, float, float],
    ) -> tuple[float, float, float]:
        v1 = sub(p1, p0)
        c1 = dot(v1, v1)
        if c1 > 1e-12:
            k1 = 2.0 / c1
            dr = k1 * dot(v1, r0)
            dt = k1 * dot(v1, t0)
            rl = (r0[0] - v1[0] * dr, r0[1] - v1[1] * dr, r0[2] - v1[2] * dr)
            tl = (t0[0] - v1[0] * dt, t0[1] - v1[1] * dt, t0[2] - v1[2] * dt)
        else:
            rl, tl = r0, t0
        v2 = sub(t1, tl)
        c2 = dot(v2, v2)
        if c2 > 1e-12:
            k2 = (2.0 / c2) * dot(v2, rl)
            rn = (rl[0] - v2[0] * k2, rl[1] - v2[1] * k2, rl[2] - v2[2] * k2)
        else:
            rn = rl
        proj = dot(rn, t1)
        return norm((rn[0] - t1[0] * proj, rn[1] - t1[1] * proj, rn[2] - t1[2] * proj))

    n = 128
    # Vertical loop in X-Y plane + chiral trefoil knot (verified nonzero RMF holonomy).
    for twisted in (False, True):
        pts = []
        tans = []
        for i in range(n + 1):
            a = 2.0 * math.pi * i / n
            if twisted:
                pts.append(
                    (
                        9.0 * (math.sin(a) + 2.0 * math.sin(2.0 * a)),
                        -9.0 * math.sin(3.0 * a),
                        9.0 * (math.cos(a) - 2.0 * math.cos(2.0 * a)),
                    )
                )
                tans.append(
                    norm(
                        (
                            9.0 * (math.cos(a) + 4.0 * math.cos(2.0 * a)),
                            -27.0 * math.cos(3.0 * a),
                            9.0 * (-math.sin(a) + 4.0 * math.sin(2.0 * a)),
                        )
                    )
                )
            else:
                pts.append((15.0 * math.sin(a), 15.0 * (1.0 - math.cos(a)), 0.0))
                tans.append(norm((math.cos(a), math.sin(a), 0.0)))
        r = [norm(cross(tans[0], (0.0, 1.0, 0.0)))]
        u = [norm(cross(r[0], tans[0]))]
        for i in range(1, n + 1):
            rn = rmf_step(pts[i - 1], tans[i - 1], r[-1], pts[i], tans[i])
            r.append(rn)
            u.append(norm(cross(rn, tans[i])))
        closure = math.atan2(dot(cross(r[-1], r[0]), tans[0]), max(-1.0, min(1.0, dot(r[-1], r[0]))))
        if twisted:
            assert abs(closure) > 0.25, f"chiral loop must have substantial nonzero RMF holonomy, got {closure}"
        u_closed = []
        for i in range(n + 1):
            ang = closure * (i / n)
            ca, sa = math.cos(ang), math.sin(ang)
            ui = (r[i][0] * sa + u[i][0] * ca, r[i][1] * sa + u[i][1] * ca, r[i][2] * sa + u[i][2] * ca)
            u_closed.append(norm(ui))
        min_step_dot = min(dot(u_closed[i - 1], u_closed[i]) for i in range(1, n + 1))
        assert min_step_dot > 0.99
        assert dot(u_closed[0], u_closed[-1]) > 0.999999


@pytest.mark.godot
def test_1km_fence_off_thread_budget_and_draw_calls(spline_report: dict[str, Any]) -> None:
    f = spline_report["fence_1km"]
    assert f["dispatched"] and f["ran_off_main_thread"], f
    assert f["worker_thread_id"] != 0 and f["worker_thread_id"] != f["main_thread_id"], f
    assert f["total_length"] >= 1000.0
    assert f["spans"] == 10 and f["draw_calls_1mat"] == 10, f
    assert f["spans_2mat"] == 10 and f["draw_calls_2mat"] == 20, f
    assert f["passes"] == 5 and len(f["pass_worker_ms"]) == 5, f
    assert f["max_span_gap_m"] < 0.001, f
    assert spline_report["cpu_ms"] < FENCE_1KM_TEST_CAP_MS, f
    assert spline_report["memory_bytes"] < 64 * 1024 * 1024, spline_report["memory_bytes"]


@pytest.mark.godot
def test_joins_below_1mm_and_caps_share_draw_calls(spline_report: dict[str, Any]) -> None:
    j = spline_report["joins"]
    assert j["spans"] >= 2
    assert j["max_piece_gap_m"] < 0.001, j
    assert j["max_span_gap_m"] < 0.001, j
    assert j["with_caps_verts"] > j["base_verts"]
    assert j["with_caps_draws"] == j["base_draws"] == j["spans"], j
    assert j["start_cap_max_dist_m"] < 0.25 and j["end_cap_max_dist_m"] < 0.25, j
    assert j["pos_z_verts"] > 0 and j["pos_x_verts"] > 0, j
    assert j["unstretched_gap_m"] < 0.001 and j["unstretched_verts"] > 0, j


@pytest.mark.godot
def test_closed_loops_never_flip_including_vertical_and_3d(spline_report: dict[str, Any]) -> None:
    loops = spline_report["loops"]
    for key in ("horizontal_closed", "horizontal_dup_end"):
        c = loops[key]
        assert c["closed"]
        assert c["total_length"] == pytest.approx(2.0 * math.pi * 25.0, rel=0.005)
        assert c["min_up_dot"] > 0.99 and c["seam_up_dot"] > 0.999 and c["seam_right_dot"] > 0.999, (key, c)
        assert c["min_basis_det"] > 0.999
        assert c["seam_gap_m"] < 0.001, (key, c)
        assert c["radial_err_m"] < 0.02, (key, c)

    v = loops["vertical_loop"]
    assert v["closed"]
    assert v["total_length"] == pytest.approx(2.0 * math.pi * 15.0, rel=0.005)
    assert v["min_up_dot"] > 0.95 and v["seam_up_dot"] > 0.999 and v["seam_right_dot"] > 0.999, v
    assert v["min_basis_det"] > 0.999 and v["seam_gap_m"] < 0.001, v

    tw = loops["twisted_3d_loop"]
    assert tw["closed"]
    assert abs(tw["raw_closure_twist_rad"]) > 0.25, tw
    assert tw["min_up_dot"] > 0.90 and tw["seam_up_dot"] > 0.999 and tw["seam_right_dot"] > 0.999, tw
    assert tw["min_basis_det"] > 0.999 and tw["seam_gap_m"] < 0.001, tw


@pytest.mark.godot
def test_determinism_sync_and_async(spline_report: dict[str, Any]) -> None:
    d = spline_report["determinism"]
    assert len(d["mesh_sha_a"]) == 64
    assert d["mesh_sha_a"] == d["mesh_sha_b"] == d["mesh_sha_async"]
    assert d["mesh_sha_diff"] != d["mesh_sha_a"]
    assert len(d["scatter_sha_a"]) == 64
    assert d["scatter_sha_a"] == d["scatter_sha_async"]
    assert d["scatter_sha_diff"] != d["scatter_sha_a"]


@pytest.mark.godot
def test_collision_matches_mesh_within_1cm(spline_report: dict[str, Any]) -> None:
    c = spline_report["collision"]
    assert c["spans"] >= 2 and c["col_face_verts"] > 0
    assert c["mesh_to_col_max_m"] < 0.01, c
    assert c["col_to_mesh_max_m"] < 0.01, c
    assert c["ray_hits"] == c["ray_total"] == 20, c
    assert c["ray_max_err_m"] < 0.01, c
    assert c["proxy_col_tris"] > 0 and c["proxy_col_tris"] < c["proxy_visual_tris"], c
    assert c["proxy_mesh_to_col_max_m"] < 0.01 and c["proxy_col_to_mesh_max_m"] < 0.01, c
    assert c["proxy_ray_hits"] == c["ray_total"] == 20 and c["proxy_ray_max_err_m"] < 0.01, c


@pytest.mark.godot
def test_partial_rebuild_rebuilds_only_changed_span(spline_report: dict[str, Any]) -> None:
    p = spline_report["partial_rebuild"]
    assert p["initial_spans"] == 5
    assert p["rebuilt_spans"] == [2], p
    assert p["unchanged_ids_kept"] is True
    assert p["span2_max_z"] > 3.0, p
    assert p["post_edit_span_gap_m"] < 0.001, p
    assert p["c0_rebuilt_spans"] == [1, 2, 3] and p["c0_ends_kept"] is True and p["c0_post_edit_gap_m"] < 0.001, p
    assert p["scatter_rebuilt_spans"] == [2], p
    assert p["scatter_unchanged_kept"] is True


@pytest.mark.godot
def test_plugin_routing_and_review_regressions(spline_report: dict[str, Any]) -> None:
    pl = spline_report["plugin"]
    assert pl["triggered_bound"] == 0 and pl["auto_commits_delta"] == 1 and pl["manual_commits_delta"] == 0, pl
    assert pl["triggered_force"] == 2 and pl["manual_force_delta"] == 1, pl
    assert pl["triggered_swap"] == 1 and pl["swapped_len"] == pytest.approx(160.0, abs=0.5), pl
    assert pl["supersede_ms"] < 10.0 and pl["retired_after_wait"] == 0 and pl["idle_after_wait"] is True, pl

    r = spline_report["regressions"]
    assert r["f3_balanced_a"] > 20 and r["f3_balanced_b"] > 20, r
    assert r["f3_weights_rebuilt_spans"] == 3 and r["f3_skewed_a"] > 90, r
    assert r["f3_async_inst_match"] is True, r
    assert r["f4_95m_count"] == 11 and r["f4_has_90"] is True and r["f4_short_x"] == pytest.approx(1.5, abs=1e-3), r
    assert r["f5_spans_before"] == 10 and r["f5_spans_after"] == 3, r
    assert r["f5_trail_spans"] == 2 and r["f5_end_cap_present"] is True and r["f5_end_posts"] == 1, r
    assert r["f6_fwd0_dot_x"] > 0.999, r
    assert r["f7_cable_samples"] >= 161 and r["f7_cable_sag_mid"] == pytest.approx(0.8, abs=0.05), r
    assert r["f8_mutated_width"] == pytest.approx(3.0, abs=0.05) and r["f8_reparent_len"] == pytest.approx(
        200.0, abs=0.5
    ), r
    assert r["f9_subspan_prng_distinct"] is True, r
    assert r["f10_null_callable_snapped"] == 2 and r["f10_null_callable_missed"] == 1, r
    assert 20 <= r["f10_conform_points"] <= 250, r
    assert r["f10_point_refused"] and r["f10_nan_mesh_refused"] and r["f10_bad_idx_refused"], r


@pytest.mark.godot
def test_scatter_and_ground_follow(spline_report: dict[str, Any]) -> None:
    sc = spline_report["scatter"]
    assert sc["spans"] == 3 and sc["instances"] == 62 and sc["draw_calls"] <= 6, sc
    assert sc["right_count"] == 31 and sc["left_count"] == 31
    assert sc["max_lat_err_m"] < 1e-4 and sc["max_y_err_m"] < 1e-4 and sc["inward_ok"] is True

    gf = spline_report["ground_follow"]
    assert gf["callable_snapped"] == 11 and gf["callable_missed"] == 1
    assert gf["callable_max_err_m"] < 1e-3, gf
    assert gf["handle_normal_dot_max"] < 0.02, gf
    assert gf["physics_snapped"] == 11 and gf["physics_max_err_m"] < 0.01, gf
    assert gf["conform_points"] >= 20 and gf["conform_snapped"] == gf["conform_points"]
    assert gf["conform_max_err_m"] < 1e-3, gf


@pytest.mark.godot
def test_edge_cases_idle_cost_and_proof_scene(spline_report: dict[str, Any]) -> None:
    e = spline_report["edge_cases"]
    for key in (
        "empty_ok",
        "one_pt_ok",
        "coincident_ok",
        "nan_rejected_ok",
        "inf_rejected_ok",
        "reenter_tree_ok",
        "idle_ok",
        "free_during_async_ok",
        "reentrant_listener_ok",
        "two_instances_ok",
        "path_inherit_ok",
    ):
        assert e[key] is True, (key, e)
    assert e["orphans_delta"] == 0, e

    pr = spline_report["proof_scene"]
    assert pr["snapped_points"] >= 15 and pr["road_spans"] >= 2
    assert pr["road_draws"] == pr["road_spans"] * 2
    assert pr["road_span_gap_m"] < 0.001, pr
    assert pr["kerb_l_verts"] > 0 and pr["kerb_r_verts"] > 0 and pr["fence_verts"] > 0
    assert pr["post_instances"] >= 50 and pr["lamp_instances"] >= 8 and pr["cable_verts"] > 0
    assert 0.55 <= pr["cable_sag_m"] <= 0.75, pr
    assert pr["hill_peak_y"] > 3.9, pr
