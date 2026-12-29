"""Animation audit (G10: addons/aaa_motion/anim_audit.gd, `aaa anim-audit`)."""

from __future__ import annotations

import json
import math
import shutil
from dataclasses import replace
from pathlib import Path
from typing import Any

import numpy as np
import pytest
from mcp import Client
from PIL import Image

from aaa_platform import anim_audit, cli, mcp_server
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


# --- independent reference math, config validation, plots, CLI and MCP (no Godot) --------------------------------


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
    # Loop seam endpoints must agree (z(1.0) == z(0.0) + 1.0) so a 1 cm stance slide is not inflated at t = 1.0.
    assert math.isclose(s1["foot_l"]["positions"][-1][2], s1["foot_l"]["positions"][0][2] + 1.0, abs_tol=1e-9)
    assert res_1["slide_faults"] == []
    assert math.isclose(res_1["max_slide_m"], 0.01, abs_tol=0.001)

    # Pure linear 1 cm slide of a planted foot measures exactly 1.000 cm across 30, 60, and 144 fps.
    steps = max(2, round(fps))
    t_lin = np.linspace(0.0, 1.0, steps + 1, dtype=np.float64)
    p_lin = np.column_stack([np.zeros(steps + 1), np.zeros(steps + 1), 0.01 * t_lin])
    res_lin = anim_audit.analyse_foot_trace(t_lin, p_lin, looping=False)
    assert res_lin["slide_faults"] == []
    assert math.isclose(res_lin["max_slide_m"], 0.01, abs_tol=1e-9)
    print(f"fps={fps:g}: exact_1cm={res_lin['max_slide_m'] * 100:.4f} cm, walk_1cm={res_1['max_slide_m'] * 100:.4f} cm")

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
        anim_audit.AuditConfig(sample_fps=True),  # type: ignore[arg-type]
        anim_audit.AuditConfig(ground_y=float("inf")),
        anim_audit.AuditConfig(max_foot_slide_m=-0.01),
        anim_audit.AuditConfig(max_penetration_m=float("nan")),
        anim_audit.AuditConfig(stride_velocity=(0.0, float("nan"), 0.0)),
        anim_audit.AuditConfig(joint_limits=[]),  # type: ignore[arg-type]
        anim_audit.AuditConfig(joint_limits="bad"),  # type: ignore[arg-type]
        anim_audit.AuditConfig(joint_limits={"shin_l": {"max_angle_deg": None}}),
        anim_audit.AuditConfig(joint_limits={"shin_l": {"max_angle_deg": 250.0}}),
        anim_audit.AuditConfig(joint_limits={"shin_l": {"min": ["bad", 0.0, 0.0], "max": [1.0, 1.0, 1.0]}}),
        anim_audit.AuditConfig(joint_limits={"shin_l": {"min": [10.0, 0.0, 0.0], "max": [5.0, 0.0, 0.0]}}),
    ],
)
def test_bad_configs_refused_before_godot(settings: Settings, cfg: anim_audit.AuditConfig) -> None:
    with pytest.raises(AaaError) as exc:
        Platform(settings).anim_audit("res://", cfg)
    assert exc.value.code == "bad_request"


def test_malformed_cli_limits_file_returns_bad_request(settings: Settings, tmp_path: Path) -> None:
    bad_limits = tmp_path / "limits.json"
    bad_limits.write_text("[]", encoding="utf-8")
    args = cli.build_parser().parse_args(["anim-audit", "res://slices", "--limits", str(bad_limits)])
    with pytest.raises(AaaError) as exc:
        cli.dispatch(Platform(settings), args)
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


