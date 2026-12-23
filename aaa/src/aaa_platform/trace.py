"""Frame timeline trace parser, analyzer and Chrome Trace Event Format exporter (T5).

Reads compact binary ``AAAT`` v1 files written by ``addons/aaa_harness/trace.gd`` (``AaaTrace``), reconstructs
per-thread nested scopes without mixing threads, flags unclosed scopes by name, excludes paused gaps from frame
durations, exports standard Trace Event Format JSON (readable by Perfetto UI, Speedscope and browser trace
viewers) and summarizes the worst frames and slowest functions.
"""

from __future__ import annotations

import bisect
import json
import math
import struct
from collections.abc import Sequence
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import numpy as np

from aaa_platform.errors import AaaError

MAGIC = b"AAAT"
FORMAT_VERSION = 1

KIND_BEGIN = 0
KIND_END = 1
KIND_FRAME = 2
KIND_CONTROL = 3

CONTROL_PAUSE = 0
CONTROL_RESUME = 1

DEFAULT_TARGET_FPS = 60.0
DEFAULT_WORST_FRAMES = 10
DEFAULT_TOP_SCOPES = 20
SORT_MODES = ("self", "total", "max")

# Hard decode caps so untrusted or corrupt files cannot trigger giant allocations.
MAX_FILE_BYTES = 512 * 1024 * 1024
MAX_NAMES = 1_048_576
MAX_NAME_BYTES = 4096
MAX_THREADS = 4096
MAX_EVENTS_PER_THREAD = 50_000_000
MAX_COUNTERS_PER_THREAD = 10_000_000

_HEADER_STRUCT = struct.Struct("<4sIIqqqQQ")


@dataclass(frozen=True)
class RawThreadTrack:
    raw_tid: int
    name: str
    ts: list[int]
    meta: list[int]
    ctr_ts: list[int]
    ctr_name_ids: list[int]
    ctr_values: list[float]


@dataclass(frozen=True)
class RawTrace:
    start_usec: int
    stop_usec: int
    main_tid: int
    dropped_events: int
    invalid_values: int
    names: list[str]
    threads: list[RawThreadTrack]


def pack_trace(
    *,
    start_usec: int,
    stop_usec: int,
    main_tid: int,
    names: Sequence[str],
    threads: Sequence[RawThreadTrack],
    dropped_events: int = 0,
    invalid_values: int = 0,
) -> bytes:
    """Packs a trace into the exact ``AAAT`` v1 little-endian binary format written by ``trace.gd``."""
    out = bytearray()
    out += _HEADER_STRUCT.pack(
        MAGIC,
        FORMAT_VERSION,
        0,
        start_usec,
        stop_usec,
        main_tid,
        dropped_events,
        invalid_values,
    )
    out += struct.pack("<I", len(names))
    for name in names:
        nb = name.encode("utf-8")
        out += struct.pack("<H", len(nb)) + nb
    out += struct.pack("<I", len(threads))
    for track in threads:
        if len(track.ts) != len(track.meta):
            raise ValueError("ts and meta length mismatch")
        if not (len(track.ctr_ts) == len(track.ctr_name_ids) == len(track.ctr_values)):
            raise ValueError("counter array length mismatch")
        tb = track.name.encode("utf-8")
        out += struct.pack("<qH", track.raw_tid, len(tb)) + tb
        out += struct.pack("<I", len(track.ts))
        if track.ts:
            out += np.asarray(track.ts, dtype="<i8").tobytes()
            out += np.asarray(track.meta, dtype="<i4").tobytes()
        out += struct.pack("<I", len(track.ctr_ts))
        if track.ctr_ts:
            out += np.asarray(track.ctr_ts, dtype="<i8").tobytes()
            out += np.asarray(track.ctr_name_ids, dtype="<i4").tobytes()
            out += np.asarray(track.ctr_values, dtype="<f8").tobytes()
    return bytes(out)


