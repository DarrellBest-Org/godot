"""Frame timeline tracer (T5: addons/aaa_harness/trace.gd, trace_view.gd, src/aaa_platform/trace.py, `aaa trace`)."""

from __future__ import annotations

import json
import math
import random
import struct
from dataclasses import replace
from pathlib import Path
from typing import Any

import pytest

from aaa_platform import cli, trace
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

ROOT = Path(__file__).resolve().parents[1]


def _meta(name_id: int, kind: int) -> int:
    return (name_id << 2) | kind


def _run_trace_check(settings: Settings, work_dir: Path) -> dict[str, Any]:
    lines = Platform(settings).build("res://addons/aaa_harness/trace_check.gd", [str(work_dir)])["lines"]
    line = next(entry for entry in lines if entry.startswith("BUILD TRACE "))
    return dict(json.loads(line[len("BUILD TRACE ") :]))


# --- Pure-Python timeline parser, analyzer, Chrome trace exporter and CLI tests (no Godot needed) ---------------


def test_nested_scopes_add_up_to_parent_and_export_chrome_trace(tmp_path: Path) -> None:
    names = ["frame_tick", "physics", "broadphase", "solver", "render_prep"]
    events = [
        (1000, _meta(0, trace.KIND_FRAME)),
        (1000, _meta(1, trace.KIND_BEGIN)),  # frame_tick: [1000, 10000] = 9000 us
        (1500, _meta(2, trace.KIND_BEGIN)),  # physics: [1500, 6500] = 5000 us
        (2000, _meta(3, trace.KIND_BEGIN)),  # broadphase: [2000, 3500] = 1500 us
        (3500, _meta(3, trace.KIND_END)),
        (4000, _meta(4, trace.KIND_BEGIN)),  # solver: [4000, 6000] = 2000 us
        (6000, _meta(4, trace.KIND_END)),
        (6500, _meta(2, trace.KIND_END)),
        (7000, _meta(5, trace.KIND_BEGIN)),  # render_prep: [7000, 9000] = 2000 us
        (9000, _meta(5, trace.KIND_END)),
        (10000, _meta(1, trace.KIND_END)),
    ]
    raw_bytes = trace.pack_trace(
        start_usec=1000,
        stop_usec=10500,
        main_tid=101,
        names=names,
        threads=[
            trace.RawThreadTrack(
                raw_tid=101,
                name="Main",
                ts=[t for t, _ in events],
                meta=[m for _, m in events],
                ctr_ts=[5000, 9500],
                ctr_name_ids=[5, 5],
                ctr_values=[120.0, 180.0],
            )
        ],
    )
    src = tmp_path / "nested.aaatrace"
    src.write_bytes(raw_bytes)
    out_json = tmp_path / "nested.chrome.json"
    summary_json = tmp_path / "nested_summary.json"

    report = trace.export_and_summarize(src, out_json, summary_path=summary_json)
    assert report["ok"] and report["nesting_valid"]
    assert report["frame_count"] == 1 and report["scope_count"] == 5 and report["unclosed_scopes"] == []

    by_name = {s["name"]: s for s in report["top_scopes"]}
    assert by_name["frame_tick"]["total_ms"] == pytest.approx(9.0)
    assert by_name["frame_tick"]["self_ms"] == pytest.approx(2.0)  # 9.0 - (5.0 + 2.0)
    assert by_name["physics"]["total_ms"] == pytest.approx(5.0)
    assert by_name["physics"]["self_ms"] == pytest.approx(1.5)  # 5.0 - (1.5 + 2.0)
    assert by_name["broadphase"]["total_ms"] == pytest.approx(1.5)
    assert by_name["broadphase"]["self_ms"] == pytest.approx(1.5)
    assert by_name["solver"]["total_ms"] == pytest.approx(2.0)
    assert by_name["solver"]["self_ms"] == pytest.approx(2.0)
    assert by_name["render_prep"]["total_ms"] == pytest.approx(2.0)
    assert by_name["render_prep"]["self_ms"] == pytest.approx(2.0)

    chrome = json.loads(out_json.read_text(encoding="utf-8"))
    assert chrome["displayTimeUnit"] == "ms"
    assert chrome["metadata"]["format"] == "aaa-trace"
    scope_events = [e for e in chrome["traceEvents"] if e.get("cat") == "scope"]
    assert [e["name"] for e in scope_events] == names  # parent always emitted before nested children
    for ev in scope_events:
        assert ev["ph"] == "X" and ev["pid"] == 1 and ev["tid"] == 1
        assert ev["args"]["self_us"] + ev["args"]["children_us"] == ev["dur"]
    assert any(e["ph"] == "X" and e.get("cat") == "frame" and e["name"] == "Frame 0" for e in chrome["traceEvents"])
    assert sum(1 for e in chrome["traceEvents"] if e["ph"] == "C") == 2


