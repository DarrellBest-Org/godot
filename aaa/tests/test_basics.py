from __future__ import annotations

import dataclasses
import json
import os
import signal
import subprocess
import sys
import time
from pathlib import Path
from typing import Any

import pytest

from aaa_platform import cli, process
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.godot import Godot, RunManager, engine_errors, spot_arg

ROOT_BLENDER = Path(__file__).resolve().parents[1] / "blender"


def test_paths_outside_the_project_are_refused(settings: Settings) -> None:
    assert settings.inside_project("res://slices/pool/pool.tscn").name == "pool.tscn"
    for bad in ("res://../secret", "/etc/passwd", "user://x", "res://a/../../b", "res:///etc/passwd"):
        with pytest.raises(AaaError) as error:
            settings.inside_project(bad)
        assert error.value.code == "bad_path"


def test_engine_errors_skip_machine_noise() -> None:
    log = "\n".join(
        [
            "ERROR: All audio drivers failed, falling back to the dummy driver.",
            "   at: ...",
            "SCRIPT ERROR: Invalid call. Nonexistent function 'x' in base 'Nil'.",
            "   at: res://player/player.gd:12",
            "WARNING: something harmless",
        ]
    )
    assert engine_errors(log) == ["SCRIPT ERROR: Invalid call. Nonexistent function 'x' in base 'Nil'."]


@pytest.mark.skipif(not sys.platform.startswith("linux"), reason="reads /proc; Windows uses taskkill /T instead")
def test_a_timeout_kills_the_whole_process_group(tmp_path: Path) -> None:
    marker = tmp_path / "child.pid"
    script = (
        f"import os, subprocess, sys, time; c = subprocess.Popen([sys.executable, '-c', "
        f"'import time; time.sleep(60)']); open({str(marker)!r}, 'w').write(str(c.pid)); time.sleep(60)"
    )
    started = time.monotonic()
    with pytest.raises(AaaError) as error:
        process.run([sys.executable, "-c", script], timeout=2)
    assert error.value.code == "timeout"
    assert time.monotonic() - started < 15
    child = int(marker.read_text(encoding="utf-8"))
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        try:
            Path(f"/proc/{child}").stat()
        except FileNotFoundError:
            break
        time.sleep(0.1)
    assert (
        not Path(f"/proc/{child}").exists() or "Z" in Path(f"/proc/{child}/stat").read_text(encoding="utf-8").split()[2]
    )


def test_utf8_output_survives_the_pipe_and_the_log(tmp_path: Path) -> None:
    """Godot prints UTF-8. Windows' default text encoding (cp1252) garbled it, or failed on characters it lacks."""
    text = "Fehler: Größe → ✓ 水"
    child = f"import sys; sys.stdout.buffer.write({text!r}.encode('utf-8') + b'\\n')"
    log = tmp_path / "child.log"
    result = process.run([sys.executable, "-c", child], timeout=30, log=log)
    assert text in result.output
    assert text in log.read_text(encoding="utf-8")


# "resolution" is the stretch base size (1280x720 here) and must not count: only the size really rendered does.
# The harness renders at the size asked even in a shrunk window (render_size), so then there is nothing to warn of.
@pytest.mark.parametrize(
    ("drawn", "rendered", "warned"),
    [
        ((2560, 1421), None, True),
        ((2560, 1440), None, False),
        ((2560, 1421), (2560, 1440), False),
        ((2560, 1421), (2560, 1421), True),
    ],
)
def test_a_run_drawn_at_another_size_says_so(
    settings: Settings,
    monkeypatch: pytest.MonkeyPatch,
    drawn: tuple[int, int],
    rendered: tuple[int, int] | None,
    warned: bool,
) -> None:
    """Windows shrinks a window that does not fit the screen; the result must not pass that off as the size asked."""
    from aaa_platform.godot import Godot

    godot = Godot(dataclasses.replace(settings, godot=Path(sys.executable), display="native"))
    monkeypatch.setattr(godot, "ensure_imported", lambda: False)
    monkeypatch.setattr(process, "run", lambda *args, **kwargs: process.Completed(0, "", 1.0, 0.5))
    monkeypatch.setattr(
        godot,
        "_result",
        lambda *args: {
            "status": "pass",
            "run": {
                "resolution": [1280, 720],
                "window_size": list(drawn),
                **({"render_size": list(rendered)} if rendered else {}),
            },
        },
    )
    report = godot.playtest(resolution=(2560, 1440), route=None)
    assert ("resolution_warning" in report) is warned
    if warned:
        assert "2560x1421" in report["resolution_warning"] and "2560x1440" in report["resolution_warning"]