def parse_trace_bytes(raw: bytes) -> RawTrace:
    """Decodes an ``AAAT`` v1 binary trace with strict bounds checks and DoS caps."""
    total = len(raw)
    if total < _HEADER_STRUCT.size + 8:
        raise AaaError("bad_trace", f"Trace file is truncated ({total} bytes).")
    magic, version, _flags, start_us, stop_us, main_tid, dropped, invalid = _HEADER_STRUCT.unpack_from(raw, 0)
    if magic != MAGIC:
        raise AaaError("bad_trace", "Not an AAAT trace file (invalid magic header).")
    if version != FORMAT_VERSION:
        raise AaaError("bad_trace", f"Unsupported trace format version {version} (expected {FORMAT_VERSION}).")
    pos = _HEADER_STRUCT.size

    def need(count: int, what: str) -> None:
        if pos + count > total:
            raise AaaError("bad_trace", f"Unexpected end of trace while reading {what}.")

    need(4, "name_count")
    (name_count,) = struct.unpack_from("<I", raw, pos)
    pos += 4
    if name_count > MAX_NAMES or name_count * 2 > total - pos:
        raise AaaError("bad_trace", f"Name count {name_count} exceeds limits.")
    names: list[str] = []
    for _ in range(name_count):
        need(2, "name length")
        (nlen,) = struct.unpack_from("<H", raw, pos)
        pos += 2
        if nlen > MAX_NAME_BYTES:
            raise AaaError("bad_trace", f"Scope name length {nlen} exceeds limit.")
        need(nlen, "name bytes")
        try:
            names.append(raw[pos : pos + nlen].decode("utf-8"))
        except UnicodeDecodeError as error:
            raise AaaError("bad_trace", f"Invalid UTF-8 in scope name: {error}.") from None
        pos += nlen

    need(4, "thread_count")
    (thread_count,) = struct.unpack_from("<I", raw, pos)
    pos += 4
    if thread_count > MAX_THREADS or thread_count * 18 > total - pos:
        raise AaaError("bad_trace", f"Thread count {thread_count} exceeds limits.")

    tracks: list[RawThreadTrack] = []
    filtered_invalid = invalid
    for _ in range(thread_count):
        need(10, "thread header")
        raw_tid, tlen = struct.unpack_from("<qH", raw, pos)
        pos += 10
        if tlen > MAX_NAME_BYTES:
            raise AaaError("bad_trace", f"Thread name length {tlen} exceeds limit.")
        need(tlen + 4, "thread name and event count")
        try:
            tname = raw[pos : pos + tlen].decode("utf-8")
        except UnicodeDecodeError as error:
            raise AaaError("bad_trace", f"Invalid UTF-8 in thread name: {error}.") from None
        pos += tlen
        (ev_count,) = struct.unpack_from("<I", raw, pos)
        pos += 4
        if ev_count > MAX_EVENTS_PER_THREAD or ev_count * 12 > total - pos:
            raise AaaError("bad_trace", f"Event count {ev_count} exceeds file bounds or limits.")
        ts_bytes = ev_count * 8
        meta_bytes = ev_count * 4
        ts = np.frombuffer(raw, dtype="<i8", count=ev_count, offset=pos).tolist() if ev_count else []
        pos += ts_bytes
        meta = np.frombuffer(raw, dtype="<i4", count=ev_count, offset=pos).tolist() if ev_count else []
        pos += meta_bytes

        need(4, "counter_count")
        (ctr_count,) = struct.unpack_from("<I", raw, pos)
        pos += 4
        if ctr_count > MAX_COUNTERS_PER_THREAD or ctr_count * 20 > total - pos:
            raise AaaError("bad_trace", f"Counter count {ctr_count} exceeds file bounds or limits.")
        raw_ctr_ts = np.frombuffer(raw, dtype="<i8", count=ctr_count, offset=pos).tolist() if ctr_count else []
        pos += ctr_count * 8
        raw_ctr_names = np.frombuffer(raw, dtype="<i4", count=ctr_count, offset=pos).tolist() if ctr_count else []
        pos += ctr_count * 4
        raw_ctr_vals = np.frombuffer(raw, dtype="<f8", count=ctr_count, offset=pos).tolist() if ctr_count else []
        pos += ctr_count * 8

        ctr_ts: list[int] = []
        ctr_name_ids: list[int] = []
        ctr_vals: list[float] = []
        for cts, cnid, cval in zip(raw_ctr_ts, raw_ctr_names, raw_ctr_vals, strict=True):
            if not math.isfinite(cval):
                filtered_invalid += 1
                continue
            ctr_ts.append(int(cts))
            ctr_name_ids.append(int(cnid))
            ctr_vals.append(0.0 if cval == 0.0 else float(cval))

        tracks.append(
            RawThreadTrack(
                raw_tid=raw_tid,
                name=tname or f"Thread {raw_tid}",
                ts=ts,
                meta=meta,
                ctr_ts=ctr_ts,
                ctr_name_ids=ctr_name_ids,
                ctr_values=ctr_vals,
            )
        )

    if pos != total:
        raise AaaError("bad_trace", f"Trailing data in trace file ({total - pos} unexpected bytes).")

    return RawTrace(
        start_usec=start_us,
        stop_usec=stop_us,
        main_tid=main_tid,
        dropped_events=dropped,
        invalid_values=filtered_invalid,
        names=names,
        threads=tracks,
    )


