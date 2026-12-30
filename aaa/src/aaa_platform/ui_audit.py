"""UI gamepad navigation, popup focus, pseudo-localization clipping and screen-reader audit (G22, G23).

Runs ``addons/aaa_harness/ui_audit_check.gd`` on a scene, parses its ``BUILD UIAUDIT`` JSON, and draws a
focus-map proof image showing every control, directed pad navigation edge, initial focus, and marked fault.
"""

from __future__ import annotations

import json
import math
from pathlib import Path
from typing import Any

from PIL import Image, ImageDraw, ImageFont

from aaa_platform.errors import AaaError
from aaa_platform.godot import Godot

BUILD_MARKER = "BUILD UIAUDIT "
DEFAULT_EXPANSION = 0.4
BUDGET_50_CONTROLS_MS = 60_000.0
FAULT_KINDS = (
    "unreachable_control",
    "focus_trap",
    "popup_focus_lost",
    "popup_not_closed",
    "clipped_label",
    "missing_screen_reader_name",
    "missing_initial_focus",
)

_ACCENT_MAP = {
    "a": "á",
    "c": "ç",
    "d": "ð",
    "e": "é",
    "i": "î",
    "n": "ñ",
    "o": "ö",
    "p": "þ",
    "s": "ß",
    "u": "û",
    "y": "ÿ",
    "A": "Á",
    "C": "Ç",
    "D": "Ð",
    "E": "É",
    "I": "Î",
    "N": "Ñ",
    "O": "Ö",
    "P": "Þ",
    "U": "Û",
    "Y": "Ý",
}
_PAD_CYCLE = "áéîöûñçÿ"

_BG_COLOR = (20, 23, 30, 255)
_GRID_COLOR = (32, 37, 48, 255)
_OK_COLOR = (42, 214, 108, 240)
_START_COLOR = (46, 224, 242, 255)
_ERR_COLOR = (242, 56, 56, 250)
_WARN_COLOR = (250, 174, 36, 250)
_MUTED_COLOR = (130, 140, 160, 180)
_DIR_COLORS: dict[str, tuple[int, int, int, int]] = {
    "up": (72, 184, 255, 230),
    "down": (62, 235, 143, 230),
    "left": (245, 194, 56, 230),
    "right": (214, 118, 255, 230),
}
_FOCUS_ERR_KINDS = frozenset(
    {"unreachable_control", "focus_trap", "popup_focus_lost", "popup_not_closed", "missing_initial_focus"}
)


def pseudo_localize(text: str, expansion: float = DEFAULT_EXPANSION, *, preserve_bbcode: bool = False) -> str:
    """Deterministic accented, expanded pseudo-localization matching ``AaaUiAudit.pseudo_localize``."""
    if not text.strip():
        return text
    out: list[str] = []
    visible = 0
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        if preserve_bbcode and ch == "[":
            close = text.find("]", i + 1)
            if close > i:
                out.append(text[i : close + 1])
                i = close + 1
                continue
        if ch == "{":
            close_brace = text.find("}", i + 1)
            if close_brace > i:
                out.append(text[i : close_brace + 1])
                i = close_brace + 1
                continue
        if ch == "%" and i + 1 < n:
            if text[i + 1] == "%":
                out.append("%%")
                i += 2
                continue
            j = i + 1
            while j < n and text[j] in "+-0123456789.*":
                j += 1
            if j < n and text[j] in "sdifouxXegc":
                out.append(text[i : j + 1])
                i = j + 1
                continue
        out.append(_ACCENT_MAP.get(ch, ch))
        visible += 1
        i += 1
    pad = ""
    if expansion > 0.0:
        pad_len = max(4, math.ceil(max(visible, 1) * expansion))
        pad = " " + "".join(_PAD_CYCLE[k % len(_PAD_CYCLE)] for k in range(pad_len))
    return f"[{''.join(out)}{pad}]"


