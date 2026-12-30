"""Editor level blockout tool (addons/aaa_blockout/: blockout_mesh.gd, blockout_node.gd, plugin.gd) and
`aaa blockout bake`."""

from __future__ import annotations

import json
import math
import shutil
from dataclasses import replace
from pathlib import Path
from statistics import median
from typing import Any

import pytest

from aaa_platform import blockout, cli
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.export import EDITOR_ONLY_EXCLUDES, TARGETS, leaked_editor_files, left_out, preset_text
from aaa_platform.service import Platform

ROOT = Path(__file__).resolve().parents[1]
ADDON_DIR = ROOT / "game" / "addons" / "aaa_blockout"
# Cost limit: 5 ms per push/pull on a 200-face room on a 2020 desktop core; CI allows 2x (10 ms).
PUSH_PULL_DESKTOP_BUDGET_MS = 5.0
PUSH_PULL_TEST_LIMIT_MS = PUSH_PULL_DESKTOP_BUDGET_MS * 2.0
MEMORY_LIMIT_BYTES = 32 * 1024 * 1024  # 32 MiB upper bound for a 268-face room + preview


def _run_blockout_check(settings: Settings, work_dir: Path) -> dict[str, Any]:
    lines = Platform(settings).build("res://addons/aaa_blockout/blockout_check.gd", [str(work_dir)])["lines"]
    line = next(entry for entry in lines if entry.startswith("BUILD BLOCKOUT "))
    return dict(json.loads(line[len("BUILD BLOCKOUT ") :]))


# --- pure-Python tests (no Godot required) ----------------------------------------------------------------------


def test_cli_parses_blockout_bake_arguments() -> None:
    parser = cli.build_parser()
    args = parser.parse_args(
        ["blockout", "bake", "res://levels/house.tscn", "--out", "res://levels/house_baked.tscn", "--texel-size", "0.2"]
    )
    assert args.command == "blockout"
    assert args.blockout_command == "bake"
    assert args.scene == "res://levels/house.tscn"
    assert args.out == "res://levels/house_baked.tscn"
    assert args.node == ""
    assert math.isclose(args.texel_size, 0.2)

    defaults = parser.parse_args(["blockout", "bake", "res://levels/room.tscn"])
    assert defaults.out is None and defaults.node == "" and math.isclose(defaults.texel_size, 0.1)


@pytest.mark.parametrize(
    ("scene", "out", "texel_size", "code"),
    [
        ("/etc/passwd", None, 0.1, "bad_path"),
        ("res://levels/room.gd", None, 0.1, "bad_path"),
        ("res://levels/room.tscn", "outside.tscn", 0.1, "bad_path"),
        ("res://levels/room.tscn", None, 0.0, "bad_texel_scale"),
        ("res://levels/room.tscn", None, -0.1, "bad_texel_scale"),
        ("res://levels/room.tscn", None, float("nan"), "bad_texel_scale"),
        ("res://levels/room.tscn", None, float("inf"), "bad_texel_scale"),
        ("res://levels/room.tscn", None, 5.0, "bad_texel_scale"),
    ],
)
def test_validate_bake_args_refuses_invalid_inputs(scene: str, out: str | None, texel_size: float, code: str) -> None:
    with pytest.raises(AaaError) as error:
        blockout.validate_bake_args(scene, out, texel_size)
    assert error.value.code == code


def test_blockout_bake_dispatches_to_godot_tool_and_parses_report(settings: Settings) -> None:
    seen: dict[str, Any] = {}

    class _FakeGodot:
        def __init__(self, cfg: Settings) -> None:
            self.settings = cfg

        def run_tool(self, name: str, args: list[str] | None = None) -> dict[str, Any]:
            seen["name"] = name
            seen["args"] = args
            payload = {
                "ok": True,
                "baked_node": "House",
                "source_count": 1,
                "faces": 18,
                "triangles": 36,
                "collision_triangles": 36,
                "closed": True,
                "manifold": True,
                "outward": True,
                "uv2_ok": True,
            }
            return {"lines": ["BUILD BLOCKOUT_BAKE " + json.dumps(payload)], "errors": [], "log": "bake.log"}

    report = blockout.bake(
        _FakeGodot(settings),  # type: ignore[arg-type]
        "res://slices/pool/pool.tscn",
        "res://slices/pool/pool_baked.tscn",
        node="Room",
        texel_size=0.15,
    )
    assert seen["name"] == "blockout_bake"
    assert seen["args"] == ["res://slices/pool/pool.tscn", "res://slices/pool/pool_baked.tscn", "0.150000", "Room"]
    assert report["ok"] is True and report["triangles"] == 36 and report["log"] == "bake.log"


