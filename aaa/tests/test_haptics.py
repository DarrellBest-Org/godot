"""Controller rumble and trigger patterns (G24, addons/aaa_input/: haptic_pattern.gd, haptics_player.gd)."""

from __future__ import annotations

import json
import os
from dataclasses import replace
from pathlib import Path
from typing import Any

import pytest
from PIL import Image, ImageDraw, ImageFont

from aaa_platform.config import Settings
from aaa_platform.service import Platform

ROOT = Path(__file__).resolve().parents[1]
LIMIT_MS = 0.05
TEST_LIMIT_MS = LIMIT_MS * 2.0  # shared rule: allow 2x the 2020 desktop single-core budget on slow CI hardware

SURFACE = "#0f1218"
PANEL_BG = "#161b24"
GRID = "#2b3342"
AXIS = "#566178"
INK = "#eef2f8"
INK_2 = "#9aa6bc"
WEAK_COL = "#f28f2e"  # high-frequency / weak motor
STRONG_COL = "#38bdf5"  # low-frequency / strong motor


def _screen_blend(values: list[float]) -> float:
    """Independent reference screen blend `1 - prod(1 - clamp(v, 0, 1))`."""
    inv = 1.0
    for v in values:
        inv *= 1.0 - max(0.0, min(1.0, v))
    return max(0.0, min(1.0, 1.0 - inv))


def _distance_attenuation(distance_m: float, max_distance_m: float, falloff_power: float = 2.0) -> float:
    """Independent reference distance falloff `(1 - d / max_m) ^ power` clamped to `[0, 1]`."""
    if max_distance_m <= 0.0 or distance_m >= max_distance_m:
        return 0.0
    if distance_m <= 0.0:
        return 1.0
    return float((1.0 - distance_m / max_distance_m) ** max(falloff_power, 0.01))


def _font(size: int) -> ImageFont.ImageFont | ImageFont.FreeTypeFont:
    for path in (
        "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
        "/usr/share/fonts/TTF/DejaVuSans.ttf",
    ):
        if Path(path).is_file():
            return ImageFont.truetype(path, size)
    return ImageFont.load_default()


def plot_motor_patterns(patterns: list[dict[str, Any]], dt_s: float, target: Path) -> Path:
    """Renders a stacked multi-panel PNG plot of weak (HF) and strong (LF) motor strength over time."""
    width, left, right, head, panel_h, gap = 1100, 74, 28, 64, 150, 44
    height = head + len(patterns) * (panel_h + gap) + 16
    canvas = Image.new("RGB", (width, height), SURFACE)
    draw = ImageDraw.Draw(canvas)
    draw.text((left, 16), "Haptics motor strength sent to device (weak HF / strong LF)", fill=INK, font=_font(18))

    # Legend in top-right header.
    lx = float(width - right)
    for label, colour in (("strong (LF)", STRONG_COL), ("weak (HF)", WEAK_COL)):
        lx -= draw.textlength(label, font=_font(13))
        draw.text((lx, 20), label, fill=INK_2, font=_font(13))
        draw.line((lx - 24, 28, lx - 6, 28), fill=colour, width=3)
        lx -= 40

    plot_w = width - left - right
    for idx, entry in enumerate(patterns):
        top = head + idx * (panel_h + gap) + 20
        base = top + panel_h - 22
        draw.rectangle((left, top, width - right, base), fill=PANEL_BG, outline=AXIS)
        title = f"{entry['name']}  ({float(entry['duration_s']):.2f} s)"
        draw.text((left, top - 19), title, fill=INK, font=_font(14))

        for tick in (0.0, 0.25, 0.5, 0.75, 1.0):
            y = base - (base - top) * tick
            draw.line((left, y, width - right, y), fill=AXIS if tick == 0.0 else GRID)
            if tick in (0.0, 0.5, 1.0):
                draw.text((left - 8, y), f"{tick:.1f}", fill=INK_2, font=_font(11), anchor="rm")

        weak: list[float] = [float(v) for v in entry["weak"]]
        strong: list[float] = [float(v) for v in entry["strong"]]
        n = max(len(weak), len(strong), 1)
        total_t = max(float(entry["duration_s"]), dt_s * max(n - 1, 1), 1e-6)
        for frac in (0.0, 0.25, 0.5, 0.75, 1.0):
            x = left + plot_w * frac
            draw.line((x, top, x, base), fill=GRID)
            draw.text((x, base + 4), f"{total_t * frac:.2f}s", fill=INK_2, font=_font(11), anchor="mt")

        for colour, series in ((STRONG_COL, strong), (WEAK_COL, weak)):
            if len(series) >= 2:
                pts = [
                    (
                        left + plot_w * min((i * dt_s) / total_t, 1.0),
                        base - (base - top) * max(0.0, min(1.0, val)),
                    )
                    for i, val in enumerate(series)
                ]
                draw.line(pts, fill=colour, width=2, joint="curve")

    target.parent.mkdir(parents=True, exist_ok=True)
    canvas.save(target)
    return target


