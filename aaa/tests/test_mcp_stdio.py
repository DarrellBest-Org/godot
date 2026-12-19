"""The real MCP server binary over stdio, the way Codex or Claude Code launches it."""

from __future__ import annotations

import os
import shutil
import sys
from pathlib import Path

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