def test_worker_threads_stay_strictly_apart_with_js_safe_tids(tmp_path: Path) -> None:
    # Real 64-bit pthread IDs exceed JS Number.MAX_SAFE_INTEGER (2^53 - 1); exporter must map them cleanly.
    main_tid = 140_234_829_104_896
    phys_tid = 140_234_829_104_999
    audio_tid = 140_234_829_105_111
    names = ["main_step", "worker_phys", "worker_audio"]

    raw_bytes = trace.pack_trace(
        start_usec=10_000,
        stop_usec=20_000,
        main_tid=main_tid,
        names=names,
        threads=[
            trace.RawThreadTrack(
                raw_tid=main_tid,
                name="Main",
                ts=[10_000, 11_000, 16_000],
                meta=[_meta(0, trace.KIND_FRAME), _meta(1, trace.KIND_BEGIN), _meta(1, trace.KIND_END)],
                ctr_ts=[],
                ctr_name_ids=[],
                ctr_values=[],
            ),
            trace.RawThreadTrack(
                raw_tid=phys_tid,
                name="PhysicsWorker",
                ts=[11_200, 14_200],
                meta=[_meta(2, trace.KIND_BEGIN), _meta(2, trace.KIND_END)],
                ctr_ts=[],
                ctr_name_ids=[],
                ctr_values=[],
            ),
            trace.RawThreadTrack(
                raw_tid=audio_tid,
                name="AudioWorker",
                ts=[11_500, 13_500],
                meta=[_meta(3, trace.KIND_BEGIN), _meta(3, trace.KIND_END)],
                ctr_ts=[],
                ctr_name_ids=[],
                ctr_values=[],
            ),
        ],
    )
    summary, chrome = trace.analyze(trace.parse_trace_bytes(raw_bytes))
    assert summary["nesting_valid"] and summary["unclosed_scopes"] == []
    assert [t["name"] for t in summary["threads"]] == ["Main", "AudioWorker", "PhysicsWorker"]
    assert [t["tid"] for t in summary["threads"]] == [1, 2, 3]

    # Overlapping wall-clock scopes on workers must NEVER be billed as children of main_step.
    by_name = {s["name"]: s for s in summary["top_scopes"]}
    assert by_name["main_step"]["self_ms"] == pytest.approx(5.0)
    assert by_name["main_step"]["threads"] == ["Main"]
    assert by_name["worker_phys"]["self_ms"] == pytest.approx(3.0)
    assert by_name["worker_phys"]["threads"] == ["PhysicsWorker"]
    assert by_name["worker_audio"]["self_ms"] == pytest.approx(2.0)
    assert by_name["worker_audio"]["threads"] == ["AudioWorker"]

    meta_names = {
        e["tid"]: (e["args"]["name"], e["args"]["raw_tid"])
        for e in chrome["traceEvents"]
        if e["ph"] == "M" and e["name"] == "thread_name"
    }
    assert meta_names == {1: ("Main", main_tid), 2: ("AudioWorker", audio_tid), 3: ("PhysicsWorker", phys_tid)}


def test_unclosed_scopes_and_unmatched_ends_are_named() -> None:
    names = ["outer", "leaked_inner", "anon_ok", "leaked_tail", "ghost_end"]
    events = [
        (0, _meta(0, trace.KIND_FRAME)),
        (100, _meta(1, trace.KIND_BEGIN)),  # outer
        (200, _meta(2, trace.KIND_BEGIN)),  # leaked_inner (never ended before outer ends)
        (400, _meta(1, trace.KIND_END)),  # closes outer, flags leaked_inner
        (500, _meta(3, trace.KIND_BEGIN)),  # anon_ok
        (700, _meta(0, trace.KIND_END)),  # anonymous end closes anon_ok
        (800, _meta(4, trace.KIND_BEGIN)),  # leaked_tail (still open at end of trace)
        (900, _meta(5, trace.KIND_END)),  # unmatched end
    ]
    raw_bytes = trace.pack_trace(
        start_usec=0,
        stop_usec=1000,
        main_tid=1,
        names=names,
        threads=[trace.RawThreadTrack(1, "Main", [t for t, _ in events], [m for _, m in events], [], [], [])],
    )
    summary, chrome = trace.analyze(trace.parse_trace_bytes(raw_bytes))
    assert [u["name"] for u in summary["unclosed_scopes"]] == ["leaked_inner", "leaked_tail"]
    assert all(u["thread"] == "Main" and u["frame"] == 0 for u in summary["unclosed_scopes"])
    assert [m["name"] for m in summary["unmatched_ends"]] == ["ghost_end"]
    assert {s["name"] for s in summary["top_scopes"]} == {"outer", "anon_ok"}
    unclosed_markers = [e for e in chrome["traceEvents"] if e.get("cat") == "unclosed" and e["ph"] == "i"]
    assert [e["args"]["name"] for e in unclosed_markers] == ["leaked_inner", "leaked_tail"]
    assert any("UNCLOSED leaked_inner" in line for line in summary["report_lines"])
    assert any("UNCLOSED leaked_tail" in line for line in summary["report_lines"])


