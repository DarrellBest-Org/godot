"""Picks the few hairs that `AaaHairMotion` moves, and how the others follow them.

    python guides.py <head dir>

writes ``scalp.guides`` beside ``scalp.hair``; build_head.py does so by itself. A guide is the middle of a lock: of
hairs that lie near each other from root to tip. File: "AHG2", then little-endian uint32 guides, points per guide and
strands, the MD5 of the groom file that they are of (16 bytes), per point of a guide its place (3 float32, metres) and
how firmly the head holds it (float32: 1 lies on the scalp or in a tie, 0 hangs free), then per strand four float32.
Three are its guides with their shares: the whole part is the guide, the rest its share. The fourth says which stretch
of its guides the strand runs along, as a plait is drawn as many short pieces: the whole part is where that begins, in
thousandths, the rest is half of its length, both as shares of the guide.
"""

from __future__ import annotations

import hashlib
import struct
import sys
from dataclasses import dataclass
from pathlib import Path

import groom
import numpy as np
import outside
from scipy.spatial import cKDTree

GUIDES = 192
POINTS = 16
LOOKS = 8  # points along a strand by which strands are told apart
SAMPLE = 16000  # strands that the locks are found from
ON_SCALP = 0.012  # metres off the scalp up to which hair lies on it
FREE = 0.02  # metres further along at which it hangs free
LIES = 0.06  # metres from the root up to which loose hair is held by what lies on it
TIED = 0.45  # of the width of the roots: hair that all runs through so narrow a place is tied there
OFF_SKIN = 0.0003  # metres off the skin that a guide is put where it would go through it
THROUGH = 0.005  # metres in it at which it is not on its way past the skin but through the head
BAND = 0.02  # metres from a band within which a lock counts as going through it

Tie = tuple[np.ndarray, float]  # where hair is tied, and the size of the bun there, 0 for none: centimetres


@dataclass
class Guides:
    points: np.ndarray  # (guides, POINTS, 3), metres, evenly spaced along each
    held: np.ndarray  # (guides, POINTS)
    shares: np.ndarray  # (strands, 3)
    runs: np.ndarray  # (strands,), the stretch of its guides that each runs along


def _even(lines: np.ndarray, count: int) -> np.ndarray:
    """The lines (n, k, 3) with ``count`` points at even distances along each."""
    steps = np.linalg.norm(np.diff(lines, axis=1), axis=2)
    far = np.concatenate([np.zeros((len(lines), 1)), np.cumsum(steps, 1)], 1)
    wanted = far[:, -1:] * np.linspace(0.0, 1.0, count)
    out = np.empty((len(lines), count, 3))
    after = np.clip((far[:, None, :] <= wanted[:, :, None]).sum(2), 1, lines.shape[1] - 1)
    rows = np.arange(len(lines))[:, None]
    long = np.maximum(far[rows, after] - far[rows, after - 1], 1e-9)
    part = np.clip((wanted - far[rows, after - 1]) / long, 0.0, 1.0)[..., None]
    out[:] = lines[rows, after - 1] * (1.0 - part) + lines[rows, after] * part
    return out


def _locks(looks: np.ndarray, count: int, rng: np.random.Generator) -> np.ndarray:
    """Which of ``count`` locks each strand belongs to (k-means, begun from strands that are far from each other)."""
    flat = looks.reshape(len(looks), -1)
    chosen = [int(rng.integers(len(flat)))]
    near = np.linalg.norm(flat - flat[chosen[0]], axis=1)
    for _ in range(count - 1):
        chosen.append(int(near.argmax()))
        near = np.minimum(near, np.linalg.norm(flat - flat[chosen[-1]], axis=1))
    middles = flat[chosen]
    for _ in range(12):
        lock = cKDTree(middles).query(flat)[1]
        full = np.bincount(lock, minlength=count)
        sums = np.zeros_like(middles)
        np.add.at(sums, lock, flat)
        middles = np.where(full[:, None] > 0, sums / np.maximum(full, 1)[:, None], middles)
    return cKDTree(middles).query(flat)[1]


