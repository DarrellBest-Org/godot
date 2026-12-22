"""Builds the shell of a civic hall: walls with crumbling plaster over brick, great arched windows, piers, cornice.

    aaa kit export blender/hall_shell_kit.py game/kit/hall

Every wall piece is one 4 m bay, 7 m high, tiled to ``DADO_H`` and plastered above. Conventions are in
``arch_core.py``: the room is on +Y, the finished face at Y = 0. A bay's plaster damage never reaches its two side
edges, so bays line up in any order; a pier covers each joint. The output is a pure function of ``--seed``.
"""

from __future__ import annotations

import argparse
import itertools
import math
import random
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import pool_kit
from arch_core import ArchModule, Point2, arch_outline, export_kit, fbm, noise2, rect, wall_frame
from mathutils import Matrix

BAY = 4.0
HALL_H = 7.0
DADO_H = 2.0
TILE_PROUD = 0.01  # the tiled dado stands this far out of the plaster, as in the pool kit
WALL_T = 0.45
COAT = 0.026  # plaster thickness
FRAME_Y = -0.26  # where the window steel sits in the wall's depth
WINDOW_W, WINDOW_SILL, WINDOW_SPRING = 1.4, 1.0, 4.75  # half-width, sill and springing of the great window
CLERE_W, CLERE_SILL, CLERE_SPRING = 0.95, 4.55, 5.5  # the smaller window above a gallery

#: An architrave's section: (distance out from the opening, height off the wall).
ARCHITRAVE = [
    (0.0, -0.03),
    (0.0, 0.035),
    (0.05, 0.05),
    (0.06, 0.03),
    (0.13, 0.035),
    (0.15, 0.065),
    (0.2, 0.065),
    (0.2, -0.03),
]
#: A cornice's section: (height off the wall, height below the ceiling line, negative down).
CORNICE = [
    (0.0, -0.46),
    (0.03, -0.46),
    (0.03, -0.42),
    (0.05, -0.40),
    (0.06, -0.33),
    (0.10, -0.29),
    (0.10, -0.25),
    (0.16, -0.23),
    (0.23, -0.17),
    (0.27, -0.09),
    (0.27, -0.05),
    (0.30, -0.04),
    (0.30, 0.0),
    (0.0, 0.0),
]


def damage(seed: int, amount: float, half: float = BAY / 2, openings: tuple[Point2, ...] = ()):
    """Where the plaster is gone: big ragged patches, more of them low down (rising damp), under the cornice (a
    leaking roof) and at the corners of openings; never at the bay's side edges."""

    def field(u: float, v: float) -> float:
        broad = fbm(u * 0.75 + seed * 3.7, v * 0.6, seed, 4)
        ragged = fbm(u * 3.1, v * 3.1, seed + 40, 3)
        low = max(0.0, 1.0 - (v - DADO_H) / 0.8)
        high = max(0.0, 1.0 - (HALL_H - 0.4 - v) / 1.1)
        near = max((max(0.0, 1.0 - math.hypot(u - x, v - z) / 0.75) for x, z in openings), default=0.0)
        edge = max(0.0, 1.0 - (half - abs(u)) / 0.35)
        return broad * 0.78 + ragged * 0.22 + 0.10 * low + 0.09 * high + 0.13 * near + amount - 0.70 - edge * 1.2

    return field


def arch_path(half_width: float, sill: float, spring: float, y: float, steps: int = 28) -> list[tuple]:
    """From the foot of the right jamb over the arch to the foot of the left."""
    arc = [
        (half_width * math.cos(math.pi * i / steps), y, spring + half_width * math.sin(math.pi * i / steps))
        for i in range(steps + 1)
    ]
    return [(half_width, y, sill), *arc, (-half_width, y, sill)]


def masonry(m: ArchModule, openings: list[list[Point2]], half: float, v0: float, v1: float) -> None:
    """The brick wall: room face, outer face, and the faces that close it round its edges and openings."""
    outline = rect(-half, v0, half, v1)
    m.sheet(outline, openings, wall_frame(-COAT), "hall_brick")
    back = Matrix(((1, 0, 0, 0), (0, 0, -1, -WALL_T), (0, 1, 0, 0), (0, 0, 0, 1)))
    m.sheet(outline, openings, back, "hall_brick")
    for u in (-half, half):
        m.box((min(u, u * 0.9995), -WALL_T, v0), (max(u, u * 0.9995), -COAT, v1), "hall_brick")


