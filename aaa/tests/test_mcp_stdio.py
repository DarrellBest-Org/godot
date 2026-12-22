"""The real MCP server binary over stdio, the way Codex or Claude Code launches it."""

from __future__ import annotations

import os
import shutil
import sys
from pathlib import Path

import anyio
import pytest
from mcp import Client, StdioServerParameters

pytestmark = pytest.mark.anyio


@pytest.fixture
def anyio_backend() -> str:
    return "asyncio"


async def test_the_installed_server_answers_over_stdio() -> None:
    command = shutil.which("aaa-mcp", path=str(Path(sys.executable).parent))
    assert command, "aaa-mcp is not installed in this environment (pip install -e .)"
    parameters = StdioServerParameters(command=command, env=dict(os.environ))
    async with Client(parameters) as client:
        tools = {tool.name for tool in (await client.list_tools()).tools}
        assert {"doctor", "playtest", "run_start", "compare_images"} <= tools
        doctor = await client.call_tool("doctor", {})
    assert not doctor.is_error


@pytest.mark.skipif(not sys.platform.startswith("linux"), reason="reads /proc")
async def test_a_client_that_quits_mid_call_leaves_no_game_running(tmp_path: Path) -> None:
    """The game has a session of its own, so a client ending the server does not end the game."""
    pid_file = tmp_path / "pid"
    godot = tmp_path / "godot"
    godot.write_text(f"#!/bin/sh\necho $$ > {pid_file}.part; mv {pid_file}.part {pid_file}\nexec sleep 25\n")
    godot.chmod(0o755)
    command = shutil.which("aaa-mcp", path=str(Path(sys.executable).parent))
    assert command
    parameters = StdioServerParameters(command=command, env={**os.environ, "AAA_GODOT": str(godot)})
    async with Client(parameters) as client, anyio.create_task_group() as calls:
        calls.start_soon(client.call_tool, "doctor", {})
        with anyio.fail_after(20):
            while not pid_file.is_file():
                await anyio.sleep(0.05)
        calls.cancel_scope.cancel()
    child = Path("/proc") / pid_file.read_text().strip()
    assert not child.is_dir() or ") Z " in (child / "stat").read_text(), "the game outlived the server"
