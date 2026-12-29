"""Subtitles and captions framework (G22, addons/aaa_text/: subtitle_track.gd, subtitle_view.gd)."""

from __future__ import annotations

import json
import os
from dataclasses import replace
from pathlib import Path
from typing import Any

import numpy as np
import pytest
from PIL import Image

from aaa_platform.config import Settings
from aaa_platform.service import Platform

ROOT = Path(__file__).resolve().parents[1]
ADDON_DIR = ROOT / "game" / "addons" / "aaa_text"


def _run_subtitle_check(settings: Settings, work_dir: Path, mode: str, *, rendered: bool = False) -> dict[str, Any]:
    lines = Platform(settings).build(
        "res://addons/aaa_text/subtitle_check.gd",
        [str(work_dir), mode],
        rendered=rendered,
    )["lines"]
    joined = "\n".join(lines)
    assert "SCRIPT ERROR" not in joined, joined
    assert "null instance" not in joined.lower(), joined
    marker = "BUILD SUBTITLES_RENDER " if mode == "render" else "BUILD SUBTITLES "
    line = next(entry for entry in lines if entry.startswith(marker))
    return dict(json.loads(line[len(marker) :]))


def test_addon_files_game_agnostic_and_no_autoload() -> None:
    """Pure-Python contract check: expected files exist, stay game-agnostic, and register no autoload."""
    expected_files = ("subtitle_track.gd", "subtitle_view.gd", "subtitle_check.gd")
    for name in expected_files:
        path = ADDON_DIR / name
        assert path.is_file(), path
        src = path.read_text(encoding="utf-8")
        lower = src.lower()
        assert "city of no angels" not in lower and "cona" not in lower, name
        assert "todo" not in lower and "placeholder" not in lower, name
    project_godot = (ROOT / "game" / "project.godot").read_text(encoding="utf-8")
    assert "aaa_text" not in project_godot, "subtitles add-on must not add an autoload"
    track_src = (ADDON_DIR / "subtitle_track.gd").read_text(encoding="utf-8")
    view_src = (ADDON_DIR / "subtitle_view.gd").read_text(encoding="utf-8")
    assert "class_name AaaSubtitleTrack" in track_src
    assert "class_name AaaSubtitleView" in view_src
    assert "DEFAULT_MAX_CHARS_PER_LINE := 42" in track_src


@pytest.fixture(scope="module")
def subtitle_report(tmp_path_factory: pytest.TempPathFactory) -> dict[str, Any]:
    work_dir = tmp_path_factory.mktemp("aaa_text")
    settings = replace(Settings.load(), root=ROOT, project=ROOT / "game", artifacts=work_dir / "artifacts")
    return _run_subtitle_check(settings, work_dir, "main")