def reveal(m: ArchModule, opening: list[Point2]) -> None:
    """The plastered inside of an opening, from the room face to the outer face, splayed 4 cm."""
    import bmesh

    part = bmesh.new()
    cu = sum(p[0] for p in opening) / len(opening)
    cv = sum(p[1] for p in opening) / len(opening)
    rings = []
    for y, spread in ((0.0, 1.0), (FRAME_Y + 0.04, 1.0), (-WALL_T, 1.0)):
        rings.append([part.verts.new((cu + (u - cu) * spread, y, cv + (v - cv) * spread)) for u, v in opening])
    count = len(opening)
    for a, b in itertools.pairwise(rings):
        for k in range(count):
            j = (k + 1) % count
            part.faces.new([a[k], a[j], b[j], b[k]])
    part.normal_update()
    for face in part.faces:  # the visible side looks into the opening
        mid = face.calc_center_median()
        if face.normal.x * (cu - mid.x) + face.normal.z * (cv - mid.z) < 0:
            face.normal_flip()
    m.add(part, "hall_plaster")


def dado(m: ArchModule, spans: list[tuple[float, float, float]]) -> None:
    """Tiled lower wall: (x0, x1, top) spans, a rounded tile cap where the plaster starts, a coved foot."""
    for x0, x1, top in spans:
        m.box((x0, -0.05, 0.0), (x1, TILE_PROUD, top), "tile_wall")
        if top >= DADO_H - 1e-6:
            cap = [(0.0, -0.05), (0.022, -0.05), (0.034, -0.035), (0.036, -0.012), (0.026, 0.004), (0.0, 0.008)]
            m.sweep(cap, [(x1, 0, top), (x0, 0, top)], (0, 0, 1), "hall_stone")
        foot = [(0.0, 0.0), (0.05, 0.0), (0.046, 0.02), (0.03, 0.045), (0.024, 0.12), (0.0, 0.125)]
        m.sweep(foot, [(x1, 0, 0), (x0, 0, 0)], (0, 0, 1), "hall_stone")


def cornice(m: ArchModule, x0: float, x1: float, seed: int, z: float = HALL_H) -> None:
    """The plaster cornice, run in lengths with bites out of its projecting edge where pieces have dropped."""
    steps = max(2, round((x1 - x0) / 0.06))
    import bmesh

    part = bmesh.new()
    rings = []
    for i in range(steps + 1):
        x = x0 + (x1 - x0) * i / steps
        lost = max(0.0, fbm(x * 1.7 + 31.0 * seed, 2.5, seed + 9, 3) - 0.60) * 5.0
        lost = min(1.0, lost) if 0 < i < steps else 0.0
        ring = []
        for off, drop in CORNICE:
            grit = 0.03 * lost * (noise2(x * 23, (off + drop) * 40, seed + 4) - 0.5) if off > 0 else 0.0
            keep = 1.0 - lost * min(1.0, off / 0.12) * 0.8
            ring.append(part.verts.new((x, off * keep + grit, z + drop)))
        rings.append(ring)
    for a, b in itertools.pairwise(rings):
        for k in range(len(CORNICE)):
            j = (k + 1) % len(CORNICE)
            part.faces.new([a[k], a[j], b[j], b[k]])
    part.faces.new(rings[0])
    part.faces.new(rings[-1])
    bmesh.ops.recalc_face_normals(part, faces=part.faces[:])
    m.add(part, "hall_stone", smooth=True)