def check_expansion(expansion: float) -> None:
    if not math.isfinite(expansion) or not 0.0 <= expansion <= 2.0:
        raise AaaError("bad_request", f"expansion must be between 0.0 and 2.0, got {expansion}.")


def parse_build_line(lines: list[str]) -> dict[str, Any]:
    found = next((line for line in lines if line.startswith(BUILD_MARKER)), None)
    if found is None:
        raise AaaError("ui_audit_failed", "ui_audit_check.gd printed no BUILD UIAUDIT result.", tail=lines[-20:])
    data: Any = json.loads(found[len(BUILD_MARKER) :])
    if not isinstance(data, dict):
        raise AaaError("ui_audit_failed", "ui_audit_check.gd output was not a JSON object.")
    return data


def render_focus_map(report: dict[str, Any], out_path: Path, background: Path | None = None) -> Path:
    """Draws the focus map over ``background`` (when rendered) or a schematic canvas, with faults marked."""
    vp = report.get("viewport") or [1280, 720]
    width, height = max(64, int(vp[0])), max(64, int(vp[1]))
    if background is not None and background.is_file():
        with Image.open(background) as opened:
            base = opened.convert("RGBA").resize((width, height))
    else:
        base = Image.new("RGBA", (width, height), _BG_COLOR)
        grid_draw = ImageDraw.Draw(base)
        for x in range(0, width, 40):
            grid_draw.line([(x, 0), (x, height)], fill=_GRID_COLOR, width=1)
        for y in range(0, height, 40):
            grid_draw.line([(0, y), (width, y)], fill=_GRID_COLOR, width=1)

    overlay = Image.new("RGBA", (width, height), (0, 0, 0, 0))
    draw = ImageDraw.Draw(overlay)
    font = ImageFont.load_default()

    controls: list[dict[str, Any]] = list(report.get("controls", []))
    edges: list[dict[str, Any]] = list(report.get("edges", []))
    faults: list[dict[str, Any]] = list(report.get("faults", []))
    initial_focus = str(report.get("initial_focus", ""))

    fault_by_node: dict[str, list[str]] = {}
    for fault in faults:
        fault_by_node.setdefault(str(fault.get("node", "")), []).append(str(fault.get("kind", "")))

    centers: dict[str, tuple[float, float]] = {}
    for ctrl in controls:
        rect = ctrl.get("rect", [0.0, 0.0, 0.0, 0.0])
        x0, y0, w, h = float(rect[0]), float(rect[1]), float(rect[2]), float(rect[3])
        x1, y1 = x0 + w, y0 + h
        path = str(ctrl.get("path", ""))
        centers[path] = ((x0 + x1) * 0.5, (y0 + y1) * 0.5)
        node_faults = fault_by_node.get(path, [])
        has_fault = bool(node_faults)
        interactive = bool(ctrl.get("interactive", False))
        if not interactive and not has_fault and not ctrl.get("text"):
            continue

        if has_fault:
            color = _ERR_COLOR if any(k in _FOCUS_ERR_KINDS for k in node_faults) else _WARN_COLOR
            fill = (color[0], color[1], color[2], 48)
            line_w = 3
        elif interactive:
            color = _OK_COLOR
            fill = (color[0], color[1], color[2], 32)
            line_w = 2
        else:
            color = _MUTED_COLOR
            fill = (color[0], color[1], color[2], 18)
            line_w = 1

        if w > 0.0 and h > 0.0:
            draw.rectangle([x0, y0, x1, y1], fill=fill, outline=color, width=line_w)
            label = str(ctrl.get("text") or path.split("/")[-1])[:26]
            draw.text((x0 + 5, y0 + 4), label, fill=(235, 240, 248, 235), font=font)

        if path == initial_focus and w > 0.0 and h > 0.0:
            draw.rectangle([x0 - 4, y0 - 4, x1 + 4, y1 + 4], outline=_START_COLOR, width=2)
            draw.rectangle([x0 - 4, max(0.0, y0 - 17), x0 + 42, y0 - 3], fill=(12, 24, 30, 220))
            draw.text((x0, max(1.0, y0 - 15)), "START", fill=_START_COLOR, font=font)

        if has_fault:
            tag = ", ".join(k.upper() for k in node_faults)
            tag_w = max(w, 6.5 * len(tag) + 10)
            draw.rectangle([x0, y1 + 2, x0 + tag_w, y1 + 17], fill=(18, 18, 22, 230), outline=color, width=1)
            draw.text((x0 + 4, y1 + 4), tag, fill=color, font=font)

    for edge in edges:
        src = centers.get(str(edge.get("from", "")))
        dst = centers.get(str(edge.get("to", "")))
        if src is None or dst is None:
            continue
        dx, dy = dst[0] - src[0], dst[1] - src[1]
        dist = math.hypot(dx, dy)
        if dist < 4.0:
            continue
        ux, uy = dx / dist, dy / dist
        px, py = -uy * 5.0, ux * 5.0
        p0 = (src[0] + ux * 10.0 + px, src[1] + uy * 10.0 + py)
        p1 = (dst[0] - ux * 10.0 + px, dst[1] - uy * 10.0 + py)
        col = _DIR_COLORS.get(str(edge.get("direction", "down")), _OK_COLOR)
        draw.line([p0, p1], fill=col, width=2)
        head = [
            p1,
            (p1[0] - ux * 9.0 + (-uy) * 4.5, p1[1] - uy * 9.0 + ux * 4.5),
            (p1[0] - ux * 9.0 - (-uy) * 4.5, p1[1] - uy * 9.0 - ux * 4.5),
        ]
        draw.polygon(head, fill=col)

    stats = report.get("stats", {})
    header = (
        f"UI AUDIT  controls={stats.get('controls_total', len(controls))}  "
        f"reachable={stats.get('reachable_total', 0)}/{stats.get('interactive_total', 0)}  "
        f"edges={stats.get('edges_total', len(edges))}  "
        f"faults={len(faults)}  cpu={stats.get('cpu_ms', 0.0)} ms"
    )
    header_color = _OK_COLOR if not faults else _ERR_COLOR
    draw.rectangle([8, 8, min(width - 8, 590), 30], fill=(12, 14, 18, 225), outline=header_color, width=1)
    draw.text((16, 13), header, fill=header_color, font=font)

    out_path.parent.mkdir(parents=True, exist_ok=True)
    Image.alpha_composite(base, overlay).convert("RGB").save(out_path)
    return out_path