def test_blockout_bake_refuses_path_escape_and_surfaces_structured_errors(settings: Settings) -> None:
    class _StructuredFailGodot:
        """Matches Godot.run_tool() when blockout_bake.gd exits 0 after printing BUILD BLOCKOUT_BAKE {"ok": false}."""

        def __init__(self, cfg: Settings) -> None:
            self.settings = cfg

        def run_tool(self, _name: str, _args: list[str] | None = None) -> dict[str, Any]:
            return {
                "lines": ['BUILD BLOCKOUT_BAKE {"ok": false, "error": "scene contains no AaaBlockout nodes"}'],
                "errors": [],
                "log": "fail.log",
            }

    class _ExitNonZeroGodot:
        """Matches Godot.run_tool() raising script_failed if a tool exits non-zero after logging JSON."""

        def __init__(self, cfg: Settings) -> None:
            self.settings = cfg

        def run_tool(self, _name: str, _args: list[str] | None = None) -> dict[str, Any]:
            raise AaaError(
                "script_failed",
                "The platform's blockout_bake script failed (exit 1).",
                tail='BUILD BLOCKOUT_BAKE {"ok": false, "error": "scene not found: res://missing.tscn"}\n',
                log="crash.log",
            )

    with pytest.raises(AaaError) as esc:
        blockout.bake(_StructuredFailGodot(settings), "res://../escape.tscn")  # type: ignore[arg-type]
    assert esc.value.code == "bad_path"

    with pytest.raises(AaaError) as fail:
        blockout.bake(_StructuredFailGodot(settings), "res://slices/pool/pool.tscn")  # type: ignore[arg-type]
    assert fail.value.code == "blockout_bake_failed"
    assert "no AaaBlockout" in fail.value.message

    with pytest.raises(AaaError) as fail_nz:
        blockout.bake(_ExitNonZeroGodot(settings), "res://slices/pool/pool.tscn")  # type: ignore[arg-type]
    assert fail_nz.value.code == "blockout_bake_failed"
    assert "scene not found" in fail_nz.value.message


def test_export_preset_excludes_blockout_addon_and_catches_leaks(tmp_path: Path) -> None:
    text = preset_text(TARGETS["linux"], tmp_path / "game.x86_64")
    assert f'exclude_filter="{EDITOR_ONLY_EXCLUDES}"' in text
    assert "addons/aaa_blockout/*" in EDITOR_ONLY_EXCLUDES

    # A project whose game script accidentally mentions a file in addons/aaa_blockout/ is treated as intentionally
    # excluded when exported with EDITOR_ONLY_EXCLUDES.
    (tmp_path / "addons" / "aaa_blockout").mkdir(parents=True)
    (tmp_path / "addons" / "aaa_blockout" / "plugin.cfg").write_text("[plugin]\n", encoding="utf-8")
    (tmp_path / "main.gd").write_text(
        'extends Node\nvar p := "res://addons/aaa_blockout/plugin.cfg"\n', encoding="utf-8"
    )
    log = "Storing File: res://main.gd.remap\n"
    assert left_out(tmp_path, log, EDITOR_ONLY_EXCLUDES) == []
    assert leaked_editor_files(log) == []

    # If a custom export_presets.cfg forgot exclude_filter and packed addons/aaa_blockout/*, flag it as leaked.
    leaked_log = log + "Storing File: res://addons/aaa_blockout/plugin.gd.remap\n"
    assert leaked_editor_files(leaked_log) == ["addons/aaa_blockout/plugin.gd"]