def steel_window(
    m: ArchModule,
    w: float,
    sill: float,
    spring: float,
    columns: int,
    row_h: float,
    rng: random.Random,
    missing: float = 0.16,
) -> None:
    """A steel window in a round-headed opening: a deep outer frame, two heavy mullions, slender T-section glazing
    bars, a fan of radial bars round a hub in the head, a pivoted light standing open, putty-set panes with some
    gone and some broken to shards."""
    y = FRAME_Y
    frame_profile = [(-0.03, -0.03), (0.0, -0.03), (0.0, 0.045), (-0.018, 0.045), (-0.018, 0.012), (-0.03, 0.012)]
    path = arch_path(w - 0.004, sill, spring, y)
    m.sweep(frame_profile, path, (0, 1, 0), "hall_iron", smooth=False)
    m.box((-w, y - 0.03, sill), (w, y + 0.045, sill + 0.035), "hall_iron")

    def bar(a: Point2, b: Point2, width: float, depth: float) -> None:
        length = math.hypot(b[0] - a[0], b[1] - a[1])
        turn = Matrix.Rotation(-math.atan2(b[1] - a[1], b[0] - a[0]), 4, "Y")
        place = Matrix.Translation(((a[0] + b[0]) / 2, y, (a[1] + b[1]) / 2)) @ turn
        m.box((-length / 2, -0.006, -width / 2), (length / 2, 0.006, width / 2), "hall_iron", transform=place)
        m.box((-length / 2, 0.006, -0.004), (length / 2, depth, 0.004), "hall_iron", transform=place)

    xs = [-w + 2 * w * i / columns for i in range(columns + 1)]
    rows = max(2, round((spring - sill) / row_h))
    zs = [sill + (spring - sill) * i / rows for i in range(rows + 1)]
    heavy = {round(columns / 3), columns - round(columns / 3)}
    for i, x in enumerate(xs[1:-1], start=1):
        thick = i in heavy
        bar((x, sill), (x, spring), 0.055 if thick else 0.024, 0.06 if thick else 0.03)
    for k, z in enumerate(zs[1:], start=1):
        thick = k == rows
        bar((-w, z), (w, z), 0.06 if thick else 0.024, 0.06 if thick else 0.03)
    # The head: a hub, an inner and a middle ring, radial bars.
    hub, middle = w * 0.24, w * 0.64
    for radius, width in ((hub, 0.035), (middle, 0.026)):
        ring = [(radius * math.cos(math.pi * i / 20), spring + radius * math.sin(math.pi * i / 20)) for i in range(21)]
        for a, b in itertools.pairwise(ring):
            bar(a, b, width, 0.035)
    rays = 10
    for i in range(1, rays):
        t = math.pi * i / rays
        c, s = math.cos(t), math.sin(t)
        bar((hub * c, spring + hub * s), (w * c, spring + w * s), 0.024, 0.03)

    def pane(outline: list[Point2]) -> None:
        roll = rng.random()
        if roll < missing:
            return
        cu, cv = (sum(p[k] for p in outline) / len(outline) for k in (0, 1))
        if roll < missing + 0.14:  # broken: shards left in the putty round a hole
            hole_u, hole_v = cu + rng.uniform(-0.06, 0.06), cv + rng.uniform(-0.06, 0.06)
            for a, b in itertools.pairwise([*outline, outline[0]]):
                reach = rng.uniform(0.35, 0.8)
                if rng.random() < 0.25:
                    continue
                tip = (
                    (a[0] + b[0]) / 2 + (hole_u - (a[0] + b[0]) / 2) * reach,
                    (a[1] + b[1]) / 2 + (hole_v - (a[1] + b[1]) / 2) * reach,
                )
                flat(  # one shard along this side
                    [a, b, tip]
                )
            return
        flat(outline)

    def flat(outline: list[Point2]) -> None:
        import bmesh

        part = bmesh.new()
        part.faces.new([part.verts.new((u, y + 0.008, v)) for u, v in outline])
        m.add(part, "glass")

    open_light = (rng.randrange(columns), rng.randrange(rows))
    for i, k in itertools.product(range(columns), range(rows)):
        if (i, k) == open_light:
            # A top-hung light left ajar: its own frame, tipped into the room.
            x0, x1, z0, z1 = xs[i], xs[i + 1], zs[k], zs[k + 1]
            tip = Matrix.Translation((0, y + 0.02, z1)) @ Matrix.Rotation(math.radians(24), 4, "X")
            for lo, hi in (
                ((x0, 0, z0 - z1), (x0 + 0.02, 0.025, 0)),
                ((x1 - 0.02, 0, z0 - z1), (x1, 0.025, 0)),
                ((x0, 0, z0 - z1), (x1, 0.025, z0 - z1 + 0.02)),
                ((x0, 0, -0.02), (x1, 0.025, 0)),
            ):
                m.box(lo, hi, "hall_iron", transform=tip)
            m.box((x0, 0.01, z0 - z1), (x1, 0.013, 0), "glass", transform=tip)
            continue
        pane(rect(xs[i], zs[k], xs[i + 1], zs[k + 1]))
    for i in range(rays):
        t0, t1 = math.pi * i / rays, math.pi * (i + 1) / rays
        for r0, r1 in ((hub, middle), (middle, w)):
            steps = [t0, (t0 + t1) / 2, t1]
            pane(
                [(r0 * math.cos(t), spring + r0 * math.sin(t)) for t in reversed(steps)]
                + [(r1 * math.cos(t), spring + r1 * math.sin(t)) for t in steps]
            )
    fan = [(hub * math.cos(math.pi * i / 8), spring + hub * math.sin(math.pi * i / 8)) for i in range(9)]
    pane(fan)