def test_proof_plot_good_vs_bad_double_support_and_custom_penetration(tmp_path: Path) -> None:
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
    left_half, right_half = arr[:, :740], arr[:, 740:]
    # PLANT_BAD_BG = #fdeaea -> (253, 234, 234); PEN_BG = #f9e6f6 -> (249, 230, 246).
    red_bg_left = np.all(left_half == np.array([253, 234, 234]), axis=-1).sum()
    red_bg_right = np.all(right_half == np.array([253, 234, 234]), axis=-1).sum()
    pen_bg_right = np.all(right_half == np.array([249, 230, 246]), axis=-1).sum()
    assert red_bg_left == 0 and red_bg_right > 1000 and pen_bg_right > 1000

    # Double support: foot_r is cleanly planted over the exact same [0.0, 0.5] window where foot_l slides.
    # Fault shading must stay on top (never overpainted by foot_r's PLANT_OK_BG).
    dbl = {
        "foot_l": bad["foot_l"],
        "foot_r": {
            "times": bad["foot_l"]["times"],
            "height_m": [0.0] * len(bad["foot_l"]["times"]),
            "speed_mps": [0.0] * len(bad["foot_l"]["times"]),
            "planted": [True] * len(bad["foot_l"]["times"]),
        },
    }
    dbl_out = anim_audit.plot_clip_feet(
        {"clip": "double_support", "faults": [bad_faults[0]], "foot_traces": dbl}, tmp_path / "dbl.png"
    )
    assert dbl_out is not None
    dbl_arr = np.asarray(Image.open(dbl_out).convert("RGB"))
    assert np.all(dbl_arr == np.array([253, 234, 234]), axis=-1).sum() > 1000

    # Custom loose penetration tolerance (no reported ground_penetration fault): zero PEN_BG even when sole dips 4 cm.
    no_pen_out = anim_audit.plot_clip_feet(
        {"clip": "loose_pen", "faults": [], "foot_traces": bad}, tmp_path / "no_pen.png"
    )
    assert no_pen_out is not None
    no_pen_arr = np.asarray(Image.open(no_pen_out).convert("RGB"))
    assert np.all(no_pen_arr == np.array([249, 230, 246]), axis=-1).sum() == 0


