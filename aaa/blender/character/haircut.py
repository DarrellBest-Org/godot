"""Haircuts as data: what a file in ``cuts/`` may say, and what it means at a place on the scalp.

A cut is a list of areas. Going down the list, the first area that holds a place decides what grows there: the way it is
combed, its length and its texture. Neighbours mix over ``blend`` centimetres. No cut has code of its own; hairdo.py
combs whatever these say. ``docs/COMMANDS.md`` lists every setting.
"""

from __future__ import annotations

import json
from dataclasses import dataclass, field, fields
from functools import cache
from pathlib import Path
from typing import Any

import numpy as np
from skin_maps import smooth

CUTS = Path(__file__).resolve().parent / "cuts"
DEGREE = 0.16  # centimetres on the scalp

# Areas with a name. ``round``: degrees from the nose to the nape, the same on both sides; ``up``: degrees over the
# height of the brows. The ear is at 92 to 108 round and -17 to -40 up.
AREAS: dict[str, dict[str, Any]] = {
    "all": {},
    "fringe": {"round": [0, 44], "up": [0, 58]},
    "top": {"over": [[0, 10], [40, 22], [70, 38], [120, 40], [180, 42]]},
    "crown": {"round": [90, 180], "up": [40, 90]},
    "sides": {"round": [40, 118]},
    "back": {"round": [112, 180]},
    "nape": {"round": [108, 180], "up": [-90, -22]},
}

# lock: centimetres across; pull: how tightly its hairs hold together at the tips; fray: centimetres each hair strays;
# curl: radius and pitch in centimetres; whole: curls run through whole locks; ribbon: how much of each turn a whole
# lock covers, 0 a cord, 0.6 a ringlet with a groove between its turns; start: centimetres from the root to the first
# turn; ends: 0 cut blunt, 1 every hair its own
# length.
TEXTURES: dict[str, dict[str, Any]] = {
    "sleek": {"lock": 0.9, "pull": 0.3, "fray": 0.05, "ends": 0.1},
    "soft": {"lock": 1.0, "pull": 0.55, "fray": 0.18, "ends": 0.28},
    "choppy": {"lock": 1.3, "pull": 0.85, "fray": 0.12, "ends": 0.4},
    "wavy": {"lock": 1.6, "pull": 0.7, "fray": 0.16, "ends": 0.3, "curl": [0.45, 7.0], "whole": True},
    "curly": {"lock": 1.15, "pull": 0.92, "fray": 0.06, "ends": 0.25, "curl": [0.42, 2.3], "whole": True},
    "coily": {"lock": 0.4, "pull": 0.15, "fray": 0.10, "ends": 0.15, "curl": [0.16, 0.8]},
}

WAYS = ("crown", "down", "up", "forward", "back", "left", "right", "parting", "middle", "out", "tie")
LANDMARKS = ("brow", "eye", "nose", "mouth", "chin", "neck", "shoulder", "chest")
PLAITS = ("plait", "twist", "loc")


@dataclass(frozen=True)
class Texture:
    lock: float = 0.9
    pull: float = 0.5
    fray: float = 0.12
    ends: float = 0.28
    curl: tuple[float, float] | None = None
    whole: bool = False
    ribbon: float = 0.0
    start: float = 0.0


@dataclass(frozen=True)
class Plait:
    """Hair worked into plaits, twists or locs; ``rows`` lie on the scalp from the forehead to the nape."""

    kind: str = "plait"
    across: float = 2.2  # of the patch of scalp one takes
    thick: float = 0.8
    turn: float = 1.6  # length of one full crossing
    rows: bool = False


@dataclass(frozen=True)
class Tie:
    """Where hair is held together, and what becomes of it behind the band."""

    round: float = 180.0
    up: float = 8.0
    tail: float = 16.0
    bun: float = 0.0  # radius of a bun in place of the tail


