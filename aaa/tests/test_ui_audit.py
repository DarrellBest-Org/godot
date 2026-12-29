"""UI gamepad navigation, popup focus, pseudo-localization and screen-reader audit (G22, G23)."""

from __future__ import annotations

import json
from dataclasses import replace
from pathlib import Path
from typing import Any

import numpy as np
import pytest
from PIL import Image

from aaa_platform import cli, mcp_server, ui_audit
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

ROOT = Path(__file__).resolve().parents[1]


# --- pure-Python checks (no Godot) ----------------------------------------------------------------------------------


def test_pseudo_localize_expands_accents_preserves_placeholders_and_is_deterministic() -> None:
    src = "Play"
    out = ui_audit.pseudo_localize(src)
    assert out == ui_audit.pseudo_localize(src), "pseudo-localization must be deterministic"
    assert out.startswith("[") and out.endswith("]")
    assert len(out) >= len(src) + 6
    assert any(ord(ch) > 127 for ch in out), "must contain accented characters"

    # Placeholders and BBCode tags stay intact while surrounding text expands and accents.
    fmt = ui_audit.pseudo_localize("Score: %0.1f pts ({0}) %%")
    assert "%0.1f" in fmt and "{0}" in fmt and "%%" in fmt

    bb = ui_audit.pseudo_localize("[b]Warning[/b]: low health", preserve_bbcode=True)
    assert "[b]" in bb and "[/b]" in bb and "Wárñîñg" in bb

    assert ui_audit.pseudo_localize("   ") == "   "
    assert ui_audit.pseudo_localize("Settings", expansion=0.0) == "[Séttîñgß]"


def test_render_focus_map_draws_controls_edges_and_fault_markers(tmp_path: Path) -> None:
    report: dict[str, Any] = {
        "ok": False,
        "viewport": [640, 360],
        "initial_focus": "VBox/PlayButton",
        "controls": [
            {
                "path": "VBox/PlayButton",
                "type": "Button",
                "rect": [40.0, 60.0, 180.0, 40.0],
                "interactive": True,
                "focusable": True,
                "reachable": True,
                "text": "Play",
            },
            {
                "path": "VBox/OptionsButton",
                "type": "Button",
                "rect": [40.0, 140.0, 180.0, 40.0],
                "interactive": True,
                "focusable": True,
                "reachable": True,
                "text": "Options",
            },
            {
                "path": "VBox/SecretButton",
                "type": "Button",
                "rect": [360.0, 60.0, 180.0, 40.0],
                "interactive": True,
                "focusable": False,
                "reachable": False,
                "text": "Secret",
            },
            {
                "path": "TightLabel",
                "type": "Label",
                "rect": [360.0, 160.0, 76.0, 26.0],
                "interactive": False,
                "focusable": False,
                "reachable": False,
                "text": "Settings",
            },
        ],
        "edges": [
            {"from": "VBox/PlayButton", "to": "VBox/OptionsButton", "direction": "down"},
            {"from": "VBox/OptionsButton", "to": "VBox/PlayButton", "direction": "up"},
        ],
        "faults": [
            {
                "kind": "unreachable_control",
                "node": "VBox/SecretButton",
                "type": "Button",
                "rect": [360.0, 60.0, 180.0, 40.0],
                "message": "focus_mode is FOCUS_NONE",
            },
            {
                "kind": "clipped_label",
                "node": "TightLabel",
                "type": "Label",
                "rect": [360.0, 160.0, 76.0, 26.0],
                "message": "overflows box",
            },
        ],
        "stats": {"controls_total": 4, "interactive_total": 3, "reachable_total": 2, "edges_total": 2, "cpu_ms": 12.5},
    }

    out_schematic = ui_audit.render_focus_map(report, tmp_path / "focus_map.png")
    with Image.open(out_schematic) as img:
        assert img.size == (640, 360)
        pixels = np.asarray(img)

    # Healthy PlayButton border at (40, 60) should be green-dominant (G > R).
    ok_border = pixels[60, 100]
    assert int(ok_border[1]) > int(ok_border[0]) + 40, f"expected green outline on PlayButton, got {ok_border}"

    # Unreachable SecretButton border at (360, 60) should be red-dominant (R > G).
    err_border = pixels[60, 420]
    assert int(err_border[0]) > int(err_border[1]) + 80, f"expected red outline on SecretButton, got {err_border}"

    # Clipped TightLabel border at (360, 160) should be amber (R > B and G > B).
    warn_border = pixels[160, 390]
    assert int(warn_border[0]) > int(warn_border[2]) + 80 and int(warn_border[1]) > int(warn_border[2]) + 40

    # Background compositing: render over a bright blue menu screenshot and confirm background shows through.
    bg = tmp_path / "menu.png"
    Image.new("RGB", (640, 360), (20, 40, 210)).save(bg)
    out_comp = ui_audit.render_focus_map(report, tmp_path / "focus_map_bg.png", background=bg)
    with Image.open(out_comp) as img:
        comp_px = np.asarray(img)
    assert tuple(int(c) for c in comp_px[320, 600]) == (20, 40, 210), "unmarked background region must remain visible"