def audit_scene(
    godot: Godot,
    scene: str,
    out_dir: Path,
    *,
    expansion: float = DEFAULT_EXPANSION,
    rendered: bool = False,
) -> dict[str, Any]:
    """Audits a Godot UI scene and writes ``ui_audit.json`` and ``focus_map.png`` into ``out_dir``."""
    check_expansion(expansion)
    scene_file = godot.settings.inside_project(scene)
    if not scene_file.is_file():
        raise AaaError("no_scene", f"No scene at {scene}.")
    out_dir.mkdir(parents=True, exist_ok=True)
    run = godot.run_script(
        "res://addons/aaa_harness/ui_audit_check.gd",
        ["scene", scene, str(out_dir), f"{expansion:.4f}"],
        timeout=300,
        rendered=rendered,
    )
    report = parse_build_line(run["lines"])
    if not report.get("runner_ok", True):
        raise AaaError("ui_audit_failed", str(report.get("error", "ui audit failed")), log=run["log"])
    bg = Path(report["menu_image"]) if report.get("menu_image") else None
    focus_map = render_focus_map(report, out_dir / "focus_map.png", background=bg)
    report["focus_map"] = str(focus_map)
    report["folder"] = str(out_dir)
    report["log"] = run["log"]
    (out_dir / "ui_audit.json").write_text(json.dumps(report, indent=2), encoding="utf-8")
    return report