def test_addon_files_present_pure_mesh_has_no_editor_deps_and_uses_tab_indentation() -> None:
    expected_files = (
        "plugin.cfg",
        "plugin.gd",
        "blockout_mesh.gd",
        "blockout_node.gd",
        "blockout_grid.gdshader",
        "blockout_check.gd",
    )
    for name in expected_files:
        assert (ADDON_DIR / name).is_file(), f"missing addon file {name}"

    # Pure mesh logic must never touch Editor* classes or @tool.
    mesh_src = (ADDON_DIR / "blockout_mesh.gd").read_text(encoding="utf-8")
    for forbidden in ("EditorPlugin", "EditorInterface", "EditorUndoRedoManager", "EditorExportPlugin", "@tool"):
        assert forbidden not in mesh_src, f"blockout_mesh.gd must stay editor-free (found {forbidden})"

    # Every GDScript file uses tab indentation (never leading spaces) and no idle _process/_physics_process.
    for gd in sorted(ADDON_DIR.glob("*.gd")):
        text = gd.read_text(encoding="utf-8")
        assert "func _process(" not in text, f"{gd.name} must not run _process when idle"
        assert "func _physics_process(" not in text, f"{gd.name} must not run _physics_process when idle"
        for lineno, line in enumerate(text.splitlines(), start=1):
            if line and line[0] == " ":
                raise AssertionError(f"{gd.name}:{lineno} uses space indentation instead of tabs")


# --- Godot headless verification tests --------------------------------------------------------------------------


@pytest.fixture(scope="module")
def blockout_report(tmp_path_factory: pytest.TempPathFactory) -> tuple[Path, dict[str, Any]]:
    work_dir = tmp_path_factory.mktemp("aaa_blockout")
    settings = replace(Settings.load(), root=ROOT, project=ROOT / "game", artifacts=work_dir / "artifacts")
    return work_dir, _run_blockout_check(settings, work_dir)