@pytest.mark.godot
def test_srt_webvtt_import_and_malformed_line_numbers(subtitle_report: dict[str, Any]) -> None:
    fmt = subtitle_report["formats"]
    assert fmt["srt_ok"] and fmt["srt_format"] == "srt" and fmt["srt_deterministic"]
    assert fmt["vtt_ok"] and fmt["vtt_format"] == "vtt" and fmt["vtt_deterministic"]
    assert fmt["speaker_color_deterministic"] and fmt["speaker_colors_distinct"]

    srt = fmt["srt_cues"]
    assert len(srt) == 5
    assert srt[0] == {
        "id": "1",
        "start": 0.2,
        "end": 1.8,
        "speaker": "Alice",
        "text": "Hold position near the east gate.",
        "is_sound": False,
        "rtl": False,
    }
    assert srt[2]["speaker"] == "Bob" and "&" in srt[2]["text"] and "&amp;" not in srt[2]["text"]
    assert srt[3]["is_sound"] is True and srt[3]["text"] == "[metal door slams]"
    assert srt[4]["rtl"] is True and srt[4]["speaker"] == "سارة"

    vtt = fmt["vtt_cues"]
    assert len(vtt) == 4
    assert vtt[0]["id"] == "intro" and vtt[0]["speaker"] == "Alice" and "<north>" in vtt[0]["text"]
    assert vtt[1]["speaker"] == "Bob" and vtt[1]["start"] == 1.0 and vtt[1]["end"] == 2.5
    assert vtt[2]["is_sound"] is True and vtt[2]["text"] == "[distant thunder]"
    assert vtt[3]["rtl"] is True and vtt[3]["speaker"] == "דוד"

    # Markup stripping preserves prose `< ... >`, rejects `<var ...>` as `<v>`, handles `<v.class>`, and is O(L).
    assert fmt["prose_angles"] == "if a < b and c > d"
    assert fmt["var_tag_speaker"] == "" and fmt["var_tag_text"] == "<var foo>bar"
    assert fmt["vclass_speaker"] == "Alice" and fmt["vclass_text"] == "Watch out"
    assert fmt["large_cue_len"] == 100012 and fmt["large_cue_ms"] < 200.0, (fmt["large_cue_len"], fmt["large_cue_ms"])

    # Every malformed file must fail cleanly with its exact 1-based line number and specific error code.
    expected_errors = {
        "srt_empty": ("empty_input", 1),
        "srt_bad_index": ("bad_index", 5),
        "srt_missing_timing": ("missing_timing", 5),
        "srt_bad_timestamp_dot": ("bad_timestamp", 2),
        "srt_seconds_65": ("bad_timestamp", 6),
        "srt_reversed_range": ("invalid_range", 2),
        "srt_huge_hours": ("bad_timestamp", 2),
        "srt_empty_cue": ("empty_cue", 6),
        "vtt_missing_header": ("missing_header", 1),
        "vtt_no_blank_after_header": ("missing_blank_line", 2),
        "vtt_comma_timestamp": ("bad_timestamp", 3),
        "vtt_bad_setting": ("bad_setting", 3),
        "vtt_reversed_range": ("invalid_range", 7),
        "missing_file": ("io_error", 0),
    }
    mal = subtitle_report["malformed"]
    for name, (code, line) in expected_errors.items():
        got = mal[name]
        assert not got["ok"] and got["code"] == code and got["line"] == line, (name, got)


@pytest.mark.godot
def test_audio_sync_through_pause_and_seek(subtitle_report: dict[str, Any]) -> None:
    a = subtitle_report["audio_sync"]
    assert a["idle_before_bind"] is True
    assert a["idle_after_bind_stopped"] is True
    assert a["proc_while_playing"] is True
    assert [r["speaker"] for r in a["at_0_5"]] == ["Alice"]
    assert [r["speaker"] for r in a["at_2_5_playing"]] == ["Alice", "Bob"]
    assert a["paused_flag"] is True
    assert [r["speaker"] for r in a["at_2_5_paused"]] == ["Alice", "Bob"]
    assert a["still_paused"] is True
    assert len(a["at_5_5_paused"]) == 1 and a["at_5_5_paused"][0]["is_sound"] is True
    assert a["at_5_5_paused"][0]["text"] == "[metal door slams]"
    assert a["playing_after_resume"] is True and a["at_5_5_resumed"] == a["at_5_5_paused"]
    assert [r["speaker"] for r in a["at_0_5_seek_back"]] == ["Alice"]
    assert a["after_stop_rows"] == [] and a["idle_after_stop"] is True
    assert a["after_external_stop"] == []
    # Swapping track while paused or manual immediately updates displayed rows.
    assert a["after_paused_track_swap"] == [{"speaker": "Alice", "text": "Maintenez la position.", "is_sound": False}]
    assert a["after_manual_track_swap"] == [{"speaker": "Narrator", "text": "Narration traduite.", "is_sound": False}]
    # Freeing a bound AudioStreamPlayer clears displayed rows and disables _process.
    assert a["before_free_count"] == 1 and a["after_free_rows"] == [] and a["idle_after_free"] is True
    # Backward seek past > 32 short cues still finds earlier long cue [0.0, 9.0].
    assert a["at_9_5_count"] == 0
    assert a["after_seek_back_36"] == [{"speaker": "Narrator", "text": "Long background narration.", "is_sound": False}]


