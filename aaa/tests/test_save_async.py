"""Off-thread saving, queueing, thumbnail persistence and 20 MiB frame-time limits (addons/aaa_save/save_job.gd)."""

from __future__ import annotations

import hashlib
import json
import re
import subprocess
import time
from dataclasses import replace
from pathlib import Path
from typing import Any

import pytest
from PIL import Image

from aaa_platform.config import Settings
from aaa_platform.service import Platform

ROOT = Path(__file__).resolve().parents[1]
ADDON_DIR = ROOT / "game" / "addons" / "aaa_save"
CHECK_SCRIPT = "res://addons/aaa_save/save_async_check.gd"

# Budget limits: 2020 desktop core bar is <= 2.0 ms per frame and <= 1000 ms load for a 20 MiB world;
# tests allow 2x so slower CI runners do not flake.
MAIN_FRAME_LIMIT_MS = 4.0
LOAD_LIMIT_MS = 2000.0


def _run_async_check(settings: Settings, work_dir: Path, mode: str, *extra: str) -> tuple[list[str], dict[str, Any]]:
    args = [str(work_dir), mode, *extra]
    lines = Platform(settings).build(CHECK_SCRIPT, args)["lines"]
    joined = "\n".join(lines)
    assert "SCRIPT ERROR" not in joined, joined
    assert "null instance" not in joined.lower(), joined
    line = next(entry for entry in lines if entry.startswith("BUILD SAVE_ASYNC "))
    return lines, dict(json.loads(line[len("BUILD SAVE_ASYNC ") :]))


def test_save_async_addon_contracts_and_zero_idle_cost() -> None:
    """Static checks that need no Godot: acyclic preload, no idle nodes/_process, game-agnostic, docs present."""
    save_job_src = (ADDON_DIR / "save_job.gd").read_text(encoding="utf-8")
    save_file_src = (ADDON_DIR / "save_file.gd").read_text(encoding="utf-8")
    check_src = (ADDON_DIR / "save_async_check.gd").read_text(encoding="utf-8")
    commands_doc = (ROOT / "docs" / "COMMANDS.md").read_text(encoding="utf-8")

    # Strictly one-way dependency: save_file.gd -> save_job.gd; save_job.gd never preloads save_file.gd.
    assert 'preload("res://addons/aaa_save/save_job.gd")' in save_file_src
    assert "save_file.gd" not in save_job_src

    # Free when unused: pure RefCounted classes, no Node, no _process / _physics_process callbacks.
    for name, src in (("save_job.gd", save_job_src), ("save_file.gd", save_file_src)):
        assert "extends RefCounted" in src, name
        assert not re.search(r"^\s*func\s+_(?:physics_)?process\b", src, re.MULTILINE), name
        assert "class_name AaaSave" in src, name

    # Game-agnostic check: scripts reference only res://addons/aaa_save/ paths.
    for name, src in (
        ("save_job.gd", save_job_src),
        ("save_file.gd", save_file_src),
        ("save_async_check.gd", check_src),
    ):
        for match in re.findall(r"res://[^\s\"']+", src):
            assert match.startswith("res://addons/aaa_save/"), (name, match)

    # Write-error paths clean up partial temporary files; no silent get_file_as_bytes in backup rotation.
    assert "get_file_as_bytes" not in save_file_src
    assert "_copy_file_chunked" in save_file_src
    assert "_remove_if_exists(path)" in save_file_src

    # Check script emits required BUILD line and top-level cost keys.
    assert "BUILD SAVE_ASYNC " in check_src
    for key in ('"cpu_ms"', '"memory_bytes"', '"load_ms"'):
        assert key in check_src, key

    # COMMANDS.md documents the async save API and check command.
    assert "save_job.gd" in commands_doc and "AaaSaveJob" in commands_doc
    assert "save_file_async" in commands_doc and "save_async_check.gd" in commands_doc


@pytest.fixture(scope="module")
def async_save_report(tmp_path_factory: pytest.TempPathFactory) -> tuple[Path, dict[str, Any]]:
    work_dir = tmp_path_factory.mktemp("aaa_save_async")
    settings = replace(Settings.load(), root=ROOT, project=ROOT / "game", artifacts=work_dir / "artifacts")
    _, report = _run_async_check(settings, work_dir, "main")
    return work_dir, report