def _run_haptics_check(settings: Settings) -> dict[str, Any]:
    lines = Platform(settings).build("res://addons/aaa_input/haptics_check.gd", [])["lines"]
    line = next(entry for entry in lines if entry.startswith("BUILD HAPTICS "))
    return dict(json.loads(line[len("BUILD HAPTICS ") :]))


# --- Pure-Python checks (no Godot needed) ---------------------------------------------------------------------------


def test_reference_mixing_and_falloff_invariants() -> None:
    assert _screen_blend([0.6]) == pytest.approx(0.6)
    assert _screen_blend([0.6, 0.6]) == pytest.approx(0.84)
    assert _screen_blend([0.5, 0.5]) == pytest.approx(0.75)
    assert _screen_blend([0.9] * 8) == pytest.approx(1.0 - 0.1**8)
    assert _screen_blend([0.9] * 8) <= 1.0
    assert _screen_blend([0.3, 0.7]) == pytest.approx(_screen_blend([0.7, 0.3]))
    assert _screen_blend([0.3, 0.7]) == pytest.approx(0.79)

    assert _distance_attenuation(0.0, 10.0, 2.0) == pytest.approx(1.0)
    assert _distance_attenuation(5.0, 10.0, 2.0) == pytest.approx(0.25)
    assert _distance_attenuation(10.0, 10.0, 2.0) == 0.0
    assert _distance_attenuation(15.0, 10.0, 2.0) == 0.0


def test_no_autoload_registered_for_haptics() -> None:
    project_text = (ROOT / "game" / "project.godot").read_text(encoding="utf-8")
    assert "aaa_input" not in project_text, "haptics must not register an autoload (zero cost when unused)"
    for rel in (
        "game/addons/aaa_input/haptic_pattern.gd",
        "game/addons/aaa_input/haptics_player.gd",
        "game/addons/aaa_input/haptics_debug_view.gd",
        "game/addons/aaa_input/haptics_check.gd",
    ):
        assert (ROOT / rel).is_file(), f"missing {rel}"


def test_proof_plotter_draws_five_patterns(tmp_path: Path) -> None:
    dt = 1.0 / 60.0
    sample_patterns = [
        {
            "name": f"pattern_{i}",
            "duration_s": 0.3,
            "weak": [max(0.0, 1.0 - k / 18.0) * (0.4 + 0.1 * i) for k in range(19)],
            "strong": [min(1.0, (k / 9.0) * (1.0 - k / 18.0) * 3.0) for k in range(19)],
        }
        for i in range(5)
    ]
    out = plot_motor_patterns(sample_patterns, dt, tmp_path / "proof_synthetic.png")
    assert out.is_file() and out.stat().st_size > 2000
    with Image.open(out) as img:
        assert img.mode == "RGB" and img.size[0] == 1100 and img.size[1] > 800
        # Both orange (weak) and blue (strong) trace colours must appear in the rendered image.
        palette = img.getcolors(maxcolors=2_000_000)
        assert palette is not None
        colours = {colour for _count, colour in palette}
        assert (242, 143, 46) in colours and (56, 189, 245) in colours


