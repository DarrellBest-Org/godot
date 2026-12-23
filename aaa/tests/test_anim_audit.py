"""Animation audit (G10: addons/aaa_motion/anim_audit.gd, `aaa anim-audit`)."""

from __future__ import annotations

import json
import math
from dataclasses import replace
from pathlib import Path
from typing import Any

import numpy as np
import pytest
from PIL import Image

from aaa_platform import anim_audit, cli
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

ROOT = Path(__file__).resolve().parents[1]
# Budget: 10 s clip in <= 2.0 s on one 2020 desktop core; test allows 2x for slow CI hardware.
BUDGET_10S_MS = 2000.0
TEST_LIMIT_10S_MS = 2.0 * BUDGET_10S_MS


def _run_check(settings: Settings, work_dir: Path) -> dict[str, Any]:
    lines = Platform(settings).build("res://addons/aaa_motion/anim_audit_check.gd", [str(work_dir)])["lines"]
    line = next(entry for entry in lines if entry.startswith("BUILD ANIM_AUDIT "))
    return dict(json.loads(line[len("BUILD ANIM_AUDIT ") :]))


# --- independent reference math, config validation, plots and CLI (no Godot) -------------------------------------


@pytest.mark.parametrize("fps", [30.0, 60.0, 144.0])
def test_foot_slide_threshold_1cm_passes_2cm_fails_across_fps(fps: float) -> None:
    clean = anim_audit.synthetic_walk_trace(fps=fps)
    res_clean = anim_audit.analyse_foot_trace(
        clean["foot_l"]["times"], clean["foot_l"]["positions"], looping=True, root_delta_xz=(0.0, 1.0)
    )
    assert res_clean["slide_faults"] == []
    assert res_clean["penetration_faults"] == []
    assert res_clean["max_slide_m"] < 1e-6

    s1 = anim_audit.synthetic_walk_trace(fps=fps, slide_m=0.01)
    res_1 = anim_audit.analyse_foot_trace(
        s1["foot_l"]["times"], s1["foot_l"]["positions"], looping=True, root_delta_xz=(0.0, 1.0)
    )
    assert res_1["slide_faults"] == []
    assert math.isclose(res_1["max_slide_m"], 0.01, abs_tol=0.0015)

    s2 = anim_audit.synthetic_walk_trace(fps=fps, slide_m=0.02)
    res_2 = anim_audit.analyse_foot_trace(
        s2["foot_l"]["times"], s2["foot_l"]["positions"], looping=True, root_delta_xz=(0.0, 1.0)
    )
    assert len(res_2["slide_faults"]) == 1
    assert math.isclose(res_2["slide_faults"][0]["value"], 0.02, abs_tol=0.0015)
    assert 0.05 <= res_2["slide_faults"][0]["time"] <= 0.46


@pytest.mark.parametrize("fps", [30.0, 60.0, 144.0])
def test_ground_penetration_and_pop_caught_across_fps(fps: float) -> None:
    clean = anim_audit.synthetic_walk_trace(fps=fps)
    assert anim_audit.analyse_pop_trace(clean["foot_l"]["times"], clean["foot_l"]["positions"], looping=True) == []

    pen = anim_audit.synthetic_walk_trace(fps=fps, penetration_m=0.04)
    res_pen = anim_audit.analyse_foot_trace(
        pen["foot_r"]["times"], pen["foot_r"]["positions"], looping=True, root_delta_xz=(0.0, 1.0)
    )
    assert len(res_pen["penetration_faults"]) == 1
    assert math.isclose(res_pen["penetration_faults"][0]["value"], 0.04, abs_tol=0.004)
    assert abs(res_pen["penetration_faults"][0]["time"] - 0.75) < 0.06

    pop = anim_audit.synthetic_walk_trace(fps=fps, pop_m=0.08)
    pops = anim_audit.analyse_pop_trace(pop["foot_l"]["times"], pop["foot_l"]["positions"], looping=True)
    assert pops and any(abs(p["time"] - 0.30) < 0.05 and p["pos_jump_m"] > 0.06 for p in pops)


@pytest.mark.parametrize(
    "cfg",
    [
        anim_audit.AuditConfig(sample_fps=0.0),
        anim_audit.AuditConfig(sample_fps=float("nan")),
        anim_audit.AuditConfig(sample_fps=2000.0),
        anim_audit.AuditConfig(ground_y=float("inf")),
        anim_audit.AuditConfig(max_foot_slide_m=-0.01),
        anim_audit.AuditConfig(max_penetration_m=float("nan")),
        anim_audit.AuditConfig(stride_velocity=(0.0, float("nan"), 0.0)),
        anim_audit.AuditConfig(joint_limits={"shin_l": {"max_angle_deg": 250.0}}),
        anim_audit.AuditConfig(joint_limits={"shin_l": {"min": [10.0, 0.0, 0.0], "max": [5.0, 0.0, 0.0]}}),
    ],
)
def test_bad_configs_refused_before_godot(settings: Settings, cfg: anim_audit.AuditConfig) -> None:
    with pytest.raises(AaaError) as exc:
        Platform(settings).anim_audit("res://", cfg)
    assert exc.value.code == "bad_request"