def surround(m: ArchModule, w: float, sill: float, spring: float, seed: int, keystone: bool = True) -> None:
    """The moulded architrave round an arch, its keystone and impost blocks, and a deep stone sill on brackets."""
    path = arch_path(w, sill, spring, 0.0)
    m.sweep([(-a, b) for a, b in ARCHITRAVE], path, (0, 1, 0), "hall_stone", smooth=False)
    for side in (-1, 1):
        x = side * (w + 0.1)
        m.worn_box((x - 0.13, -0.02, spring - 0.1), (x + 0.13, 0.09, spring + 0.1), "hall_stone", seed=seed + side)
    if keystone:
        top = spring + w
        for k, (half, out) in enumerate(((0.11, 0.10), (0.085, 0.13))):
            m.worn_box(
                (-half, -0.02, top - 0.04 + 0.05 * k),
                (half, out, top + 0.36 - 0.05 * k),
                "hall_stone",
                seed=seed + 7 + k,
            )
    m.worn_box(
        (-w - 0.3, FRAME_Y - 0.02, sill - 0.09),
        (w + 0.3, 0.12, sill),
        "hall_stone",
        radius=0.02,
        chip=0.03,
        seed=seed + 11,
    )


def window_bay(name: str, seed: int, amount: float) -> ArchModule:
    """The great window: 2.8 m wide and 5.2 m high in a 4 m bay."""
    m = ArchModule(name)
    half, w, sill, spring = BAY / 2, WINDOW_W, WINDOW_SILL, WINDOW_SPRING
    opening = arch_outline(w, sill, spring, 28)
    masonry(m, [opening], half, 0.0, HALL_H)
    corners = ((-w, spring + 0.9), (w, spring + 0.9), (-w - 0.3, DADO_H + 0.2), (w + 0.3, DADO_H + 0.4))
    loss = damage(seed, amount, half, corners)
    # The coat stops at the dado, so its outline runs along the dado, over the arch and on.
    outline = [
        (-half, DADO_H),
        (-w - 0.1, DADO_H),
        *arch_ccw(w + 0.1, spring),
        (w + 0.1, DADO_H),
        (half, DADO_H),
        (half, HALL_H),
        (-half, HALL_H),
    ]
    m.coat(outline, [], loss, wall_frame(), COAT, seed=seed)
    reveal(m, opening)
    dado(m, [(-half, -w - 0.2, DADO_H), (w + 0.2, half, DADO_H), (-w - 0.2, w + 0.2, sill - 0.09)])
    surround(m, w, sill, spring, seed)
    cornice(m, -half, half, seed)
    steel_window(m, w, sill, spring, 6, 0.54, random.Random(seed))
    m.colliders += [
        ((-half, -WALL_T, 0), (-w, 0, HALL_H)),
        ((w, -WALL_T, 0), (half, 0, HALL_H)),
        ((-w, -WALL_T, 0), (w, 0, sill)),
        ((-w, FRAME_Y - 0.03, sill), (w, FRAME_Y + 0.03, spring + w)),
        ((-w, -WALL_T, spring + w), (w, 0, HALL_H)),
    ]
    return m


