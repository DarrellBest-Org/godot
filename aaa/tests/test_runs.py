"""RunManager.request against a fake game: replies, errors, a stale reply, a game that vanished."""

from __future__ import annotations

import json
import socket
import subprocess
import sys
import threading
from collections.abc import Callable, Iterator
from pathlib import Path
from typing import Any

import pytest

from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.godot import LiveRun, RunManager, request_timeout

Answer = Callable[[dict[str, Any]], dict[str, Any] | str | None]


@pytest.fixture
def fake_game(settings: Settings, tmp_path: Path) -> Iterator[Callable[[Answer], tuple[RunManager, str]]]:
    """A loopback server that answers each request with ``answer(request)`` (None: hang up; text: sent as it is)."""
    listeners: list[socket.socket] = []
    sleepers: list[subprocess.Popen[str]] = []

    def start(answer: Answer) -> tuple[RunManager, str]:
        listener = socket.create_server(("127.0.0.1", 0))
        listeners.append(listener)

        def serve() -> None:
            while True:
                try:
                    connection, _ = listener.accept()
                except OSError:
                    return
                with connection:
                    request = json.loads(connection.makefile().readline())
                    reply = answer(request)
                    if isinstance(reply, str):
                        connection.sendall(reply.encode())
                    elif reply is not None:
                        connection.sendall((json.dumps(reply) + "\n").encode())

        threading.Thread(target=serve, daemon=True).start()
        sleeper = subprocess.Popen(
            [sys.executable, "-c", "import time; time.sleep(60)"], text=True, start_new_session=True, encoding="utf-8"
        )
        sleepers.append(sleeper)
        manager = RunManager(settings)
        manager.runs["fake"] = LiveRun("fake", listener.getsockname()[1], tmp_path, sleeper)
        return manager, "fake"

    yield start
    for listener in listeners:
        listener.close()
    for sleeper in sleepers:
        sleeper.kill()
        sleeper.wait()


def test_a_reply_returns_its_result(fake_game: Callable[[Answer], tuple[RunManager, str]]) -> None:
    manager, run = fake_game(lambda r: {"id": r["id"], "ok": True, "result": {"echo": r["op"]}})
    assert manager.request(run, {"op": "state"}) == {"echo": "state"}


def test_a_game_error_keeps_its_code(fake_game: Callable[[Answer], tuple[RunManager, str]]) -> None:
    manager, run = fake_game(
        lambda r: {"id": r["id"], "ok": False, "error": {"code": "no_player", "message": "no player"}}
    )
    with pytest.raises(AaaError) as error:
        manager.request(run, {"op": "look"})
    assert error.value.code == "no_player"


def test_a_reply_to_another_request_is_refused(fake_game: Callable[[Answer], tuple[RunManager, str]]) -> None:
    manager, run = fake_game(lambda r: {"id": r["id"] + 100, "ok": True, "result": {}})
    with pytest.raises(AaaError) as error:
        manager.request(run, {"op": "state"})
    assert error.value.code == "stale_reply"


def test_a_hang_up_is_reported_as_disconnected(fake_game: Callable[[Answer], tuple[RunManager, str]]) -> None:
    manager, run = fake_game(lambda r: None)
    with pytest.raises(AaaError) as error:
        manager.request(run, {"op": "state"})
    assert error.value.code == "disconnected"


def test_a_reply_cut_short_is_reported_as_disconnected(fake_game: Callable[[Answer], tuple[RunManager, str]]) -> None:
    manager, run = fake_game(lambda r: '{"id": 1, "ok": tr')
    with pytest.raises(AaaError) as error:
        manager.request(run, {"op": "state"})
    assert error.value.code == "disconnected"


def test_an_unknown_run_lists_the_live_ones(settings: Settings) -> None:
    with pytest.raises(AaaError) as error:
        RunManager(settings).request("nope", {"op": "state"})
    assert error.value.code == "no_run"


def test_a_lighting_switch_may_take_longer_than_a_plain_request() -> None:
    """It draws ten frames and every reflection probe again: the pool took over 120 s on a software renderer."""
    assert request_timeout({"op": "lighting", "mode": "sky_only"}) >= 600 > request_timeout({"op": "state"})
