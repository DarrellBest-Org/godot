"""Animation audit (G10, ``aaa anim-audit``): configuration validation, independent reference math for
foot slide, ground penetration and pops, and proof plots of foot height and speed for good vs bad clips."""

from __future__ import annotations

import math
from collections.abc import Sequence
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

import numpy as np
import numpy.typing as npt
from PIL import Image, ImageDraw, ImageFont

from aaa_platform.errors import AaaError

SURFACE, INK, INK_2, GRID, AXIS = "#ffffff", "#191919", "#666666", "#e7e7e7", "#c2c2c2"
BLUE, ORANGE, GREEN, RED, MAGENTA = "#257de0", "#f47230", "#229a48", "#d9322a", "#b822a8"
PLANT_OK_BG, PLANT_BAD_BG, PEN_BG = "#e8f7ec", "#fdeaea", "#f9e6f6"

Series = npt.NDArray[np.float64]


def _finite_number(val: Any, label: str) -> float:
    if isinstance(val, bool) or not isinstance(val, (int, float)):
        raise AaaError("bad_request", f"{label} must be a finite number, not {val!r}.")
    out = float(val)
    if not math.isfinite(out):
        raise AaaError("bad_request", f"{label} must be a finite number, not {val!r}.")
    return out


@dataclass(frozen=True)
class AuditConfig:
    """Thresholds and options for ``AaaAnimAudit`` (metres, degrees, Hz)."""

    sample_fps: float = 60.0
    ground_y: float = 0.0
    foot_sole_offset: float = 0.0
    plant_height_m: float = 0.02
    max_foot_slide_m: float = 0.015
    max_penetration_m: float = 0.005
    max_loop_pos_m: float = 0.01
    max_loop_rot_deg: float = 2.0
    max_loop_scale: float = 0.01
    allow_root_motion_xz: bool = True
    max_pop_pos_m: float = 0.04
    max_pop_rot_deg: float = 15.0
    max_pop_speed_mps: float = 12.0
    max_pop_ang_speed_dps: float = 900.0
    stride_velocity: tuple[float, float, float] = (0.0, 0.0, 0.0)
    foot_bones: tuple[str, ...] = ()
    joint_limits: dict[str, dict[str, Any]] = field(default_factory=dict)
    use_default_limits: bool = True
    include_traces: bool = True

    def check(self) -> None:
        fps = _finite_number(self.sample_fps, "sample_fps")
        if not (0.0 < fps <= 1000.0):
            raise AaaError("bad_request", f"sample_fps must be finite in (0, 1000] Hz, not {self.sample_fps}.")
        _finite_number(self.ground_y, "ground_y")
        _finite_number(self.foot_sole_offset, "foot_sole_offset")
        if not isinstance(self.stride_velocity, (tuple, list)) or len(self.stride_velocity) != 3:
            raise AaaError("bad_request", f"stride_velocity must be 3 finite floats, not {self.stride_velocity!r}.")
        for idx, comp in enumerate(self.stride_velocity):
            _finite_number(comp, f"stride_velocity[{idx}]")
        non_neg = (
            ("plant_height_m", self.plant_height_m),
            ("max_foot_slide_m", self.max_foot_slide_m),
            ("max_penetration_m", self.max_penetration_m),
            ("max_loop_pos_m", self.max_loop_pos_m),
            ("max_loop_rot_deg", self.max_loop_rot_deg),
            ("max_loop_scale", self.max_loop_scale),
            ("max_pop_pos_m", self.max_pop_pos_m),
            ("max_pop_rot_deg", self.max_pop_rot_deg),
            ("max_pop_speed_mps", self.max_pop_speed_mps),
            ("max_pop_ang_speed_dps", self.max_pop_ang_speed_dps),
        )
        for name, val in non_neg:
            num = _finite_number(val, name)
            if num < 0.0:
                raise AaaError("bad_request", f"{name} must be finite and >= 0, not {val}.")
        if not isinstance(self.joint_limits, dict):
            raise AaaError(
                "bad_request", f"joint_limits must be a JSON object, not {type(self.joint_limits).__name__}."
            )
        for bone, entry in self.joint_limits.items():
            if not isinstance(bone, str):
                raise AaaError("bad_request", f"joint_limits key must be a string, not {bone!r}.")
            if not isinstance(entry, dict):
                raise AaaError("bad_request", f"joint_limits[{bone!r}] must be an object.")
            if "max_angle_deg" in entry:
                ang = _finite_number(entry["max_angle_deg"], f"joint_limits[{bone!r}].max_angle_deg")
                if not (0.0 <= ang <= 180.0):
                    raise AaaError("bad_request", f"joint_limits[{bone!r}].max_angle_deg must be in [0, 180].")
            if "min" in entry or "max" in entry:
                if "min" not in entry or "max" not in entry:
                    raise AaaError("bad_request", f"joint_limits[{bone!r}] requires both min and max.")
                lo, hi = entry["min"], entry["max"]
                if not isinstance(lo, list) or not isinstance(hi, list) or len(lo) != 3 or len(hi) != 3:
                    raise AaaError("bad_request", f"joint_limits[{bone!r}] min/max must be 3 finite degrees.")
                lo_f = [_finite_number(v, f"joint_limits[{bone!r}].min[{i}]") for i, v in enumerate(lo)]
                hi_f = [_finite_number(v, f"joint_limits[{bone!r}].max[{i}]") for i, v in enumerate(hi)]
                if any(a > b for a, b in zip(lo_f, hi_f, strict=True)):
                    raise AaaError("bad_request", f"joint_limits[{bone!r}] min must be <= max.")

    def to_godot_dict(self) -> dict[str, Any]:
        return {
            "sample_fps": self.sample_fps,
            "ground_y": self.ground_y,
            "foot_sole_offset": self.foot_sole_offset,
            "plant_height_m": self.plant_height_m,
            "max_foot_slide_m": self.max_foot_slide_m,
            "max_penetration_m": self.max_penetration_m,
            "max_loop_pos_m": self.max_loop_pos_m,
            "max_loop_rot_deg": self.max_loop_rot_deg,
            "max_loop_scale": self.max_loop_scale,
            "allow_root_motion_xz": self.allow_root_motion_xz,
            "max_pop_pos_m": self.max_pop_pos_m,
            "max_pop_rot_deg": self.max_pop_rot_deg,
            "max_pop_speed_mps": self.max_pop_speed_mps,
            "max_pop_ang_speed_dps": self.max_pop_ang_speed_dps,
            "stride_velocity": list(self.stride_velocity),
            "foot_bones": list(self.foot_bones),
            "joint_limits": self.joint_limits,
            "use_default_limits": self.use_default_limits,
            "include_traces": self.include_traces,
        }