def arch_ccw(w: float, spring: float, steps: int = 28) -> list[Point2]:
    """The arch from its left springing over the crown to its right."""
    return [
        (w * math.cos(math.pi - math.pi * i / steps), spring + w * math.sin(math.pi - math.pi * i / steps))
        for i in range(steps + 1)
    ]


def blind_bay(name: str, seed: int, amount: float, width: float = BAY) -> ArchModule:
    """A solid bay: tiled dado, plaster, cornice."""
    m = ArchModule(name)
    half = width / 2
    masonry(m, [], half, 0.0, HALL_H)
    m.coat(rect(-half, DADO_H, half, HALL_H), [], damage(seed, amount, half), wall_frame(), COAT, seed=seed)
    dado(m, [(-half, half, DADO_H)])
    cornice(m, -half, half, seed)
    m.colliders.append(((-half, -WALL_T, 0), (half, 0, HALL_H)))
    return m


def clerestory_bay(name: str, seed: int, amount: float) -> ArchModule:
    """A solid lower wall for the side with a gallery, and an arched window above the gallery's floor."""
    m = ArchModule(name)
    half, w, sill, spring = BAY / 2, CLERE_W, CLERE_SILL, CLERE_SPRING
    opening = arch_outline(w, sill, spring, 20)
    masonry(m, [opening], half, 0.0, HALL_H)
    hole = arch_outline(w + 0.1, sill - 0.04, spring, 20)
    corners = ((-w, sill), (w, sill), (0.3, 3.0))
    m.coat(
        rect(-half, DADO_H, half, HALL_H), [hole], damage(seed, amount, half, corners), wall_frame(), COAT, seed=seed
    )
    reveal(m, opening)
    dado(m, [(-half, half, DADO_H)])
    surround(m, w, sill, spring, seed, keystone=False)
    cornice(m, -half, half, seed)
    steel_window(m, w, sill, spring, 4, 0.46, random.Random(seed))
    m.colliders.append(((-half, -WALL_T, 0), (half, 0, HALL_H)))
    return m