# --- Godot headless checks ------------------------------------------------------------------------------------------


@pytest.fixture(scope="module")
def haptics_report(tmp_path_factory: pytest.TempPathFactory) -> dict[str, Any]:
    work_dir = tmp_path_factory.mktemp("aaa_haptics")
    settings = replace(Settings.load(), root=ROOT, project=ROOT / "game", artifacts=work_dir / "artifacts")
    return _run_haptics_check(settings)


@pytest.mark.godot
def test_idle_zero_cost_and_debug_view_idle(haptics_report: dict[str, Any]) -> None:
    idle = haptics_report["idle"]
    assert not idle["idle_processing"]
    assert not idle["idle_physics_processing"]
    assert idle["idle_events"] == 0
    assert not idle["debug_idle_no_player"]
    assert not idle["debug_idle_hidden"]
    assert idle["debug_idle_redraws"] == 1, "visible debug view draws once on idle player then stops redrawing"
    assert idle["debug_extra_after_settle"] == 0, "debug view stops redrawing after ring settles to zero"
    assert idle["processing_while_playing"]
    assert not idle["processing_after_finish"]
    assert not idle["running_after_finish"]
    assert idle["last_event_kind"] == "stop"


@pytest.mark.godot
def test_mixing_layers_and_priority_without_passing_full_strength(haptics_report: dict[str, Any]) -> None:
    m = haptics_report["mixing"]
    assert m["two_mix"] == pytest.approx([_screen_blend([0.6, 0.6]), _screen_blend([0.5, 0.5])], abs=1e-4)
    expected_eight = _screen_blend([0.9] * 8)
    assert m["eight_mix"] == pytest.approx([expected_eight, expected_eight], abs=1e-4)
    assert m["eight_mix"][0] <= 1.0 and m["eight_mix"][1] <= 1.0
    assert m["clamped_mix"] == pytest.approx([1.0, 1.0], abs=1e-4)

    # Multi-layer timings and layer-priority override.
    assert m["layer_t005"] == pytest.approx([0.0, 0.5], abs=1e-4)
    assert m["layer_t020_blend"] == pytest.approx([0.8, _screen_blend([0.5, 0.4])], abs=1e-4)
    assert m["layer_t035"] == pytest.approx([0.0, 0.5], abs=1e-4)
    assert m["layer_t020_override"] == pytest.approx([0.8, 0.4], abs=1e-4)

    # Voice cap stealing: prio-5 steals oldest prio-1; prio-0 is rejected (-1).
    v_low_a, v_low_b, v_high, v_rejected = m["steal_ids"]
    assert v_low_a > 0 and v_low_b > 0 and v_high > 0 and v_rejected == -1
    assert m["voices_at_cap"] == 2
    assert m["after_steal"] == pytest.approx([_screen_blend([0.3, 0.7]), 0.3], abs=1e-4)

    # Cross-voice priority ducking (0.5): low-priority weak 0.8 ducks to 0.4 alongside prio-5 strong 0.6.
    assert m["ducked_mix"] == pytest.approx([0.4, 0.6], abs=1e-4)

    # Lowering max_voices trims excess lowest-priority voices immediately (keeps prio 5 and 6).
    assert m["trimmed_count"] == 2
    assert m["trimmed_mix"] == pytest.approx([0.5, 0.6], abs=1e-4)

    # Expired and out-of-range high-priority voices must not duck audible lower-priority voices.
    assert m["duck_while_hi_active"] == pytest.approx([0.9, 0.0], abs=1e-4)
    assert m["duck_after_hi_expired"] == pytest.approx([0.8, 0.0], abs=1e-4)
    assert m["duck_with_oor_hi"] == pytest.approx([0.8, 0.0], abs=1e-4)