def test_paths_outside_project_or_missing_refused(settings: Settings) -> None:
    platform = Platform(settings)
    for bad in ("res://../outside.tscn", "/etc/hostname"):
        with pytest.raises(AaaError) as exc:
            platform.anim_audit(bad)
        assert exc.value.code == "bad_path"
    with pytest.raises(AaaError) as exc:
        platform.anim_audit("res://does_not_exist_at_all.tscn")
    assert exc.value.code == "not_found"


def test_proof_plot_good_vs_bad_foot_height_and_speed(tmp_path: Path) -> None:
    good = anim_audit.synthetic_walk_trace(fps=60.0)
    bad = anim_audit.synthetic_walk_trace(fps=60.0, slide_m=0.02, penetration_m=0.04)
    bad_faults = [
        {"kind": "foot_slide", "bone": "foot_l", "start_time": 0.0, "end_time": 0.5, "time": 0.25, "value": 0.02},
        {"kind": "ground_penetration", "bone": "foot_r", "start_time": 0.65, "end_time": 0.85, "time": 0.75},
    ]
    out = anim_audit.plot_comparison(
        good,
        bad,
        tmp_path / "proof_good_vs_bad.png",
        good_faults=[],
        bad_faults=bad_faults,
        bad_title="Bad clip (2 cm slide + 4 cm penetration)",
    )
    assert out.is_file() and out.stat().st_size > 8000
    arr = np.asarray(Image.open(out).convert("RGB"))
    assert arr.shape == (680, 1480, 3)
    # Left (good) half has green plant shading and no red/magenta fault shading; right (bad) half has fault shading.
    left_half, right_half = arr[:, :740], arr[:, 740:]
    # PLANT_BAD_BG = #fdeaea -> (253, 234, 234); PEN_BG = #f9e6f6 -> (249, 230, 246).
    red_bg_left = np.all(left_half == np.array([253, 234, 234]), axis=-1).sum()
    red_bg_right = np.all(right_half == np.array([253, 234, 234]), axis=-1).sum()
    pen_bg_right = np.all(right_half == np.array([249, 230, 246]), axis=-1).sum()
    assert red_bg_left == 0 and red_bg_right > 1000 and pen_bg_right > 1000

    single = anim_audit.plot_clip_feet({"clip": "walk_clean", "faults": [], "foot_traces": good}, tmp_path / "one.png")
    assert single is not None and single.is_file() and single.stat().st_size > 4000