@dataclass(frozen=True)
class Area:
    where: tuple[dict[str, Any], ...] = ({},)  # any of these
    blend: float = 1.2
    bare: bool = False
    length: Any = 3.0
    comb: dict[str, float] = field(default_factory=lambda: {"crown": 1.0, "down": 0.8})
    then: dict[str, float] | None = None  # the way the tips go
    lift: float = 0.5  # how upright hair leaves the skin
    stand: float = 0.0  # how far it goes the way it is combed whatever lies under it: 1 stands free
    volume: float = 1.0  # how far off the skin the outer hair lies
    stiff: float = 0.6
    weight: float = 0.0
    taper: bool = True  # clipped shorter towards the ears and the nape
    texture: Texture = Texture()
    plait: Plait | None = None


@dataclass(frozen=True)
class Haircut:
    name: str
    about: str = ""
    areas: tuple[Area, ...] = ()
    strands: float = 90.0  # a square centimetre
    points: int = 8  # a strand
    width: float = 0.00012  # metres, at the root
    top: float = (
        0.0  # length on top of the head, which a person's hair_length replaces; 0: this cut has one length only
    )
    parted: bool = False
    over_edge: bool = False  # long enough to hang or be combed over its own hairline
    kink: float = 0.0  # how curled a beard grows with it
    tie: Tie | None = None


def _known(what: str, values: dict[str, Any], names: Any) -> None:
    unknown = set(values) - set(names)
    if unknown:
        raise ValueError(f"{what}: unknown {', '.join(sorted(unknown))}; there are {', '.join(names)}")


def _make(kind: type, what: str, values: dict[str, Any]) -> Any:
    _known(what, values, [f.name for f in fields(kind)])
    return kind(**values)


def _where(what: str, value: Any) -> tuple[dict[str, Any], ...]:
    out = []
    for one in value if isinstance(value, list) else [value]:
        if isinstance(one, str):
            _known(what, {one: 0}, AREAS)
            one = AREAS[one]
        elif "area" in one:
            _known(what, {one["area"]: 0}, AREAS)
            one = AREAS[one["area"]] | {key: v for key, v in one.items() if key != "area"}
        _known(what, one, ("round", "up", "over", "under", "across", "side", "edge"))
        if one.get("side", "left") not in ("left", "right"):
            raise ValueError(f"{what}: side must be left or right, not {one['side']}")
        out.append(one)
    return tuple(out)


def _texture(what: str, value: Any) -> Texture:
    if isinstance(value, str):
        value = {"like": value}
    value = dict(value)
    like = value.pop("like", None)
    if like is not None:
        _known(what, {like: 0}, TEXTURES)
        value = TEXTURES[like] | value
    if value.get("curl") is not None:
        value["curl"] = tuple(value["curl"])
    return _make(Texture, what, value)


def parse(name: str, values: dict[str, Any]) -> Haircut:
    """A cut from its file's contents; a ValueError says what is wrong with it."""
    values = dict(values)
    areas = []
    tie = values.pop("tie", None)
    for index, given in enumerate(values.pop("areas", [])):
        what = f"cut {name}, area {index + 1}"
        area = dict(given)
        area["where"] = _where(what, area.get("where", "all"))
        area["texture"] = _texture(what, area.get("texture", "soft"))
        if "plait" in area:
            area["plait"] = _make(Plait, what, area["plait"])
            if area["plait"].kind not in PLAITS:
                raise ValueError(f"{what}: plait kind must be one of {', '.join(PLAITS)}, not {area['plait'].kind}")
        for way in ("comb", "then"):
            if area.get(way) is not None:
                _known(what, area[way], WAYS)
                if "tie" in area[way] and tie is None:
                    raise ValueError(f"{what}: combed to a tie the cut does not have")
        length = area.get("length", 3.0)
        if isinstance(length, dict):
            _known(what, length, ("top", "front", "sides", "nape", "up", "round", "edge", "to", "plus"))
            if "to" in length:
                _known(what, {length["to"]: 0}, LANDMARKS)
        elif not 0.0 < length <= 80.0:
            raise ValueError(f"{what}: length must be over 0 and up to 80 cm, not {length}")
        areas.append(_make(Area, what, area))
    if areas and areas[-1].where != ({},):
        raise ValueError(f"cut {name}: the last area must be for all that is left")
    if tie is not None:
        tie = _make(Tie, f"cut {name}, tie", tie)
    return _make(Haircut, f"cut {name}", {"name": name, "areas": tuple(areas), "tie": tie} | values)