def test_seeded_slow_function_is_top_line_of_report_and_worst_frame(tmp_path: Path) -> None:
    rng = random.Random(2026)
    slow_frame = rng.randrange(2, 8)
    names = ["frame_root", "physics", "seeded_slow_solver", "ai_step", "render_submit"]
    ts: list[int] = []
    meta: list[int] = []
    clock = 0
    for f_idx in range(10):
        ts.append(clock)
        meta.append(_meta(0, trace.KIND_FRAME))
        ts.append(clock)
        meta.append(_meta(1, trace.KIND_BEGIN))  # frame_root
        clock += 200
        ts.append(clock)
        meta.append(_meta(2, trace.KIND_BEGIN))  # physics
        clock += 400
        if f_idx == slow_frame:
            ts.append(clock)
            meta.append(_meta(3, trace.KIND_BEGIN))  # seeded_slow_solver
            clock += 25_000  # 25.0 ms spike
            ts.append(clock)
            meta.append(_meta(3, trace.KIND_END))
        clock += 400
        ts.append(clock)
        meta.append(_meta(2, trace.KIND_END))
        ts.append(clock)
        meta.append(_meta(4, trace.KIND_BEGIN))  # ai_step
        clock += 1_200
        ts.append(clock)
        meta.append(_meta(4, trace.KIND_END))
        ts.append(clock)
        meta.append(_meta(5, trace.KIND_BEGIN))  # render_submit
        clock += 1_500
        ts.append(clock)
        meta.append(_meta(5, trace.KIND_END))
        clock += 300
        ts.append(clock)
        meta.append(_meta(1, trace.KIND_END))

    src = tmp_path / "seeded.aaatrace"
    src.write_bytes(
        trace.pack_trace(
            start_usec=0,
            stop_usec=clock,
            main_tid=1,
            names=names,
            threads=[trace.RawThreadTrack(1, "Main", ts, meta, [], [], [])],
        )
    )
    out = tmp_path / "seeded.json"
    report = trace.export_and_summarize(src, out, fps=60.0, sort_by="self")

    # Even though frame_root has higher inclusive total_ms across 10 frames, seeded_slow_solver has the highest self_ms
    # and MUST be the top line of the report.
    assert report["top_scopes"][0]["name"] == "seeded_slow_solver"
    assert report["top_scopes"][0]["self_ms"] == pytest.approx(25.0)
    assert report["report_lines"][0].startswith("seeded_slow_solver:")
    assert report["worst_frames"][0]["frame"] == slow_frame
    assert report["worst_frames"][0]["duration_ms"] == pytest.approx(29.0)
    assert report["worst_frames"][0]["top_scopes"][0]["name"] == "seeded_slow_solver"
    assert report["frames_over_budget"] == 1

    # Explicit sort_by="total" switches ranking to inclusive time.
    by_total, _ = trace.analyze(trace.load_trace(src), sort_by="total")
    assert by_total["top_scopes"][0]["name"] == "frame_root"