# --- independent reference math (no Godot) ------------------------------------------------------------------------


def analyse_foot_trace(
    times: SequenceLike,
    positions: SequenceLike,
    *,
    ground_y: float = 0.0,
    plant_height_m: float = 0.02,
    max_slide_m: float = 0.015,
    max_penetration_m: float = 0.005,
    looping: bool = False,
    root_delta_xz: tuple[float, float] = (0.0, 0.0),
) -> dict[str, Any]:
    """Independent NumPy computation of foot slide while planted and ground penetration from 3D sole positions."""
    t = np.asarray(times, dtype=np.float64)
    p = np.asarray(positions, dtype=np.float64).reshape(-1, 3)
    n = len(t)
    if n < 2:
        return {"slide_faults": [], "penetration_faults": [], "max_slide_m": 0.0, "max_penetration_m": 0.0}
    dt = float((t[-1] - t[0]) / (n - 1))
    heights = p[:, 1]
    planted = heights <= (ground_y + plant_height_m)
    step_xz = np.hypot(np.diff(p[:, 0]), np.diff(p[:, 2]))
    speeds = np.empty(n, dtype=np.float64)
    speeds[1:] = step_xz / dt
    speeds[0] = speeds[1]

    pen_faults: list[dict[str, float]] = []
    max_pen_all = float(max(0.0, np.max(ground_y - heights)))
    i = 0
    while i < n:
        if ground_y - heights[i] <= max_penetration_m:
            i += 1
            continue
        start = i
        while i + 1 < n and ground_y - heights[i + 1] > max_penetration_m:
            i += 1
        depths = ground_y - heights[start : i + 1]
        best = start + int(np.argmax(depths))
        pen_faults.append(
            {
                "start_time": float(t[start]),
                "end_time": float(t[i]),
                "time": float(t[best]),
                "value": float(np.max(depths)),
            }
        )
        i += 1

    segs: list[dict[str, float | int]] = []
    i = 0
    while i < n:
        if not planted[i]:
            i += 1
            continue
        start = i
        while i + 1 < n and planted[i + 1]:
            i += 1
        sl = float(np.sum(step_xz[start:i])) if i > start else 0.0
        peak_i = start + 1 + int(np.argmax(step_xz[start:i])) if i > start else start
        peak_spd = float(np.max(step_xz[start:i]) / dt) if i > start else 0.0
        segs.append(
            {
                "start_i": start,
                "end_i": i,
                "start_time": float(t[start]),
                "end_time": float(t[i]),
                "slide": sl,
                "peak_speed_mps": peak_spd,
                "time": float(t[peak_i]),
            }
        )
        i += 1

    if looping and len(segs) >= 2 and segs[0]["start_i"] == 0 and segs[-1]["end_i"] == n - 1:
        last = segs.pop()
        seam = math.hypot((p[0, 0] + root_delta_xz[0]) - p[-1, 0], (p[0, 2] + root_delta_xz[1]) - p[-1, 2])
        segs[0]["slide"] = float(last["slide"]) + seam + float(segs[0]["slide"])
        segs[0]["start_time"] = float(last["start_time"])
        if float(last["peak_speed_mps"]) > float(segs[0]["peak_speed_mps"]):
            segs[0]["peak_speed_mps"] = float(last["peak_speed_mps"])
            segs[0]["time"] = float(last["time"])

    max_slide = max((float(s["slide"]) for s in segs), default=0.0)
    slide_faults = [
        {
            "start_time": float(s["start_time"]),
            "end_time": float(s["end_time"]),
            "time": float(s["time"]),
            "value": float(s["slide"]),
            "peak_speed_mps": float(s["peak_speed_mps"]),
        }
        for s in segs
        if float(s["slide"]) > max_slide_m
    ]
    return {
        "slide_faults": slide_faults,
        "penetration_faults": pen_faults,
        "max_slide_m": max_slide,
        "max_penetration_m": max_pen_all,
        "speeds": speeds.tolist(),
    }


