"""Editor level blockout tool (addons/aaa_blockout/: blockout_mesh.gd, blockout_node.gd, plugin.gd) and
`aaa blockout bake`."""

from __future__ import annotations

import json
import math
import shutil
from dataclasses import replace
from pathlib import Path
from typing import Any

import pytest

from aaa_platform import blockout, cli
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.export import EDITOR_ONLY_EXCLUDES, TARGETS, left_out, preset_text
from aaa_platform.service import Platform

ROOT = Path(__file__).resolve().parents[1]
ADDON_DIR = ROOT / "game" / "addons" / "aaa_blockout"
# Cost limit: 5 ms per push/pull on a 200-face room on a 2020 desktop core; CI allows 2x (10 ms).
PUSH_PULL_DESKTOP_BUDGET_MS = 5.0
PUSH_PULL_TEST_LIMIT_MS = PUSH_PULL_DESKTOP_BUDGET_MS * 2.0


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


def test_blockout_bake_refuses_path_escape_and_error_payload(settings: Settings) -> None:
    class _FailingGodot:
        def __init__(self, cfg: Settings) -> None:
            self.settings = cfg

        def run_tool(self, _name: str, _args: list[str] | None = None) -> dict[str, Any]:
            return {
                "lines": ['BUILD BLOCKOUT_BAKE {"ok": false, "error": "scene contains no AaaBlockout nodes"}'],
                "errors": [],
                "log": "fail.log",
            }

    with pytest.raises(AaaError) as esc:
        blockout.bake(_FailingGodot(settings), "res://../escape.tscn")  # type: ignore[arg-type]
    assert esc.value.code == "bad_path"

    with pytest.raises(AaaError) as fail:
        blockout.bake(_FailingGodot(settings), "res://slices/pool/pool.tscn")  # type: ignore[arg-type]
    assert fail.value.code == "blockout_bake_failed"


def test_export_preset_excludes_blockout_addon_and_left_out_respects_it(tmp_path: Path) -> None:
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
        "two_rooms",
        "door_touching_walls",
        "door_separated_walls",
        "window",
        "stairs_isolated",
        "stairs_house",
        "ramp_isolated",
        "final_house",
    ):
        m = ops[key]["manifold"]
        assert m["closed"] and m["manifold"] and m["outward"], (key, m)
        assert m["open_edges"] == 0 and m["non_manifold_edges"] == 0, (key, m)
        assert m["degenerate_triangles"] == 0 and m["flipped_normals"] == 0, (key, m)
        assert m["max_uv_metre_error"] < 1e-3, (key, m)

    # Analytical volumes verified independently from exact dimensions (metres^3):
    # Room: outer (6.5 * 3.4 * 5.5 = 121.55) - inner (6.0 * 3.0 * 5.0 = 90.0) = 31.55 m^3
    assert math.isclose(ops["room"]["manifold"]["signed_volume"], 31.55, abs_tol=1e-3)
    # Push North wall (+0.5 m over 6.5 x 3.0 m = +9.75 m^3) -> 41.30 m^3
    assert math.isclose(ops["push"]["manifold"]["signed_volume"], 41.30, abs_tol=1e-3)
    # Pull North wall (-0.25 m over 6.5 x 3.0 m = -4.875 m^3) -> 36.425 m^3
    assert math.isclose(ops["pull"]["manifold"]["signed_volume"], 36.425, abs_tol=1e-3)

    # Door cut through TWO touching walls opens BOTH while keeping lintel and jamb solid.
    dt = ops["door_touching_walls"]
    assert dt["ok"] and dt["clear_hits"] == 0 and dt["lintel_hits"] >= 2 and dt["jamb_hits"] >= 2, dt

    # Door cut through TWO SEPARATED parallel walls (0.20 m air gap) opens BOTH walls:
    # before = 4 triangle hits (2 walls x 2 faces); after doorway = 0 hits; lintel & side = 4 hits;
    # volume = 2*(0.25*3*4) - 2*(0.25*1*2.2) = 6.0 - 1.1 = 4.90 m^3.
    ds = ops["door_separated_walls"]
    assert ds["ok"] and ds["before_hits"] == 4 and ds["after_door_hits"] == 0, ds
    assert ds["after_lintel_hits"] == 4 and ds["after_side_hits"] == 4, ds
    assert ds["manifold"]["components"] == 2
    assert math.isclose(ds["manifold"]["signed_volume"], 4.90, abs_tol=1e-3)

    # Window opens middle while keeping sill and header closed and solid.
    w = ops["window"]
    assert w["ok"] and w["clear_hits"] == 0 and w["sill_hits"] >= 2 and w["header_hits"] >= 2, w

    # Stairs: 10 steps (width 1.4, height 2.5, run 3.0) -> volume = 1.4 * 0.3 * 0.25 * 55 = 5.775 m^3,
    # and every step tread sits at exact height (i + 1) * 0.25 m.
    st = ops["stairs_isolated"]
    assert st["ok"] and math.isclose(st["manifold"]["signed_volume"], 5.775, abs_tol=1e-3)
    for idx, h in enumerate(st["step_heights"]):
        assert math.isclose(h, (idx + 1) * 0.25, abs_tol=1e-3), (idx, h)

    # Ramp: wedge (width 1.6, height 1.2, run 3.6) -> volume = 0.5 * 1.6 * 1.2 * 3.6 = 3.456 m^3,
    # and slope heights at 25%, 50%, 75% run are 0.3, 0.6, 0.9 m.
    rp = ops["ramp_isolated"]
    assert rp["ok"] and math.isclose(rp["manifold"]["signed_volume"], 3.456, abs_tol=1e-3)
    for got, expected in zip(rp["heights"], (0.3, 0.6, 0.9), strict=True):
        assert math.isclose(got, expected, abs_tol=1e-3), (got, expected)


