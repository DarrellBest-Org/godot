"""Running the tools: one place that knows about virtual displays, timeouts and cleaning up after itself."""

from __future__ import annotations

import contextlib
import math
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


_running: set[subprocess.Popen[str]] = set()  # the children run() is waiting for


def stop_running() -> None:
    """Stops whatever ``run`` was still waiting for when it was interrupted. A child has a session of its own, so
    a Ctrl-C in the terminal never reaches it and the game would play on without a parent."""
    for process in tuple(_running):
        kill_group(process)
        _running.discard(process)


class ReadyWatch:
    """Tells a game that is slow to start from one that hangs. Fed the game's output line by line, ``problem()``
    says why to stop it: no sign of life for ``window`` seconds, or not ready ``limit`` seconds after the start.
    Signs of life are the start itself and each line with ``PROGRESS`` (harness.gd prints one when it loads, when
    the scene is up and as warm-up frames are drawn). Other output does not count: a game whose harness failed to
    load may print on and never get ready. After the first sign of life the silence may last ``frame_window`` seconds,
    if given: nothing can be printed while one frame is drawn, and the first compiles every shader. Once ``marker``
    was seen there is no problem any more."""

    PROGRESS = "HARNESS STARTING"

    def __init__(
        self, marker: str, window: float, limit: float = math.inf, *, frame_window: float | None = None
    ) -> None:
        self.marker = marker
        self.window = window
        self.limit = limit
        self.frame_window = window if frame_window is None else frame_window
        self.started = self._alive = time.monotonic()
        self.ready_seconds: float | None = None
        self._last = ""

    def see(self, line: str) -> None:
        if self.ready_seconds is not None:
            return
        if self.marker in line:
            self.ready_seconds = time.monotonic() - self.started
        elif self.PROGRESS in line:
            self._alive = time.monotonic()
            self._last = line.strip()

    def problem(self) -> str | None:
        if self.ready_seconds is not None:
            return None
        now = time.monotonic()
        if now - self.started > self.limit:
            return f"was still starting after {self.limit:.0f} s (last: {self._last or 'no sign of the test harness'})"
        if now - self._alive <= (self.frame_window if self._last else self.window):
            return None
        if self._last:
            return f"hung while starting: nothing for {self.frame_window:.0f} s after {self._last!r}"
        return (
            f"never printed {self.marker!r} and gave no sign of the test harness within {self.window:.0f} s (did it "
            "fail to load? see the log)"
        )


def cannot_start(command: list[str], error: OSError) -> AaaError:
    """For a program that is there but is not one: a folder (macOS's Godot.app), a file that may not run."""
    return AaaError("cannot_start", f"Cannot run {command[0]}: {error.strerror or error}. Check the path to the tool.")


def run(
    command: list[str],
    *,
    timeout: float,
    cwd: Path | None = None,
    log: Path | None = None,
    env: dict[str, str] | None = None,
    ready_marker: str | None = None,
    ready_timeout: float = 240.0,
    frame_timeout: float | None = None,
    start_limit: float | None = None,
    offscreen: bool = False,
    quiet_timeout: float | None = None,
) -> Completed:
    """Runs to completion with a hard timeout. On timeout the whole process group is killed.

    With ``ready_marker``, the run is stopped early with ``not_ready`` when it shows no progress towards that
    text for ``ready_timeout`` seconds (``ReadyWatch``): a game whose test harness failed to load would otherwise
    idle until the full timeout. ``frame_timeout`` is the silence allowed once the harness is up and frames are drawn
    (default: the same). With ``start_limit``, getting ready may take that long and ``timeout`` counts from
    then on, so a slow start does not eat the time for the work.
    ``offscreen`` keeps the child's windows hidden (``start_hidden``, ``keep_hidden``). With
    ``quiet_timeout``, a run that prints nothing for that long is stopped with ``stalled`` (a hung program).
    """
    started = time.monotonic()
    try:
        process = subprocess.Popen(
            command,
            cwd=cwd,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            errors="replace",
            env={**os.environ, **(env or {})},
            **own_group(),
            **(start_hidden() if offscreen else {}),
            encoding="utf-8",
        )
    except OSError as error:
        raise cannot_start(command, error) from None
    _running.add(process)
    lines: list[str] = []
    watch = None
    if ready_marker is not None:
        watch = ReadyWatch(ready_marker, ready_timeout, start_limit or math.inf, frame_window=frame_timeout)
    last_output = [started]  # when the last line came, for quiet_timeout

    def read() -> None:
        assert process.stdout is not None
        for line in process.stdout:
            lines.append(line)
            last_output[0] = time.monotonic()
            if watch is not None:
                watch.see(line)

    reader = threading.Thread(target=read, daemon=True)
    reader.start()
    if offscreen:
        keep_hidden(process)
    failure: AaaError | None = None
    while process.poll() is None:
        elapsed = time.monotonic() - started
        if watch is not None and start_limit is not None:
            elapsed = 0.0 if watch.ready_seconds is None else elapsed - watch.ready_seconds
        if elapsed > timeout:
            failure = AaaError(
                "timeout", f"{Path(command[0]).name} did not finish within {timeout:.0f} s and was stopped."
            )
            break
        if quiet_timeout is not None and time.monotonic() - last_output[0] > quiet_timeout:
            failure = AaaError(
                "stalled", f"{Path(command[0]).name} printed nothing for {quiet_timeout:.0f} s and was stopped."
            )
            break
        problem = watch.problem() if watch is not None else None
        if problem is not None:
            failure = AaaError("not_ready", f"{Path(command[0]).name} {problem}, so it was stopped.")
            break
        time.sleep(0.1)
    if failure is not None:
        kill_group(process)
    with contextlib.suppress(subprocess.TimeoutExpired):
        process.wait(timeout=10)
    _running.discard(process)
    reader.join(timeout=10)
    output = "".join(lines)
    if log is not None:
        log.parent.mkdir(parents=True, exist_ok=True)
        log.write_text(output, encoding="utf-8")
    if failure is not None:
        failure.details.update(log=str(log) if log else None, tail=tail(output))
        raise failure
    return Completed(
        process.returncode if process.returncode is not None else -1,
        output,
        time.monotonic() - started,
        watch.ready_seconds if watch is not None else None,
    )