def test_clocks_30_and_144_fps_and_pause_exclusion() -> None:
    # 4 frames with active durations [10 ms, 12 ms (+ 50 ms paused), 20 ms, 40 ms].
    ts = [
        0,  # frame 0 start
        10_000,  # frame 1 start (frame 0 = 10 ms)
        15_000,  # pause
        65_000,  # resume (50 ms paused)
        72_000,  # frame 2 start (frame 1 wall = 62 ms, active = 12 ms)
        92_000,  # frame 3 start (frame 2 = 20 ms)
    ]
    meta = [
        _meta(0, trace.KIND_FRAME),
        _meta(0, trace.KIND_FRAME),
        _meta(trace.CONTROL_PAUSE, trace.KIND_CONTROL),
        _meta(trace.CONTROL_RESUME, trace.KIND_CONTROL),
        _meta(0, trace.KIND_FRAME),
        _meta(0, trace.KIND_FRAME),
    ]
    raw = trace.parse_trace_bytes(
        trace.pack_trace(
            start_usec=0,
            stop_usec=132_000,  # frame 3 = 40 ms
            main_tid=1,
            names=[],
            threads=[trace.RawThreadTrack(1, "Main", ts, meta, [], [], [])],
        )
    )
    at_30, _ = trace.analyze(raw, target_fps=30.0)
    at_60, _ = trace.analyze(raw, target_fps=60.0)
    at_144, _ = trace.analyze(raw, target_fps=144.0)

    durs = {fr["frame"]: fr["duration_ms"] for fr in at_30["worst_frames"]}
    assert durs == {0: pytest.approx(10.0), 1: pytest.approx(12.0), 2: pytest.approx(20.0), 3: pytest.approx(40.0)}
    assert at_30["budget_ms"] == pytest.approx(1000.0 / 30.0, rel=1e-4)
    assert at_30["frames_over_budget"] == 1
    assert at_60["frames_over_budget"] == 2
    assert at_144["budget_ms"] == pytest.approx(1000.0 / 144.0, rel=1e-4)
    assert at_144["frames_over_budget"] == 4


def test_empty_nan_inf_and_corrupt_inputs_are_handled_safely(tmp_path: Path) -> None:
    # Empty trace (0 events, 0 frames) with NaN/Inf/-Inf counters filtered out.
    empty_bytes = trace.pack_trace(
        start_usec=500,
        stop_usec=500,
        main_tid=1,
        names=["mem_mb"],
        threads=[
            trace.RawThreadTrack(
                1,
                "Main",
                [],
                [],
                [500, 501, 502, 503, 504],
                [1, 1, 1, 1, 1],
                [float("nan"), float("inf"), float("-inf"), -0.0, 12.5],
            )
        ],
    )
    src = tmp_path / "empty.aaatrace"
    src.write_bytes(empty_bytes)
    out = tmp_path / "empty.json"
    report = trace.export_and_summarize(src, out)
    assert report["ok"] and report["frame_count"] == 0 and report["invalid_values"] == 3
    assert report["counters"]["mem_mb"]["count"] == 2
    assert report["counters"]["mem_mb"]["min"] == 0.0 and report["counters"]["mem_mb"]["max"] == 12.5
    json.loads(out.read_text(encoding="utf-8"))

    # Hostile / corrupt binary payloads must be refused without large allocations.
    valid_hdr = struct.pack("<4sIIqqqQQ", b"AAAT", 1, 0, 0, 10, 1, 0, 0)
    bad_payloads = [
        b"",
        b"AAAT" + b"\x00" * 10,
        struct.pack("<4sIIqqqQQII", b"NOPE", 1, 0, 0, 10, 1, 0, 0, 0, 0),
        struct.pack("<4sIIqqqQQII", b"AAAT", 99, 0, 0, 10, 1, 0, 0, 0, 0),
        valid_hdr + struct.pack("<II", 0x7FFFFFFF, 0),  # huge name_count
        valid_hdr + struct.pack("<II", 0, 0x7FFFFFFF),  # huge thread_count
        valid_hdr + struct.pack("<IIqHII", 0, 1, 1, 0, 0x7FFFFFFF, 0),  # huge event_count
        valid_hdr + struct.pack("<IIqHII", 0, 1, 1, 0, 0, 0x7FFFFFFF),  # huge counter_count
        empty_bytes + b"TRAILING",
    ]
    for payload in bad_payloads:
        with pytest.raises(AaaError) as err:
            trace.parse_trace_bytes(payload)
        assert err.value.code == "bad_trace"

    with pytest.raises(AaaError) as missing:
        trace.load_trace(tmp_path / "does_not_exist.aaatrace")
    assert missing.value.code == "no_trace"

    parsed = trace.parse_trace_bytes(empty_bytes)
    for kwargs in (
        {"target_fps": 0.0},
        {"target_fps": float("nan")},
        {"budget_ms": -5.0},
        {"budget_ms": float("inf")},
        {"worst_count": -1},
        {"top_count": -1},
        {"sort_by": "invalid"},
    ):
        with pytest.raises(AaaError) as bad_opt:
            trace.analyze(parsed, **kwargs)  # type: ignore[arg-type]
        assert bad_opt.value.code == "bad_request"


