"""process.start_minimized + keep_off_screen (AAA_OFFSCREEN=1, Windows): a Godot test window never shows on a
monitor, and it is restored (Godot does not draw while minimized).

Godot is the child because the behaviour depends on the program: Godot opens its first window with the show
command the launcher gives (minimized), while Tk, for one, ignores it. And Godot does not read its window
messages while it loads, which is what makes a plain move arrive seconds late. The window is sampled every few
milliseconds from here; it may be minimized or off to the left of every monitor, never on one.
"""

from __future__ import annotations

import subprocess
import time

import pytest

from aaa_platform import process
from aaa_platform.config import Settings

pytestmark = [
    pytest.mark.skipif(not process.WINDOWS, reason="Windows only: other systems use xvfb"),
    pytest.mark.godot,
    pytest.mark.render,
]

Window = tuple[bool, bool, int, int, int, int]  # visible, minimized, left, top, right, bottom


def _windows_of(pid: int) -> list[Window]:
    """Each top-level window ``pid`` owns, with the rectangle a person sees: DWM's frame bounds, which leave
    out the invisible resize border that GetWindowRect includes (8 px on each side here)."""
    import ctypes
    from ctypes import wintypes

    dwmapi = ctypes.WinDLL("dwmapi")  # type: ignore[attr-defined]
    dwmapi.DwmGetWindowAttribute.argtypes = [wintypes.HWND, wintypes.DWORD, ctypes.c_void_p, wintypes.DWORD]
    user32 = ctypes.WinDLL("user32")  # type: ignore[attr-defined]
    enum_proc = ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HWND, wintypes.LPARAM)  # type: ignore[attr-defined]
    user32.EnumWindows.argtypes = [enum_proc, wintypes.LPARAM]
    user32.GetWindowThreadProcessId.argtypes = [wintypes.HWND, ctypes.POINTER(wintypes.DWORD)]
    user32.GetWindowRect.argtypes = [wintypes.HWND, ctypes.POINTER(wintypes.RECT)]
    user32.IsWindowVisible.argtypes = [wintypes.HWND]
    user32.IsIconic.argtypes = [wintypes.HWND]
    found: list[Window] = []

    def visit(hwnd: int, _: int) -> bool:
        owner = wintypes.DWORD()
        user32.GetWindowThreadProcessId(hwnd, ctypes.byref(owner))
        if owner.value == pid:
            rect = wintypes.RECT()
            frame_bounds = 9  # DWMWA_EXTENDED_FRAME_BOUNDS
            if dwmapi.DwmGetWindowAttribute(hwnd, frame_bounds, ctypes.byref(rect), ctypes.sizeof(rect)) != 0:
                user32.GetWindowRect(hwnd, ctypes.byref(rect))
            visible, minimized = bool(user32.IsWindowVisible(hwnd)), bool(user32.IsIconic(hwnd))
            found.append((visible, minimized, rect.left, rect.top, rect.right, rect.bottom))
        return True

    user32.EnumWindows(enum_proc(visit), 0)
    return found


def _desktop_left() -> int:
    import ctypes

    return int(ctypes.WinDLL("user32").GetSystemMetrics(76))  # type: ignore[attr-defined]  # SM_XVIRTUALSCREEN


def test_a_loading_godot_window_never_shows_on_a_monitor(settings: Settings) -> None:
    command = [
        str(settings.require_godot()),
        "--path",
        str(settings.require_project()),
        "--audio-driver",
        "Dummy",
        "--quit-after",
        "120",
    ]
    child = subprocess.Popen(
        command,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        text=True,
        **process.own_group(),
        **process.start_minimized(),
        encoding="utf-8",
    )
    process.keep_off_screen(child)
    desktop_left = _desktop_left()
    on_monitor: list[tuple[float, Window]] = []
    restored_off_screen = False
    started = time.monotonic()
    try:
        while child.poll() is None and time.monotonic() - started < 120:
            for window in _windows_of(child.pid):
                visible, minimized, _, _, right, _ = window
                if visible and not minimized:
                    if right > desktop_left:
                        on_monitor.append((round(time.monotonic() - started, 3), window))
                    else:
                        restored_off_screen = True
            time.sleep(0.003)
    finally:
        process.kill_group(child)
    assert child.returncode == 0, "Godot did not quit by itself after its frames"
    assert not on_monitor, f"the window was on a monitor: {on_monitor[:5]}"
    assert restored_off_screen, "the window was never restored, so Godot would not have drawn"