def test_cli_and_service_anim_audit_uses_run_tool_and_preserves_load_errors(
    settings: Settings, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    good = anim_audit.synthetic_walk_trace(fps=60.0)
    bad = anim_audit.synthetic_walk_trace(fps=60.0, slide_m=0.02)
    platform = Platform(settings)

    def fake_run_tool(name: str, args: list[str] | None = None, **_kwargs: Any) -> dict[str, Any]:
        assert name == "anim_audit_run"
        assert args is not None and len(args) == 1
        req = json.loads(Path(args[0]).read_text(encoding="utf-8"))
        assert req["target"] == "res://slices"
        assert Path(req["auditor_script"]).name == "anim_audit.gd"
        assert math.isclose(req["config"]["max_foot_slide_m"], 0.015)
        payload = {
            "ok": False,
            "passed": False,
            "target": req["target"],
            "files_scanned": 2,
            "load_errors": ["res://slices/corrupt.tscn"],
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
        return {
            "lines": ["BUILD ANIM_AUDIT {}"],
            "errors": ["ERROR: Failed loading resource: res://slices/corrupt.tscn"],
            "log": str(tmp_path / "fake.log"),
        }

    monkeypatch.setattr(platform.godot, "run_tool", fake_run_tool)
    args = cli.build_parser().parse_args(
        ["anim-audit", "res://slices", "--fps", "60", "--max-slide-cm", "1.5", "--out", str(tmp_path / "out")]
    )
    report = cli.dispatch(platform, args)
    assert not report["ok"] and not report["passed"]
    assert report["load_errors"] == ["res://slices/corrupt.tscn"]
    assert report["engine_errors"] and report["fault_count"] == 1
    assert len(report["plots"]) == 2 and all(Path(p).is_file() for p in report["plots"])


@pytest.mark.anyio
async def test_mcp_audit_animation_forwards_and_validates_stride_velocity(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    seen: list[anim_audit.AuditConfig] = []

    class Fake:
        def anim_audit(self, target: str, cfg: anim_audit.AuditConfig, **_kwargs: Any) -> dict[str, Any]:
            assert target == "res://hero.tscn"
            seen.append(cfg)
            return {"ok": True, "passed": True}

    monkeypatch.setattr(mcp_server, "platform", Fake)
    async with Client(mcp_server.server) as client:
        ok_res = await client.call_tool(
            "audit_animation", {"target": "res://hero.tscn", "stride_velocity": [0.0, 0.0, 1.4]}
        )
        assert not ok_res.is_error
        assert seen and seen[0].stride_velocity == (0.0, 0.0, 1.4)

        bad_res = await client.call_tool(
            "audit_animation", {"target": "res://hero.tscn", "stride_velocity": [1.0, 2.0]}
        )
        assert bad_res.is_error
        text = bad_res.content[0].text
        assert json.loads(text[text.index("{") :])["error"]["code"] == "bad_request"


@pytest.fixture
def anyio_backend() -> str:
    return "asyncio"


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

    # 1 cm slide passes (exact measure = 1.00 cm); 2 cm slide fails with clip, bone and time.
    assert rep["exact_1cm_passed"] and math.isclose(rep["exact_1cm_measured_m"], 0.01, abs_tol=1e-5)
    assert rep["slide_1cm"]["passed"] and rep["slide_1cm"]["faults"] == []
    assert math.isclose(rep["slide_1cm_measured_m"], 0.01, abs_tol=0.001), rep["slide_1cm_measured_m"]
    print(
        f"Godot 60fps: exact_1cm={rep['exact_1cm_measured_m'] * 100:.4f} cm, "
        f"walk_1cm={rep['slide_1cm_measured_m'] * 100:.4f} cm, "
        f"walk_2cm={rep['slide_2cm_measured_m'] * 100:.4f} cm"
    )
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

    # Pops isolated to the offending bone only (no descendant propagation).
    pr_faults = rep["pop_rot"]["faults"]
    assert not rep["pop_rot"]["passed"] and len(pr_faults) == 1
    assert pr_faults[0]["kind"] == "pop" and pr_faults[0]["clip"] == "walk_pop_rot"
    assert pr_faults[0]["bone"] == "forearm_r" and abs(pr_faults[0]["time"] - 0.40) < 0.04
    assert pr_faults[0]["rot_jump_deg"] > 20.0

    pp_faults = rep["pop_pos"]["faults"]
    assert not rep["pop_pos"]["passed"] and len(pp_faults) == 1
    assert pp_faults[0]["kind"] == "pop" and pp_faults[0]["clip"] == "walk_pop_pos"
    assert pp_faults[0]["bone"] == "hips" and abs(pp_faults[0]["time"] - 0.30) < 0.04
    assert pp_faults[0]["pos_jump_m"] > 0.05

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
def test_godot_fps_invariance_edges_regressions_debug_mesh_and_budget(
    audit_report: tuple[Path, dict[str, Any]],
) -> None:
    work_dir, rep = audit_report

    # Clock invariance at 30, 60, and 144 Hz.
    for fps_key in ("30", "60", "144"):
        fc = rep["fps_checks"][fps_key]
        assert fc["clean_passed"], (fps_key, fc)
        assert fc["slide_1cm_passed"], (fps_key, fc)
        assert math.isclose(fc["slide_1cm_measured_m"], 0.01, abs_tol=0.0015), (fps_key, fc)
        assert not fc["slide_2cm_passed"] and fc["slide_2cm_kinds"] == ["foot_slide"], (fps_key, fc)
        assert math.isclose(fc["slide_2cm_measured_m"], 0.02, abs_tol=0.002), (fps_key, fc)
        assert not fc["pop_passed"] and "pop" in fc["pop_kinds"], (fps_key, fc)

    # Edge cases: non-finite position/rotation/zero-quat caught without engine ERROR, malformed dicts, huge length, etc.
    edges = rep["edges"]
    assert edges["nan_keys_bones"] == ["chest", "hips", "spine"], edges
    for key, val in edges.items():
        if key != "nan_keys_bones":
            assert val, (key, edges)
    assert rep["orphans"] == 0, rep["orphans"]

    # Regressions: gimbal-free flex > 90 deg, cm-scale/Z-up loops, in-place stride, seam slide, multi-root.
    reg = rep["regressions"]
    assert reg["gimbal_deep_flex_passed"], reg
    assert reg["cm_scale_clean_passed"] and reg["cm_scale_bad_kinds"] == ["loop_mismatch"], reg
    assert reg["zup_root_motion_passed"], reg
    assert reg["loop_pos_kinds"] == ["loop_mismatch"] and reg["loop_scale_kinds"] == ["loop_mismatch"], reg
    assert reg["inplace_stride_passed"] and reg["multi_root_passed"], reg
    assert not reg["seam_slide_passed"] and len(reg["seam_slide_faults"]) == 1, reg
    assert reg["seam_slide_faults"][0]["kind"] == "foot_slide"
    assert math.isclose(reg["seam_slide_faults"][0]["value"], 0.022, abs_tol=0.003), reg["seam_slide_faults"]

    # Debug mesh material and fault colours (green plant, red slide, magenta penetration, unshaded vertex color).
    dbg = rep["debug_mesh"]
    assert dbg["good_surfaces"] == 1 and dbg["good_verts"] >= 100
    assert dbg["bad_surfaces"] == 1 and dbg["bad_verts"] >= 100
    assert dbg["mat_unshaded"] and dbg["mat_vertex_color"], dbg
    assert dbg["good_green_plant"] > 0 and dbg["good_red_slide"] == 0 and dbg["bad_red_slide"] > 0, dbg
    assert dbg["pen_fault_magenta"] > 0 and dbg["pen_nonfault_magenta"] == 0, dbg

    # Multi-skeleton scene & absolute root_node out of tree.
    sc = rep["scene"]
    assert sc["ok"] and not sc["passed"] and sc["clip_count"] == 2 and sc["fault_kinds"] == ["foot_slide"]
    assert sc["multi_ok"] and sc["multi_clip_count"] == 2 and sc["multi_skeletons"] == ["SkelA", "SkelB"], sc
    assert sc["multi_fault_count"] == 1 and sc["multi_fault_kinds"] == ["foot_slide"], sc

    # End-to-end external AAA_PROJECT folder scan (no addons/aaa_motion/ in project), non-PackedScene file ->
    # load_errors (no engine ERROR printed), and symlink cycle guard via `Platform.anim_audit` (`run_tool`).
    # Import the clean external project first so Godot's --import itself does not walk the test symlink loop.
    ext_proj = work_dir / "ext_project"
    scenes_dir = ext_proj / "scenes" / "nested"
    scenes_dir.mkdir(parents=True, exist_ok=True)
    (ext_proj / "project.godot").write_text('config_version=5\n[application]\nconfig/name="Ext"\n', encoding="utf-8")
    shutil.copy2(Path(sc["saved_scene"]), scenes_dir / "audit_rig.tscn")
    ext_settings = replace(Settings.load(), root=ROOT, project=ext_proj, artifacts=work_dir / "ext_artifacts")
    Platform(ext_settings).import_assets()
    (scenes_dir / "not_a_scene.tscn").write_text(
        '[gd_resource type="Resource" format=3]\n\n[resource]\n', encoding="utf-8"
    )
    (scenes_dir / "loop_dir").symlink_to("..")
    (scenes_dir / "alias.tscn").symlink_to("audit_rig.tscn")
    folder_rep = Platform(ext_settings).anim_audit("res://scenes")
    assert not folder_rep["ok"] and not folder_rep["passed"]
    assert not folder_rep.get("engine_errors"), folder_rep.get("engine_errors")
    assert folder_rep["files_scanned"] == 2
    assert folder_rep["load_errors"] == ["res://scenes/nested/not_a_scene.tscn"]
    assert folder_rep["clip_count"] == 2 and folder_rep["fault_count"] == 1
    assert len(folder_rep["plots"]) == 2 and all(Path(p).is_file() for p in folder_rep["plots"])

    # 10 s clip (2 s desktop target, 4 s CI ceiling) on a 65-bone rig with 64 keyed tracks.
    bench = rep["benchmark_10s"]
    assert bench["passed_15"] and bench["passed_65"] and bench["samples"] == 601 and bench["tracks_65"] == 64
    assert bench["cpu_ms_15_bones"] <= TEST_LIMIT_10S_MS, bench
    assert bench["cpu_ms_65_bones"] <= TEST_LIMIT_10S_MS, bench
    assert 0 < bench["memory_bytes_65_bones"] < 64 * 1024 * 1024, bench
    print(
        f"10s walk (601 frames, 64 tracks): 15-bone={bench['cpu_ms_15_bones']:.1f} ms "
        f"({bench['memory_bytes_15_bones'] / 1048576:.2f} MB), "
        f"65-bone={bench['cpu_ms_65_bones']:.1f} ms ({bench['memory_bytes_65_bones'] / 1048576:.2f} MB)"
    )


@pytest.mark.godot
def test_unmeasured_clip_fails_both_runners(
    audit_report: tuple[Path, dict[str, Any]], tmp_path: Path, settings: Settings
) -> None:
    _, fixture = audit_report
    (tmp_path / "project.godot").write_text('config_version=5\n[application]\nconfig/name="Limits"\n', encoding="utf-8")
    rig = Path(fixture["scene"]["saved_scene"]).read_text(encoding="utf-8")
    # Leave the clean clip intact. Reject the other clip before its slide can be measured.
    marker = '&"walk_slide_2cm": SubResource("'
    resource = rig.split(marker, 1)[1].split('"', 1)[0]
    header = f'[sub_resource type="Animation" id="{resource}"]'
    assert rig.count(header) == 1
    target = tmp_path / "mixed.tscn"
    target.write_text(rig.replace(header, header + "\nlength = 3601.0"), encoding="utf-8")
    ext = Platform(replace(settings, project=tmp_path, artifacts=tmp_path.parent / "limit_artifacts"))
    ext.import_assets()
    external = ext.anim_audit("res://mixed.tscn", plot=False)
    request = tmp_path / "request.json"
    out = tmp_path / "result.json"
    request.write_text(json.dumps({"target": str(target), "out": str(out)}), encoding="utf-8")
    Platform(settings).build("res://addons/aaa_motion/anim_audit_check.gd", ["audit", str(request)])
    for report in (external, json.loads(out.read_text(encoding="utf-8"))):
        assert report["clip_count"] == 2 and report["fault_count"] == 0
        good, rejected = report["clips"]
        assert good["ok"] and good["passed"] and not rejected["ok"] and "duration" in rejected["error"]
        assert not report["ok"] and not report["passed"]


@pytest.mark.godot
def test_missing_requested_foot_is_an_audit_error(
    audit_report: tuple[Path, dict[str, Any]], tmp_path: Path, settings: Settings
) -> None:
    _, fixture = audit_report
    (tmp_path / "project.godot").write_text('config_version=5\n[application]\nconfig/name="Feet"\n', encoding="utf-8")
    shutil.copy2(fixture["scene"]["saved_scene"], tmp_path / "rig.tscn")
    ext = Platform(replace(settings, project=tmp_path, artifacts=tmp_path.parent / "foot_artifacts"))
    ext.import_assets()
    config = anim_audit.AuditConfig(foot_bones=("foot_l", "fooot_r"))
    result = ext.anim_audit("res://rig.tscn", config, plot=False)
    assert result["clip_count"] == 2 and not result["ok"] and not result["passed"]
    assert all("fooot_r" in clip["error"] for clip in result["clips"])