def doorway_bay(name: str, seed: int, amount: float, offset: float = -1.0) -> ArchModule:
    """A solid bay with a framed doorway (1.2 x 2.2 m) ``offset`` from its middle, finished on both sides: the passage
    behind it (2 m wide, 4 m high) sees tile, plaster and a moulded frame too. The wall is 0.3 m thick here."""
    m = ArchModule(name)
    half, thick = BAY / 2, 0.3
    w, head = 0.6, 2.2
    x0, x1 = offset - w, offset + w
    outline = [(-half, 0.0), (x0, 0.0), (x0, head), (x1, head), (x1, 0.0), (half, 0.0), (half, HALL_H), (-half, HALL_H)]
    back = Matrix(((-1, 0, 0, 0), (0, 0, -1, -thick), (0, 1, 0, 0), (0, 0, 0, 1)))
    m.sheet(outline, [], wall_frame(-COAT), "hall_brick")
    m.sheet([(-u, v) for u, v in reversed(outline)], [], back, "hall_brick")
    for u in (-half, half):
        m.box((min(u, u * 0.9995), -thick, 0), (max(u, u * 0.9995), -COAT, HALL_H), "hall_brick")
    # Lining of the opening, and the walkable threshold (floors stop at the wall's faces).
    m.box((x0 - 0.02, -thick - 0.01, 0), (x0 + 0.03, 0.01, head), "hall_iron", bevel=0.004)
    m.box((x1 - 0.03, -thick - 0.01, 0), (x1 + 0.02, 0.01, head), "hall_iron", bevel=0.004)
    m.box((x0 - 0.02, -thick - 0.01, head - 0.03), (x1 + 0.02, 0.01, head + 0.02), "hall_iron", bevel=0.004)
    m.box((x0, -thick, -0.2), (x1, 0, 0), "hall_stone", collide=True)
    upper = [
        (-half, DADO_H),
        (x0, DADO_H),
        (x0, head),
        (x1, head),
        (x1, DADO_H),
        (half, DADO_H),
        (half, HALL_H),
        (-half, HALL_H),
    ]
    m.coat(upper, [], damage(seed, amount, half, ((x1 + 0.4, head + 0.3),)), wall_frame(), COAT, seed=seed)
    dado(m, [(-half, x0 - 0.16, DADO_H), (x1 + 0.16, half, DADO_H)])
    cornice(m, -half, half, seed)
    section = [
        (0.0, -0.03),
        (0.0, 0.02),
        (0.03, 0.035),
        (0.05, 0.022),
        (0.12, 0.028),
        (0.135, 0.05),
        (0.17, 0.05),
        (0.17, -0.03),
    ]
    path = [(x1, 0, 0), (x1, 0, head), (x0, 0, head), (x0, 0, 0)]
    m.sweep([(-a, b) for a, b in section], path, (0, 1, 0), "hall_joinery", smooth=False)
    m.worn_box((x0 - 0.24, -0.02, head + 0.17), (x1 + 0.24, 0.12, head + 0.23), "hall_stone", chip=0.02, seed=seed + 5)
    # The passage's side: seen from the passage, u runs the other way.
    far = -thick
    m.sweep(section, [(x, far, z) for x, _, z in path], (0, -1, 0), "hall_joinery", smooth=False)
    lo, hi = offset - 1.0, offset + 1.0
    m.worn_box(
        (x0 - 0.24, far - 0.12, head + 0.17),
        (x1 + 0.24, far + 0.02, head + 0.23),
        "hall_stone",
        chip=0.02,
        seed=seed + 6,
    )
    for a, b in ((lo, x0 - 0.16), (x1 + 0.16, hi)):
        m.box((a, far - TILE_PROUD, 0), (b, far + 0.05, DADO_H), "tile_wall")
        m.box((a, far - 0.035, DADO_H - 0.05), (b, far + 0.02, DADO_H + 0.008), "hall_stone", bevel=0.012)
    over = [
        (-hi, DADO_H),
        (-x1, DADO_H),
        (-x1, head),
        (-x0, head),
        (-x0, DADO_H),
        (-lo, DADO_H),
        (-lo, 4.0),
        (-hi, 4.0),
    ]
    proud = back @ Matrix.Translation((0, 0, COAT))
    m.coat(over, [], lambda u, v: fbm(u * 1.3 + 4, v * 1.3, seed + 60) - 0.60, proud, COAT * 0.95, seed=seed)
    m.colliders += [
        ((-half, -thick, 0), (x0, 0, HALL_H)),
        ((x1, -thick, 0), (half, 0, HALL_H)),
        ((x0, -thick, head), (x1, 0, HALL_H)),
    ]
    return m


def gable(name: str, seed: int, amount: float) -> ArchModule:
    """The end wall inside the vault, from the cornice up: the same plaster and brick as the bays below. Origin at
    the springing line."""
    m = ArchModule(name)
    r, cz = pool_kit.VAULT_R + 0.08, pool_kit.VAULT_CZ
    reach = 6.4
    arc = [(-reach + 2 * reach * i / 40, cz + math.sqrt(r * r - (reach - 2 * reach * i / 40) ** 2)) for i in range(41)]
    outline = [(-reach, -0.0), (reach, -0.0), *reversed([(x, max(z, 0.02)) for x, z in arc])]
    m.sheet(outline, [], wall_frame(-COAT), "hall_brick")
    m.sheet(outline, [], Matrix(((1, 0, 0, 0), (0, 0, -1, -WALL_T), (0, 1, 0, 0), (0, 0, 0, 1))), "hall_brick")
    flat = damage(seed, amount, 7.0)

    def loss(u: float, v: float) -> float:
        # High up is dry, except in a band under the leaking roof.
        under_roof = max(0.0, 1.0 - (cz + math.sqrt(r * r - min(u * u, 40.0)) - v) / 0.8)
        return flat(u, 3.6 + v * 0.4) + 0.12 * under_roof

    m.coat(outline, [], loss, wall_frame(), COAT, cell=0.06, seed=seed)
    m.colliders.append(((-6.15, -WALL_T, 0), (6.15, 0, 3.0)))
    return m