def _held(
    guides: np.ndarray, roots: np.ndarray, normals: np.ndarray, plaits: bool = False, tied: Tie | None = None
) -> np.ndarray:
    """1 as far as a guide lies on the scalp or runs to a tie, then less, to 0. Plaits are held as far as they lie."""
    long = np.linalg.norm(np.diff(guides, axis=1), axis=2).sum(1)
    along = long[:, None] * np.linspace(0.0, 1.0, guides.shape[1])
    near = cKDTree(roots).query(guides.reshape(-1, 3), k=range(1, min(len(roots), 8) + 1))[1]
    off = ((guides.reshape(-1, 1, 3) - roots[near]) * normals[near]).sum(2).mean(1).reshape(along.shape)
    aside = np.linalg.norm(guides.reshape(-1, 1, 3) - roots[near], axis=2).min(1).reshape(along.shape)
    lies = (off < ON_SCALP) & (aside < 2.0 * ON_SCALP)
    left = np.where(lies.all(1), along[:, -1], np.take_along_axis(along, lies.argmin(1)[:, None], 1)[:, 0])
    if plaits:
        tie = None
    elif tied is not None:
        tie = tied[0] * 0.01, BAND + tied[1] * 0.01
    else:
        tie = _tie(guides)
    left = np.minimum(left, LIES) if tie is None and not plaits else left
    if tie is not None:
        gap = np.linalg.norm(guides - tie[0], axis=2)
        through = np.take_along_axis(along, gap.argmin(1)[:, None], 1)[:, 0]
        left = np.where(gap.min(1) < tie[1], through, left)
        if tied is not None and tied[1] > 0.0:  # all of it, and what ends short of it on the way
            left = np.where((gap.min(1) < tie[1]) | (gap[:, -1] < 0.6 * gap[:, 0]), along[:, -1], left)
    return np.clip(1.0 - (along - left[:, None]) / FREE, 0.0, 1.0)