@pytest.mark.godot
def test_async_save_byte_identical_to_blocking_and_deterministic(
    async_save_report: tuple[Path, dict[str, Any]],
) -> None:
    work_dir, report = async_save_report
    eq = report["equivalence"]
    assert eq["sync_ok"] and eq["async_ok"] and eq["reord_ok"], eq
    assert eq["bytes_identical"] and eq["finished_emitted"] and eq["loaded_matches"], eq
    assert eq["upload_count"] == 3, eq
    assert eq["sync_sha"] == eq["async_sha"] == eq["reord_sha"], eq

    sync_bytes = (work_dir / "eq_sync.aaasave").read_bytes()
    async_bytes = (work_dir / "eq_async.aaasave").read_bytes()
    reord_bytes = (work_dir / "eq_reord.aaasave").read_bytes()
    assert sync_bytes == async_bytes == reord_bytes
    assert hashlib.sha256(async_bytes).hexdigest() == eq["async_sha"]


@pytest.mark.godot
def test_live_world_mutation_during_save_does_not_change_file(
    async_save_report: tuple[Path, dict[str, Any]],
) -> None:
    work_dir, report = async_save_report
    mut = report["mutation"]
    assert mut["ref_ok"] and mut["async_ok"], mut
    assert mut["running_during_mutation"], mut
    assert mut["bytes_identical"] and mut["sha_match"], mut
    assert mut["thumb_exact"] and mut["live_mutated"], mut
    assert (work_dir / "mut_ref.aaasave").read_bytes() == (work_dir / "mut_async.aaasave").read_bytes()


@pytest.mark.godot
def test_queued_packed_sections_keep_their_submitted_values(async_save_report: tuple[Path, dict[str, Any]]) -> None:
    _, report = async_save_report
    packed = report["packed_sections"]
    assert packed["queued"] and packed["saved"], packed
    assert (packed["byte"], packed["name"]) == (7, "before"), packed
    assert packed["typed_header_unchanged"]
    assert packed["async_dimensions"] == packed["sync_dimensions"] == [16, 9]
    assert packed["typed_thumbnail"] and packed["typed_bytes"] and packed["typed_sync_matches"], packed


@pytest.mark.godot
def test_cancelling_a_detached_middle_job_preserves_fifo(async_save_report: tuple[Path, dict[str, Any]]) -> None:
    _, report = async_save_report
    chain = report["detached_cancel"]
    assert chain["cancelled"] and chain["saved"] and chain["idle"], chain
    assert chain["drained"] and chain["order"] == [1, 3], chain


@pytest.mark.godot
def test_shutdown_rejects_saves_from_finish_callbacks(async_save_report: tuple[Path, dict[str, Any]]) -> None:
    _, report = async_save_report
    shutdown = report["shutdown_callbacks"]
    assert shutdown["finished"] and shutdown["idle"], shutdown
    assert shutdown["codes"] == ["shutting_down", "shutting_down"], shutdown
    assert shutdown["sync_codes"] == ["shutting_down"], shutdown
    assert shutdown["sibling_when_notified"] == ["cancelled"], shutdown
    assert not shutdown["wrote_retry"] and shutdown["reusable"], shutdown


@pytest.mark.godot
def test_two_saves_queue_in_fifo_order(async_save_report: tuple[Path, dict[str, Any]]) -> None:
    _, report = async_save_report
    q = report["queue"]
    assert q["j1_running"] and q["j2_queued"], q
    assert q["pending_after_submit"] == 2 and q["pending_after_done"] == 0, q
    assert q["j1_ok"] and q["j2_ok"], q
    assert q["finish_order"] == ["job1", "job2"], q
    assert q["upload_matches_jobs"], q
    assert q["primary_gen"] == 2 and q["backup1_gen"] == 1, q
    assert q["primary_thumb_exact"] and q["backup1_thumb_exact"], q
    assert q["two_paths_ok"], q
    assert q["pending_after_mid_cancel"] == 2 and q["mid_cancel_code"] == "cancelled", q
    assert q["mid_cancel_order"] == ["j1", "j3"] and q["mid_primary_gen"] == 3 and q["mid_bak1_gen"] == 1, q


@pytest.mark.godot
def test_thumbnail_survives_async_round_trip(async_save_report: tuple[Path, dict[str, Any]]) -> None:
    _, report = async_save_report
    t = report["thumbnail"]
    assert t["saved_ok"], t
    assert t["header_size"] == [320, 180], t
    assert t["read_thumb_ok"] and t["read_thumb_size"] == [320, 180] and t["read_max_diff"] == 0, t
    assert t["extract_ok"] and t["extract_max_diff"] == 0, t
    assert t["empty_thumb_code"] == "invalid_thumbnail", t
    assert t["reserved_section_code"] == "invalid_section", t
    assert t["no_thumb_code"] == "no_thumbnail", t
    assert not t["intact_no_thumb_ok"] and t["intact_no_thumb_code"] == "no_thumbnail", t
    assert not t["intact_no_thumb_used_backup"], t
    assert t["corrupt_fallback_ok"] and t["corrupt_fallback_used_backup"] and t["corrupt_fallback_index"] == 1, t
    assert t["corrupt_fallback_diff"] == 0, t