def names() -> tuple[str, ...]:
    """The cuts that come with the tool."""
    return tuple(sorted(path.stem for path in CUTS.glob("*.json")))


@cache
def load(style: str) -> Haircut:
    """A cut by its name in ``cuts/``, or by the path of a JSON file of one's own."""
    path = Path(style) if style.endswith(".json") else CUTS / f"{style}.json"
    if not path.is_file():
        raise ValueError(f"hair_style must be a .json file or one of {', '.join(names())}, not {style}")
    return parse(path.stem, json.loads(path.read_text(encoding="utf-8")))


def _within(value: np.ndarray, low: float, high: float, scale: float) -> np.ndarray:
    return np.minimum(value - low, high - value) * scale


def shares(cut: Haircut, at: dict[str, np.ndarray]) -> np.ndarray:
    """How much of each area there is at places, (n, areas), adding up to 1. ``at``: ``round``, ``up``, ``x``
    (centimetres to the wearer's left of the middle) and ``edge`` (centimetres inside the hairline) of every place."""
    left = np.ones(len(at["up"]))
    out = []
    for area in cut.areas:
        best = np.full(len(left), -np.inf)
        for where in area.where:
            inside = np.full(len(left), np.inf)
            for key, value in where.items():
                if key in ("round", "up"):
                    far = _within(at[key], *value, DEGREE)
                elif key == "edge":
                    far = _within(at["edge"], *value, 1.0)
                elif key == "across":
                    far = _within(at["x"], *value, 1.0)
                elif key == "side":
                    far = at["x"] if value == "left" else -at["x"]
                else:
                    line = np.interp(at["round"], *np.array(value, float).T)
                    far = (at["up"] - line) * DEGREE * (1.0 if key == "over" else -1.0)
                inside = np.minimum(inside, far)
            best = np.maximum(best, inside)
        half = max(area.blend, 0.02) / 2.0
        here = np.ones(len(left)) if area is cut.areas[-1] else smooth(-half, half, best)
        out.append(left * here)
        left = left * (1.0 - here)
    return np.stack(out, 1)


def flat_top(at: dict[str, np.ndarray]) -> np.ndarray:
    """1 on top of the head, 0 on its sides: from the forehead to the crown and as far down as the skull is flat."""
    lean = np.degrees(np.arctan2(np.abs(at["x"]), at["high"]))
    return smooth(68.0, 24.0, lean) * smooth(12.0, 55.0, at["up"] + 40.0 * smooth(90.0, 50.0, at["round"]))


def lengths(area: Area, at: dict[str, np.ndarray]) -> np.ndarray:
    """Centimetres of hair at places; not for areas cut at a landmark, whose length depends on how the hair falls."""
    given = area.length
    if not isinstance(given, dict):
        return np.full(len(at["up"]), float(given))
    for key in ("up", "round", "edge"):
        if key in given:
            return np.interp(at[key], *np.array(given[key], float).T)
    sides = float(given.get("sides", given.get("top", 3.0)))
    out = sides + (float(given.get("top", sides)) - sides) * flat_top(at)
    if "front" in given:
        front = smooth(52.0, 24.0, at["round"]) * smooth(74.0, 44.0, at["up"])
        out = out + (float(given["front"]) - out) * front
    if "nape" in given:
        nape = smooth(95.0, 125.0, at["round"]) * smooth(-5.0, -42.0, at["up"])
        out = out + (float(given["nape"]) - out) * nape
    return out