WINDOWS = os.name == "nt"


def own_group() -> dict[str, Any]:
    """Popen arguments that put the child and everything it starts in a group of its own, so it can all be
    stopped together: a new session on POSIX, a new process group on Windows."""
    if WINDOWS:
        return {"creationflags": subprocess.CREATE_NEW_PROCESS_GROUP}  # type: ignore[attr-defined, unused-ignore]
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
    for sig in (signal.SIGTERM, signal.SIGKILL):  # type: ignore[attr-defined, unused-ignore]
        try:
            os.killpg(group, sig)  # type: ignore[attr-defined, unused-ignore]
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
            os.killpg(pgid, 0)  # type: ignore[attr-defined, unused-ignore]
        except (ProcessLookupError, PermissionError):
            return False
        return True
    for entry in proc.iterdir():
        if not entry.name.isdigit():
            continue
        try:
            fields = (entry / "stat").read_text(encoding="utf-8").rsplit(")", 1)[1].split()
        except (OSError, IndexError):
            continue
        state, process_group = fields[0], int(fields[2])
        if process_group == pgid and state not in ("Z", "X"):
            return True
    return False


def start_hidden() -> dict[str, Any]:
    """Windows only: Popen arguments that make the child's first window open hidden (STARTUPINFO's show
    command, which Windows applies to a program's first ShowWindow). Hidden, not minimized: a minimized window
    still gets a taskbar button, which pops the taskbar up over a full-screen game.
    Godot still draws into a hidden window (it skips drawing only while minimized), and captures read the
    viewport. ``keep_hidden`` stays as the fallback for a window the program shows itself."""
    if not WINDOWS:
        return {}
    startup = subprocess.STARTUPINFO()  # type: ignore[attr-defined, unused-ignore]
    startup.dwFlags |= subprocess.STARTF_USESHOWWINDOW  # type: ignore[attr-defined, unused-ignore]
    startup.wShowWindow = 0  # SW_HIDE
    return {"startupinfo": startup}


