"""Clothes as flat patterns: what a tailor cuts, drawn in the wearer's own measurements.

A garment is a JSON file:

- ``sizes``: lengths in metres, worked out in order from the wearer's measurements and each other (``"chest / 4"``).
- ``pieces``: outlines. A piece has a ``start`` and ``edges``: a name and the end point, or two handles and the end
  point of a curve. A ``mirror`` piece is drawn from its middle line on, for the wearer's left; its other half is the
  mirror image. A ``pair`` piece is cut twice, for the left and, mirrored, for the right.
- ``fits``: a size that is found so that one row of edges is as long as another, as a sleeve's cap and its armhole.
- A piece's ``finish`` says how its edges are sewn: ``hem``, how wide it is folded over, or ``stitch``, how far from the
  edge there are rows of stitches. A collar has ``rib`` (the edge its ribs start at), ``thick`` and ``stiff``.
- ``fabric``: ``weight`` in kg a square metre, ``stretch`` and ``bend``.
- ``seams``: pairs of edges that are sewn together, start to start, or start to end if a third word says ``turned``.
  ``across`` sews an edge of a pair's left piece to the same edge of its right one, as down the front of a coat.
  ``tacked`` does so only until the garment hangs: a slit that is tacked shut falls straight, as tailors know.
- A piece with ``laid`` is not draped but laid on the others when they hang, as a collar and pocket flaps are (laid.py).
  Its ``lines`` are seams across it. ``buttons`` are sewn on: the piece they are ``on``, ``at`` which point of it, how
  ``wide``, and for a row of them the ``count`` and the ``step`` from one to the next.
- ``pads``: how thick (metres) the shoulders are padded.
- ``hangs``: how much what is below the hips hangs from them (1) and is only pushed by the legs, as a coat or a skirt
  is, instead of going with them (0) as trousers do. It needs ``AaaClothMotion``: without it, and beyond its ``far``,
  legs come through.
- ``moves``: settings of ``AaaClothMotion``, as ``bend``: how firmly its folds open in the game.
- ``look``: settings of cloth.gdshader that its cloth has from the start, as ``twill``; colours are sRGB.

An expression can use an edge's length: ``front.neck``.
"""

from __future__ import annotations

import ast
import json
import math
import operator
from dataclasses import dataclass, field, replace
from pathlib import Path

import numpy as np
from scipy.spatial import Delaunay, cKDTree

GARMENTS = Path(__file__).parent / "garments"
_DOES = {ast.Add: operator.add, ast.Sub: operator.sub, ast.Mult: operator.mul, ast.Div: operator.truediv}
_CALLS = {"min": min, "max": max, "sqrt": math.sqrt}


def value(text: str | float, known: dict[str, float]) -> float:
    """A length. Only arithmetic: a garment's file cannot run code."""

    def of(node: ast.expr) -> float:
        match node:
            case ast.Constant(value=float() | int() as number) if not isinstance(number, bool):
                return float(number)
            case ast.Name(id=name) if name in known:
                return known[name]
            case ast.Attribute(value=ast.Name(id=piece), attr=edge) if f"{piece}.{edge}" in known:
                return known[f"{piece}.{edge}"]
            case ast.BinOp(left=left, op=op, right=right) if type(op) in _DOES:
                return _DOES[type(op)](of(left), of(right))
            case ast.UnaryOp(op=ast.USub(), operand=operand):
                return -of(operand)
            case ast.Call(func=ast.Name(id=name), args=given, keywords=[]) if name in _CALLS:
                return float(_CALLS[name](*map(of, given)))
        raise ValueError(f"{text!r}: cannot work out {ast.unparse(node)!r}")

    return float(text) if isinstance(text, (int, float)) else of(ast.parse(text, mode="eval").body)


def curve(points: np.ndarray, steps: int = 200) -> np.ndarray:
    """A line, or a cubic curve with two handles, as a row of points."""
    t = np.linspace(0.0, 1.0, steps)[:, None]
    if len(points) == 2:
        return points[0] + t * (points[1] - points[0])
    a, b, c, d = points
    return (1 - t) ** 3 * a + 3 * (1 - t) ** 2 * t * b + 3 * (1 - t) * t**2 * c + t**3 * d


def length(line: np.ndarray) -> float:
    return float(np.linalg.norm(np.diff(line, axis=0), axis=1).sum())


def evenly(line: np.ndarray, count: int) -> np.ndarray:
    """``count`` + 1 points along a line, equally far apart."""
    along = np.concatenate([[0.0], np.linalg.norm(np.diff(line, axis=0), axis=1).cumsum()])
    at = np.linspace(0.0, along[-1], count + 1)
    return np.stack([np.interp(at, along, line[:, i]) for i in range(2)], 1)