def load_trace(path: Path) -> RawTrace:
    """Loads an ``AAAT`` v1 trace file (or ``trace.aaatrace`` inside a directory)."""
    target = path / "trace.aaatrace" if path.is_dir() else path
    if not target.is_file():
        raise AaaError("no_trace", f"Trace file not found: {target}.")
    try:
        size = target.stat().st_size
    except OSError as error:
        raise AaaError("no_trace", f"Cannot stat trace file {target}: {error}.") from None
    if size > MAX_FILE_BYTES:
        raise AaaError("bad_trace", f"Trace file exceeds maximum allowed size ({size} > {MAX_FILE_BYTES} bytes).")
    try:
        raw = target.read_bytes()
    except OSError as error:
        raise AaaError("no_trace", f"Cannot read trace file {target}: {error}.") from None
    return parse_trace_bytes(raw)


def _check_options(
    target_fps: float, budget_ms: float | None, worst: int, top: int, sort_by: str
) -> tuple[float, float]:
    if not math.isfinite(target_fps) or target_fps <= 0.0:
        raise AaaError("bad_request", f"fps must be a positive finite number, got {target_fps!r}.")
    if budget_ms is not None and (not math.isfinite(budget_ms) or budget_ms <= 0.0):
        raise AaaError("bad_request", f"budget_ms must be a positive finite number, got {budget_ms!r}.")
    if worst < 0 or top < 0:
        raise AaaError("bad_request", "worst and top counts must be non-negative.")
    if sort_by not in SORT_MODES:
        raise AaaError("bad_request", f"sort must be one of {', '.join(SORT_MODES)}, got {sort_by!r}.")
    effective_budget = budget_ms if budget_ms is not None else 1000.0 / target_fps
    effective_fps = 1000.0 / effective_budget if budget_ms is not None else target_fps
    return effective_fps, effective_budget


def _compact_us(rel_us: int, pauses: list[tuple[int, int]]) -> int:
    return _active_duration_us(0, max(0, rel_us), pauses)


def _active_duration_us(start_rel: int, end_rel: int, pauses: list[tuple[int, int]]) -> int:
    if end_rel <= start_rel:
        return 0
    paused = 0
    for p_start, p_end in pauses:
        lo = max(start_rel, p_start)
        hi = min(end_rel, p_end)
        if hi > lo:
            paused += hi - lo
    return max(0, (end_rel - start_rel) - paused)