def pier(name: str, seed: int) -> ArchModule:
    """The engaged pier between bays: a stone plinth, a reeded shaft standing 18 cm proud, a stepped capital with a
    bracket that carries the roof's arch."""
    m = ArchModule(name)
    m.worn_box((-0.36, -0.02, 0.0), (0.36, 0.30, 0.34), "hall_stone", radius=0.02, chip=0.045, seed=seed)
    m.worn_box((-0.32, -0.02, 0.34), (0.32, 0.26, 0.46), "hall_stone", radius=0.03, chip=0.03, seed=seed + 1)
    # The shaft's section, reeded: five rounds between square corners.
    top, out, half = HALL_H - 0.95, 0.20, 0.27
    outline: list[Point2] = [(-half, 0.0), (-half, out)]
    reeds, span = 5, 2 * (half - 0.05)
    for r in range(reeds):
        cx = -half + 0.05 + span * (r + 0.5) / reeds
        radius = span / reeds / 2 - 0.004
        outline += [
            (cx - radius * math.cos(math.pi * i / 6), out - 0.012 + radius * 0.75 * math.sin(math.pi * i / 6))
            for i in range(7)
        ]
    outline += [(half, out), (half, 0.0)]
    import bmesh

    part = bmesh.new()
    zs = [0.46 + (top - 0.46) * i / 60 for i in range(61)]
    rings = []
    for z in zs:
        ring = []
        for x, y in outline:
            corner = abs(abs(x) - half) < 1e-6 and y > 0.01
            bite = max(
                0.0,
                noise2(z * 3.3 + (5 if x > 0 else 0), 1.5, seed + 2) * 0.6
                + noise2(z * 13, 9.1 if x > 0 else 2.2, seed + 3) * 0.4
                - 0.62,
            ) * (0.32 if corner else 0.0)
            ring.append(part.verts.new((x - math.copysign(bite, x), y - bite * 0.8 if y > 0.01 else y, z)))
        rings.append(ring)
    for a, b in itertools.pairwise(rings):
        for k in range(len(outline) - 1):
            part.faces.new([a[k], a[k + 1], b[k + 1], b[k]])
    bmesh.ops.recalc_face_normals(part, faces=part.faces[:])
    m.add(part, "hall_stone", smooth=True)
    for k, (half_w, depth, z0, z1) in enumerate(
        (
            (0.31, 0.25, top, top + 0.07),
            (0.28, 0.22, top + 0.07, top + 0.2),
            (0.33, 0.29, top + 0.2, top + 0.32),
            (0.39, 0.36, top + 0.32, top + 0.44),
            (0.45, 0.42, top + 0.44, HALL_H - 0.44),
        )
    ):
        m.worn_box((-half_w, -0.02, z0), (half_w, depth, z1), "hall_stone", radius=0.015, chip=0.03, seed=seed + 4 + k)
    m.worn_box(
        (-0.45, -0.02, HALL_H - 0.44), (0.45, 0.46, HALL_H), "hall_stone", radius=0.015, chip=0.04, seed=seed + 12
    )
    m.colliders.append(((-0.36, 0, 0), (0.36, 0.3, HALL_H)))
    return m


def build_modules(seed: int) -> list[ArchModule]:
    return [
        window_bay("hall_window_a", seed + 1, 0.03),
        window_bay("hall_window_b", seed + 2, 0.07),
        window_bay("hall_window_c", seed + 3, 0.05),
        clerestory_bay("hall_clerestory_a", seed + 11, 0.05),
        clerestory_bay("hall_clerestory_b", seed + 12, 0.08),
        blind_bay("hall_blind_4_a", seed + 21, 0.05),
        blind_bay("hall_blind_4_b", seed + 22, 0.09),
        doorway_bay("hall_doorway_4", seed + 23, 0.07),
        gable("hall_gable_a", seed + 25, 0.05),
        gable("hall_gable_b", seed + 26, 0.08),
        pier("hall_pier_a", seed + 31),
        pier("hall_pier_b", seed + 32),
    ]


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=(__doc__ or "").splitlines()[0])
    parser.add_argument("--out", type=Path, required=True, help="directory for the .glb files")
    parser.add_argument("--blend", type=Path, help="also save the editable source here")
    parser.add_argument("--seed", type=int, default=7)
    args = parser.parse_args(argv)
    export_kit(build_modules(args.seed), args.out, args.blend)
    return 0


if __name__ == "__main__":
    own = sys.argv[sys.argv.index("--") + 1 :] if "--" in sys.argv else sys.argv[1:]
    sys.exit(main(own))