@pytest.mark.parametrize("expansion", [-0.1, 2.5, float("nan"), float("inf")])
def test_bad_expansion_refused_before_godot_starts(settings: Settings, expansion: float) -> None:
    with pytest.raises(AaaError) as err:
        Platform(settings).ui_audit("res://slices/pool/pool.tscn", expansion=expansion)
    assert err.value.code == "bad_request"


def test_missing_or_out_of_scope_scene_refused_before_godot_starts(settings: Settings) -> None:
    with pytest.raises(AaaError) as bad_path:
        Platform(settings).ui_audit("res://../outside.tscn")
    assert bad_path.value.code == "bad_path"

    with pytest.raises(AaaError) as missing:
        Platform(settings).ui_audit("res://does_not_exist_ui.tscn")
    assert missing.value.code == "no_scene"


def test_cli_service_and_mcp_wiring_without_godot(
    monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str], tmp_path: Path
) -> None:
    """Verifies `aaa ui-audit`, `Platform.ui_audit`, and MCP `ui_audit` end to end with a stubbed Godot script run."""
    clean_payload = {
        "runner_ok": True,
        "ok": True,
        "scene": "res://slices/pool/pool.tscn",
        "viewport": [1280, 720],
        "initial_focus": "VBox/PlayButton",
        "controls": [
            {
                "path": "VBox/PlayButton",
                "type": "Button",
                "rect": [80.0, 100.0, 240.0, 36.0],
                "interactive": True,
                "focusable": True,
                "reachable": True,
                "screen_reader_name": "Play",
                "text": "Play",
                "pseudo_text": "[Pláÿ áéîö]",
            }
        ],
        "edges": [],
        "popups": [],
        "faults": [],
        "fault_counts": dict.fromkeys(ui_audit.FAULT_KINDS, 0),
        "stats": {
            "controls_total": 1,
            "interactive_total": 1,
            "reachable_total": 1,
            "edges_total": 0,
            "popups_tested": 0,
            "pseudo_loc_checked": 1,
            "cpu_ms": 4.2,
            "memory_bytes": 1024,
            "peak_memory_bytes": 2048,
        },
    }
    faulty_payload = {
        **clean_payload,
        "ok": False,
        "faults": [
            {
                "kind": "clipped_label",
                "node": "VBox/TitleLabel",
                "type": "Label",
                "rect": [80.0, 60.0, 60.0, 24.0],
                "message": "label text overflows box",
            }
        ],
        "fault_counts": {**dict.fromkeys(ui_audit.FAULT_KINDS, 0), "clipped_label": 1},
    }

    active: dict[str, Any] = {"payload": clean_payload}

    def fake_run_script(
        self: object, script: str, args: list[str] | None = None, timeout: float = 300, *, rendered: bool = False
    ) -> dict[str, Any]:
        assert script == "res://addons/aaa_harness/ui_audit_check.gd"
        assert args is not None and args[0] == "scene" and args[1] == "res://slices/pool/pool.tscn"
        return {"ok": True, "script": script, "lines": [f"BUILD UIAUDIT {json.dumps(active['payload'])}"], "log": "x"}

    from aaa_platform.godot import Godot

    monkeypatch.setattr(Godot, "run_script", fake_run_script)

    # Clean menu -> CLI exits 0, writes ui_audit.json and focus_map.png.
    out_clean = tmp_path / "clean_out"
    code_clean = cli.main(["ui-audit", "res://slices/pool/pool.tscn", "--out", str(out_clean)])
    parsed_clean = json.loads(capsys.readouterr().out)
    assert code_clean == 0 and parsed_clean["ok"] is True
    assert (out_clean / "focus_map.png").is_file() and (out_clean / "ui_audit.json").is_file()

    # Faulty menu -> CLI exits 1, reports the fault.
    active["payload"] = faulty_payload
    out_fault = tmp_path / "fault_out"
    code_fault = cli.main(["ui-audit", "res://slices/pool/pool.tscn", "--out", str(out_fault)])
    parsed_fault = json.loads(capsys.readouterr().out)
    assert code_fault == 1 and parsed_fault["ok"] is False
    assert parsed_fault["faults"][0]["kind"] == "clipped_label"
    assert (out_fault / "focus_map.png").is_file()

    # MCP wrapper returns the exact same service output under _project_lock.
    import anyio
    from mcp import Client

    async def _call_mcp() -> dict[str, Any]:
        async with Client(mcp_server.server) as client:
            res = await client.call_tool(
                "ui_audit", {"scene": "res://slices/pool/pool.tscn", "out": str(tmp_path / "mcp_out")}
            )
            assert not res.is_error
            return dict(json.loads(res.content[0].text))

    mcp_result = anyio.run(_call_mcp)
    assert mcp_result["ok"] is False and mcp_result["fault_counts"]["clipped_label"] == 1