def _stats(values: list[float]) -> dict[str, float]:
    if not values:
        return {}
    arr = np.asarray(values, dtype=np.float64)
    return {
        "mean": round(float(arr.mean()), 4),
        "median": round(float(np.percentile(arr, 50)), 4),
        "p95": round(float(np.percentile(arr, 95)), 4),
        "p99": round(float(np.percentile(arr, 99)), 4),
        "max": round(float(max(values)), 4),
        "min": round(float(min(values)), 4),
    }


def _name_for(names: list[str], name_id: int) -> str:
    if 1 <= name_id <= len(names):
        return names[name_id - 1]
    return ""


def _order_threads(raw: RawTrace) -> list[RawThreadTrack]:
    """Deterministic thread ordering: main thread first, then workers by (name, raw_tid)."""
    main_tracks = [t for t in raw.threads if t.raw_tid == raw.main_tid]
    workers = sorted((t for t in raw.threads if t.raw_tid != raw.main_tid), key=lambda t: (t.name, t.raw_tid))
    return [*main_tracks, *workers]


def analyze(
    raw: RawTrace,
    *,
    target_fps: float = DEFAULT_TARGET_FPS,
    budget_ms: float | None = None,
    worst_count: int = DEFAULT_WORST_FRAMES,
    top_count: int = DEFAULT_TOP_SCOPES,
    sort_by: str = "self",
) -> tuple[dict[str, Any], dict[str, Any]]:
    """Reconstructs nested per-thread scopes, frames, unclosed scopes and Chrome Trace Event JSON.

    Returns ``(summary, chrome_trace)``.
    """
    fps, eff_budget_ms = _check_options(target_fps, budget_ms, worst_count, top_count, sort_by)
    ordered_threads = _order_threads(raw)
    start_us = raw.start_usec
    stop_us = max(raw.stop_usec, start_us)

    # 1. Extract frame marks and pause intervals from the main thread.
    frame_marks: list[int] = []
    pauses: list[tuple[int, int]] = []
    if ordered_threads and ordered_threads[0].raw_tid == raw.main_tid:
        main = ordered_threads[0]
        pause_open: int | None = None
        for ev_ts, ev_meta in zip(main.ts, main.meta, strict=True):
            kind = ev_meta & 3
            nid = ev_meta >> 2
            if kind == KIND_FRAME:
                frame_marks.append(ev_ts)
            elif kind == KIND_CONTROL:
                if nid == CONTROL_PAUSE and pause_open is None:
                    pause_open = ev_ts
                elif nid == CONTROL_RESUME and pause_open is not None:
                    pauses.append((pause_open - start_us, max(ev_ts, pause_open) - start_us))
                    pause_open = None
        if pause_open is not None:
            pauses.append((pause_open - start_us, max(stop_us, pause_open) - start_us))

    total_events = sum(len(t.ts) for t in ordered_threads)
    frames: list[dict[str, Any]] = []
    frame_starts: list[int] = []
    if frame_marks:
        for idx, f_start in enumerate(frame_marks):
            f_end = frame_marks[idx + 1] if idx + 1 < len(frame_marks) else max(stop_us, f_start)
            start_active = _compact_us(f_start - start_us, pauses)
            active_us = _active_duration_us(f_start - start_us, f_end - start_us, pauses)
            dur_ms = active_us / 1000.0
            frames.append(
                {
                    "frame": len(frames),
                    "start_us": f_start,
                    "start_active_us": start_active,
                    "end_us": f_end,
                    "active_us": active_us,
                    "start_ms": round(start_active / 1000.0, 4),
                    "duration_ms": round(dur_ms, 4),
                    "over_budget_ms": round(max(0.0, dur_ms - eff_budget_ms), 4),
                }
            )
            frame_starts.append(f_start)
    elif total_events > 0:
        active_us = _active_duration_us(0, max(0, stop_us - start_us), pauses)
        dur_ms = active_us / 1000.0
        frames.append(
            {
                "frame": 0,
                "start_us": start_us,
                "start_active_us": 0,
                "end_us": stop_us,
                "active_us": active_us,
                "start_ms": 0.0,
                "duration_ms": round(dur_ms, 4),
                "over_budget_ms": round(max(0.0, dur_ms - eff_budget_ms), 4),
            }
        )
        frame_starts.append(start_us)

    def frame_for(ts_us: int) -> int:
        if not frame_starts:
            return 0
        pos = bisect.bisect_right(frame_starts, ts_us) - 1
        return max(0, min(pos, len(frames) - 1))

    # 2. Build Chrome Trace Event metadata and frame markers (dedicated tid 0 lane for Frames).
    trace_events: list[dict[str, Any]] = [
        {"name": "process_name", "ph": "M", "pid": 1, "tid": 0, "args": {"name": "Godot"}},
    ]
    if frames:
        trace_events.append({"name": "thread_name", "ph": "M", "pid": 1, "tid": 0, "args": {"name": "Frames"}})
        trace_events.append({"name": "thread_sort_index", "ph": "M", "pid": 1, "tid": 0, "args": {"sort_index": -1}})
    for compact_tid, track in enumerate(ordered_threads, start=1):
        trace_events.append(
            {
                "name": "thread_name",
                "ph": "M",
                "pid": 1,
                "tid": compact_tid,
                "args": {"name": track.name, "raw_tid": track.raw_tid},
            }
        )
        trace_events.append(
            {
                "name": "thread_sort_index",
                "ph": "M",
                "pid": 1,
                "tid": compact_tid,
                "args": {"sort_index": compact_tid - 1},
            }
        )

    for fr in frames:
        trace_events.append(
            {
                "name": f"Frame {fr['frame']}",
                "cat": "frame",
                "ph": "X",
                "pid": 1,
                "tid": 0,
                "ts": fr["start_active_us"],
                "dur": fr["active_us"],
                "args": {"frame": fr["frame"], "active_ms": fr["duration_ms"]},
            }
        )

    # 3. Per-thread scope stack reconstruction, counters and unclosed detection.
    unclosed_scopes: list[dict[str, Any]] = []
    unmatched_ends: list[dict[str, Any]] = []
    scope_agg: dict[str, dict[str, Any]] = {}
    frame_scope_agg: list[dict[tuple[str, str], dict[str, Any]]] = [{} for _ in frames]
    counter_agg: dict[str, dict[str, Any]] = {}
    thread_summaries: list[dict[str, Any]] = []
    nesting_valid = True
    total_scopes = 0
    total_counters = 0

    for compact_tid, track in enumerate(ordered_threads, start=1):
        # Stack frame: [name, start_us, children_us, frame_idx, depth, open_order]
        stack: list[list[Any]] = []
        completed_for_thread: list[tuple[int, dict[str, Any]]] = []
        open_order = 0
        t_scopes = 0
        t_root_us = 0

        for ev_ts, ev_meta in zip(track.ts, track.meta, strict=True):
            kind = ev_meta & 3
            nid = ev_meta >> 2
            if kind == KIND_BEGIN:
                sname = _name_for(raw.names, nid) or "(unknown)"
                stack.append([sname, ev_ts, 0, frame_for(ev_ts), len(stack), open_order])
                open_order += 1
            elif kind == KIND_END:
                ename = _name_for(raw.names, nid)
                if not stack:
                    unmatched_ends.append(
                        {
                            "name": ename,
                            "thread": track.name,
                            "tid": compact_tid,
                            "ts_ms": round(_compact_us(ev_ts - start_us, pauses) / 1000.0, 4),
                        }
                    )
                    continue
                match_idx = len(stack) - 1
                if ename and stack[match_idx][0] != ename:
                    match_idx = -1
                    for si in range(len(stack) - 1, -1, -1):
                        if stack[si][0] == ename:
                            match_idx = si
                            break
                    if match_idx < 0:
                        unmatched_ends.append(
                            {
                                "name": ename,
                                "thread": track.name,
                                "tid": compact_tid,
                                "ts_ms": round(_compact_us(ev_ts - start_us, pauses) / 1000.0, 4),
                            }
                        )
                        continue
                    while len(stack) - 1 > match_idx:
                        leaked = stack.pop()
                        # Roll closed child time under the unwound unclosed scope up to the surviving parent.
                        stack[-1][2] += leaked[2]
                        _record_unclosed(
                            unclosed_scopes, trace_events, leaked, track.name, compact_tid, start_us, pauses
                        )

                opened = stack.pop()
                sname, s_start, child_us, f_idx, _depth, s_order = opened
                open_rel = s_start - start_us
                dur_us = _active_duration_us(open_rel, ev_ts - start_us, pauses)
                if child_us > dur_us:
                    nesting_valid = False
                self_us = max(0, dur_us - child_us)
                if stack:
                    stack[-1][2] += dur_us
                else:
                    t_root_us += dur_us

                t_scopes += 1
                total_scopes += 1
                entry = scope_agg.get(sname)
                if entry is None:
                    entry = {"name": sname, "total_us": 0, "self_us": 0, "max_us": 0, "calls": 0, "threads": set()}
                    scope_agg[sname] = entry
                entry["total_us"] += dur_us
                entry["self_us"] += self_us
                entry["max_us"] = max(entry["max_us"], dur_us)
                entry["calls"] += 1
                entry["threads"].add(track.name)

                if frames:
                    fkey = (sname, track.name)
                    f_bucket = frame_scope_agg[f_idx]
                    f_entry = f_bucket.get(fkey)
                    if f_entry is None:
                        f_entry = {"name": sname, "thread": track.name, "total_us": 0, "self_us": 0, "calls": 0}
                        f_bucket[fkey] = f_entry
                    f_entry["total_us"] += dur_us
                    f_entry["self_us"] += self_us
                    f_entry["calls"] += 1

                completed_for_thread.append(
                    (
                        s_order,
                        {
                            "name": sname,
                            "cat": "scope",
                            "ph": "X",
                            "pid": 1,
                            "tid": compact_tid,
                            "ts": _compact_us(open_rel, pauses),
                            "dur": dur_us,
                            "args": {"frame": f_idx, "self_us": self_us, "children_us": child_us},
                        },
                    )
                )

        while stack:
            leftover = stack.pop()
            if stack:
                stack[-1][2] += leftover[2]
            else:
                t_root_us += leftover[2]
            _record_unclosed(unclosed_scopes, trace_events, leftover, track.name, compact_tid, start_us, pauses)

        # Emit scopes in open order so parents always precede nested children with identical timestamps.
        completed_for_thread.sort(key=lambda pair: pair[0])
        trace_events.extend(ev for _order, ev in completed_for_thread)

        # Counters for this thread.
        total_counters += len(track.ctr_ts)
        for cts, cnid, cval in zip(track.ctr_ts, track.ctr_name_ids, track.ctr_values, strict=True):
            cname = _name_for(raw.names, cnid) or "(unknown)"
            trace_events.append(
                {
                    "name": cname,
                    "cat": "counter",
                    "ph": "C",
                    "pid": 1,
                    "tid": compact_tid,
                    "ts": _compact_us(cts - start_us, pauses),
                    "args": {"value": cval},
                }
            )
            c_entry = counter_agg.get(cname)
            if c_entry is None:
                counter_agg[cname] = {
                    "count": 1,
                    "min": cval,
                    "max": cval,
                    "mean": cval,
                    "last": cval,
                    "last_ts": cts,
                }
            else:
                new_cnt = c_entry["count"] + 1
                old_mean = c_entry["mean"]
                c_entry["count"] = new_cnt
                c_entry["min"] = min(c_entry["min"], cval)
                c_entry["max"] = max(c_entry["max"], cval)
                # Overflow-safe incremental mean for arbitrary finite float64 values.
                c_entry["mean"] = old_mean + (cval / new_cnt - old_mean / new_cnt)
                if cts >= c_entry["last_ts"]:
                    c_entry["last"] = cval
                    c_entry["last_ts"] = cts

        thread_summaries.append(
            {
                "tid": compact_tid,
                "raw_tid": track.raw_tid,
                "name": track.name,
                "scope_count": t_scopes,
                "event_count": len(track.ts),
                "total_scope_ms": round(t_root_us / 1000.0, 4),
            }
        )

    # 4. Build ranked top scopes and worst frames.
    top_scopes = [
        {
            "name": agg["name"],
            "self_ms": round(agg["self_us"] / 1000.0, 4),
            "total_ms": round(agg["total_us"] / 1000.0, 4),
            "max_ms": round(agg["max_us"] / 1000.0, 4),
            "mean_ms": round((agg["total_us"] / 1000.0) / max(agg["calls"], 1), 4),
            "calls": agg["calls"],
            "threads": sorted(agg["threads"]),
        }
        for agg in scope_agg.values()
    ]
    sort_key_map = {"self": "self_ms", "total": "total_ms", "max": "max_ms"}
    primary = sort_key_map[sort_by]
    top_scopes.sort(key=lambda s: (-s[primary], -s["self_ms"], -s["total_ms"], s["name"]))
    top_scopes_cut = top_scopes[:top_count]

    frame_durations = [float(fr["duration_ms"]) for fr in frames]
    over_budget = sum(1 for d in frame_durations if d > eff_budget_ms)
    worst_sorted = sorted(frames, key=lambda fr: (-float(fr["duration_ms"]), int(fr["frame"])))[:worst_count]
    worst_frames: list[dict[str, Any]] = []
    for fr in worst_sorted:
        f_idx = int(fr["frame"])
        f_scopes = [
            {
                "name": item["name"],
                "thread": item["thread"],
                "self_ms": round(item["self_us"] / 1000.0, 4),
                "total_ms": round(item["total_us"] / 1000.0, 4),
                "calls": item["calls"],
            }
            for item in frame_scope_agg[f_idx].values()
        ]
        f_scopes.sort(key=lambda s: (-s["self_ms"], -s["total_ms"], s["name"]))
        worst_frames.append(
            {
                "frame": f_idx,
                "start_ms": fr["start_ms"],
                "duration_ms": fr["duration_ms"],
                "over_budget_ms": fr["over_budget_ms"],
                "top_scopes": f_scopes[:5],
            }
        )

    counters_out = {
        name: {
            "count": c["count"],
            "min": round(c["min"], 6),
            "max": round(c["max"], 6),
            "mean": round(c["mean"], 6),
            "last": round(c["last"], 6),
        }
        for name, c in sorted(counter_agg.items())
    }

    active_total_ms = round(_active_duration_us(0, max(0, stop_us - start_us), pauses) / 1000.0, 4)
    report_lines = _format_report_lines(top_scopes_cut, worst_frames, unclosed_scopes)

    summary: dict[str, Any] = {
        "ok": True,
        "duration_ms": active_total_ms,
        "target_fps": round(fps, 3),
        "budget_ms": round(eff_budget_ms, 4),
        "sort_by": sort_by,
        "frame_count": len(frames),
        "frames_over_budget": over_budget,
        "frame_ms": _stats(frame_durations),
        "event_count": total_events,
        "scope_count": total_scopes,
        "counter_count": total_counters,
        "dropped_events": raw.dropped_events,
        "invalid_values": raw.invalid_values,
        "nesting_valid": nesting_valid,
        "threads": thread_summaries,
        "worst_frames": worst_frames,
        "top_scopes": top_scopes_cut,
        "counters": counters_out,
        "unclosed_scopes": unclosed_scopes,
        "unmatched_ends": unmatched_ends,
        "report_lines": report_lines,
    }
    chrome_trace: dict[str, Any] = {
        "displayTimeUnit": "ms",
        "metadata": {
            "format": "aaa-trace",
            "version": FORMAT_VERSION,
            "frames": len(frames),
            "duration_ms": active_total_ms,
            "target_fps": round(fps, 3),
            "budget_ms": round(eff_budget_ms, 4),
        },
        "traceEvents": trace_events,
    }
    return summary, chrome_trace