def analyse_pop_trace(
    times: SequenceLike,
    positions: SequenceLike,
    *,
    max_pop_pos_m: float = 0.04,
    max_pop_speed_mps: float = 12.0,
    looping: bool = False,
) -> list[dict[str, float]]:
    """Independent central third-difference linear pop detector (FPS-invariant across 30/60/144 Hz)."""
    t = np.asarray(times, dtype=np.float64)
    p = np.asarray(positions, dtype=np.float64).reshape(-1, 3)
    n = len(t)
    if n < 3:
        return []
    dt = float((t[-1] - t[0]) / (n - 1))
    dp = np.diff(p, axis=0)
    steps = len(dp)
    out: list[dict[str, float]] = []
    for i in range(steps):
        if 0 < i < steps - 1:
            pred = 0.5 * (dp[i - 1] + dp[i + 1])
        elif looping and steps >= 2:
            pred = 0.5 * (dp[(i - 1) % steps] + dp[(i + 1) % steps])
        elif i == 0:
            pred = dp[1]
        else:
            pred = dp[-2]
        jump = float(np.linalg.norm(dp[i] - pred))
        spd = float(np.linalg.norm(dp[i]) / dt)
        if jump > max_pop_pos_m or spd > max_pop_speed_mps:
            out.append({"time": float(t[i + 1]), "pos_jump_m": jump, "speed_mps": spd})
    return out