@dataclass
class Pattern:
    """A garment cut out for one wearer. Pieces are named like ``front`` or ``sleeve+`` (left) and ``sleeve-`` (right);
    the edges of a mirrored piece end in + or - in the same way."""

    name: str
    sizes: dict[str, float]
    outlines: dict[str, list[tuple[str, np.ndarray]]]
    seams: list[tuple[tuple[str, str], tuple[str, str], bool]]  # each side: piece, edge; whether the second is turned
    about: dict[str, dict]  # what the file says of each piece
    fabric: dict[str, float]
    buttons: list[dict] = field(default_factory=list)
    pads: float = 0.0
    look: dict[str, float | list[float]] = field(default_factory=dict)
    moves: dict[str, float] = field(default_factory=dict)
    hangs: float = 0.0
    tacked: list[int] = field(default_factory=list)  # which seams are opened again when the garment hangs

    def part(self, laid: bool) -> Pattern:
        """Only the pieces that are laid on the others, or only those others."""
        some = {name: line for name, line in self.outlines.items() if ("laid" in self.about[name]) == laid}
        return replace(self, outlines=some, seams=[] if laid else self.seams, tacked=[] if laid else self.tacked)


def _outline(piece: dict, known: dict[str, float]) -> list[tuple[str, np.ndarray]]:
    def point(pair: list) -> list[float]:
        return [value(x, known) for x in pair]

    at, out = point(piece["start"]), []
    for name, *points in piece["edges"]:
        if len(points) not in (1, 3):
            raise ValueError(f"edge {name}: give its end point, or two handles and its end point")
        line = np.array([at, *map(point, points)])
        out.append((name, curve(line)))
        at = line[-1].tolist()
    return out


def draw(garment: dict, measured: dict[str, float]) -> Pattern:
    fits = garment.get("fits", {})

    def pieces(fitted: dict[str, float]) -> tuple[dict[str, float], dict[str, list]]:
        known, drawn = dict(measured) | fitted, {}
        for name, text in garment["sizes"].items():
            known[name] = value(text, known)
        for name, piece in garment["pieces"].items():
            drawn[name] = _outline(piece, known)
            known |= {f"{name}.{edge}": length(line) for edge, line in drawn[name]}
        return known, drawn

    fitted = {name: 0.5 * (fit["between"][0] + fit["between"][1]) for name, fit in fits.items()}
    for name, fit in fits.items():
        low, high = fit["between"]

        def off(size: float, name: str = name, fit: dict = fit) -> float:
            known, _ = pieces(fitted | {name: size})
            return value(fit["length"], known) - value(fit["like"], known)

        if off(low) * off(high) > 0.0:
            raise ValueError(f"no {name} between {low} and {high} makes {fit['length']} as long as {fit['like']}")
        rises = off(high) > 0.0
        for _ in range(40):
            middle = 0.5 * (low + high)
            low, high = (low, middle) if (off(middle) > 0.0) == rises else (middle, high)
        fitted[name] = 0.5 * (low + high)
    known, drawn = pieces(fitted)

    flip = np.array([-1.0, 1.0])
    outlines, about = {}, {}
    for name, edges in drawn.items():
        piece = garment["pieces"][name]
        if piece.get("mirror"):
            other = [(edge + "-", line[::-1] * flip) for edge, line in reversed(edges)]
            outlines[name] = [(edge + "+", line) for edge, line in edges] + other
            about[name] = piece
        elif piece.get("pair"):
            outlines[name + "+"] = edges
            outlines[name + "-"] = [(edge, line[::-1] * flip) for edge, line in reversed(edges)]
            about[name + "+"] = about[name + "-"] = piece
        else:
            outlines[name], about[name] = edges, piece

    def named(text: str, side: str) -> tuple[str, str]:
        piece, _, edge = text.partition(".")
        at = garment["pieces"][piece]
        return piece + (side if at.get("pair") else ""), edge + (side if at.get("mirror") else "")

    seams, tacked = [], []
    for one, other, *way in garment["seams"]:
        across = way in (["across"], ["tacked"])
        for side in "+" if across else "+-":
            pair = named(one, side), named(other, side), way == ["turned"]
            if across:  # the right one is drawn the other way round
                pair = named(one, "+"), named(other, "-"), True
            for piece, edge in pair[:2]:
                if edge not in dict(outlines[piece]):
                    raise ValueError(f"seam {one} to {other}: {piece} has no edge {edge}")
            if pair not in seams:
                if way == ["tacked"]:
                    tacked.append(len(seams))
                seams.append(pair)
    return Pattern(
        garment["name"],
        known,
        outlines,
        seams,
        about,
        garment.get("fabric", {}),
        garment.get("buttons", []),
        value(garment.get("pads", 0.0), known),
        garment.get("look", {}),
        garment.get("moves", {}),
        value(garment.get("hangs", 0.0), known),
        tacked,
    )


