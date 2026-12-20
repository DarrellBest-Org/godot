"""The handoff's definition of done, driven through MCP the way an agent would: discover the tools, export a
Blender asset, edit and reopen a scene, play the game live (capture, move, interact, pause, resume, reset),
catch a seeded gameplay defect, fix it (rerun clean) and compare frames."""

from __future__ import annotations

import json
from collections.abc import Iterator
from pathlib import Path
from typing import Any

import pytest
from mcp import Client

from aaa_platform import mcp_server
from aaa_platform.config import Settings

pytestmark = [pytest.mark.anyio, pytest.mark.godot, pytest.mark.render, pytest.mark.blender]
ROOT = Path(__file__).resolve().parents[1]
SCRATCH = "res://.aaa_e2e"


@pytest.fixture
def anyio_backend() -> str:
    return "asyncio"


@pytest.fixture
def fresh_server(settings: Settings) -> Iterator[None]:
    scratch = settings.inside_project(SCRATCH)
    yield
    for file in sorted(scratch.glob("*")) if scratch.is_dir() else []:
        file.unlink()
    if scratch.is_dir():
        scratch.rmdir()


async def call(client: Client, tool: str, **arguments: Any) -> dict[str, Any]:
    result = await client.call_tool(tool, arguments)
    assert not result.is_error, result.content[0].text
    data: dict[str, Any] = result.structured_content or json.loads(result.content[0].text)
    return data.get("result", data) if set(data) == {"result"} else data


async def test_an_agent_can_build_play_break_fix_and_compare(fresh_server: None, tmp_path: Path) -> None:
    async with Client(mcp_server.server) as client:
        assert (await call(client, "doctor"))["ok"]

        kit = await call(
            client, "kit_export", script=str(ROOT / "blender/pool_kit.py"), out=str(tmp_path / "kit"), seed=7
        )
        assert "pool_floor_2x2.glb" in kit["files"]

        edited = f"{SCRATCH}/pool_edited.tscn"
        await call(
            client,
            "scene_edit",
            scene="res://slices/pool/pool.tscn",
            save_as=edited,
            ops=[{"op": "set", "node": "Player", "property": "walk_speed", "value": 3.25}],
        )
        reopened = await call(
            client,
            "scene_edit",
            scene=edited,
            save=False,
            ops=[{"op": "get", "node": "Player", "property": "walk_speed"}],
        )
        assert "3.25" in json.dumps(reopened["results"][0])

        run = await call(client, "run_start", width=640, height=360)
        run_id = run["run_id"]
        try:
            frame = await client.call_tool("run_capture", {"run_id": run_id, "view": "view_1_entrance"})
            assert frame.content[0].type == "image"
            await call(client, "run_place", run_id=run_id, x=-11.1, y=0.05, z=-4.0, yaw_degrees=90)
            await call(client, "run_input", run_id=run_id, action="interact")
            state = await call(client, "run_state", run_id=run_id)
            assert state["breaker"]["lamps_lit"] == 2
            paused = await call(client, "run_request", run_id=run_id, request={"op": "pause"})
            assert paused["paused"] is True
            assert (await call(client, "run_request", run_id=run_id, request={"op": "resume"}))["paused"] is False
            reset = await call(client, "run_request", run_id=run_id, request={"op": "reset"})
            assert reset["breaker"]["lamps_lit"] == 0
        finally:
            stopped = await call(client, "run_stop", run_id=run_id)
        assert stopped["processes_left"] is False

        # Break the game in a scene file (sun off: visual; a work lamp dead: gameplay), catch both, then fix the
        # file and check against a separate baseline run of the untouched scene.
        pool = "res://slices/pool/pool.tscn"
        broken_scene = f"{SCRATCH}/pool_broken.tscn"
        originals = await call(
            client,
            "scene_edit",
            scene=pool,
            save=False,
            ops=[
                {"op": "get", "node": "Lighting/Sun", "property": "light_energy"},
                {"op": "get", "node": "Lighting/WorkLampWest", "property": "light_energy"},
            ],
        )
        sun_energy, lamp_energy = (str(result["value"]) for result in originals["results"])
        await call(
            client,
            "scene_edit",
            scene=pool,
            save_as=broken_scene,
            ops=[
                {"op": "set", "node": "Lighting/Sun", "property": "light_energy", "value": 0.0},
                {"op": "set", "node": "Lighting/WorkLampWest", "property": "light_energy", "value": 0.0},
            ],
        )
        view = "shots/view_2_sunlight.png"
        baseline = await call(client, "playtest", route=None, width=640, height=360)
        assert baseline["status"] == "pass", baseline["lines"]
        broken = await call(client, "playtest", scene=broken_scene, width=640, height=360)
        assert broken["status"] == "fail"
        route = next(step for step in broken["steps"] if step["step"] == "route")
        assert "lamps_lit is 1, expected 2" in route["reason"]
        seen = await call(
            client,
            "compare_images",
            reference=str(Path(baseline["artifacts"]) / view),
            candidate=str(Path(broken["artifacts"]) / view),
            threshold=0.95,
            out=str(tmp_path / "c1"),
        )
        assert seen["verdict"] == "fail"

        await call(
            client,
            "scene_edit",
            scene=broken_scene,
            ops=[
                {"op": "set", "node": "Lighting/Sun", "property": "light_energy", "value_text": sun_energy},
                {"op": "set", "node": "Lighting/WorkLampWest", "property": "light_energy", "value_text": lamp_energy},
            ],
        )
        fixed = await call(client, "playtest", scene=broken_scene, width=640, height=360)
        assert fixed["status"] == "pass", fixed["lines"]
        report = await call(
            client,
            "compare_images",
            reference=str(Path(baseline["artifacts"]) / view),
            candidate=str(Path(fixed["artifacts"]) / view),
            threshold=0.95,
            out=str(tmp_path / "c2"),
        )
        assert report["verdict"] == "pass", report


async def test_an_agent_can_report_a_spot_capture_any_pose_and_check_seams() -> None:
    async with Client(mcp_server.server) as client:
        run_id = (await call(client, "run_start", width=320, height=180, spot="-11.2,0.05,-1,-90,-5"))["run_id"]
        try:
            report = await call(client, "run_report", run_id=run_id, note="dark corner", name="corner")
            assert report["spot"].startswith("-11.200,") and Path(report["frame"]).is_file()
            pose = await client.call_tool("run_capture_at", {"run_id": run_id, "x": 0, "y": 1.6, "z": 2})
            assert not pose.is_error and pose.content[0].type == "image"
            zones = await call(client, "run_events", run_id=run_id, category="audio_zone")
            assert zones["events"][-1]["zone"] == "Hall"  # the scene spawns in the corridor, the spot is in the hall
            seams = await call(client, "seam_test", run_id=run_id)
            assert seams["status"] == "pass", seams
        finally:
            await call(client, "run_stop", run_id=run_id)