def synthetic_walk_trace(
    fps: float = 60.0,
    *,
    duration: float = 1.0,
    slide_m: float = 0.0,
    penetration_m: float = 0.0,
    pop_m: float = 0.0,
) -> dict[str, dict[str, Any]]:
    """Analytical left/right foot traces matching anim_audit_check.gd, for pure-Python checks and proof plots."""
    steps = max(2, round(duration * fps))
    t = np.linspace(0.0, duration, steps + 1, dtype=np.float64)
    dt = duration / steps
    traces: dict[str, dict[str, Any]] = {}
    for leg_idx, name in ((0, "foot_l"), (1, "foot_r")):
        pos = np.zeros((steps + 1, 3), dtype=np.float64)
        pos[:, 0] = 0.10 if leg_idx == 0 else -0.10
        for i, ti in enumerate(t):
            frac = float(ti / duration)
            u = frac % 1.0
            lu = u if leg_idx == 0 else (u + 0.5) % 1.0
            z_hip = frac
            if lu <= 0.5:
                dz = 0.25 - lu
                yf = 0.0
                if leg_idx == 0 and slide_m != 0.0 and 0.05 <= frac <= 0.45:
                    c = (frac - 0.05) / 0.40
                    dz += slide_m * (c * c * (3.0 - 2.0 * c))
                elif leg_idx == 0 and slide_m != 0.0 and 0.45 < frac <= 0.50:
                    dz += slide_m
                if leg_idx == 1 and penetration_m != 0.0 and 0.65 < frac < 0.85:
                    s_pen = math.sin(math.pi * (frac - 0.65) / 0.20)
                    yf -= penetration_m * s_pen * s_pen
            else:
                s = (lu - 0.5) * 2.0
                yf = 0.12 * math.sin(math.pi * s)
                mt = min(max((s - 0.08) / 0.84, 0.0), 1.0)
                sm = mt * mt * mt * (mt * (mt * 6.0 - 15.0) + 10.0)
                dz = -0.25 - (lu - 0.5) + sm
                if leg_idx == 0 and slide_m != 0.0:
                    dz += slide_m * (1.0 - sm)
            if leg_idx == 0 and pop_m != 0.0 and frac >= 0.30:
                if frac <= 0.45:
                    yf += pop_m
                elif frac < 0.85:
                    c = (frac - 0.45) / 0.40
                    yf += pop_m * (1.0 - c * c * (3.0 - 2.0 * c))
            pos[i, 1] = yf
            pos[i, 2] = z_hip + dz
        step_xz = np.hypot(np.diff(pos[:, 0]), np.diff(pos[:, 2]))
        spd = np.empty(steps + 1, dtype=np.float64)
        spd[1:] = step_xz / dt
        spd[0] = spd[1]
        planted = (pos[:, 1] <= 0.02).tolist()
        traces[name] = {
            "times": t.tolist(),
            "height_m": pos[:, 1].tolist(),
            "speed_mps": spd.tolist(),
            "planted": planted,
            "positions": pos.tolist(),
        }
    return traces


SequenceLike = Any


# --- proof plots (foot height and speed for good and bad clips) ---------------------------------------------------


def _font(size: int) -> ImageFont.FreeTypeFont | ImageFont.ImageFont:
    return ImageFont.load_default(size=size)


def _ticks(low: float, high: float) -> list[float]:
    span = max(high - low, 1e-6)
    raw = span / 4.0
    power = 10.0 ** math.floor(math.log10(raw))
    step = next(m * power for m in (1, 2, 5, 10) if m * power >= raw)
    start = math.ceil(low / step) * step
    ticks: list[float] = []
    cur = start
    while cur <= high + 1e-9:
        ticks.append(round(cur, 6))
        cur += step
    return ticks