def _tie(guides: np.ndarray) -> tuple[np.ndarray, float] | None:
    """The place that all long guides run through, and how wide it is, if there is one."""
    wide = np.linalg.norm(guides[:, 0] - guides[:, 0].mean(0), axis=1).mean()
    long = np.linalg.norm(np.diff(guides, axis=1), axis=2).sum(1)
    guides = guides[long > 0.6 * np.percentile(long, 95)]
    tight, best = TIED * wide, None
    for start in guides[:, 1:-1].reshape(-1, 3)[:: max(guides.shape[0] // 24, 1)]:
        at = start
        for _ in range(4):
            gap = np.linalg.norm(guides - at, axis=2)
            at = guides[np.arange(len(guides)), gap.argmin(1)].mean(0)
        gap = np.linalg.norm(guides - at, axis=2).min(1)
        if np.percentile(gap, 90) < tight:
            tight, best = np.percentile(gap, 90), at
    return None if best is None else (best, 1.5 * float(tight))


def pick(
    points: np.ndarray,
    normals: np.ndarray,
    count: int = GUIDES,
    seed: int = 1,
    tied: Tie | None = None,
    skin: outside.Skin | None = None,
) -> Guides:
    """``points`` (strands, k, 3) in metres and the normals of the skin at their roots. ``tied`` says where the hair is
    tied; without it that is looked for, which finds a tail and no bun. The ``skin`` of the head is not gone through."""
    if not len(points):
        raise ValueError("hair without a strand has no guides")
    rng = np.random.default_rng(seed)
    count = min(count, len(points))
    some = np.sort(rng.choice(len(points), min(SAMPLE, len(points)), replace=False))
    lines = _even(points[some], POINTS)
    lock = _locks(lines[:, np.linspace(0, POINTS - 1, LOOKS).round().astype(int)], count, rng)
    used = np.unique(lock)
    middles = np.stack([lines[lock == k].mean(0) for k in used])
    guides = _even(middles, POINTS)
    if skin is not None:
        # Half of a lock may fall to each side of the neck: its middle goes through, and no hair does.
        deep = skin.above(guides.reshape(-1, 3))[0].reshape(len(guides), -1).min(1) < -THROUGH
        for k in np.flatnonzero(deep):
            own = lines[lock == used[k]]
            guides[k] = own[np.linalg.norm(own - middles[k], axis=2).sum(1).argmin()]
    looks = guides[:, np.linspace(0, POINTS - 1, LOOKS).round().astype(int)].reshape(len(guides), -1)
    apart, which = np.empty((len(points), 4)), np.empty((len(points), 4), int)
    tree = cKDTree(looks)
    for start in range(0, len(points), 20000):
        part = _even(points[start : start + 20000], LOOKS).reshape(-1, LOOKS * 3)
        apart[start : start + 20000], which[start : start + 20000] = tree.query(part, k=[1, 2, 3, 4])
    if len(guides) < 4:
        apart, which = np.where(np.isfinite(apart), apart, 1e3), np.minimum(which, len(guides) - 1)
    share = np.maximum(1.0 - apart[:, :3] / np.maximum(apart[:, 3:], 1e-9), 1e-3) ** 2
    share /= share.sum(1, keepdims=True)
    return Guides(
        guides,
        _held(guides, points[some, 0], normals[some], tied=tied),
        which[:, :3] + np.minimum(share, 0.998),
        np.full(len(points), 0.5),
    )


def write(path: Path, guides: Guides, hair: Path) -> None:
    """``hair`` is the groom file they are of: with any other, `AaaHairMotion` leaves the hair as it was combed."""
    rows = np.concatenate([guides.points, guides.held[..., None]], 2)
    path.write_bytes(
        b"AHG2"
        + struct.pack("<III", *guides.held.shape, len(guides.shares))
        + hashlib.md5(hair.read_bytes(), usedforsecurity=False).digest()
        + rows.astype("<f4").tobytes()
        + np.column_stack([guides.shares, guides.runs]).astype("<f4").tobytes()
    )


def along_plaits(hair: groom.Strands) -> Guides:
    """Each plait goes by its own line, and what is loose beside them as ``pick`` has it."""
    assert hair.lines is not None and hair.follows is not None
    points, roots, skin = hair.points * 0.01, hair.held * 0.01, hair.normals if hair.skin is None else hair.skin
    loose = hair.follows[:, 0] < 0.0
    used, line = np.unique(hair.follows[~loose, 0].astype(int), return_inverse=True)
    lines = _even(hair.lines[used] * 0.01, POINTS)
    begin, end = hair.follows[~loose, 1:].T
    runs = np.full(len(points), 0.5)
    runs[~loose] = np.floor(1000.0 * begin) + 0.5 * np.clip(end - np.floor(1000.0 * begin) / 1000.0, 0.0, 0.998)
    shares = np.zeros((len(points), 3))
    shares[~loose, 0] = line + 0.998
    held = _held(lines, roots[~loose], skin[~loose], plaits=True)
    if loose.sum() >= 50:
        rest = pick(points[loose], hair.normals[loose], tied=hair.tie)
        shares[loose] = rest.shares + len(lines)
        lines, held = np.concatenate([lines, rest.points]), np.concatenate([held, rest.held])
    elif loose.any():
        shares[loose, 0] = 0.998 + cKDTree(lines[:, 0]).query(roots[loose])[1]
    return Guides(lines, held, shares, runs)


def make(path: Path, hair: groom.Strands | None = None, skin: outside.Skin | None = None) -> Guides:
    """Writes the guides of a groom beside it. Only from ``hair`` as it was grown is it known how plaits run and
    where a bun is. With so few points they cut corners, and would through an ear: not through the ``skin`` of the head
    (in metres), if that is given."""
    if hair is not None and hair.follows is not None:
        guides = along_plaits(hair)
    else:
        points, normals, *_ = groom.read(path)
        guides = pick(points, normals, tied=None if hair is None else hair.tie, skin=skin)
    if skin is not None:
        guides.points = outside.bring(guides.points, skin, OFF_SKIN)
        loose = guides.held < 1.0
        guides.points[loose] = outside.open_up(guides.points[loose], skin, OFF_SKIN)
    write(path.with_suffix(".guides"), guides, path)
    return guides


if __name__ == "__main__":
    folder = Path(sys.argv[1])
    made = make(
        folder / "scalp.hair", skin=outside.of_head(folder / "head.glb") if (folder / "head.glb").exists() else None
    )
    print({"guides": len(made.points), "free": round(float((made.held == 0.0).mean()), 3)})