def test_cli_prints_json_and_exits_2_for_a_missing_tool(
    monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str], tmp_path: Path
) -> None:
    monkeypatch.setenv("AAA_GODOT", str(tmp_path / "no-godot"))
    code = cli.main(["import"])
    printed = json.loads(capsys.readouterr().out)
    assert code == 2
    assert printed["error"]["code"] == "godot_not_found"


def test_cli_compare_exit_code_follows_the_verdict(capsys: pytest.CaptureFixture[str], tmp_path: Path) -> None:
    from PIL import Image

    Image.new("RGB", (64, 64), (10, 20, 30)).save(tmp_path / "a.png")
    Image.new("RGB", (64, 64), (200, 20, 30)).save(tmp_path / "b.png")
    same = cli.main(
        [
            "compare",
            str(tmp_path / "a.png"),
            str(tmp_path / "a.png"),
            "--out",
            str(tmp_path / "o1"),
            "--threshold",
            "0.9",
        ]
    )
    different = cli.main(
        [
            "compare",
            str(tmp_path / "a.png"),
            str(tmp_path / "b.png"),
            "--out",
            str(tmp_path / "o2"),
            "--threshold",
            "0.9",
        ]
    )
    capsys.readouterr()
    assert (same, different) == (0, 1)


def test_cli_rejects_a_bad_resolution() -> None:
    with pytest.raises(SystemExit):
        cli.build_parser().parse_args(["playtest", "--resolution", "wide"])