@pytest.mark.godot
def test_overlapping_stack_line_limit_reading_speed_rtl_and_arrows(subtitle_report: dict[str, Any]) -> None:
    s = subtitle_report["stacking_and_wrap"]
    assert s["row_count"] == 4
    assert s["speakers"] == ["Alice", "Bob", "Commander Vance", ""]
    assert s["speaker_colors"]["Alice"] == pytest.approx([0.4, 0.85, 1.0], abs=0.02)
    assert s["speaker_colors"]["Bob"] == pytest.approx([1.0, 0.78, 0.35], abs=0.02)
    assert s["max_visual_chars"] <= 42, s
    assert s["direct_wrap_max_chars"] <= 42 and s["direct_wrap_line_count"] >= 4, s
    assert s["non_overlapping"] is True and s["inside_viewport"] is True

    # Hand-computed reading speed: 43 chars / 17 cps = 2.5294 s -> end = 1.0 + 2.5294 = 3.5294 s.
    rs = subtitle_report["reading_speed"]
    assert rs["end_17cps"] == pytest.approx(1.0 + 43.0 / 17.0, abs=1e-3)
    assert rs["end_12cps_clamped_by_same_speaker"] == pytest.approx(4.0, abs=1e-3)
    assert rs["end_short_min_dur"] == pytest.approx(7.0, abs=1e-3)
    assert rs["end_same_speaker_overlap"] == pytest.approx(11.5, abs=1e-3)
    assert rs["end_off"] == pytest.approx(2.0, abs=1e-3)
    assert rs["visible_at_2_8_17cps"] is True and rs["visible_at_2_8_off"] is False

    # Right-to-left: Arabic & Hebrew flip layout direction so speaker sits to the RIGHT of the body text.
    rtl = subtitle_report["rtl"]
    by_sp = {r["speaker"]: r for r in rtl["rows"]}
    for sp in ("سارة", "דוד"):
        row = by_sp[sp]
        assert row["is_rtl"] is True and row["layout_rtl"] is True
        assert row["text_direction"] == rtl["rtl_const"]
        assert row["horizontal_alignment"] == rtl["align_right_const"]
        assert row["speaker_x"] > row["body_x"], (sp, row)
    en = by_sp["Alice"]
    assert en["is_rtl"] is False and en["layout_rtl"] is False
    assert en["text_direction"] == rtl["ltr_const"]
    assert en["speaker_x"] < en["body_x"], en

    # Directional sound captions against hand-computed bearings.
    snd = subtitle_report["sound_and_arrows"]
    b = snd["bearings"]
    assert b["ahead"] == {"deg": 0.0, "sym": "↑"}
    assert b["right"] == {"deg": 90.0, "sym": "→"}
    assert b["left"] == {"deg": -90.0, "sym": "←"}
    assert b["behind"] == {"deg": 180.0, "sym": "↓"}
    assert b["front_right"] == {"deg": 45.0, "sym": "↗"}
    assert b["back_left"] == {"deg": -135.0, "sym": "↙"}
    assert b["rotated_facing_plus_x_source_at_plus_x"] == {"deg": 0.0, "sym": "↑"}
    assert b["pitched_down_60_behind_ground"] == {"deg": 180.0, "sym": "↓"}
    assert b["pitched_down_90_behind_ground"] == {"deg": 180.0, "sym": "↓"}
    assert b["non_uniform_scale_front_right"] == {"deg": 45.0, "sym": "↗"}
    assert snd["live_proc_on"] is True and snd["live_deg"] == pytest.approx(-90.0, abs=0.2)
    assert snd["live_sym"] == "←" and snd["live_arrow_vis"] is True
    assert snd["moved_sym"] == "→"
    assert snd["after_expire_count"] == 0 and snd["after_expire_proc"] is False
    assert snd["with_sfx"] == 4 and snd["without_sfx"] == 1
    assert snd["without_sfx_rows"] == [{"speaker": "Alice", "text": "Hello there.", "is_sound": False}]

    # Backgrounds and size scaling across 1280x720 and 1280x800.
    sb = subtitle_report["sizes_and_backgrounds"]
    assert sb["bg_alphas"]["none"] == 0.0 and sb["bg_alphas"]["shadow_only"] == 0.0
    assert sb["bg_alphas"]["translucent"] == pytest.approx(0.72, abs=0.02)
    assert sb["bg_alphas"]["solid"] == 1.0
    mat = sb["matrix"]
    for res in ("1280x720", "1280x800"):
        assert mat[f"{res}_default"]["observed_max_chars"] <= 42
        for sz in ("small", "default", "large"):
            assert mat[f"{res}_{sz}"]["all_inside"] is True, (res, sz, mat[f"{res}_{sz}"])
        assert mat[f"{res}_large"]["font_px"] > mat[f"{res}_default"]["font_px"] > mat[f"{res}_small"]["font_px"]
        assert mat[f"{res}_large"]["total_height_px"] > mat[f"{res}_small"]["total_height_px"]


