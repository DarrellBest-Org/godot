"""Sunlight through stained glass (AaaStainedGlass) against what it should be, in a small test room.

The room (addons/aaa_render/stained_glass_check.gd) has one 2 x 3 m window, red on the left and blue on the right with
a missing pane at the top left, a white floor under it and a post standing in the blue light. The camera looks straight
down, 60 pixels to the meter, so every number here is read off the floor.
"""

from __future__ import annotations

import itertools
import json
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import numpy as np
import pytest
from PIL import Image

from aaa_platform.config import Settings
from aaa_platform.service import Platform

pytestmark = [pytest.mark.godot, pytest.mark.render]

PIXELS_PER_METER = 60
RED, BLUE = 265, 335  # columns in the middle of each half's light
TRANSMISSION = 0.9
PANES = {"red": (230, 0), "blue": (240, 2)}  # each half's strongest channel: its sRGB value, its index


@dataclass
class Room:
    state: dict[str, Any]
    one_state: dict[str, Any]
    folder: Path

    def linear(self, name: str) -> np.ndarray:
        value = np.asarray(Image.open(self.folder / f"{name}.png").convert("RGB")) / 255.0
        linear: np.ndarray = np.where(value <= 0.04045, value / 12.92, ((value + 0.055) / 1.055) ** 2.4)
        return linear

    def edge_width(self, name: str, row: int) -> float:
        """Meters the red light takes to rise from 10 to 90 percent across its outer edge."""
        line = self.linear(name)[row, 150:300, 0]
        rise = line[: int(np.argmax(line > 0.95 * line.max())) + 1]
        low, high = np.interp([0.1 * line.max(), 0.9 * line.max()], rise, np.arange(len(rise)))
        return float(high - low) / PIXELS_PER_METER


@pytest.fixture(scope="module")
def room(tmp_path_factory: pytest.TempPathFactory) -> Room:
    folder = tmp_path_factory.mktemp("glass")
    lines = Platform(Settings.load()).build(
        "res://addons/aaa_render/stained_glass_check.gd", [str(folder)], rendered=True
    )["lines"]
    stats = json.loads(next(line for line in lines if line.startswith("BUILD GLASS ")).removeprefix("BUILD GLASS "))
    return Room(stats["state"], stats["one_state"], folder)


def _to_linear(value: float) -> float:
    return ((value / 255 + 0.055) / 1.055) ** 2.4


def test_the_light_has_the_panes_colour_and_energy(room: Room) -> None:
    sunlit = room.linear("clear")[400, RED].mean()
    for column, (value, channel) in ((RED, PANES["red"]), (BLUE, PANES["blue"])):
        seen = room.linear("no_post")[400, column]
        expected = sunlit * TRANSMISSION * _to_linear(value)
        print(column, seen, "expected", expected)
        assert seen[channel] == pytest.approx(expected, rel=0.05)
        assert np.argmax(seen) == channel
    assert room.state["photographed"] and room.state["lights"] == 7 and room.one_state["lights"] == 1


def test_raw_sun_comes_through_a_missing_pane_only(room: Room) -> None:
    lit, clear = room.linear("lit"), room.linear("clear")
    hole = (slice(336, 346), slice(255, 285))  # clear of the red light's own soft edge
    assert lit[hole] == pytest.approx(clear[hole], rel=0.06), "sunlight, uncoloured"
    red_half = lit[380:520, 255:285]
    assert red_half[..., 1:].max() < 0.05 * red_half[..., 0].min(), "no raw sun through the red panes"


def test_what_stands_in_the_coloured_light_casts_a_shadow(room: Room) -> None:
    lit, blocked = room.linear("no_post")[..., 2], room.linear("lit")[..., 2]
    shadow = blocked < 0.1 * lit[400, BLUE]
    inside = shadow & (lit > 0.8 * lit[400, BLUE])
    plain = room.linear("clear")[..., 0]
    ys, xs = np.nonzero(inside)
    print("shadow pixels", len(ys), "middle", xs.mean(), ys.mean())
    assert plain[inside].mean() < 0.1 * plain.max(), "the same place as in plain sunlight"
    assert len(ys) > 300


def test_the_light_softens_with_distance(room: Room) -> None:
    sharp = room.edge_width("one", 430)
    widths = [room.edge_width("no_post", 500), room.edge_width("no_post", 400), room.edge_width("high", 300)]
    widths.append(room.edge_width("high", 200))
    print("edge widths, m: one light", sharp, "seven, near to far", widths)
    assert sharp < 0.06
    assert widths[0] > 3 * sharp and all(b > 1.1 * a for a, b in itertools.pairwise(widths)), widths