@pytest.mark.godot
def test_distance_falloff_and_strength_setting(haptics_report: dict[str, Any]) -> None:
    f = haptics_report["falloff"]
    for dist in (0, 5, 10, 15):
        expected = _distance_attenuation(float(dist), 10.0, 2.0)
        assert f["distances"][str(dist)] == pytest.approx([expected, expected], abs=1e-4)
    assert f["moving_near"] == pytest.approx([1.0, 1.0], abs=1e-4)
    assert f["moving_mid"] == pytest.approx([0.25, 0.25], abs=1e-4)
    assert f["detached_src"] == pytest.approx([0.25, 0.25], abs=1e-4)
    assert f["off_tree_src"] == pytest.approx([0.25, 0.25], abs=1e-4)
    assert f["off_tree_listener"] == pytest.approx([0.25, 0.25], abs=1e-4)

    s = haptics_report["strength_setting"]
    assert s["id_at_zero"] == -1
    assert s["calls_at_zero"] == 0, "strength 0 must send nothing to the device"
    assert not s["proc_at_zero"]
    assert s["half_motor"] == pytest.approx([0.4, 0.3], abs=1e-4)
    assert s["stopped_mid"]
    assert s["extra_events_while_muted"] == 0
    assert s["resurrected_voices"] == 0, "raising strength after mute must not replay stale one-shots"
    assert s["after_unmute_motor"] == [0.0, 0.0]


@pytest.mark.godot
def test_pause_unplug_and_quit_all_stop_motors(haptics_report: dict[str, Any]) -> None:
    lc = haptics_report["lifecycle"]
    assert lc["before_pause"] == pytest.approx([0.7, 0.5], abs=1e-4)
    assert lc["on_pause"] == [0.0, 0.0]
    assert lc["stops_on_pause"] >= 1
    assert lc["extra_events_while_paused"] == 0
    assert lc["after_unpause"] == pytest.approx([0.7, 0.5], abs=1e-4)
    assert not lc["paused_after_reenter"]
    assert lc["after_reenter"] == pytest.approx([0.6, 0.4], abs=1e-4)

    assert lc["dev0_after_unplug"] == [0.0, 0.0]
    assert lc["dev1_after_unplug"] == pytest.approx([0.4, 0.6], abs=1e-4)
    assert lc["dev0_stays_off"]

    assert lc["after_wm_close"] == [0.0, 0.0] and lc["wm_close_stopped"]
    assert lc["after_exit_tree"] == [0.0, 0.0] and lc["exit_tree_stopped"]
    assert lc["freed_backend_calls_before"] == 1


@pytest.mark.godot
def test_pattern_plays_the_same_at_30_and_144_fps(haptics_report: dict[str, Any]) -> None:
    r30 = haptics_report["fps_parity"]["fps30"]
    r144 = haptics_report["fps_parity"]["fps144"]

    # Independent hand-computed analytical integrals for the 3-layer piecewise-linear pattern:
    # strong: triangle(0..0.5, peak 0.8) = 0.20; weak: ramp(0..0.25, 1->0) + triangle(0.25..0.5, peak 0.6) = 0.20.
    exact_weak_impulse = 0.5 * 0.25 * 1.0 + 0.5 * 0.25 * 0.6
    exact_strong_impulse = 0.5 * 0.5 * 0.8

    for run in (r30, r144):
        assert run["stopped_cleanly"]
        assert run["weak_impulse"] == pytest.approx(exact_weak_impulse, rel=0.02)
        assert run["strong_impulse"] == pytest.approx(exact_strong_impulse, rel=0.02)
        assert run["active_duration_s"] == pytest.approx(0.5, abs=1.0 / 30.0 + 1e-4)

    assert abs(r30["weak_impulse"] - r144["weak_impulse"]) < 0.005
    assert abs(r30["strong_impulse"] - r144["strong_impulse"]) < 0.005
    assert abs(r30["strong_peak"] - r144["strong_peak"]) < 0.02
    assert abs(r30["weak_peak"] - r144["weak_peak"]) < 0.07