@pytest.mark.godot
def test_every_operation_leaves_closed_outward_manifold_and_exact_geometry(
    blockout_report: tuple[Path, dict[str, Any]],
) -> None:
    _, report = blockout_report
    ops = report["operations"]

    # Every single operation leaves a strictly closed 2-manifold with outward normals and metre-scale UVs.
    for key in (
        "room",
        "push",
        "pull",
        "interior_wall_pull",
        "interior_floor_pull",
        "interior_wall_push",
        "two_rooms",
        "door_touching_walls",
        "door_separated_walls",
        "window",
        "stairs_isolated",
        "stairs_house",
        "ramp_isolated",
        "ramp_slope_push",
        "ramp_slope_pull",
        "angled_door",
        "rotated_touch_merge",
        "mirrored_merge",
        "self_merge",
        "final_house",
    ):
        m = ops[key]["manifold"]
        assert m["closed"] and m["manifold"] and m["outward"], (key, m)
        assert m["open_edges"] == 0 and m["non_manifold_edges"] == 0, (key, m)
        assert m["degenerate_triangles"] == 0 and m["flipped_normals"] == 0, (key, m)
        assert m["max_uv_metre_error"] < 1e-3, (key, m)

    # Analytical volumes verified independently from exact dimensions (metres^3):
    # Room: outer (6.5 * 3.4 * 5.5 = 121.55) - inner cavity (6.0 * 3.0 * 5.0 = 90.0) = 31.55 m^3
    assert ops["room"]["manifold"]["components"] == 2 and ops["room"]["manifold"]["cavity_components"] == 1
    assert math.isclose(ops["room"]["manifold"]["signed_volume"], 31.55, abs_tol=1e-3)
    # Push North wall (+0.5 m over 6.5 x 3.0 m = +9.75 m^3) -> 41.30 m^3
    assert math.isclose(ops["push"]["manifold"]["signed_volume"], 41.30, abs_tol=1e-3)
    # Tracked pull of the SAME North wall (-0.25 m over 6.5 x 3.0 m = -4.875 m^3) -> 36.425 m^3
    assert ops["pull"]["ok"] and ops["pull"]["tracked"] >= 0
    assert math.isclose(ops["pull"]["manifold"]["signed_volume"], 36.425, abs_tol=1e-3)

    # Interior wall & floor pull keep perpendicular corners and wall supports attached (no slits or perimeter gap):
    # North interior wall pull (-0.1 m over 6 x 3 m = -1.8 m^3) -> 31.55 - 1.8 = 29.75 m^3
    iwp = ops["interior_wall_pull"]
    assert iwp["ok"] and iwp["corner_ray_hits"] >= 2
    assert math.isclose(iwp["manifold"]["signed_volume"], 29.75, abs_tol=1e-3)
    # Interior floor pull (-0.1 m over 6 x 5 m = -3.0 m^3) -> 29.75 - 3.0 = 26.75 m^3
    ifp = ops["interior_floor_pull"]
    assert ifp["ok"] and ifp["rim_ray_hits"] >= 2
    assert math.isclose(ifp["manifold"]["signed_volume"], 26.75, abs_tol=1e-3)
    # Interior wall push (+0.2 m over 6 x 3 m = +3.6 m^3) -> 31.55 + 3.6 = 35.15 m^3
    assert ops["interior_wall_push"]["ok"]
    assert math.isclose(ops["interior_wall_push"]["manifold"]["signed_volume"], 35.15, abs_tol=1e-3)

    # Door cut through TWO touching walls opens BOTH while keeping lintel and jamb solid.
    dt = ops["door_touching_walls"]
    assert dt["ok"] and dt["clear_hits"] == 0 and dt["lintel_hits"] >= 2 and dt["jamb_hits"] >= 2, dt

    # Door cut through TWO SEPARATED parallel walls (0.20 m air gap) opens BOTH walls.
    ds = ops["door_separated_walls"]
    assert ds["ok"] and ds["before_hits"] == 4 and ds["after_door_hits"] == 0, ds
    assert ds["after_lintel_hits"] == 4 and ds["after_side_hits"] == 4, ds
    assert ds["manifold"]["components"] == 2
    assert math.isclose(ds["manifold"]["signed_volume"], 4.90, abs_tol=1e-3)

    # Window opens middle while keeping sill and header closed and solid.
    w = ops["window"]
    assert w["ok"] and w["clear_hits"] == 0 and w["sill_hits"] >= 2 and w["header_hits"] >= 2, w

    # Stairs: 10 steps (width 1.4, height 2.5, run 3.0) -> volume = 5.775 m^3, exact step heights.
    st = ops["stairs_isolated"]
    assert st["ok"] and math.isclose(st["manifold"]["signed_volume"], 5.775, abs_tol=1e-3)
    for idx, h in enumerate(st["step_heights"]):
        assert math.isclose(h, (idx + 1) * 0.25, abs_tol=1e-3), (idx, h)

    # Ramp: wedge (width 1.6, height 1.2, run 3.6) -> volume = 3.456 m^3, exact slope heights,
    # and non-perpendicular push/pull on the sloped face increases then decreases volume.
    rp = ops["ramp_isolated"]
    assert rp["ok"] and math.isclose(rp["manifold"]["signed_volume"], 3.456, abs_tol=1e-3)
    for got, expected in zip(rp["heights"], (0.3, 0.6, 0.9), strict=True):
        assert math.isclose(got, expected, abs_tol=1e-3), (got, expected)
    assert ops["ramp_slope_push"]["ok"] and ops["ramp_slope_push"]["manifold"]["signed_volume"] > 3.456 + 0.5
    assert ops["ramp_slope_pull"]["ok"] and (
        ops["ramp_slope_pull"]["manifold"]["signed_volume"] < ops["ramp_slope_push"]["manifold"]["signed_volume"] - 0.2
    )

    # Angled 30-deg door, 45-deg rotated touching merge (internal face cancelled: 10 exposed faces, vol 2.0),
    # mirrored merge (vol 1.0), and self-merge (vol 2.0, 2 components).
    assert ops["angled_door"]["ok"] and ops["angled_door"]["clear_hits"] == 0
    assert ops["rotated_touch_merge"]["manifold"]["exposed_faces"] == 10
    assert math.isclose(ops["rotated_touch_merge"]["manifold"]["signed_volume"], 2.0, abs_tol=1e-3)
    assert math.isclose(ops["mirrored_merge"]["manifold"]["signed_volume"], 1.0, abs_tol=1e-3)
    assert ops["self_merge"]["ok"] and ops["self_merge"]["manifold"]["components"] == 2
    assert math.isclose(ops["self_merge"]["manifold"]["signed_volume"], 2.0, abs_tol=1e-3)