@pytest.mark.godot
def test_undo_and_redo_restore_byte_identical_geometry(blockout_report: tuple[Path, dict[str, Any]]) -> None:
    _, report = blockout_report
    u = report["undo_redo"]
    assert u["all_applied"] and u["undo_exact"] and u["undo_mesh_exact"], u
    assert u["redo_exact"] and u["redo_mesh_exact"] and u["deterministic"], u
    assert u["final_bytes"] > 0 and len(u["final_sha"]) == 64


@pytest.mark.godot
def test_baked_room_is_one_mesh_with_collision_lightmap_uvs_and_level_metres(
    blockout_report: tuple[Path, dict[str, Any]],
) -> None:
    _, report = blockout_report
    b = report["bake"]
    res = b["result"]
    assert res["ok"] and res["source_count"] == 2 and res["closed"] and res["manifold"] and res["outward"], res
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
    assert perf["initial_manifold"] and perf["final_manifold"], perf
    # Single worst tick must stay within 2x of the 5 ms desktop budget (10 ms).
    assert report["cpu_ms"] <= PUSH_PULL_TEST_LIMIT_MS, perf
    assert report["memory_bytes"] >= 0


@pytest.mark.godot
def test_edge_cases_idle_zero_cost_debug_view_isolation_and_export_strip(
    blockout_report: tuple[Path, dict[str, Any]],
) -> None:
    _, report = blockout_report
    edge = report["edge_cases"]
    for name, ok in edge["refused"].items():
        assert ok, f"invalid input {name} was not refused"
    assert edge["untouched"]
    assert edge["idle_processing_off"] and edge["idle_rebuilds"] == 0
    assert edge["debug_wire_ok"] and edge["debug_wire_verts"] > 0
    assert edge["debug_idle_rebuilds"] == 0 and edge["debug_processing_off"] and edge["wire_hidden"]
    assert edge["two_instances_isolated"]
    assert edge["reenter_ok"] and edge["internal_previews"] == 1
    assert edge["export_stripped_count"] == 1 and edge["export_kept_baked"]
    assert edge["export_skips_addon_path"] and edge["export_keeps_game_path"]


@pytest.mark.godot
def test_cli_blockout_bake_end_to_end_on_isolated_project(tmp_path: Path) -> None:
    project = tmp_path / "blockout_proj"
    (project / "addons").mkdir(parents=True)
    shutil.copytree(ADDON_DIR, project / "addons" / "aaa_blockout")
    (project / "project.godot").write_text(
        'config_version=5\n\n[application]\n\nconfig/name="blockout_test"\n', encoding="utf-8"
    )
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