def load(path: str | Path, measured: dict[str, float]) -> Pattern:
    file = Path(path)
    file = file if file.suffix == ".json" else GARMENTS / f"{path}.json"
    return draw(json.loads(file.read_text(encoding="utf-8")), measured)


@dataclass
class Cloth:
    """A pattern in triangles, still flat. ``edges`` has the points of every edge in order, ``sewn`` the pairs of points
    that its seams bring together."""

    points: np.ndarray
    triangles: np.ndarray
    piece: np.ndarray  # number of each point's piece
    names: list[str]
    edges: dict[tuple[str, str], np.ndarray]
    sewn: np.ndarray
    seam: np.ndarray  # number of each pair's seam
    tacked: np.ndarray  # whether that seam is only tacked


def cut(pattern: Pattern, spacing: float = 0.01) -> Cloth:
    """Triangles about ``spacing`` wide. Two edges that are sewn together get as many points."""
    counts = {
        (piece, edge): max(1, round(length(line) / spacing))
        for piece, edges in pattern.outlines.items()
        for edge, line in edges
    }
    for _ in pattern.seams:  # until every row of edges agrees
        for one, other, _ in pattern.seams:
            counts[one] = counts[other] = max(counts[one], counts[other])
    points, triangles, which, edges, start = [], [], [], {}, 0
    for number, (piece, outline) in enumerate(pattern.outlines.items()):
        rim, at = [], start
        for edge, line in outline:
            row = evenly(line, counts[piece, edge])
            edges[piece, edge] = np.arange(at, at + len(row))
            rim.append(row[:-1])
            at += len(row) - 1
        border = np.concatenate(rim)
        edges[piece, outline[-1][0]][-1] = start  # the outline closes
        low, high = border.min(0), border.max(0)
        rows = np.arange(low[1], high[1], spacing * math.sqrt(0.75))
        grid = np.concatenate(
            [
                np.stack([x := np.arange(low[0] + (k % 2) * 0.5 * spacing, high[0], spacing), np.full(len(x), y)], 1)
                for k, y in enumerate(rows)
            ]
        )
        grid = grid[inside(border, grid) & (cKDTree(border).query(grid)[0] > 0.6 * spacing)]
        own = np.concatenate([border, grid])
        faces = Delaunay(own).simplices
        faces = faces[inside(border, own[faces].mean(1))]
        a, b, c = own[faces].transpose(1, 0, 2)
        turn = (b[:, 0] - a[:, 0]) * (c[:, 1] - a[:, 1]) - (b[:, 1] - a[:, 1]) * (c[:, 0] - a[:, 0])
        faces, turn = faces[np.abs(turn) > 1e-9], turn[np.abs(turn) > 1e-9]
        faces[turn < 0.0] = faces[turn < 0.0][:, ::-1]
        points.append(own)
        triangles.append(faces + start)
        which.append(np.full(len(own), number))
        start += len(own)
    pairs = [np.stack([edges[one], edges[other][:: -1 if turned else 1]], 1) for one, other, turned in pattern.seams]
    return Cloth(
        np.concatenate(points),
        np.concatenate(triangles),
        np.concatenate(which),
        list(pattern.outlines),
        edges,
        np.concatenate([np.empty((0, 2), int), *pairs]),
        np.repeat(np.arange(len(pairs)), [len(pair) for pair in pairs]),
        np.repeat([i in pattern.tacked for i in range(len(pairs))], [len(pair) for pair in pairs]).astype(bool),
    )


def inside(border: np.ndarray, points: np.ndarray) -> np.ndarray:
    """Which points a closed outline goes around."""
    a, b = border, np.roll(border, -1, 0)
    x, y = points[:, :1], points[:, 1:]
    crosses = (a[:, 1] > y) != (b[:, 1] > y)
    rise = np.where(a[:, 1] == b[:, 1], 1.0, b[:, 1] - a[:, 1])
    return (crosses & (x < a[:, 0] + (y - a[:, 1]) * (b[:, 0] - a[:, 0]) / rise)).sum(1) % 2 == 1