# --- headless Godot integration checks (`addons/aaa_harness/ui_audit_check.gd`) -------------------------------------


@pytest.fixture(scope="module")
def ui_audit_self_report(tmp_path_factory: pytest.TempPathFactory) -> tuple[Path, dict[str, Any]]:
    work_dir = tmp_path_factory.mktemp("aaa_ui_audit")
    settings = replace(Settings.load(), root=ROOT, project=ROOT / "game", artifacts=work_dir / "artifacts")
    lines = Platform(settings).build("res://addons/aaa_harness/ui_audit_check.gd", ["self", str(work_dir)])["lines"]
    report = ui_audit.parse_build_line(lines)
    return work_dir, report


@pytest.mark.godot
def test_clean_menu_reports_no_faults(ui_audit_self_report: tuple[Path, dict[str, Any]]) -> None:
    _, report = ui_audit_self_report
    clean = report["cases"]["clean"]
    assert clean["ok"] is True and clean["faults"] == [], clean["faults"]
    assert clean["initial_focus_missing"] is False
    assert clean["stats"]["interactive_total"] == 5
    assert clean["stats"]["reachable_total"] == 5
    assert clean["stats"]["popups_tested"] == 1
    assert clean["popups"][0]["focus_restored"] is True
    assert clean["title_after_audit"] == "Main Menu", "pseudo-localized text must be restored after audit"
    assert clean["slider_value_after"] == 0.0, "HSlider value mutated during BFS must be restored"


@pytest.mark.godot
def test_option_button_internal_popup_and_quit_skip(ui_audit_self_report: tuple[Path, dict[str, Any]]) -> None:
    _, report = ui_audit_self_report
    case = report["cases"]["option_and_quit"]
    assert case["ok"] is True and case["faults"] == [], case["faults"]
    assert case["quit_triggered"] is False, "QuitButton / ExitButton must not be clicked by popup audit"
    assert case["option_popup_visible"] is False, "OptionButton internal PopupMenu must be closed cleanly"
    assert case["stats"]["popups_tested"] == 2, case["popups"]
    assert all(p["focus_restored"] for p in case["popups"]), case["popups"]


@pytest.mark.godot
def test_popup_never_confirms_an_unsafe_action(ui_audit_self_report: tuple[Path, dict[str, Any]]) -> None:
    _, report = ui_audit_self_report
    popup = report["cases"]["unsafe_popup"]
    assert popup["unsafe_triggered"] is False
    assert any(f["kind"] == "popup_not_closed" for f in popup["faults"])


@pytest.mark.godot
def test_mouse_only_popup_reports_each_unreachable_button(ui_audit_self_report: tuple[Path, dict[str, Any]]) -> None:
    _, report = ui_audit_self_report
    popup = report["cases"]["mouse_popup"]
    unreachable = {f["node"] for f in popup["faults"] if f["kind"] == "unreachable_control"}
    assert unreachable == {"Confirm/QuitButton", "Confirm/CloseButton", "Confirm/Apply"}
    assert popup["unsafe_triggered"] is False