@pytest.mark.godot
def test_dropped_save_file_does_not_abort_held_jobs(async_save_report: tuple[Path, dict[str, Any]]) -> None:
    _, report = async_save_report
    d = report["detached_owner"]
    assert d["single_running"] and d["single_ok"] and d["single_finished"] and d["single_bytes_match"], d
    assert d["chain_queued"] and d["chain_ok"] and d["chain_primary_gen"] == 2 and d["chain_bak1_gen"] == 1, d


@pytest.mark.godot
def test_cancel_and_backup_errors_preserve_backup_ring(async_save_report: tuple[Path, dict[str, Any]]) -> None:
    _, report = async_save_report
    b = report["backup_integrity"]
    assert b["seen_bak_tmp"] and b["commit_cancel_code"] == "cancelled", b
    assert b["ring_preserved"] and b["temps_cleaned"], b
    assert b["copy_missing_code"] == "io_error" and b["copy_missing_no_file"], b
    assert b["shutdown_idle"], b


@pytest.mark.godot
def test_cancel_and_drop_mid_save_leave_last_good_save(async_save_report: tuple[Path, dict[str, Any]]) -> None:
    _, report = async_save_report
    c = report["cancel"]
    assert c["cancelled_count"] == 2 and c["queued_code"] == "cancelled", c
    assert c["after_cancel_ok"] and c["after_cancel_gen"] == 1 and c["after_cancel_sha_preserved"], c
    assert not c["cancel_tmp_exists"], c
    assert c["active_after_drop"] == 0 and not c["guard_after_drop"], c
    assert c["after_drop_ok"] and c["after_drop_sha_preserved"] and not c["drop_tmp_exists"], c


@pytest.mark.godot
def test_20mb_world_main_thread_budget_and_load_limit(async_save_report: tuple[Path, dict[str, Any]]) -> None:
    work_dir, report = async_save_report
    p = report["perf_20mb"]
    assert p["raw_bytes"] >= 20 * 1024 * 1024, p
    assert p["sync_ok"] and p["async_ok"] and p["bytes_identical"], p
    assert p["load_ok"] and p["loaded_matches"] and p["read_thumb_ok"], p
    assert p["in_flight_frames"] >= 1, p
    assert report["cpu_ms"] == p["async_max_frame_ms"]
    assert report["memory_bytes"] == p["memory_bytes"]
    assert report["load_ms"] == p["load_ms"]

    # Independently verify byte identity of the 20 MiB sync and async files and the generated frame-time chart.
    assert (work_dir / "world_20mb_sync.aaasave").read_bytes() == (work_dir / "world_20mb_async.aaasave").read_bytes()
    assert p["chart_saved"] and p["chart_size"] == [800, 360]
    with Image.open(work_dir / "frame_times.png") as chart:
        assert chart.size == (800, 360)

    # Cost limits (2x desktop core bar) and proof that async removes the blocking main-thread spike.
    assert p["async_max_frame_ms"] <= MAIN_FRAME_LIMIT_MS, p
    assert p["load_ms"] <= LOAD_LIMIT_MS, p
    assert p["async_max_frame_ms"] < p["sync_max_frame_ms"], p
    assert p["retained_memory_bytes"] < 8 * 1024 * 1024, p
    assert p["dict_handoff_ok"] and p["dict_handoff_submit_ms"] <= MAIN_FRAME_LIMIT_MS, p
    assert p["idle_after_perf"], p
    print(
        f"20 MiB save: sync_max={p['sync_max_frame_ms']:.3f} ms vs async_max={p['async_max_frame_ms']:.3f} ms "
        f"(phase={p['max_frame_phase']}, submit={p['submit_ms']:.3f} ms, snapshot={p['snapshot_ms']:.3f} ms, "
        f"in_flight_poll_max={p['in_flight_poll_max_ms']:.3f} ms, completion={p['completion_ms']:.3f} ms, "
        f"worker={p['worker_ms']:.1f} ms, in_flight_frames={p['in_flight_frames']}), load={p['load_ms']:.1f} ms, "
        f"read_thumb={p['read_thumb_ms']:.2f} ms, peak_mem={p['memory_bytes'] / (1024 * 1024):.1f} MiB"
    )