def keep_hidden(process: subprocess.Popen[str]) -> threading.Thread | None:
    """Windows only: while ``process`` runs, hides each top-level window it shows, so a rendered test run
    neither covers the screen nor puts a button on the taskbar (which pops the taskbar up over a full-screen
    game) of someone using the machine.

    The program starts hidden (``start_hidden``); this is the fallback for a window the program shows itself,
    as the editor does (bakes). A shown window is hidden by a queued ``ShowWindowAsync``, which lands once the
    program reads its messages. A minimized one is restored hidden, by ``SetWindowPlacement``, to a
    rectangle whose only column on a monitor is the invisible resize border (fully off, Windows would pull it
    back on), so Godot draws again. That call waits until the
    program reads its messages (this thread blocks while the program loads; it is a daemon thread and ends with
    the program). Windows are matched by process id, so no other program's window is ever touched. Godot draws
    into a hidden window (it skips drawing only while minimized); captures read the viewport, not the screen.
    """
    if not WINDOWS:
        return None
    import ctypes
    from ctypes import wintypes

    class Placement(ctypes.Structure):
        _fields_ = (
            ("length", wintypes.UINT),
            ("flags", wintypes.UINT),
            ("showCmd", wintypes.UINT),
            ("ptMinPosition", wintypes.POINT),
            ("ptMaxPosition", wintypes.POINT),
            ("rcNormalPosition", wintypes.RECT),
        )

    user32 = ctypes.WinDLL("user32", use_last_error=True)  # type: ignore[attr-defined, unused-ignore]
    enum_proc = ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HWND, wintypes.LPARAM)  # type: ignore[attr-defined, unused-ignore]
    user32.EnumWindows.argtypes = [enum_proc, wintypes.LPARAM]
    user32.GetWindowThreadProcessId.argtypes = [wintypes.HWND, ctypes.POINTER(wintypes.DWORD)]
    user32.IsWindowVisible.argtypes = [wintypes.HWND]
    user32.IsIconic.argtypes = [wintypes.HWND]
    user32.GetWindowPlacement.argtypes = [wintypes.HWND, ctypes.POINTER(Placement)]
    user32.SetWindowPlacement.argtypes = [wintypes.HWND, ctypes.POINTER(Placement)]
    user32.ShowWindowAsync.argtypes = [wintypes.HWND, ctypes.c_int]
    user32.GetSystemMetrics.argtypes = [ctypes.c_int]
    user32.SystemParametersInfoW.argtypes = [wintypes.UINT, wintypes.UINT, ctypes.c_void_p, wintypes.UINT]
    sw_hide = 0
    sm_xvirtualscreen, sm_yvirtualscreen = 76, 77
    spi_getworkarea = 0x0030
    queued: dict[int, float] = {}  # window -> when its requests were queued, so they are not queued again

    def move_windows() -> None:
        desktop_left = user32.GetSystemMetrics(sm_xvirtualscreen)
        desktop_top = user32.GetSystemMetrics(sm_yvirtualscreen)
        # A placement's rectangle is in workspace coordinates: screen coordinates less the primary monitor's
        # work-area corner, which is not 0,0 when the taskbar is docked left or top.
        work = wintypes.RECT()
        user32.SystemParametersInfoW(spi_getworkarea, 0, ctypes.byref(work), 0)

        def visit(hwnd: int, _: int) -> bool:
            owner = wintypes.DWORD()
            user32.GetWindowThreadProcessId(hwnd, ctypes.byref(owner))
            if owner.value != process.pid or not user32.IsWindowVisible(hwnd):
                return True
            if hwnd in queued and time.monotonic() - queued[hwnd] < 1.0:
                return True  # the program has not handled the last requests yet
            if user32.IsIconic(hwnd):
                placement = Placement()
                placement.length = ctypes.sizeof(Placement)
                if not user32.GetWindowPlacement(hwnd, ctypes.byref(placement)):
                    return True  # the window went away; a zero rectangle would restore it at 0x0
                normal = placement.rcNormalPosition
                width, height = normal.right - normal.left, normal.bottom - normal.top
                # Restored with one pixel column on the leftmost monitor: fully off, Windows would pull it on.
                left, top = desktop_left - width + 1 - work.left, desktop_top - work.top
                normal.left, normal.right, normal.top, normal.bottom = left, left + width, top, top + height
                placement.showCmd, placement.flags = sw_hide, 0  # not minimized, so Godot draws; no taskbar button
                user32.SetWindowPlacement(hwnd, ctypes.byref(placement))  # waits until the program takes it
                return True
            # Hidden, not moved: a shown window, even off every monitor, has a taskbar button, which pops the
            # taskbar up over a full-screen game. The editor shows its own window, whatever the start-up says.
            user32.ShowWindowAsync(hwnd, sw_hide)
            queued[hwnd] = time.monotonic()
            return True

        user32.EnumWindows(enum_proc(visit), 0)

    def watch() -> None:
        started = time.monotonic()
        while process.poll() is None:
            move_windows()
            # Fast at first, to catch the window as it opens; then slow, to put back one the game moved.
            time.sleep(0.02 if time.monotonic() - started < 30 else 0.5)

    thread = threading.Thread(target=watch, daemon=True)
    thread.start()
    return thread


def tail(text: str, lines: int = 25) -> str:
    return "\n".join(text.splitlines()[-lines:])