@pytest.mark.godot
def test_undo_and_redo_restore_byte_identical_geometry(blockout_report: tuple[Path, dict[str, Any]]) -> None:
    _, report = blockout_report
    u = report["undo_redo"]
    assert u["all_applied"] and u["undo_exact"] and u["undo_mesh_exact"], u
    assert u["redo_exact"] and u["redo_mesh_exact"] and u["deterministic"] and u["apply_bytes_ok"], u
    assert u["final_bytes"] > 0 and len(u["final_sha"]) == 64


@pytest.mark.godot
def test_baked_room_is_one_mesh_with_collision_lightmap_uvs_and_level_metres(
    blockout_report: tuple[Path, dict[str, Any]],
) -> None:
    _, report = blockout_report
    b = report["bake"]
    res = b["result"]
    assert res["ok"] and res["source_count"] == 2 and res["closed"] and res["manifold"] and res["outward"], res
    assert b["lamp_preserved"] and b["sub_scene_untouched"], b
    assert b["root_bake_refused"] and b["root_bake_orphan_delta"] == 0, b
    assert b["uv2_overlap_caught"], "validate_uv2 must reject overlapping UV2 triangles"
    assert b["mesh_node_count"] == 1 and b["remaining_blockout_count"] == 0 and b["surface_count"] == 1, b
    assert b["gi_static"] and b["has_collision"] and b["collision_triangles"] == res["triangles"] > 0, b
    assert res["max_uv_metre_error"] < 1e-3, res
    uv2 = b["uv2"]
    assert uv2["ok"] and uv2["non_finite"] == 0 and uv2["out_of_range"] == 0, uv2
    assert uv2["zero_area"] == 0 and uv2["overlaps"] == 0, uv2
    assert b["pack_ok"] and b["save_ok"] and b["reload_ok"] and b["reload_tris"] == b["collision_triangles"], b
    assert b["addon_dep_count"] == 0, "baked scene must carry zero references to addons/aaa_blockout/"


@pytest.mark.godot
def test_push_pull_200_face_room_meets_cost_budget(blockout_report: tuple[Path, dict[str, Any]]) -> None:
    _, report = blockout_report
    perf = report["perf"]
    assert perf["face_count"] >= 200, perf
    assert perf["initial_manifold"] and perf["final_manifold"] and perf["incremental_matches_fresh"], perf
    samples = perf["samples_ms"]
    assert len(samples) == 50
    assert report["cpu_ms"] == perf["cpu_ms"] == max(samples)
    assert perf["median_ms"] == pytest.approx(median(samples))
    assert perf["worst_with_snapshot_ms"] >= report["cpu_ms"]
    passes = [samples[i : i + 10] for i in range(0, 50, 10)]
    assert perf["pass_worst_ms"] == [max(group) for group in passes]
    assert perf["pass_median_ms"] == pytest.approx([median(group) for group in passes])
    print(f"Push/pull on {perf['face_count']} faces in ms, median {perf['median_ms']}, max {perf['cpu_ms']}")
    # Single worst tick must stay within 2x of the 5 ms desktop budget (10 ms), median within 5 ms, memory < 32 MiB.
    assert report["cpu_ms"] <= PUSH_PULL_TEST_LIMIT_MS, perf
    assert perf["median_ms"] <= PUSH_PULL_DESKTOP_BUDGET_MS, perf
    assert report["memory_bytes"] < MEMORY_LIMIT_BYTES, perf