@pytest.mark.godot
def test_voice_steal_and_reentrant_trigger_stop(haptics_report: dict[str, Any]) -> None:
    reuse = haptics_report["slot_reuse"]
    assert reuse["started"] and reuse["replaced"]
    assert reuse["stopped"] and reuse["idle"] and reuse["survivor"]
    assert reuse["cancelled"] == -1 and reuse["cancelled_idle"]


@pytest.mark.godot
def test_adaptive_triggers_reported_unsupported(haptics_report: dict[str, Any]) -> None:
    at = haptics_report["adaptive_triggers"]
    assert at["static_supported"] is False
    caps = at["capabilities"]
    assert caps["rumble"] is True and caps["adaptive_triggers"] is False and caps["adaptive_triggers_reason"]
    res = at["direct_result"]
    assert res["ok"] is False and res["supported"] is False and res["code"] == "unsupported"
    assert at["voice_id"] > 0
    assert at["rumble_still_played"] == pytest.approx([0.5, 0.4], abs=1e-4)
    assert at["last_trigger_status"]["code"] == "unsupported"
    assert at["signals_count"] == 2
    assert [(s["device"], s["side"], s["mode"]) for s in at["signals_seen"]] == [(0, 1, 2), (0, 1, 1)]
    assert at["rejected_voice_id"] == -1
    assert at["signals_on_reject"] == 0
    assert at["status_after_reject"] == {"code": "sentinel"}


@pytest.mark.godot
def test_five_proof_patterns_deterministic_and_plotted(haptics_report: dict[str, Any], tmp_path: Path) -> None:
    proof = haptics_report["proof_patterns"]
    assert proof["deterministic"] is True
    patterns: list[dict[str, Any]] = proof["patterns"]
    assert [p["name"] for p in patterns] == ["gunshot", "footstep", "explosion_mixed", "heartbeat", "engine_idle"]
    for p in patterns:
        weak, strong = p["weak"], p["strong"]
        assert len(weak) > 10 and len(strong) == len(weak)
        assert all(0.0 <= v <= 1.0 for v in weak) and all(0.0 <= v <= 1.0 for v in strong)
        assert max(weak) > 0.15 and max(strong) > 0.25, p["name"]

    keep_dir = os.environ.get("AAA_KEEP_PICTURES")
    plot_path = (Path(keep_dir) if keep_dir else tmp_path) / "haptics_patterns.png"
    plot_motor_patterns(patterns, float(proof["dt_s"]), plot_path)
    assert plot_path.is_file() and plot_path.stat().st_size > 4000


@pytest.mark.godot
def test_cpu_and_memory_budget_for_eight_patterns(haptics_report: dict[str, Any]) -> None:
    perf = haptics_report["perf"]
    assert haptics_report["cpu_ms"] == perf["cpu_ms"]
    assert haptics_report["memory_bytes"] == perf["memory_bytes"]
    assert perf["patterns"] == 8 and perf["motor_updates"] > 0
    assert perf["memory_bytes"] == 0, f"per-frame static memory grew by {perf['memory_bytes']} B"
    assert perf["object_delta"] == 0, f"per-frame object count grew by {perf['object_delta']}"
    assert perf["cpu_ms"] <= TEST_LIMIT_MS, f"{perf['cpu_ms']:.4f} ms/frame exceeds {TEST_LIMIT_MS:.3f} ms (2x limit)"
    print(
        f"8 patterns: {perf['cpu_ms']:.4f} ms/frame (limit {LIMIT_MS:.2f} ms), "
        f"per-frame alloc={perf['memory_bytes']} B, resident={perf['resident_bytes'] / 1024.0:.1f} KiB"
    )