def _draw_panel(
    draw: ImageDraw.ImageDraw,
    box: tuple[int, int, int, int],
    times: Series,
    series: list[tuple[str, str, Series]],
    y_bounds: tuple[float, float],
    ylabel: str,
    title: str,
    *,
    spans: Sequence[tuple[float, float, str]] = (),
    hlines: Sequence[tuple[float, str, str]] = (),
) -> None:
    left, top, right, bottom = box
    width, height = right - left, bottom - top
    y_min, y_max = y_bounds
    t_max = max(float(times[-1]), 1e-6)

    def x_of(tv: float) -> float:
        return left + width * (tv / t_max)

    def y_of(yv: float) -> float:
        return bottom - height * ((yv - y_min) / max(y_max - y_min, 1e-6))

    for t0, t1, colour in spans:
        draw.rectangle((x_of(t0), top, x_of(t1), bottom), fill=colour)

    draw.text((left, top - 24), title, fill=INK, font=_font(15))
    for tick in _ticks(y_min, y_max):
        yp = y_of(tick)
        draw.line((left, yp, right, yp), fill=AXIS if abs(tick) < 1e-9 else GRID, width=1)
        draw.text((left - 8, yp), f"{tick:g}", fill=INK_2, font=_font(12), anchor="rm")
    for tick in _ticks(0.0, t_max):
        xp = x_of(tick)
        draw.text((xp, bottom + 6), f"{tick:g}s", fill=INK_2, font=_font(12), anchor="mt")
    draw.text((left - 52, (top + bottom) // 2), ylabel, fill=INK_2, font=_font(12), anchor="mm")
    draw.rectangle((left, top, right, bottom), outline=AXIS, width=1)

    for level, label, colour in hlines:
        if y_min <= level <= y_max:
            yp = y_of(level)
            for sx in range(left, right, 10):
                draw.line((sx, yp, min(sx + 6, right), yp), fill=colour, width=2)
            tb = draw.textbbox((right - 4, yp - 4), label, font=_font(11), anchor="rb")
            draw.rectangle(tb, fill=SURFACE)
            draw.text((right - 4, yp - 4), label, fill=colour, font=_font(11), anchor="rb")

    for _label, colour, values in series:
        pts = [(x_of(float(tv)), y_of(float(yv))) for tv, yv in zip(times, values, strict=True)]
        if len(pts) > 1:
            draw.line(pts, fill=colour, width=2, joint="curve")

    x_key = float(right)
    for label, colour, _ in reversed(series):
        x_key -= draw.textlength(label, font=_font(12))
        draw.text((x_key, top - 22), label, fill=INK_2, font=_font(12))
        draw.line((x_key - 22, top - 14, x_key - 4, top - 14), fill=colour, width=3)
        x_key -= 34


def _overlaps_any(t0: float, t1: float, intervals: Sequence[tuple[float, float]]) -> bool:
    for s0, s1 in intervals:
        if s0 <= s1:
            if not (t1 < s0 or t0 > s1):
                return True
        elif t1 >= s0 or t0 <= s1:
            return True
    return False


def _contact_spans(traces: dict[str, dict[str, Any]], faults: list[dict[str, Any]]) -> list[tuple[float, float, str]]:
    prioritized: list[tuple[int, float, float, str]] = []
    slide_by_bone: dict[str, list[tuple[float, float]]] = {}
    pen_by_bone: dict[str, list[tuple[float, float]]] = {}
    for f in faults:
        kind = f.get("kind")
        if kind == "foot_slide":
            slide_by_bone.setdefault(str(f.get("bone", "")), []).append(
                (float(f.get("start_time", 0.0)), float(f.get("end_time", 0.0)))
            )
        elif kind == "ground_penetration":
            pen_by_bone.setdefault(str(f.get("bone", "")), []).append(
                (float(f.get("start_time", 0.0)), float(f.get("end_time", 0.0)))
            )
    for bone, tr in traces.items():
        times = tr["times"]
        planted = tr["planted"]
        n = len(times)
        i = 0
        while i < n:
            if not planted[i]:
                i += 1
                continue
            start = i
            while i + 1 < n and planted[i + 1]:
                i += 1
            t0, t1 = float(times[start]), float(times[i])
            has_pen = _overlaps_any(t0, t1, pen_by_bone.get(bone, ()))
            has_slide = _overlaps_any(t0, t1, slide_by_bone.get(bone, ()))
            if has_pen:
                prioritized.append((2, t0, t1, PEN_BG))
            elif has_slide:
                prioritized.append((1, t0, t1, PLANT_BAD_BG))
            else:
                prioritized.append((0, t0, t1, PLANT_OK_BG))
            i += 1
    # Draw clean plants first, then sliding, then ground penetration on top so double support never hides a fault.
    prioritized.sort(key=lambda item: item[0])
    return [(t0, t1, col) for _prio, t0, t1, col in prioritized]


def plot_comparison(
    good_traces: dict[str, dict[str, Any]],
    bad_traces: dict[str, dict[str, Any]],
    target: Path,
    *,
    good_faults: Sequence[dict[str, Any]] = (),
    bad_faults: Sequence[dict[str, Any]] = (),
    good_title: str = "Good clip (clean walk)",
    bad_title: str = "Bad clip (seeded fault)",
    ground_y: float = 0.0,
    plant_height_m: float = 0.02,
    title: str = "Animation audit: foot height and horizontal speed",
) -> Path:
    """Two-column proof plot: foot height (cm) and horizontal speed (m/s) for a good and a bad clip."""
    width, height = 1480, 680
    canvas = Image.new("RGB", (width, height), SURFACE)
    draw = ImageDraw.Draw(canvas)
    draw.text((76, 16), title, fill=INK, font=_font(22))
    draw.text(
        (76, 46),
        "Shaded bands: green = clean plant, red = sliding plant, magenta = ground penetration",
        fill=INK_2,
        font=_font(13),
    )

    palette = (BLUE, ORANGE, GREEN, MAGENTA)
    all_h_cm = [
        float(h) * 100.0 for group in (good_traces, bad_traces) for tr in group.values() for h in tr["height_m"]
    ]
    all_spd = [float(v) for group in (good_traces, bad_traces) for tr in group.values() for v in tr["speed_mps"]]
    h_lo = min(-2.0, min(all_h_cm, default=0.0) - 1.5)
    h_hi = max(14.0, max(all_h_cm, default=12.0) * 1.12)
    s_hi = max(1.0, max(all_spd, default=4.0) * 1.12)

    cols = [
        (76, 700, good_traces, list(good_faults), good_title, GREEN if not good_faults else RED),
        (800, 1440, bad_traces, list(bad_faults), bad_title, GREEN if not bad_faults else RED),
    ]
    for left, right, traces, faults, col_title, badge_col in cols:
        badge = "PASS" if not faults else f"FAIL ({len(faults)})"
        draw.text((left, 76), col_title, fill=INK, font=_font(17))
        draw.text((right, 78), badge, fill=badge_col, font=_font(16), anchor="ra")
        if not traces:
            continue
        first_tr = next(iter(traces.values()))
        times = np.asarray(first_tr["times"], dtype=np.float64)
        spans = _contact_spans(traces, faults)
        h_series = [
            (bone, palette[idx % len(palette)], np.asarray(tr["height_m"], dtype=np.float64) * 100.0)
            for idx, (bone, tr) in enumerate(sorted(traces.items()))
        ]
        s_series = [
            (bone, palette[idx % len(palette)], np.asarray(tr["speed_mps"], dtype=np.float64))
            for idx, (bone, tr) in enumerate(sorted(traces.items()))
        ]
        _draw_panel(
            draw,
            (left, 130, right, 360),
            times,
            h_series,
            (h_lo, h_hi),
            "cm",
            "Foot sole height (cm)",
            spans=spans,
            hlines=[
                (ground_y * 100.0, "ground 0 cm", INK_2),
                ((ground_y + plant_height_m) * 100.0, f"plant {plant_height_m * 100.0:g} cm", GREEN),
            ],
        )
        _draw_panel(
            draw,
            (left, 420, right, 640),
            times,
            s_series,
            (0.0, s_hi),
            "m/s",
            "Foot horizontal speed (m/s)",
            spans=spans,
        )

    target.parent.mkdir(parents=True, exist_ok=True)
    canvas.save(target)
    return target


def plot_clip_feet(
    clip_report: dict[str, Any],
    target: Path,
    *,
    ground_y: float = 0.0,
    plant_height_m: float = 0.02,
) -> Path | None:
    """Single-clip plot of foot sole height (cm) and horizontal speed (m/s)."""
    traces: dict[str, dict[str, Any]] = clip_report.get("foot_traces", {})
    if not traces:
        return None
    width, height = 960, 620
    canvas = Image.new("RGB", (width, height), SURFACE)
    draw = ImageDraw.Draw(canvas)
    clip_name = str(clip_report.get("clip", "clip"))
    faults: list[dict[str, Any]] = list(clip_report.get("faults", []))
    badge = "PASS" if not faults else f"FAIL ({len(faults)})"
    draw.text((76, 18), f"Animation audit: {clip_name}", fill=INK, font=_font(20))
    draw.text((width - 36, 22), badge, fill=GREEN if not faults else RED, font=_font(16), anchor="ra")

    first_tr = next(iter(traces.values()))
    times = np.asarray(first_tr["times"], dtype=np.float64)
    spans = _contact_spans(traces, faults)
    palette = (BLUE, ORANGE, GREEN, MAGENTA)
    h_series = [
        (bone, palette[idx % len(palette)], np.asarray(tr["height_m"], dtype=np.float64) * 100.0)
        for idx, (bone, tr) in enumerate(sorted(traces.items()))
    ]
    s_series = [
        (bone, palette[idx % len(palette)], np.asarray(tr["speed_mps"], dtype=np.float64))
        for idx, (bone, tr) in enumerate(sorted(traces.items()))
    ]
    all_h = [float(v) for _, _, arr in h_series for v in arr]
    all_s = [float(v) for _, _, arr in s_series for v in arr]
    h_lo = min(-2.0, min(all_h, default=0.0) - 1.5)
    h_hi = max(14.0, max(all_h, default=12.0) * 1.12)
    s_hi = max(1.0, max(all_s, default=4.0) * 1.12)
    _draw_panel(
        draw,
        (76, 86, width - 36, 316),
        times,
        h_series,
        (h_lo, h_hi),
        "cm",
        "Foot sole height (cm)",
        spans=spans,
        hlines=[
            (ground_y * 100.0, "ground", INK_2),
            ((ground_y + plant_height_m) * 100.0, f"plant {plant_height_m * 100.0:g} cm", GREEN),
        ],
    )
    _draw_panel(
        draw,
        (76, 376, width - 36, 586),
        times,
        s_series,
        (0.0, s_hi),
        "m/s",
        "Foot horizontal speed (m/s)",
        spans=spans,
    )
    target.parent.mkdir(parents=True, exist_ok=True)
    canvas.save(target)
    return target