@pytest.mark.godot
def test_performance_and_zero_cost_idle_budget(subtitle_report: dict[str, Any]) -> None:
    p = subtitle_report["perf"]
    assert p["cue_count"] == 2000 and p["active_rows"] == 4 and p["live_arrow_rows"] == 4
    # Idle: zero cost (no _process running, zero calls).
    assert p["idle_process_enabled"] is False
    assert p["idle_process_calls"] == 0
    assert p["idle_cpu_ms"] == 0.0
    # Budget: 0.1 ms/frame on a 2020 desktop core -> test allows 2x (0.2 ms) for slower runners.
    assert p["cpu_ms"] < 0.2 and p["cpu_p95_ms"] < 0.2, p
    assert p["live_arrow_cpu_ms"] < 0.2 and p["live_arrow_p95_ms"] < 0.2, p
    assert p["transition_cpu_ms"] < 1.0, p
    assert p["alloc_delta_bytes"] <= 1024 and p["live_arrow_alloc_delta_bytes"] <= 1024, p
    assert p["memory_bytes"] < 8 * 1024 * 1024, p
    print(
        f"subtitles 2000 cues (4 active lines): cpu_ms={p['cpu_ms']:.4f} p95={p['cpu_p95_ms']:.4f} "
        f"live_arrow={p['live_arrow_cpu_ms']:.4f} (p95={p['live_arrow_p95_ms']:.4f}) "
        f"transition={p['transition_cpu_ms']:.4f} (p95={p['transition_p95_ms']:.4f}) idle={p['idle_cpu_ms']:.1f} "
        f"alloc_delta={p['alloc_delta_bytes']}B/{p['live_arrow_alloc_delta_bytes']}B "
        f"load={p['load_ms']:.2f}ms mem={p['memory_bytes'] / (1024 * 1024):.2f}MB"
    )


@pytest.mark.godot
@pytest.mark.render
def test_subtitle_proof_pictures_720p_and_800p_small_and_large(settings: Settings, tmp_path: Path) -> None:
    keep = os.environ.get("AAA_KEEP_PICTURES", "").strip()
    out_dir = Path(keep) if keep else tmp_path
    out_dir.mkdir(parents=True, exist_ok=True)
    report = _run_subtitle_check(settings, out_dir, "render", rendered=True)
    files = report["files"]
    metrics = report["metrics"]

    for w, h in ((1280, 720), (1280, 800)):
        for size_name in ("small", "large", "rtl"):
            key = f"{w}x{h}_{size_name}"
            path = Path(files[key])
            assert path.is_file(), path
            img = Image.open(path).convert("RGB")
            assert img.size == (w, h), (key, img.size)
            arr = np.asarray(img, dtype=np.float32) / 255.0
            # Lower half carries the subtitle stack: must show bright legible text over dark panels.
            lower = arr[h // 2 :, :, :]
            assert lower.max() > 0.75 and lower.std() > 0.04, (key, lower.max(), lower.std())
            assert metrics[key]["rtl_rows"] == (2 if size_name == "rtl" else 0)
            assert metrics[key]["rows"] == 4 and metrics[key]["all_inside"] is True, (key, metrics[key])
        assert metrics[f"{w}x{h}_large"]["total_height_px"] > metrics[f"{w}x{h}_small"]["total_height_px"] * 1.4