def _record_unclosed(
    unclosed_scopes: list[dict[str, Any]],
    trace_events: list[dict[str, Any]],
    opened: list[Any],
    thread_name: str,
    compact_tid: int,
    start_us: int,
    pauses: list[tuple[int, int]],
) -> None:
    sname, s_start, _child_us, f_idx, _depth, _order = opened
    rel_us = _compact_us(s_start - start_us, pauses)
    unclosed_scopes.append(
        {
            "name": sname,
            "thread": thread_name,
            "tid": compact_tid,
            "frame": f_idx,
            "start_ms": round(rel_us / 1000.0, 4),
        }
    )
    trace_events.append(
        {
            "name": f"{sname} (unclosed)",
            "cat": "unclosed",
            "ph": "i",
            "s": "t",
            "pid": 1,
            "tid": compact_tid,
            "ts": rel_us,
            "args": {"name": sname, "frame": f_idx},
        }
    )


def _format_report_lines(
    top_scopes: list[dict[str, Any]],
    worst_frames: list[dict[str, Any]],
    unclosed_scopes: list[dict[str, Any]],
) -> list[str]:
    """Human-readable summary lines; the top slow function is line 0 when scopes exist."""
    lines: list[str] = []
    for scope in top_scopes:
        lines.append(
            f"{scope['name']}: self {scope['self_ms']:.3f} ms, total {scope['total_ms']:.3f} ms, "
            f"max {scope['max_ms']:.3f} ms ({scope['calls']} calls)"
        )
    for fr in worst_frames:
        top_name = fr["top_scopes"][0]["name"] if fr["top_scopes"] else "-"
        lines.append(
            f"frame {fr['frame']}: {fr['duration_ms']:.3f} ms "
            f"(over budget +{fr['over_budget_ms']:.3f} ms, top {top_name})"
        )
    for leaked in unclosed_scopes:
        lines.append(
            f"UNCLOSED {leaked['name']} on {leaked['thread']} (frame {leaked['frame']} at {leaked['start_ms']:.3f} ms)"
        )
    return lines


def export_and_summarize(
    source: Path,
    out: Path,
    *,
    summary_path: Path | None = None,
    worst: int = DEFAULT_WORST_FRAMES,
    top: int = DEFAULT_TOP_SCOPES,
    fps: float = DEFAULT_TARGET_FPS,
    budget_ms: float | None = None,
    sort_by: str = "self",
) -> dict[str, Any]:
    """Loads ``source``, writes Chrome Trace Event JSON to ``out`` and optional summary JSON, and returns the report."""
    raw = load_trace(source)
    summary, chrome_trace = analyze(
        raw,
        target_fps=fps,
        budget_ms=budget_ms,
        worst_count=worst,
        top_count=top,
        sort_by=sort_by,
    )
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(chrome_trace, separators=(",", ":"), allow_nan=False), encoding="utf-8")
    result: dict[str, Any] = {
        **summary,
        "input": str(source),
        "chrome_trace": str(out),
        "chrome_trace_bytes": out.stat().st_size,
    }
    if summary_path is not None:
        summary_path.parent.mkdir(parents=True, exist_ok=True)
        result["summary_path"] = str(summary_path)
        summary_path.write_text(json.dumps(result, indent=2, allow_nan=False), encoding="utf-8")
    return result
