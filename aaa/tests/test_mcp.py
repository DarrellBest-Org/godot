"""The MCP server in-process: its tool list, and a tool error carrying the platform's JSON error."""

from __future__ import annotations

import json
from pathlib import Path

import pytest
from mcp import Client

from aaa_platform import mcp_server

pytestmark = pytest.mark.anyio

EXPECTED = {
    "doctor",
    "kit_export",
    "blender_script",
    "import_assets",
    "build_scene",
    "scene_tree",
    "scene_edit",
    "scene_diff",
    "scene_merge",
    "bake",
    "blockout_bake",
    "export",
    "export_templates",
    "validate_assets",
    "ui_audit",
    "audit_assets",
    "measure_loudness",
    "generate_lipsync",
    "render_lighting_reference",
    "make_graffiti_decal",
    "make_leaf_texture",
    "grow_tree",
    "make_leaf_atlas",
    "bake_impostor",
    "bake_wear",
    "bake_wetness",
    "import_splats",
    "make_tile_wear",
    "scan_material",
    "make_stained_glass",
    "import_ies",
    "reduce_foliage",
    "make_stain_texture",
    "measure_ghost_trail",
    "measure_motion_blur",
    "measure_impostor_swap",
    "body_bench",
    "measure_lod_pop",
    "lod_gate",
    "measure_sky_day",
    "measure_world_stream",
    "measure_physics_bench",
    "audit_animation",
    "make_poster_texture",
    "make_crack_texture",
    "playtest",
    "explore",
    "compare_images",
    "view_image",
    "run_start",
    "run_list",
    "run_request",
    "run_state",
    "run_capture",
    "baseline_check",
    "baseline_approve",
    "baseline_list",
    "perf_gate",
    "perf_approve",
    "run_capture_at",
    "run_events",
    "run_report",
    "measure_stability",
    "seam_test",
    "survey",
    "run_fit_camera",
    "run_input",
    "run_device_input",
    "run_bindings",
    "run_look",
    "run_place",
    "run_set",
    "run_stop",
    "editor_start",
    "editor_state",
    "editor_create",
    "editor_move",
    "editor_undo",
    "editor_redo",
    "editor_save",
    "editor_replay",
    "editor_stop",
}


@pytest.fixture
def anyio_backend() -> str:
    return "asyncio"


async def test_the_server_lists_every_tool() -> None:
    async with Client(mcp_server.server) as client:
        tools = {tool.name for tool in (await client.list_tools()).tools}
    assert tools == EXPECTED


async def test_a_failure_comes_back_as_the_platform_error(tmp_path: Path) -> None:
    async with Client(mcp_server.server) as client:
        result = await client.call_tool(
            "compare_images", {"reference": str(tmp_path / "missing.png"), "candidate": str(tmp_path / "missing.png")}
        )
    assert result.is_error
    text = result.content[0].text  # the SDK prefixes "Error executing tool ...: "
    error = json.loads(text[text.index("{") :])
    assert error["error"]["code"] == "no_image"


async def test_view_image_returns_an_image(tmp_path: Path) -> None:
    from PIL import Image

    Image.new("RGB", (2000, 100), (1, 2, 3)).save(tmp_path / "wide.png")
    async with Client(mcp_server.server) as client:
        result = await client.call_tool("view_image", {"path": str(tmp_path / "wide.png"), "max_width": 500})
    assert not result.is_error
    assert result.content[0].type == "image"


async def test_device_input_lists_the_valid_devices() -> None:
    async with Client(mcp_server.server) as client:
        tool = next(t for t in (await client.list_tools()).tools if t.name == "run_device_input")
    assert tool.input_schema["properties"]["device"]["enum"] == [
        "key",
        "pad_button",
        "pad_axis",
        "mouse_button",
        "mouse_motion",
    ]


@pytest.mark.parametrize(
    ("reference", "budget", "code"), [("/etc/hostname", 10, "bad_path"), ("photo.png", 100000, "bad_budget")]
)
async def test_fit_camera_refuses_before_rendering(tmp_path: Path, reference: str, budget: int, code: str) -> None:
    from PIL import Image

    Image.new("RGB", (320, 180)).save(tmp_path / "photo.png")  # artifacts are tmp_path, so this is in scope
    path = reference if reference.startswith("/") else str(tmp_path / reference)
    arguments = {"run_id": "no-such-run", "reference": path, "position": [0, 1, 0], "rotation_degrees": [0, 0, 0]}
    async with Client(mcp_server.server) as client:
        result = await client.call_tool("run_fit_camera", {**arguments, "budget": budget})
    assert result.is_error
    text = result.content[0].text
    assert json.loads(text[text.index("{") :])["error"]["code"] == code


@pytest.mark.parametrize(
    ("tool", "arguments", "method"),
    [
        ("bake_wear", {"scene": "res://a.tscn"}, "wear"),
        ("blockout_bake", {"scene": "res://a.tscn"}, "blockout_bake"),
        ("bake_impostor", {"model": "res://a.tscn"}, "impostor"),
        ("measure_lod_pop", {"model": "res://a.tscn"}, "lod_pop"),
        ("lod_gate", {"paths": ["res://a.tscn"]}, "lod_gate"),
        ("measure_sky_day", {}, "sky_day"),
        ("measure_world_stream", {}, "world_stream"),
        ("measure_physics_bench", {}, "physics_bench"),
        ("audit_animation", {"target": "res://a.tscn"}, "anim_audit"),
        ("measure_impostor_swap", {"model": "res://a.tscn", "impostor": "res://b.tscn"}, "impostor_swap"),
        ("measure_ghost_trail", {}, "ghost_trail"),
        ("measure_motion_blur", {}, "motion_blur"),
        ("audit_assets", {}, "audit"),
        ("ui_audit", {"scene": "res://menu.tscn"}, "ui_audit"),
        ("explore", {"scene": "res://a.tscn", "minutes": 1.0}, "explore"),
    ],
)
async def test_tools_that_run_godot_on_the_project_take_turns(
    monkeypatch: pytest.MonkeyPatch, tool: str, arguments: dict[str, object], method: str
) -> None:
    held: list[bool] = []

    class Fake:
        def __getattr__(self, name: str) -> object:
            assert name == method
            return lambda *_, **__: held.append(mcp_server._project_lock.locked()) or {}

    monkeypatch.setattr(mcp_server, "platform", Fake)
    async with Client(mcp_server.server) as client:
        await client.call_tool(tool, arguments)
    assert held == [True], "two at once would import and write the same project"