@pytest.mark.godot
def test_edge_cases_idle_zero_cost_debug_view_isolation_plugin_and_export_strip(
    blockout_report: tuple[Path, dict[str, Any]],
) -> None:
    _, report = blockout_report
    edge = report["edge_cases"]
    for name, ok in edge["refused"].items():
        assert ok, f"invalid input {name} was not refused"
    assert edge["untouched"]
    assert edge["idle_processing_off"] and edge["idle_rebuilds"] == 0
    assert edge["sel_shows_wire"] and edge["deselect_hides_wire"]
    assert edge["debug_wire_ok"] and edge["debug_wire_verts"] > 0
    assert edge["debug_idle_rebuilds"] == 0 and edge["debug_processing_off"] and edge["wire_hidden"]
    assert edge["two_instances_isolated"]
    assert edge["reenter_ok"] and edge["internal_previews"] == 1
    assert edge["export_clean_returns_null"] and edge["export_strip_modified"]
    assert edge["export_kept_baked"] and edge["export_promoted_child"] and edge["export_root_replaced"]
    assert edge["nested_export"]
    assert edge["export_skips_addon_path"] and edge["export_keeps_game_path"]
    assert edge["plugin_loaded"] and edge["plugin_door_cuts_thin_wall"] and edge["plugin_cardinal_ok"]
    assert edge["inverted_detached_rejected"]


@pytest.mark.godot
def test_cli_blockout_bake_end_to_end_and_structured_error_on_isolated_project(tmp_path: Path) -> None:
    project = tmp_path / "blockout_proj"
    (project / "addons").mkdir(parents=True)
    shutil.copytree(ADDON_DIR, project / "addons" / "aaa_blockout")
    (project / "project.godot").write_text(
        'config_version=5\n\n[application]\n\nconfig/name="blockout_test"\n', encoding="utf-8"
    )
    (project / "empty.tscn").write_text('[gd_scene format=3]\n\n[node name="Empty" type="Node3D"]\n', encoding="utf-8")
    # Build a scene containing an AaaBlockout room via headless build script, then bake it with `aaa blockout bake`.
    (project / "make_room.gd").write_text(
        "\n".join(
            [
                "extends SceneTree",
                'const BlockoutNode := preload("res://addons/aaa_blockout/blockout_node.gd")',
                "func _initialize() -> void:",
                "\tvar root_node := Node3D.new()",
                '\troot_node.name = "Level"',
                "\tvar blk := BlockoutNode.new()",
                '\tblk.name = "Room"',
                "\tblk.get_blockout_mesh().add_room(Vector3.ZERO, Vector3(5.0, 3.0, 4.0))",
                "\tblk.get_blockout_mesh().cut_door(Vector3(2.5, 0.0, 4.125), 1.1, 2.2, 0.8, Vector3.BACK)",
                "\tblk.sync_from_mesh()",
                "\troot_node.add_child(blk)",
                "\tblk.owner = root_node",
                "\tvar packed := PackedScene.new()",
                "\tpacked.pack(root_node)",
                '\tResourceSaver.save(packed, "res://room_raw.tscn")',
                "\troot_node.free()",
                '\tprint("BUILD ROOM OK")',
                "\tquit(0)",
            ]
        )
        + "\n",
        encoding="utf-8",
    )
    cfg = replace(Settings.load(), root=ROOT, project=project, artifacts=tmp_path / "artifacts")
    plat = Platform(cfg)
    plat.build("res://make_room.gd")
    report = plat.blockout_bake("res://room_raw.tscn", "res://room_baked.tscn", texel_size=0.1)
    assert report["ok"] and report["closed"] and report["manifold"] and report["outward"], report
    assert report["uv2_ok"] and report["collision_triangles"] == report["triangles"] > 0, report
    assert (project / "room_baked.tscn").is_file()

    # Baking a scene with no AaaBlockout nodes must surface a structured blockout_bake_failed error (not script_failed).
    with pytest.raises(AaaError) as empty_err:
        plat.blockout_bake("res://empty.tscn")
    assert empty_err.value.code == "blockout_bake_failed"
    assert "no AaaBlockout" in empty_err.value.message


@pytest.mark.godot
def test_bake_preserves_descendants_on_reload(blockout_report: tuple[Path, dict[str, Any]]) -> None:
    _, report = blockout_report
    checks = report["persistence"]
    for name in ("nested_target", "nested_all", "flat", "do", "undo", "redo"):
        assert checks.get(name), checks
