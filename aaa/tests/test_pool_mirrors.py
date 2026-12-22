"""The pool carries both puddle mirrors, each receiving its own floor material (the committed scene, read as text:
loading the 24 MB scene is for the render tests). The basin mirror works on any engine; the deck mirror needs the
fork's oblique near plane and says so."""

from __future__ import annotations

import re
from pathlib import Path

POOL = Path(__file__).resolve().parents[1] / "game" / "slices" / "pool" / "pool.tscn"


def _node(text: str, name: str) -> str:
    match = re.search(rf'\[node name="{name}" type="Node3D" parent="Basin"[^\n]*\n(?:(?!\[node ).*\n)*', text)
    assert match, f"the pool has no {name}"
    return match.group(0)


def _ext_resources(text: str) -> dict[str, str]:
    return {
        m.group(2): m.group(1)
        for m in re.finditer(r'\[ext_resource type="[^"]*" [^\]]*?path="([^"]+)" id="([^"]+)"\]', text)
    }


def test_the_pool_has_a_basin_mirror_and_a_deck_mirror() -> None:
    text = POOL.read_text()
    resources = _ext_resources(text)
    receivers = {}
    for name in ("PuddleMirror", "DeckMirror"):
        node = _node(text, name)
        ids = re.findall(r'ExtResource\("([^"]+)"\)', node.split("materials = ", 1)[1].splitlines()[0])
        receivers[name] = [resources[i] for i in ids]
    assert receivers["PuddleMirror"] == ["res://materials/tile_pool.tres"]
    assert receivers["DeckMirror"] == ["res://materials/tile_floor.tres"]
    assert "needs_oblique = true" in _node(text, "DeckMirror")
    assert "needs_oblique" not in _node(text, "PuddleMirror")
