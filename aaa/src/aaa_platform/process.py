"""Running the tools: one place that knows about virtual displays, timeouts and cleaning up after itself."""

from __future__ import annotations

import contextlib
import os
import shutil
import signal
import subprocess
import threading
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from aaa_platform.errors import AaaError


@dataclass(frozen=True)
class Completed:
    returncode: int
    output: str
    seconds: float
    ready_seconds: float | None = None  # when the ready marker appeared, if one was asked for

    def lines_with(self, *needles: str) -> list[str]:
        return [line for line in self.output.splitlines() if any(needle in line for needle in needles)]


def display_prefix(display: str, size: tuple[int, int] = (1920, 1080)) -> list[str]:
    """The command prefix that gives a child a display: nothing natively, xvfb-run otherwise."""
    if display != "xvfb":
        return []
    if shutil.which("xvfb-run") is None:
        raise AaaError(
            "no_display",
            "No display and no xvfb-run. Install xvfb, or run on a machine with a screen and set AAA_DISPLAY=native.",
        )
    return ["xvfb-run", "-a", "-s", f"-screen 0 {size[0]}x{size[1]}x24"]


def run(
    command: list[str],
    *,
    timeout: float,
    cwd: Path | None = None,
    log: Path | None = None,
    env: dict[str, str] | None = None,
    ready_marker: str | None = None,
    ready_timeout: float = 240.0,
) -> Completed:
    """Runs to completion with a hard timeout. On timeout the whole process group is killed.

    With ``ready_marker``, the output must contain that text within ``ready_timeout`` seconds, or the run is
    stopped early with ``not_ready``: a game whose test harness failed to load would otherwise idle until the
    full timeout.
    """
    started = time.monotonic()
    process = subprocess.Popen(
        command,
        cwd=cwd,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        errors="replace",
        env={**os.environ, **(env or {})},
        **own_group(),
    )
    lines: list[str] = []
    ready = threading.Event()
    ready_at: list[float] = []

    def read() -> None:
        assert process.stdout is not None
        for line in process.stdout:
            lines.append(line)
            if ready_marker is not None and not ready.is_set() and ready_marker in line:
                ready_at.append(time.monotonic() - started)
                ready.set()

    reader = threading.Thread(target=read, daemon=True)
    reader.start()
    failure: AaaError | None = None
    while process.poll() is None:
        elapsed = time.monotonic() - started
        if elapsed > timeout:
            failure = AaaError(
                "timeout", f"{Path(command[0]).name} did not finish within {timeout:.0f} s and was stopped."
            )
            break
        if ready_marker is not None and not ready.is_set() and elapsed > ready_timeout:
            failure = AaaError(
                "not_ready",
                f"{Path(command[0]).name} never printed {ready_marker!r} within {ready_timeout:.0f} s (did the test "
                "harness fail to load? see the log), so it was stopped.",
            )
            break
        time.sleep(0.1)
    if failure is not None:
        kill_group(process)
    with contextlib.suppress(subprocess.TimeoutExpired):
        process.wait(timeout=10)
    reader.join(timeout=10)
    output = "".join(lines)
    if log is not None:
        log.parent.mkdir(parents=True, exist_ok=True)
        log.write_text(output)
    if failure is not None:
        failure.details.update(log=str(log) if log else None, tail=tail(output))
        raise failure
    return Completed(
        process.returncode if process.returncode is not None else -1,
        output,
        time.monotonic() - started,
        ready_at[0] if ready_at else None,
    )


WINDOWS = os.name == "nt"


def own_group() -> dict[str, Any]:
    """Popen arguments that put the child and everything it starts in a group of its own, so it can all be
    stopped together: a new session on POSIX, a new process group on Windows."""
    if WINDOWS:
        return {"creationflags": subprocess.CREATE_NEW_PROCESS_GROUP}  # type: ignore[attr-defined]
    return {"start_new_session": True}


def kill_group(process: subprocess.Popen[str], grace: float = 3.0) -> None:
    """Stops a process started with ``own_group()`` and everything it spawned, also when the leader has
    already exited and left children behind (xvfb-run leaves Xvfb)."""
    if WINDOWS:
        if process.poll() is None:
            subprocess.run(["taskkill", "/T", "/F", "/PID", str(process.pid)], capture_output=True, check=False)
        with contextlib.suppress(subprocess.TimeoutExpired):
            process.wait(timeout=grace)
        return
    group = process.pid  # the leader of a new session is its own process group
    for sig in (signal.SIGTERM, signal.SIGKILL):
        try:
            os.killpg(group, sig)
        except (ProcessLookupError, PermissionError):
            break
        deadline = time.monotonic() + grace
        while time.monotonic() < deadline and _group_alive(group):
            time.sleep(0.05)
        if not _group_alive(group):
            break
    if process.poll() is None:
        with contextlib.suppress(subprocess.TimeoutExpired):
            process.wait(timeout=grace)


def group_alive(process: subprocess.Popen[str]) -> bool:
    """True while anything started in ``process``'s group still runs. On Windows only the leader is checked:
    ``taskkill /T`` has already ended its tree."""
    if WINDOWS:
        return process.poll() is None
    return _group_alive(process.pid)


def _group_alive(pgid: int) -> bool:
    """True while a live (not zombie) process is in the group. Zombies count as gone: in a container whose
    init does not reap, an orphan can stay a zombie forever although it no longer runs."""
    proc = Path("/proc")
    if not proc.is_dir():  # not Linux: ask the kernel, zombies and all
        try:
            os.killpg(pgid, 0)
        except (ProcessLookupError, PermissionError):
            return False
        return True
    for entry in proc.iterdir():
        if not entry.name.isdigit():
            continue
        try:
            fields = (entry / "stat").read_text().rsplit(")", 1)[1].split()
        except (OSError, IndexError):
            continue
        state, process_group = fields[0], int(fields[2])
        if process_group == pgid and state not in ("Z", "X"):
            return True
    return False


def tail(text: str, lines: int = 25) -> str:
    return "\n".join(text.splitlines()[-lines:])