@pytest.mark.godot
def test_seeded_faults_are_each_found(ui_audit_self_report: tuple[Path, dict[str, Any]]) -> None:
    work_dir, report = ui_audit_self_report
    cases = report["cases"]

    # 1. Unreachable button (both FOCUS_NONE mouse-only button and isolated FOCUS_ALL button).
    unreach = cases["unreachable_button"]
    assert not unreach["ok"]
    unreach_nodes = {f["node"] for f in unreach["faults"] if f["kind"] == "unreachable_control"}
    assert unreach_nodes == {"VBox/MouseOnlyButton", "IsolatedButton"}, unreach["faults"]
    assert len(unreach["faults"]) == 2

    # 2. Focus trap (both 1-node self-loop trap and 2-node trap cycle).
    trap = cases["focus_trap"]
    assert not trap["ok"]
    trap_nodes = {f["node"] for f in trap["faults"] if f["kind"] == "focus_trap"}
    assert trap_nodes == {"VBox/TrapButton", "TrapCycleA", "TrapCycleB"}, trap["faults"]

    # 3. Focus lost when a popup closes (both Control modal overlay and PopupPanel window).
    for case_name in ("popup_focus_lost", "popup_window_focus_lost"):
        pop = cases[case_name]
        assert not pop["ok"], (case_name, pop)
        pop_faults = [f for f in pop["faults"] if f["kind"] == "popup_focus_lost"]
        assert len(pop_faults) == 1 and pop_faults[0]["node"] == "VBox/OptionsButton", (case_name, pop["faults"])

    # 3b. Faults hidden inside a popup are audited while the popup is open.
    pop_in = cases["popup_contents"]
    assert not pop_in["ok"]
    pop_clipped = {f["node"] for f in pop_in["faults"] if f["kind"] == "clipped_label"}
    pop_no_sr = {f["node"] for f in pop_in["faults"] if f["kind"] == "missing_screen_reader_name"}
    assert pop_clipped == {"OptionsPopup/PopupVBox/PopupTightLabel"}, pop_in["faults"]
    assert pop_no_sr == {"OptionsPopup/PopupVBox/PopupIconButton"}, pop_in["faults"]

    # 4. Clipped text under pseudo-localization (Label clip_text, parent clip_contents, default scroll RichTextLabel
    # horizontal overflow, LinkButton overflow, and multi-line Label line_spacing overflow).
    clipped = cases["clipped_label"]
    assert not clipped["ok"]
    clipped_nodes = {f["node"] for f in clipped["faults"] if f["kind"] == "clipped_label"}
    assert clipped_nodes == {
        "TightLabel",
        "NarrowPanel/OverflowLabel",
        "ScrollRichText",
        "VBox/TightLink",
        "TightMultiLineLabel",
    }, clipped["faults"]

    # 5. Text / controls with no screen-reader name (bare LineEdit, focusable Label, icon-only Button).
    no_sr = cases["missing_screen_reader_name"]
    assert not no_sr["ok"]
    sr_nodes = {f["node"] for f in no_sr["faults"] if f["kind"] == "missing_screen_reader_name"}
    assert sr_nodes == {"VBox/UnnamedLineEdit", "VBox/UnnamedFocusLabel", "VBox/IconOnlyButton"}, no_sr["faults"]

    # 6. Menu with no initial focus (dead to D-pad on open) is flagged instead of silently masked.
    no_init = cases["missing_initial_focus"]
    assert not no_init["ok"] and no_init["initial_focus_missing"] is True
    init_faults = [f for f in no_init["faults"] if f["kind"] == "missing_initial_focus"]
    assert len(init_faults) == 1 and init_faults[0]["node"] == "VBox/PlayButton", no_init["faults"]
    assert no_init["stats"]["reachable_total"] == 5, "audit should still walk the rest of the menu after fallback"

    # Proof map renders cleanly from real Godot audit output with faults marked.
    proof = ui_audit.render_focus_map(trap, work_dir / "trap_focus_map.png")
    assert proof.is_file() and proof.stat().st_size > 2000


@pytest.mark.godot
def test_scale_50_controls_budget_determinism_and_zero_idle_cost(
    ui_audit_self_report: tuple[Path, dict[str, Any]],
) -> None:
    work_dir, report = ui_audit_self_report
    scale = report["cases"]["scale_50"]
    assert scale["ok"] is True and scale["faults"] == [], scale["faults"]
    assert scale["stats"]["controls_total"] >= 50
    assert scale["stats"]["interactive_total"] == 40
    assert scale["stats"]["reachable_total"] == 40
    assert report["deterministic"] is True
    assert report["overlay_idle"] is True, "FocusOverlay must not run _process or _physics_process"
    assert report["orphan_nodes"] == 0, f"leaked {report['orphan_nodes']} orphan nodes"

    # Limit is 60 s for a 50-control screen; test allows 2x for slow test machines per shared rules.
    assert report["limit_ms"] == ui_audit.BUDGET_50_CONTROLS_MS
    assert report["cpu_ms"] < 2.0 * ui_audit.BUDGET_50_CONTROLS_MS
    proof = ui_audit.render_focus_map(scale, work_dir / "scale_50_focus_map.png")
    assert proof.is_file() and proof.stat().st_size > 2000
    print(
        f"50-control UI audit: cpu_ms={report['cpu_ms']:.2f} ms (limit {report['limit_ms']:.0f} ms), "
        f"memory_bytes={report['memory_bytes']} B, peak_delta={report['peak_memory_bytes']} B"
    )