def test_determinism_cli_and_memory_budget_math(tmp_path: Path, capsys: pytest.CaptureFixture[str]) -> None:
    raw = trace.pack_trace(
        start_usec=100,
        stop_usec=5100,
        main_tid=1,
        names=["work"],
        threads=[
            trace.RawThreadTrack(
                1,
                "Main",
                [100, 200, 3200],
                [_meta(0, trace.KIND_FRAME), _meta(1, trace.KIND_BEGIN), _meta(1, trace.KIND_END)],
                [],
                [],
                [],
            )
        ],
    )
    src = tmp_path / "det.aaatrace"
    src.write_bytes(raw)
    out_a, sum_a = tmp_path / "a.json", tmp_path / "a_sum.json"
    out_b, sum_b = tmp_path / "b.json", tmp_path / "b_sum.json"

    assert cli.main(["trace", str(src), "--out", str(out_a), "--summary", str(sum_a), "--fps", "60"]) == 0
    stdout_a = json.loads(capsys.readouterr().out)
    assert stdout_a["ok"] and stdout_a["top_scopes"][0]["name"] == "work"

    assert cli.main(["trace", str(src), "--out", str(out_b), "--summary", str(sum_b), "--fps", "60"]) == 0
    capsys.readouterr()
    assert out_a.read_bytes() == out_b.read_bytes()

    # Path scope check: reading /etc/hostname must be refused with exit code 2.
    assert cli.main(["trace", "/etc/hostname"]) == 2
    err = json.loads(capsys.readouterr().out)
    assert err["error"]["code"] == "bad_path"

    # Independent memory budget check: 12 bytes per half-event (24 bytes per scope) for 60 s of 500 scopes/frame.
    bytes_60fps = 60 * 60 * 500 * 2 * 12
    bytes_144fps = 60 * 144 * 500 * 2 * 12
    assert bytes_60fps == 43_200_000 < 200_000_000
    assert bytes_144fps == 103_680_000 < 200_000_000
    assert math.isfinite(stdout_a["duration_ms"])


@pytest.mark.anyio
async def test_mcp_summarize_trace_and_path_scope(tmp_path: Path) -> None:
    from mcp import Client

    from aaa_platform import mcp_server

    src = tmp_path / "mcp_sample.aaatrace"
    src.write_bytes(
        trace.pack_trace(
            start_usec=0,
            stop_usec=4000,
            main_tid=1,
            names=["slow_leaf"],
            threads=[
                trace.RawThreadTrack(
                    1,
                    "Main",
                    [0, 500, 3500],
                    [_meta(0, trace.KIND_FRAME), _meta(1, trace.KIND_BEGIN), _meta(1, trace.KIND_END)],
                    [],
                    [],
                    [],
                )
            ],
        )
    )
    async with Client(mcp_server.server) as client:
        ok_res = await client.call_tool("summarize_trace", {"source": str(src), "fps": 60.0})
        assert not ok_res.is_error
        payload = json.loads(ok_res.content[0].text)
        assert payload["ok"] and payload["top_scopes"][0]["name"] == "slow_leaf"
        assert Path(payload["chrome_trace"]).is_file()

        bad_res = await client.call_tool("summarize_trace", {"source": "/etc/hostname"})
        assert bad_res.is_error
        text = bad_res.content[0].text
        assert json.loads(text[text.index("{") :])["error"]["code"] == "bad_path"


# --- Headless Godot verification (addons/aaa_harness/trace_check.gd) -------------------------------------------


@pytest.fixture(scope="module")
def trace_report(tmp_path_factory: pytest.TempPathFactory) -> tuple[Path, dict[str, Any]]:
    work_dir = tmp_path_factory.mktemp("aaa_trace")
    settings = replace(Settings.load(), root=ROOT, project=ROOT / "game", artifacts=work_dir / "artifacts")
    return work_dir, _run_trace_check(settings, work_dir)