def test_tools_stay_in_scope(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    from aaa_platform.service import Platform

    outside = tmp_path.parent / f"{tmp_path.name}-outside"
    outside.mkdir()
    (outside / "a.png").write_bytes(b"")
    (outside / "evil.py").write_text("print('ran')\n", encoding="utf-8")
    platform = Platform(Settings.load())
    for call in (
        lambda: platform.compare(str(outside / "a.png"), str(outside / "a.png")),  # read outside
        lambda: platform.compare(str(tmp_path / "x.png"), str(tmp_path / "x.png"), out=str(outside / "o")),  # write
        lambda: platform.export_kit(str(ROOT_BLENDER / "pool_kit.py"), str(outside / "kit")),  # write
        lambda: platform.readable("/etc/passwd"),
    ):
        with pytest.raises(AaaError) as error:
            call()
        assert error.value.code == "bad_path"
    with pytest.raises(AaaError) as error:
        platform.blender_script(str(tmp_path / "evil.py"))  # readable, but not a script directory
    assert error.value.code == "script_not_allowed"

    settings = Settings.load()
    with pytest.raises(AaaError):  # the platform's own code is readable, never writable
        settings.writable(settings.root / "src" / "aaa_platform" / "x.py")
    assert settings.writable(settings.root / "sources" / "kit.blend").name == "kit.blend"  # asset sources are
    with pytest.raises(AaaError):  # a script folder never is: a tool that wrote a script could then run it
        settings.writable(settings.root / "blender" / "new.py")
    monkeypatch.setenv("AAA_WRITE_PATHS", str(outside))
    assert Settings.load().writable(outside / "o") == (outside / "o").resolve()

    monkeypatch.setenv("AAA_ALLOW_PATHS", str(outside))
    assert Platform(Settings.load()).readable(str(outside / "a.png")) == (outside / "a.png").resolve()
    monkeypatch.setenv("AAA_ALLOW_ANY_SCRIPT", "1")
    assert Settings.load().runnable_script(outside / "evil.py") == (outside / "evil.py").resolve()


def test_a_spot_is_checked_before_godot_starts() -> None:
    assert spot_arg(" 1, 2.5,-3,90 ") == "--aaa-spot=1,2.5,-3,90"
    assert spot_arg("0,0,0,0,-10") == "--aaa-spot=0,0,0,0,-10"
    for bad in ("1,2,3", "1,2,3,4,5,6", "a,b,c,d", "1,2,nan,4", "1,2,3,inf"):
        with pytest.raises(AaaError) as error:
            spot_arg(bad)
        assert error.value.code == "bad_spot"


@pytest.mark.parametrize(("codes", "ok"), [((0xC0000005, 0), True), ((0xC0000005,) * 3, False), ((1,), False)])
def test_an_import_that_crashes_on_exit_is_run_again(
    settings: Settings, monkeypatch: pytest.MonkeyPatch, tmp_path: Path, codes: tuple[int, ...], ok: bool
) -> None:
    """Godot 4.7.2 on Windows sometimes crashes (access violation) at the end of --import on a fresh project (1 run
    in 5, plain Godot, 2026-12-20). The import is run again; any other failure still fails."""
    from aaa_platform.godot import Godot

    project = tmp_path / "game"  # a fake Godot writes nothing, so the import cache folder is made here
    (project / ".godot").mkdir(parents=True)
    (project / "project.godot").write_text("", encoding="utf-8")
    godot = Godot(dataclasses.replace(settings, godot=Path(sys.executable), project=project, artifacts=tmp_path))
    exits = iter(codes)
    runs: list[int] = []

    def fake_run(*args: object, **kwargs: object) -> process.Completed:
        runs.append(1)
        return process.Completed(next(exits), "Godot Engine v4.7.2.stable.official\n", 1.0)

    monkeypatch.setattr(process, "run", fake_run)
    if ok:
        report = godot.import_assets()
        assert report["ok"] and len(runs) == 2 and "crashed" in report["engine_warnings"][0]
    else:
        with pytest.raises(AaaError) as error:
            godot.import_assets()
        assert error.value.code == "import_failed" and len(runs) == len(codes)
        assert ("crashed" in error.value.message) is (codes[0] == 0xC0000005)


def test_a_failed_import_says_why(settings: Settings, monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> None:
    from aaa_platform.godot import Godot

    project = tmp_path / "game"
    (project / ".godot").mkdir(parents=True)
    (project / "project.godot").write_text("", encoding="utf-8")
    godot = Godot(dataclasses.replace(settings, godot=Path(sys.executable), project=project, artifacts=tmp_path))
    log = "ERROR: Error importing 'res://moss.jpg'.\n   at: reimport (editor/file_system.cpp:1)\n"
    monkeypatch.setattr(process, "run", lambda *args, **kwargs: process.Completed(0, log, 1.0))
    with pytest.raises(AaaError, match=r"moss\.jpg"):
        godot.import_assets()


def test_an_import_that_fails_only_as_the_editor_quits_is_run_again(
    settings: Settings, monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    project = tmp_path / "game"
    (project / ".godot").mkdir(parents=True)
    (project / "project.godot").write_text("", encoding="utf-8")
    fake = dataclasses.replace(settings, godot=Path(sys.executable), project=project, artifacts=tmp_path)
    at_quit = 'ERROR: Parameter "singleton" is null.\n   at: is_cmdline_mode (editor/editor_node.cpp:6618)\n'
    runs: list[process.Completed] = []
    monkeypatch.setattr(process, "run", lambda *_, **__: runs.pop(0))

    runs[:] = [process.Completed(-6, at_quit, 1.0), process.Completed(0, "fine\n", 1.0)]
    report = Godot(fake).import_assets()
    assert report["ok"] and not runs and "as it quit" in report["engine_warnings"][0]

    broken = "ERROR: Error importing 'res://pool/pool.exr'.\n   at: x\n"
    runs[:] = [process.Completed(-6, broken + at_quit, 1.0)]  # a real failure is not run again, it might not repeat
    with pytest.raises(AaaError, match="Error importing"):
        Godot(fake).import_assets()

    runs[:] = [process.Completed(-6, at_quit, 1.0) for _ in range(3)]  # and it gives up after two more runs
    with pytest.raises(AaaError, match="singleton"):
        Godot(fake).import_assets()
    assert not runs


def test_files_git_lfs_never_filled_in_are_named(
    settings: Settings, monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    """A clone without Git LFS failed the pool's import with an error about pool.exr that said nothing of LFS."""
    project = tmp_path / "game"
    (project / "pool").mkdir(parents=True)
    (project / ".godot").mkdir()
    (project / "project.godot").write_text("", encoding="utf-8")
    (project / "pool" / "real.exr").write_bytes(b"v/1\x01")
    from aaa_platform.service import Platform

    fake = dataclasses.replace(settings, godot=Path(sys.executable), project=project, artifacts=tmp_path)
    output = ["ERROR: Error importing 'res://pool/pool.exr'.\n   at: x\n"]
    monkeypatch.setattr(process, "run", lambda *_, **__: process.Completed(0, output[0], 1.0))
    with pytest.raises(AaaError) as other:
        Godot(fake).import_assets()
    assert other.value.code == "import_failed"  # no pointer: an ordinary failure

    pointer = "version https://git-lfs.github.com/spec/v1\noid sha256:00\nsize 123\n"
    (project / "pool" / "pool.exr").write_text(pointer, encoding="utf-8")
    monkeypatch.delenv("AAA_ALLOW_LFS_POINTERS", raising=False)  # conftest sets it: this is the early check's test
    started: list[bool] = []
    monkeypatch.setattr(process, "run", lambda *_, **__: started.append(True) or process.Completed(0, output[0], 1.0))
    # Before the import starts, not after it: an import of the pool takes 11 minutes.
    with pytest.raises(AaaError, match=r"pool/pool\.exr.*git lfs pull.*Nothing was imported") as early:
        Godot(fake).import_assets()
    assert early.value.code == "lfs_pointers" and early.value.details["files"] == ["pool/pool.exr"]
    with pytest.raises(AaaError, match="git lfs pull"):
        Platform(fake).import_assets()
    with pytest.raises(AaaError, match="git lfs pull"):
        Godot(fake).ensure_imported()
    assert not started
    assert Platform(fake).doctor()["checks"]["git_lfs"]["code"] == "lfs_pointers"

    # A pointer of a type Godot does not import breaks nothing: no early stop (a document, a nested project's file).
    (project / "pool" / "pool.exr").write_bytes(b"v/1\x01")
    (project / "notes.pdf").write_text(pointer, encoding="utf-8")
    (project / "other").mkdir()
    (project / "other" / "project.godot").write_text("", encoding="utf-8")
    (project / "other" / "x.png").write_text(pointer, encoding="utf-8")
    errors = output[0]
    output[0] = "fine\n"
    assert Godot(fake).import_assets()["ok"] is True
    output[0] = errors
    (project / "pool" / "pool.lmbake").write_text(pointer, encoding="utf-8")  # the baked light does count
    with pytest.raises(AaaError, match=r"pool/pool\.lmbake"):
        Godot(fake).import_assets()
    (project / "pool" / "pool.lmbake").unlink()
    (project / "pool" / "pool.exr").write_text(pointer, encoding="utf-8")

    # AAA_ALLOW_LFS_POINTERS=1 skips the check: a failure still names the pointers, a success warns.
    monkeypatch.setenv("AAA_ALLOW_LFS_POINTERS", "1")
    with pytest.raises(AaaError, match=r"pool/pool\.exr.*git lfs pull.*Error importing") as failed:
        Godot(fake).import_assets()
    assert failed.value.code == "lfs_pointers" and failed.value.details["files"] == ["pool/pool.exr"]
    output[0] = "fine\n"
    assert "pool/pool.exr" in Godot(fake).import_assets()["lfs_warning"]


def test_a_run_that_goes_quiet_is_stopped(tmp_path: Path) -> None:
    """Godot 4.7.2 on Windows sometimes hangs mid-import, printing nothing more (2026-12-20: silent from 316 of about
    396 files for about 15 minutes); a quiet timeout stops it long before the full timeout."""
    child = "import sys, time; print('working', flush=True); time.sleep(60)"
    started = time.monotonic()
    with pytest.raises(AaaError) as error:
        process.run([sys.executable, "-c", child], timeout=50, quiet_timeout=2, log=tmp_path / "child.log")
    assert error.value.code == "stalled" and time.monotonic() - started < 20
    assert "working" in (tmp_path / "child.log").read_text(encoding="utf-8")


def test_a_tool_that_is_not_a_program_is_reported(settings: Settings, tmp_path: Path) -> None:
    """AAA_GODOT set to a folder, as macOS's Godot.app is, ended even `aaa doctor` in a traceback."""
    from aaa_platform.service import Platform

    (tmp_path / "Godot.app").mkdir()
    (tmp_path / "project.godot").touch()
    broken = dataclasses.replace(
        settings, godot=tmp_path / "Godot.app", project=tmp_path, artifacts=tmp_path / "out", display="native"
    )
    checked = Platform(broken).doctor()["checks"]
    assert checked["godot"]["code"] == "cannot_start" and "Godot.app" in checked["godot"]["message"]
    assert "blender" in checked, "doctor goes on to the other checks"
    runs = RunManager(broken)
    runs.godot.needs_import = lambda: False  # type: ignore[method-assign]
    with pytest.raises(AaaError) as error:
        runs.start()
    assert error.value.code == "cannot_start"


# A stand-in for a game: prints each line after its delay, as harness.gd does while it starts.
FAKE_GAME = """
import sys, time
for step in sys.argv[1:]:
    delay, _, line = step.partition("|")
    time.sleep(float(delay))
    print(line, flush=True)
"""
SLOW_START = [f"0.5|HARNESS STARTING warm-up frame {i} of 8" for i in range(1, 9)]


def _start_live(settings: Settings, monkeypatch: pytest.MonkeyPatch, tmp_path: Path, steps: list[str]) -> RunManager:
    """A RunManager whose game is FAKE_GAME; it is only asked for its status, which is answered here."""
    runs = RunManager(dataclasses.replace(settings, project=tmp_path, artifacts=tmp_path))
    monkeypatch.setattr(runs.godot, "ensure_imported", lambda: False)
    monkeypatch.setattr(runs.godot, "_game_command", lambda *_: [sys.executable, "-c", FAKE_GAME, *steps])
    monkeypatch.setattr(runs, "request", lambda *_, **__: {"ready": True})
    stop = runs.stop
    monkeypatch.setattr(runs, "stop", lambda run_id: stop(run_id, timeout=0.1))  # it does not answer "quit"
    return runs


def test_a_slow_start_that_shows_progress_is_not_a_hang(
    settings: Settings, monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    """On a software renderer the pool's warm-up took over the 240 s window while drawing a frame every few seconds."""
    command = [sys.executable, "-c", FAKE_GAME, *SLOW_START, "0|HARNESS READY run=x"]
    result = process.run(command, timeout=30, ready_marker="HARNESS READY", ready_timeout=3)
    assert result.ready_seconds is not None and result.ready_seconds > 3

    runs = _start_live(settings, monkeypatch, tmp_path, [*SLOW_START, "0|HARNESS CONTROL port=1", "60|"])
    run_id = runs.start(port=1, ready_timeout=3)["run_id"]
    assert runs.stop(run_id)["processes_left"] is False


def test_the_first_frame_may_take_longer_than_the_harness_to_load() -> None:
    """With a cold shader cache the pool's first frame alone took over 240 s after "scene loaded" (2026-12-22)."""
    child = [sys.executable, "-c", FAKE_GAME]
    ready: dict[str, Any] = {"timeout": 50, "ready_marker": "HARNESS READY", "ready_timeout": 2}
    process.run([*child, "0|HARNESS STARTING scene loaded", "4|HARNESS READY run=x"], frame_timeout=20, **ready)
    started = time.monotonic()
    with pytest.raises(AaaError, match="nothing for 4 s"):  # still a limit
        process.run([*child, "0|HARNESS STARTING scene loaded", "60|"], frame_timeout=4, **ready)
    with pytest.raises(AaaError, match="no sign of the test harness within 2 s"):  # a harness that never loads
        process.run([*child, "60|"], frame_timeout=30, **ready)
    assert time.monotonic() - started < 25


@pytest.mark.parametrize(
    ("steps", "reason"),
    [
        ([*SLOW_START[:2], "60|"], "hung while starting"),  # got going, then silent
        (["60|"], "no sign of the test harness"),  # never started
        ([f"0.2|frame {i}" for i in range(300)], "no sign of the test harness"),  # prints on, but has no harness
    ],
)
def test_a_start_without_progress_is_stopped(
    settings: Settings, monkeypatch: pytest.MonkeyPatch, tmp_path: Path, steps: list[str], reason: str
) -> None:
    started = time.monotonic()
    with pytest.raises(AaaError, match=reason) as scripted:
        process.run(
            [sys.executable, "-c", FAKE_GAME, *steps], timeout=50, ready_marker="HARNESS READY", ready_timeout=3
        )
    runs = _start_live(settings, monkeypatch, tmp_path, steps)
    with pytest.raises(AaaError, match=reason) as live:
        runs.start(port=1, ready_timeout=3)
    assert scripted.value.code == live.value.code == "not_ready" and not runs.runs
    assert time.monotonic() - started < 30


def test_a_start_that_never_ends_is_stopped_however_much_progress_it_shows() -> None:
    endless = [sys.executable, "-c", FAKE_GAME, *[f"0.2|HARNESS STARTING {i}" for i in range(300)]]
    with pytest.raises(AaaError) as capped:
        process.run(endless, timeout=5, ready_marker="HARNESS READY", ready_timeout=3)
    assert capped.value.code == "timeout"
    with pytest.raises(AaaError, match="still starting") as limited:
        process.run(endless, timeout=50, ready_marker="HARNESS READY", ready_timeout=3, start_limit=5)
    assert limited.value.code == "not_ready"


def test_with_a_start_limit_the_timeout_counts_from_ready() -> None:
    steps = ["2|HARNESS STARTING scene loaded", "2|HARNESS READY run=x"]
    ready: dict[str, Any] = {"ready_marker": "HARNESS READY", "ready_timeout": 10, "start_limit": 20}
    process.run([sys.executable, "-c", FAKE_GAME, *steps, "1|done"], timeout=3, **ready)  # 5 s in all
    with pytest.raises(AaaError) as error:
        process.run([sys.executable, "-c", FAKE_GAME, *steps, "60|"], timeout=3, **ready)
    assert error.value.code == "timeout"


@pytest.mark.skipif(not process.WINDOWS, reason="the quiet timeout is for Windows, where the hang was seen")
def test_an_import_that_stalls_is_run_again(
    settings: Settings, monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    from aaa_platform.godot import Godot

    project = tmp_path / "game"
    (project / ".godot").mkdir(parents=True)
    (project / "project.godot").write_text("", encoding="utf-8")
    godot = Godot(dataclasses.replace(settings, godot=Path(sys.executable), project=project, artifacts=tmp_path))
    calls: list[dict[str, object]] = []

    def fake_run(*args: object, **kwargs: object) -> process.Completed:
        calls.append(kwargs)
        if len(calls) == 1:
            raise AaaError("stalled", "went quiet", log=str(kwargs["log"]))
        return process.Completed(0, "Godot Engine v4.7.2.stable.official\n", 1.0)

    monkeypatch.setattr(process, "run", fake_run)
    report = godot.import_assets()
    assert report["ok"] and len(calls) == 2 and "stalled" in report["engine_warnings"][0]
    assert calls[0]["quiet_timeout"], "an import must be stopped when it goes quiet"


def test_imports_elsewhere_have_no_quiet_timeout() -> None:
    """Off Windows one slow file may stay silent for minutes; only the full timeout applies there."""
    from aaa_platform import godot

    assert (godot.IMPORT_QUIET_SECONDS is None) is (not process.WINDOWS)


@pytest.mark.skipif(not sys.platform.startswith("linux"), reason="reads /proc and sends signals")
@pytest.mark.parametrize(("sent", "exit_code"), [(signal.SIGINT, 130), (signal.SIGTERM, 143)])
def test_a_stopped_command_stops_the_game_it_was_waiting_for(
    tmp_path: Path, sent: signal.Signals, exit_code: int
) -> None:
    """The child has a session of its own, so the terminal's Ctrl-C, or the SIGTERM of `timeout 100 aaa ...`,
    reaches only the command."""
    pid_file = tmp_path / "pid"
    godot = tmp_path / "godot"
    godot.write_text(f"#!/bin/sh\necho $$ > {pid_file}.part; mv {pid_file}.part {pid_file}\nexec sleep 25\n")
    godot.chmod(0o755)
    env = {**os.environ, "AAA_GODOT": str(godot)}
    command = subprocess.Popen([sys.executable, "-m", "aaa_platform.cli", "doctor"], env=env, stdout=subprocess.DEVNULL)
    deadline = time.monotonic() + 20
    while not pid_file.is_file() and time.monotonic() < deadline:
        time.sleep(0.05)
    child = Path("/proc") / pid_file.read_text().strip()
    assert child.is_dir()
    command.send_signal(sent)
    assert command.wait(timeout=20) == exit_code
    assert not child.is_dir() or ") Z " in (child / "stat").read_text(), "the game outlived the command"


def test_names_an_agent_gives_cannot_move_a_report_out_of_the_artifacts(settings: Settings, tmp_path: Path) -> None:
    import dataclasses

    from PIL import Image

    from aaa_platform.service import Platform

    settings = dataclasses.replace(settings, artifacts=tmp_path / "artifacts", godot=None)
    platform = Platform(settings)
    escape = "x/../../../outside"
    camera = {"position": [0, 0, 0], "rotation_degrees": [0, 0, 0]}
    photo = settings.artifacts / "photo.png"
    photo.parent.mkdir(parents=True)
    Image.new("RGB", (32, 32)).save(photo)
    manifest = settings.artifacts / "spots.json"
    manifest.write_text(json.dumps({"spots": [{"id": "a", "reference": "photo.png", "camera": camera}]}))
    for call in (
        lambda: platform.fit_camera(escape, str(photo), camera),
        lambda: platform.survey(escape, str(manifest)),
        lambda: platform.reference("res://slices/pool/pool.tscn", escape),
    ):
        with pytest.raises(AaaError) as error:
            call()
        assert error.value.code == "bad_path", error.value.message
    assert [p.name for p in tmp_path.iterdir()] == ["artifacts"]