@pytest.mark.godot
def test_quit_and_sigkill_mid_save_leave_last_good_save(tmp_path: Path) -> None:
    settings = replace(Settings.load(), root=ROOT, project=ROOT / "game", artifacts=tmp_path / "artifacts")
    assert settings.godot is not None

    # 1a. Graceful SceneTree.quit(0) called immediately after starting a 20 MiB async save.
    quit_dir = tmp_path / "quit_case"
    _, quit_rep = _run_async_check(settings, quit_dir, "quit_mid_save")
    quit_good_sha = str(quit_rep["good_sha"])
    _, verified_quit = _run_async_check(settings, quit_dir, "verify_slot", "quit_slot.aaasave")
    assert verified_quit["ok"] and verified_quit["gen"] == 1 and verified_quit["label"] == "Before Quit", verified_quit
    assert verified_quit["sha256"] == quit_good_sha and verified_quit["thumb_ok"], verified_quit
    assert not verified_quit["tmp_exists"], verified_quit
    assert hashlib.sha256((quit_dir / "quit_slot.aaasave").read_bytes()).hexdigest() == quit_good_sha

    # 1b. Graceful SceneTree.quit(0) while an AaaSaveJob is pinned in a static variable (outliving SceneTree).
    pinned_dir = tmp_path / "quit_pinned_case"
    _, pinned_rep = _run_async_check(settings, pinned_dir, "quit_pinned_mid_save")
    pinned_good_sha = str(pinned_rep["good_sha"])
    _, verified_pinned = _run_async_check(settings, pinned_dir, "verify_slot", "quit_pinned_slot.aaasave")
    assert verified_pinned["ok"] and verified_pinned["gen"] == 1 and verified_pinned["label"] == "Before Pinned Quit", (
        verified_pinned
    )
    assert verified_pinned["sha256"] == pinned_good_sha and verified_pinned["thumb_ok"], verified_pinned
    assert not verified_pinned["tmp_exists"], verified_pinned
    assert hashlib.sha256((pinned_dir / "quit_pinned_slot.aaasave").read_bytes()).hexdigest() == pinned_good_sha

    # 2. Hard OS SIGKILL while 20 MiB async saves are actively writing `.tmp` on WorkerThreadPool.
    kill_dir = tmp_path / "kill_case"
    kill_dir.mkdir(parents=True, exist_ok=True)
    cmd = [
        str(settings.godot),
        "--headless",
        "--path",
        str(settings.project),
        "--script",
        CHECK_SCRIPT,
        "--",
        str(kill_dir),
        "kill_mid_save",
    ]
    # An undrained Windows pipe can block the child before the save even starts.
    log_path = kill_dir / "interrupted-save.log"
    with log_path.open("wb") as stream:
        proc = subprocess.Popen(cmd, stdout=stream, stderr=subprocess.STDOUT)
    flag_path = kill_dir / "kill_now.flag"
    tmp_path_file = kill_dir / "kill_slot.aaasave.tmp"
    deadline = time.monotonic() + 60.0
    flag_seen_at: float | None = None
    killed = False
    try:
        while time.monotonic() < deadline:
            if flag_seen_at is None and flag_path.exists():
                flag_seen_at = time.monotonic()
            # Prefer killing once `.tmp` is actively being written on disk; fall back after 2 s if still encoding.
            if flag_seen_at is not None and (tmp_path_file.exists() or time.monotonic() - flag_seen_at >= 2.0):
                proc.kill()
                killed = True
                break
            if proc.poll() is not None:
                break
            time.sleep(0.001)
        if not killed and proc.poll() is None:
            proc.kill()
        proc.wait(timeout=15)
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=5)
    out = log_path.read_text(encoding="utf-8", errors="replace")
    assert killed and proc.returncode != 0 and "UNEXPECTED_COMPLETE" not in out, (killed, proc.returncode, out)

    good_sha = json.loads((kill_dir / "kill_ready.json").read_text(encoding="utf-8"))["good_sha"]
    _, verified_kill = _run_async_check(settings, kill_dir, "verify_slot", "kill_slot.aaasave")
    disk_sha = hashlib.sha256((kill_dir / "kill_slot.aaasave").read_bytes()).hexdigest()
    assert verified_kill["ok"] and verified_kill["thumb_ok"] and verified_kill["sha256"] == disk_sha, verified_kill
    if verified_kill["gen"] == 1:
        assert verified_kill["label"] == "Last Good Save" and verified_kill["sha256"] == good_sha, verified_kill
    else:
        # Fast machine atomically committed an earlier queued generation before SIGKILL hit the next `.tmp` write.
        assert verified_kill["gen"] in (2, 3) and verified_kill["label"] == f"In Flight {verified_kill['gen']}"
        _, verified_bak = _run_async_check(settings, kill_dir, "verify_slot", "kill_slot.aaasave.bak.1")
        assert verified_bak["ok"] and verified_bak["gen"] == verified_kill["gen"] - 1, verified_bak