@pytest.mark.godot
def test_godot_nesting_threads_unclosed_and_seeded_slow(trace_report: tuple[Path, dict[str, Any]]) -> None:
    work_dir, report = trace_report

    n = report["nesting"]
    assert n["saved_ok"] and n["nesting_valid"] and n["unclosed_count"] == 0
    assert n["outer_children_exact"] and n["mid_b_children_exact"]
    assert n["outer_sum_exact"] and n["mid_b_sum_exact"]
    assert n["outer_dur_us"] >= n["outer_children_us"] > 0

    th = report["threads"]
    assert th["saved_ok"] and th["nesting_valid"] and th["unclosed_count"] == 0
    assert th["thread_count"] >= 2 and th["worker_tids_distinct_from_main"]
    assert th["main_overlap_children_us"] == 0  # worker scopes never leak into main thread stack

    unc = report["unclosed"]
    assert unc["saved_ok"] and unc["frame_root_closed"]
    assert unc["unclosed_names"] == ["leaked_inner_step", "leaked_tail_scope"]
    assert unc["unmatched_names"] == ["never_opened_end"]

    # Verify the real Godot-written .aaatrace through `aaa trace` (src/aaa_platform/trace.py).
    seeded = report["seeded_slow"]
    assert seeded["saved_ok"] and seeded["top_scope_name"] == "seeded_slow_solver"
    assert seeded["worst_frame"] == seeded["seeded_slow_frame"]

    out_chrome = work_dir / "seeded.chrome.json"
    out_summary = work_dir / "seeded_summary.json"
    parsed_report = trace.export_and_summarize(Path(seeded["path"]), out_chrome, summary_path=out_summary)
    assert parsed_report["ok"] and parsed_report["nesting_valid"]
    assert parsed_report["top_scopes"][0]["name"] == "seeded_slow_solver"
    assert parsed_report["report_lines"][0].startswith("seeded_slow_solver:")
    assert parsed_report["worst_frames"][0]["frame"] == seeded["seeded_slow_frame"]
    chrome = json.loads(out_chrome.read_text(encoding="utf-8"))
    assert chrome["displayTimeUnit"] == "ms" and len(chrome["traceEvents"]) > 20


@pytest.mark.godot
def test_godot_edge_cases_two_instances_clocks_and_debug_view(trace_report: tuple[Path, dict[str, Any]]) -> None:
    _, report = trace_report

    e = report["edge_cases"]
    assert e["unused_mem"] == 0 and e["idle_events"] == 0 and e["cleared_mem"] == 0
    assert e["refused_while_recording"] and e["refused_empty_path"] and e["empty_save_ok"]
    assert e["invalid_values_rejected"] and e["good_counter_kept"]
    assert e["pause_ignored_scopes"] and 0.5 <= e["paused_frame_ms"] < 5.0  # 8 ms pause excluded
    assert e["restart_clean"]
    assert e["mutating_listener_events"] == ["started"] and e["secondary_listener_hits"] >= 1
    assert e["late_worker_events"] == 0

    two = report["two_instances"]
    assert two["names_a"] == ["only_in_a"]
    assert two["names_b"] == ["after_a_stopped", "only_in_b", "still_running_in_b"]

    clocks = report["clocks"]
    assert clocks["frame_count"] == 3
    assert clocks["fps30_over_budget"] == 0 and clocks["fps144_over_budget"] == 3

    view = report["debug_view"]
    assert view["process_off"] and view["draws_while_hidden"] == 0 and view["draws_still_hidden"] == 0
    assert view["selected_after_show"] == 0
    assert report["orphans"] == 0


@pytest.mark.godot
def test_godot_cpu_and_memory_limits(trace_report: tuple[Path, dict[str, Any]]) -> None:
    _, report = trace_report
    lim = report["limits"]
    # 2x allowance on CPU limits for slower test runners (targets: 0.1 us idle, 1.0 us recording).
    assert lim["idle_us_per_scope_median"] <= 0.2, lim
    assert lim["idle_alloc_bytes"] == 0, lim
    assert lim["recording_us_per_scope_median"] <= 2.0, lim
    assert lim["recording_alloc_bytes"] == 0, lim

    long_run = lim["long_run_60s"]
    assert long_run["frames"] == 3600 and long_run["scopes_per_frame"] == 500
    assert long_run["event_count"] == 3_603_600 and long_run["dropped_events"] == 0
    assert long_run["memory_bytes"] < 200_000_000, long_run
    assert long_run["static_mem_delta_bytes"] < 200_000_000, long_run
    print(
        f"trace limits: idle={lim['idle_us_per_scope_median']:.3f} us/scope, "
        f"recording={lim['recording_us_per_scope_median']:.3f} us/scope, "
        f"60s@500/frame={long_run['memory_bytes'] / (1024 * 1024):.1f} MiB "
        f"(static delta {long_run['static_mem_delta_bytes'] / (1024 * 1024):.1f} MiB, {long_run['cpu_ms']:.0f} ms)"
    )
