"""Running the tools: one place that knows about virtual displays, timeouts and cleaning up after itself."""

from __future__ import annotations

import os
import shutil
import signal
import subprocess
import time
from dataclasses import dataclass
from pathlib import Path

from aaa_platform.errors import AaaError


@dataclass(frozen=True)
class Completed:
    returncode: int
    output: str
    seconds: float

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
) -> Completed:
    """Runs to completion with a hard timeout. On timeout the whole process group is killed."""
    started = time.monotonic()
    process = subprocess.Popen(
        command,
        cwd=cwd,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        errors="replace",
        start_new_session=True,
        env={**os.environ, **(env or {})},
    )
    try:
        output, _ = process.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        kill_group(process)
        output, _ = process.communicate()
        if log is not None:
            log.parent.mkdir(parents=True, exist_ok=True)
            log.write_text(output)
        raise AaaError(
            "timeout",
            f"{Path(command[0]).name} did not finish within {timeout:.0f} s and was stopped.",
            log=str(log) if log else None,
            tail=tail(output),
        ) from None
    if log is not None:
        log.parent.mkdir(parents=True, exist_ok=True)
        log.write_text(output)
    return Completed(process.returncode, output, time.monotonic() - started)


def kill_group(process: subprocess.Popen[str], grace: float = 3.0) -> None:
    """Stops a process started with ``start_new_session=True`` and everything it spawned."""
    if process.poll() is not None:
        return
    try:
        group = os.getpgid(process.pid)
    except ProcessLookupError:
        return
    for sig in (signal.SIGTERM, signal.SIGKILL):
        try:
            os.killpg(group, sig)
        except ProcessLookupError:
            return
        try:
            process.wait(timeout=grace)
            return
        except subprocess.TimeoutExpired:
            continue


def group_alive(pgid: int) -> bool:
    try:
        os.killpg(pgid, 0)
    except (ProcessLookupError, PermissionError):
        return False
    return True


def tail(text: str, lines: int = 25) -> str:
    return "\n".join(text.splitlines()[-lines:])