def test_cli_and_service_anim_audit_flow(settings: Settings, tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    good = anim_audit.synthetic_walk_trace(fps=60.0)
    bad = anim_audit.synthetic_walk_trace(fps=60.0, slide_m=0.02)
    platform = Platform(settings)

    def fake_run_script(script: str, args: list[str] | None = None, **_kwargs: Any) -> dict[str, Any]:
        assert script == "res://addons/aaa_motion/anim_audit_check.gd"
        assert args is not None and args[0] == "audit"
        req = json.loads(Path(args[1]).read_text(encoding="utf-8"))
        assert req["target"] == "res://slices"
        assert math.isclose(req["config"]["max_foot_slide_m"], 0.015)
        payload = {
            "ok": True,
            "passed": False,
            "target": req["target"],
            "files_scanned": 1,
            "clip_count": 2,
            "fault_count": 1,
            "clips": [
                {"clip": "walk_clean", "passed": True, "faults": [], "foot_traces": good},
                {
                    "clip": "walk_slide_2cm",
                    "passed": False,
                    "faults": [
                        {
                            "kind": "foot_slide",
                            "clip": "walk_slide_2cm",
                            "bone": "foot_l",
                            "time": 0.25,
                            "start_time": 0.0,
                            "end_time": 0.5,
                            "value": 0.02,
                        }
                    ],
                    "foot_traces": bad,
                },
            ],
            "faults": [{"kind": "foot_slide", "clip": "walk_slide_2cm", "bone": "foot_l", "time": 0.25, "value": 0.02}],
            "cpu_ms": 12.5,
            "memory_bytes": 65536,
        }
        Path(req["out"]).write_text(json.dumps(payload), encoding="utf-8")
        return {"ok": True, "lines": ["BUILD ANIM_AUDIT {}"], "log": str(tmp_path / "fake.log")}

    monkeypatch.setattr(platform.godot, "run_script", fake_run_script)
    args = cli.build_parser().parse_args(
        ["anim-audit", "res://slices", "--fps", "60", "--max-slide-cm", "1.5", "--out", str(tmp_path / "out")]
    )
    report = cli.dispatch(platform, args)
    assert report["ok"] and not report["passed"] and report["fault_count"] == 1
    assert len(report["plots"]) == 2 and all(Path(p).is_file() for p in report["plots"])


# --- headless Godot check (runs in cloud / with Godot) ------------------------------------------------------------


@pytest.fixture(scope="module")
def audit_report(tmp_path_factory: pytest.TempPathFactory) -> tuple[Path, dict[str, Any]]:
    work_dir = tmp_path_factory.mktemp("aaa_anim_audit")
    settings = replace(Settings.load(), root=ROOT, project=ROOT / "game", artifacts=work_dir / "artifacts")
    return work_dir, _run_check(settings, work_dir)


@pytest.mark.godot
def test_godot_clean_walk_and_every_seeded_fault(audit_report: tuple[Path, dict[str, Any]]) -> None:
    work_dir, rep = audit_report
    assert rep["ok"]

    # Clean walk passes with zero faults.
    assert rep["clean"]["passed"] and rep["clean"]["faults"] == []

    # 1 cm slide passes; 2 cm slide fails with clip, bone and time.
    assert rep["slide_1cm"]["passed"] and rep["slide_1cm"]["faults"] == []
    s2_faults = rep["slide_2cm"]["faults"]
    assert not rep["slide_2cm"]["passed"] and len(s2_faults) == 1
    f_slide = s2_faults[0]
    assert f_slide["kind"] == "foot_slide" and f_slide["clip"] == "walk_slide_2cm" and f_slide["bone"] == "foot_l"
    assert 0.05 <= f_slide["time"] <= 0.46 and math.isclose(f_slide["value"], 0.02, abs_tol=0.0025)

    # Foot through the ground caught on foot_r at t ~ 0.75 s.
    pen_faults = rep["penetration"]["faults"]
    assert not rep["penetration"]["passed"] and len(pen_faults) == 1
    f_pen = pen_faults[0]
    assert f_pen["kind"] == "ground_penetration" and f_pen["clip"] == "walk_penetration" and f_pen["bone"] == "foot_r"
    assert abs(f_pen["time"] - 0.75) < 0.05 and math.isclose(f_pen["value"], 0.04, abs_tol=0.004)

    # Loop that does not close caught on upper_arm_l at t = 1.0 s.
    loop_faults = rep["open_loop"]["faults"]
    assert not rep["open_loop"]["passed"] and len(loop_faults) == 1
    f_loop = loop_faults[0]
    assert f_loop["kind"] == "loop_mismatch" and f_loop["clip"] == "walk_open_loop" and f_loop["bone"] == "upper_arm_l"
    assert math.isclose(f_loop["time"], 1.0, abs_tol=1e-4) and math.isclose(f_loop["rot_error_deg"], 18.0, abs_tol=0.5)

    # Joints past limits: default anatomical limit (neck) and explicit signed limit (forearm_l).
    jl_faults = rep["joint_limit"]["faults"]
    assert not rep["joint_limit"]["passed"] and len(jl_faults) == 1
    assert jl_faults[0]["kind"] == "joint_limit" and jl_faults[0]["clip"] == "walk_joint_limit"
    assert jl_faults[0]["bone"] == "neck" and abs(jl_faults[0]["time"] - 0.50) < 0.05
    assert math.isclose(jl_faults[0]["value"], 110.0, abs_tol=2.0)

    jls_faults = rep["joint_limit_signed"]["faults"]
    assert not rep["joint_limit_signed"]["passed"] and len(jls_faults) == 1
    assert jls_faults[0]["kind"] == "joint_limit" and jls_faults[0]["bone"] == "forearm_l"
    assert jls_faults[0]["axis"] == "x" and abs(jls_faults[0]["time"] - 0.50) < 0.06

    # Pops: rotational snap on forearm_r at t ~ 0.40 s and linear snap on hips at t ~ 0.30 s.
    pr_faults = rep["pop_rot"]["faults"]
    assert not rep["pop_rot"]["passed"]
    assert any(
        f["kind"] == "pop"
        and f["clip"] == "walk_pop_rot"
        and f["bone"] == "forearm_r"
        and abs(f["time"] - 0.40) < 0.04
        and f["rot_jump_deg"] > 20.0
        for f in pr_faults
    )
    pp_faults = rep["pop_pos"]["faults"]
    assert not rep["pop_pos"]["passed"]
    assert any(
        f["kind"] == "pop"
        and f["clip"] == "walk_pop_pos"
        and f["bone"] == "hips"
        and abs(f["time"] - 0.30) < 0.04
        and f["pos_jump_m"] > 0.05
        for f in pp_faults
    )

    # Independently cross-check Godot's recorded foot traces in Python.
    good_py = anim_audit.analyse_foot_trace(
        rep["good_trace"]["foot_l"]["times"],
        rep["good_trace"]["foot_l"]["positions"],
        looping=True,
        root_delta_xz=(0.0, 1.0),
    )
    bad_py = anim_audit.analyse_foot_trace(
        rep["bad_trace"]["foot_l"]["times"],
        rep["bad_trace"]["foot_l"]["positions"],
        looping=True,
        root_delta_xz=(0.0, 1.0),
    )
    assert good_py["slide_faults"] == [] and len(bad_py["slide_faults"]) == 1
    assert math.isclose(bad_py["slide_faults"][0]["value"], f_slide["value"], abs_tol=1e-4)

    # Render the proof plot from Godot's actual traces.
    proof = anim_audit.plot_comparison(
        rep["good_trace"],
        rep["bad_trace"],
        work_dir / "proof_good_vs_bad.png",
        good_faults=rep["clean"]["faults"],
        bad_faults=rep["slide_2cm"]["faults"],
        bad_title="Bad clip (2 cm planted foot slide)",
    )
    assert proof.is_file() and proof.stat().st_size > 8000


@pytest.mark.godot
def test_godot_fps_invariance_edges_debug_mesh_and_budget(audit_report: tuple[Path, dict[str, Any]]) -> None:
    work_dir, rep = audit_report

    # Clock invariance at 30, 60, and 144 Hz.
    for fps_key in ("30", "60", "144"):
        fc = rep["fps_checks"][fps_key]
        assert fc["clean_passed"], (fps_key, fc)
        assert fc["slide_1cm_passed"], (fps_key, fc)
        assert not fc["slide_2cm_passed"] and fc["slide_2cm_kinds"] == ["foot_slide"], (fps_key, fc)
        assert not fc["pop_passed"] and "pop" in fc["pop_kinds"], (fps_key, fc)

    # Edge cases, determinism, two instances, non-mutation, zero orphans.
    edges = rep["edges"]
    assert all(edges.values()), edges
    assert rep["orphans"] == 0, rep["orphans"]

    # Debug mesh built on demand.
    dbg = rep["debug_mesh"]
    assert dbg["good_surfaces"] == 1 and dbg["good_verts"] >= 100
    assert dbg["bad_surfaces"] == 1 and dbg["bad_verts"] >= 100

    # Scene audit catches the bad clip on a multi-clip character scene, and audit mode works on the saved .tscn.
    sc = rep["scene"]
    assert sc["ok"] and not sc["passed"] and sc["clip_count"] == 2 and sc["fault_kinds"] == ["foot_slide"]
    saved_scene = Path(sc["saved_scene"])
    assert saved_scene.is_file()
    out_json = work_dir / "cli_audit.json"
    req_json = work_dir / "cli_req.json"
    req_payload = {
        "target": str(saved_scene),
        "out": str(out_json),
        "config": anim_audit.AuditConfig().to_godot_dict(),
    }
    req_json.write_text(json.dumps(req_payload), encoding="utf-8")
    settings = replace(Settings.load(), root=ROOT, project=ROOT / "game", artifacts=work_dir / "artifacts")
    Platform(settings).build("res://addons/aaa_motion/anim_audit_check.gd", ["audit", str(req_json)])
    cli_rep = json.loads(out_json.read_text(encoding="utf-8"))
    assert cli_rep["ok"] and not cli_rep["passed"] and cli_rep["files_scanned"] == 1 and cli_rep["fault_count"] == 1

    # 10 s clip budget (2.0 s target on 2020 desktop core; test allows 2x = 4.0 s).
    bench = rep["benchmark_10s"]
    assert bench["passed_15"] and bench["passed_65"] and bench["samples"] == 601
    assert bench["cpu_ms_15_bones"] <= TEST_LIMIT_10S_MS, bench
    assert bench["cpu_ms_65_bones"] <= TEST_LIMIT_10S_MS, bench
    assert bench["memory_bytes_65_bones"] < 64 * 1024 * 1024, bench
    print(
        f"10s walk (601 frames): 15-bone={bench['cpu_ms_15_bones']:.1f} ms "
        f"({bench['memory_bytes_15_bones'] / 1048576:.2f} MB), "
        f"65-bone={bench['cpu_ms_65_bones']:.1f} ms ({bench['memory_bytes_65_bones'] / 1048576:.2f} MB)"
    )
