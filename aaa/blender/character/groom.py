"""Grows strands on a head and writes them as .hair files for the AaaHair node (its header describes the format).

On a scanned person the photo shows the hairline, the beard's edge and the grey in it, so the strands stand where the
real ones did, with that colour. A made-up person's hair is cut as their settings say (hairdo.py combs it).
Kit space in, metres out.
"""

from __future__ import annotations

import struct
from collections.abc import Callable, Iterator
from dataclasses import dataclass
from pathlib import Path

import haircut
import hairdo
import ict_face
import neck
import numpy as np
import person_skin
import skin_maps
from person import Person
from PIL import Image
from scipy.interpolate import LinearNDInterpolator
from scipy.spatial import cKDTree
from skin_maps import Atlas, Noise, Regions, near, smooth

POINTS = 6
LASH = 0.00008  # metres: a bare lash is this thick at its root
# Hairs finer than a pixel are drawn a pixel wide, where a black one is a stroke of ink: these take a share of the
# skin's colour.
BROW_SKIN = 0.06
STUBBLE_SKIN = 0.45
_GREY = np.array([0.50, 0.47, 0.43])


@dataclass
class Strands:
    points: np.ndarray  # (n, POINTS, 3), centimetres in kit space
    normals: np.ndarray
    colours: np.ndarray  # linear
    # Where on the head each strand belongs, if not where it starts: hair in a plait goes with the plait's root.
    stands: np.ndarray | None = None
    skin: np.ndarray | None = None  # the skin's normals there, if not ``normals``: a plait's hair has the plait's own
    # Of plaits: their lines, and for each strand which of them and from where to where on it; -1 for loose hair.
    lines: np.ndarray | None = None
    follows: np.ndarray | None = None
    tie: tuple[np.ndarray, float] | None = None  # where hair is tied, and the size of the bun there, 0 for none

    @property
    def held(self) -> np.ndarray:
        return self.points[:, 0] if self.stands is None else self.stands

    def __add__(self, other: Strands) -> Strands:
        return Strands(
            *(np.concatenate([getattr(self, k), getattr(other, k)]) for k in ("points", "normals", "colours"))
        )


@dataclass
class Skin:
    """One atlas of the head as places hair can grow from."""

    atlas: Atlas
    colour: np.ndarray  # linear albedo
    hair: np.ndarray | None = None  # where a photo shows hair, 0 to 1; None without a photo

    def roots(self, per_cm2: np.ndarray, rng: np.random.Generator) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
        """Position, normal and skin colour of roots scattered with the given density (per square centimetre, per
        texel).
        """
        across, down = skin_maps._texel_size(self.atlas.position)
        chance = per_cm2 * across * down * self.atlas.covered
        whole = np.floor(chance).astype(np.int32)
        counts = whole + (rng.random(chance.shape) < (chance - whole))
        rows, cols = np.nonzero(counts)
        reps = counts[rows, cols]
        at = (np.repeat(rows, reps), np.repeat(cols, reps))
        shift = rng.uniform(-0.5, 0.5, (len(at[0]), 2))
        position = self.atlas.position[at]
        position = (
            position
            + np.gradient(self.atlas.position, axis=0)[at] * shift[:, :1]
            + np.gradient(self.atlas.position, axis=1)[at] * shift[:, 1:]
        )
        return position, self.atlas.normal[at], self.colour[at]


def openness(
    points: np.ndarray, width: float, skin: tuple[np.ndarray, np.ndarray] | None = None, cell: float = 0.4
) -> np.ndarray:
    """The light that reaches each point through the hair about it, (n, points, 4).

    First its share from all round, 0 to 1, then where it comes from: from a lamp in direction d (glTF axes) about
    ``light[0] + light[1:] @ d`` gets here (the first two bands of spherical harmonics).

    ``points`` and ``cell`` in centimetres, ``width`` of a strand in metres. Hair is counted into cells; from each cell
    the hair on the way out is summed along the 26 ways out of it, and lets through what Beer and Lambert say.
    ``skin``: places on the head and their normals; what is under them lets nothing through."""
    low = points.min((0, 1)) - 1.5 * cell
    at = (points - low) / cell
    size = np.ceil(at.max((0, 1))).astype(int) + 3
    long = np.linalg.norm(np.diff(points, axis=1), axis=2)
    each = np.zeros(points.shape[:2])
    each[:, 1:] += 0.5 * long
    each[:, :-1] += 0.5 * long
    # A strand from the side hides pi / 4 of its width times its length, whichever way it lies.
    hides = each * width * 100.0 * np.pi / 4.0 / cell**3
    base = np.floor(at).astype(int)
    part = at - base
    thick = np.zeros(size)
    corners = [(i, j, k) for i in (0, 1) for j in (0, 1) for k in (0, 1)]

    def shares() -> Iterator[tuple[np.ndarray, np.ndarray]]:
        for corner in corners:
            spot = base + corner
            share = np.prod(np.where(corner, part, 1.0 - part), axis=2)
            yield np.ravel_multi_index(tuple(np.moveaxis(spot, 2, 0)), size), share

    for spot, share in shares():
        thick += np.bincount(spot.ravel(), (share * hides).ravel(), thick.size).reshape(size)
    if skin is not None:
        on, normals = skin
        # Over 3 cm, or the skin behind an ear, which faces back, would make the air beside the ear part of the head.
        some = slice(None, None, len(on) // 4000 + 1)
        about = cKDTree(on[some])
        broad = _unit(np.array([normals[some][near].mean(0) for near in about.query_ball_point(on[some], 3.0)]))
        normals = broad[about.query(on, workers=-1)[1]]
        middles = np.argwhere(np.ones(size, bool))
        centres = low + middles * cell
        away, root = cKDTree(on).query(centres, distance_upper_bound=2.5, workers=-1)
        near = np.isfinite(away)
        under = np.einsum("nx,nx->n", centres[near] - on[root[near]], normals[root[near]])
        # The head curves away from the plane at each place: what lies under that plane further off may be hair on it.
        curve = away[near] ** 2 / (2.0 * 6.0)
        head = np.zeros(size, bool)
        head[tuple(middles[near][under < -0.5 * cell - curve].T)] = True
        head[tuple(np.moveaxis(np.rint(at).astype(int), 2, 0))] = False  # where there is hair is no head
        thick[head] = 100.0
    through = np.zeros((4, *size))
    ways = [(i, j, k) for i in (-1, 0, 1) for j in (-1, 0, 1) for k in (-1, 0, 1) if (i, j, k) != (0, 0, 0)]
    for way in ways:
        step = cell * float(np.linalg.norm(way))
        passed, moved = 0.5 * thick, thick
        for _ in range(int(4.0 / step)):
            shifted = np.zeros(size)
            into = tuple(slice(max(-w, 0), n - max(w, 0)) for w, n in zip(way, size, strict=True))
            out_of = tuple(slice(max(w, 0), n - max(-w, 0)) for w, n in zip(way, size, strict=True))
            shifted[into] = moved[out_of]
            moved = shifted
            passed = passed + moved
        light = np.exp(-passed * step) / len(ways)
        through[0] += light
        for axis in range(3):
            through[axis + 1] += 3.0 * way[axis] / np.linalg.norm(way) * light
    flat = through.reshape(4, -1)
    return np.stack([np.asarray(sum(share * band[spot] for spot, share in shares())) for band in flat], -1)


def write(path: Path, strands: Strands, ties: np.ndarray, width: float = 0.0) -> None:
    """``ties``: the rig triangle each strand follows (its low byte in byte 3, its high byte in byte 7). ``width`` of a
    strand in metres: how much hair hides each point is worked out from it; 0 for hair that is too thin to hide any."""
    points = strands.points * 0.01
    low = points.min((0, 1))
    size = np.maximum(points.max((0, 1)) - low, 1e-6)
    head = np.zeros((len(points), 8), np.uint8)
    head[:, :3] = skin_maps._srgb(strands.colours)
    head[:, 3], head[:, 7] = ties & 255, ties >> 8
    head[:, 4:7] = (strands.normals * 127).round().astype(np.int8).view(np.uint8)
    body = ((points - low) / size * 65535 + 0.5).astype("<u2")
    light = (
        openness(strands.points, width, (strands.held, strands.normals if strands.skin is None else strands.skin))
        if width
        else np.tile([1.0, 0.0, 0.0, 0.0], (*points.shape[:2], 1))
    )
    lit = np.empty(light.shape, np.uint8)
    lit[..., 0] = light[..., 0] * 255 + 0.5
    lit[..., 1:] = (np.clip(light[..., 1:], -1.0, 1.0) * 127).round().astype(np.int8).view(np.uint8)
    path.write_bytes(
        b"AHR3"
        + struct.pack("<II6f", len(points), points.shape[1], *low, *size)
        + head.tobytes()
        + body.tobytes()
        + lit.tobytes()
    )


def read(path: Path) -> tuple[np.ndarray, np.ndarray, np.ndarray, np.ndarray]:
    """Points (metres, glTF axes), root normals, linear colours and rig triangles of a .hair file."""
    data = path.read_bytes()
    count, per, *bounds = struct.unpack_from("<II6f", data, 4)
    head = np.frombuffer(data, np.uint8, count * 8, 36).reshape(-1, 8)
    body = np.frombuffer(data, "<u2", count * per * 3, 36 + count * 8).reshape(count, per, 3)
    colour = head[:, :3] / 255.0
    linear = np.where(colour <= 0.04045, colour / 12.92, ((colour + 0.055) / 1.055) ** 2.4)
    points = body / 65535.0 * np.array(bounds[3:]) + np.array(bounds[:3])
    return points, head[:, 4:7].view(np.int8) / 127.0, linear, head[:, 3] + 256 * head[:, 7].astype(np.int64)


def _unit(v: np.ndarray) -> np.ndarray:
    return v / np.maximum(np.linalg.norm(v, axis=-1, keepdims=True), 1e-9)


def _tone(photo: np.ndarray, base: np.ndarray, share: float) -> np.ndarray:
    """Hair colour where the photo shows hair: its brightness times ``share``, its hue half way to the pigment's (the
    sky tints photos of hair).
    """
    luminance = np.array([0.2126, 0.7152, 0.0722])
    bright = (photo @ luminance)[:, None]
    return share * np.sqrt(photo * bright * base / (base @ luminance))


def _grow(
    root: np.ndarray,
    normal: np.ndarray,
    flow: np.ndarray,
    length: np.ndarray,
    lift: float,
    bend: float,
    curl: float,
    seed: int,
) -> np.ndarray:
    """Strands leaving the skin at ``lift`` (0 flat, 1 upright), leaning into ``flow`` by ``bend``, wavering by
    ``curl``.
    """
    rng = np.random.default_rng(seed)
    noise = Noise(seed)
    flow = _unit(flow - (flow * normal).sum(-1, keepdims=True) * normal)
    sideways = np.cross(normal, flow)
    # Neighbours lean the same way: hair falls in tufts, not one by one.
    tuft = np.stack([noise(root, 2.2, 3.0), noise(root, 2.2, 9.0)], -1) * 0.45 + rng.normal(0.0, 0.16, (len(root), 2))
    direction = _unit(normal * lift + flow * (1.0 - lift) + sideways * tuft[:, :1] + normal * 0.5 * tuft[:, 1:])
    points = [root - normal * 0.02]
    phase = rng.uniform(0.0, 2.0 * np.pi, len(root))
    step = (length / (POINTS - 1))[:, None]
    for i in range(1, POINTS):
        t = i / (POINTS - 1)
        direction = _unit(direction + flow * bend / POINTS + sideways * (curl * np.sin(phase + 5.0 * t))[:, None])
        # Never back into the head.
        inward = np.minimum((direction * normal).sum(-1, keepdims=True) - 0.04, 0.0)
        direction = _unit(direction - normal * inward)
        points.append(points[-1] + direction * step)
    return np.stack(points, 1)


def _pigment(
    count: int, base: np.ndarray, grey: np.ndarray | float, rng: np.random.Generator, varied: float = 0.28
) -> np.ndarray:
    """Hair colours around ``base`` (one, or one per strand); a ``grey`` share of the strands has lost its pigment."""
    colour = base * rng.lognormal(0.0, varied, (count, 1))
    white = rng.random(count) < grey
    colour[white] = _GREY * rng.uniform(0.6, 1.1, (white.sum(), 1))
    return np.clip(colour, 0.002, 0.9)


def grow(face: Skin, body: Skin, head: ict_face.Head, who: Person, join: neck.Neck | None = None) -> dict[str, Strands]:
    """``scalp``, ``beard``, ``brows``, ``lashes`` and ``fuzz`` for one head, without those the person has not. Hair
    lies on the shoulders that ``join`` knows."""
    if face.hair is not None:
        return _grow_scanned(face, body, head, who)
    return _grow_made_up(face, body, head, who, join)


def _grow_made_up(
    face: Skin, body: Skin, head: ict_face.Head, who: Person, join: neck.Neck | None
) -> dict[str, Strands]:
    """Hair as ``who`` describes it."""
    skull = hairdo.Skull(head.landmarks, head.vertices[:11248, 1].max())
    regions = Regions(head.landmarks)
    m = regions.marks
    base = np.array(who.hair_colour)
    skins = (face, body)
    surface = _surface(skins, join)
    streams = dict(
        zip(("scalp", "beard", "brows", "fuzz", "lashes"), np.random.default_rng(who.seed).spawn(5), strict=True)
    )

    def roots(
        per_cm2: float | Callable[[np.ndarray], np.ndarray],
        share: Callable[[np.ndarray], np.ndarray],
        rng: np.random.Generator,
    ) -> tuple[np.ndarray, np.ndarray]:
        """Roots and their normals over both atlases, kept with the chance ``share`` gives each place."""
        found = []
        for skin in skins:
            if callable(per_cm2):
                density = np.zeros(skin.atlas.covered.shape, np.float32)
                on = skin.atlas.covered
                density[on] = per_cm2(skin.atlas.position[on].astype(np.float64))
            else:
                density = np.full(skin.atlas.covered.shape, per_cm2, np.float32)
            at = skin.roots(density, rng)
            keep = rng.random(len(at[0])) < share(at[0])
            found.append([part[keep].astype(np.float64) for part in at[:2]])
        return tuple(np.concatenate(parts) for parts in zip(*found, strict=True))

    out: dict[str, Strands] = {}
    cut = haircut.load(who.hair_style)
    if cut.areas:
        rng = streams["scalp"]
        root, normal = roots(lambda p: hairdo.scalp_density(p, skull, who), lambda p: hairdo.growth(p, skull, who), rng)
        made = hairdo.comb_scalp(root, normal, skull, surface, who)
        # Grey starts at the temples. Locks differ a little, as the sun and age leave them.
        round_, up = skull.angles(made.roots)
        temple = smooth(95.0, 55.0, round_) * smooth(45.0, 20.0, up)
        colour = _pigment(len(round_), base, _share(who.grey, 0.5 * temple), rng, 0.12)
        colour *= rng.lognormal(0.0, 0.14 if cut.over_edge else 0.08, made.lock.max() + 1)[made.lock, None]
        out["scalp"] = Strands(made.points, made.normals, colour, made.roots, surface.above(made.roots)[1])
        out["scalp"].tie = made.tie
        if made.along is not None:
            loose = made.along[:, 0] < 0.0
            out["scalp"].lines = made.lines
            out["scalp"].follows = np.column_stack([np.where(loose, -1.0, made.lock), made.along])

    if who.beard > 0.0:
        rng = streams["beard"]
        root, normal = roots(
            260.0 if who.beard_shape == "stubble" else 140.0, lambda p: hairdo.beard_growth(p, skull, regions, who), rng
        )
        points = hairdo.comb_beard(root, normal, skull, surface, who, rng)
        chin = near(root, m[[8]], 4.5)
        # Beards are a little redder than the hair and turn grey first, the chin before the rest.
        colour = _pigment(len(root), base * [1.35, 1.1, 1.0], _share(who.grey, 0.25 + 0.5 * chin), rng)
        if who.beard_shape == "stubble":
            colour += STUBBLE_SKIN * (0.6 * np.exp(person_skin.tone(np.array(who.melanin))) - colour)
        out["beard"] = Strands(points, normal, colour)

    if who.brows > 0.0:
        rng = streams["brows"]
        lines = brow_lines(regions, who)
        brow_mid = np.mean([line[30] for line in lines], axis=0)
        root, normal = roots(
            lambda p: np.where(np.linalg.norm(p - brow_mid, axis=1) < 8.5, 620.0, 0.0).astype(np.float32),
            lambda p: _brow_growth(p, lines, who),
            rng,
        )
        points = _comb_brows(root, normal, lines, surface, who, rng)
        # Brows are darker than the hair, which the sun bleaches, and less red; those of blond people are brown.
        fair = float(smooth(0.05, 0.16, base[0]))
        dark = base * ((1.0 - fair) * 0.75 * np.array([0.85, 1.0, 1.05]) + fair * np.array([0.42, 0.40, 0.42]))
        colour = _pigment(len(root), dark, 0.6 * who.grey**2, rng)
        colour += BROW_SKIN * (0.5 * np.exp(person_skin.tone(np.array(who.melanin))) - colour)
        out["brows"] = Strands(points, normal, colour)

    rng = streams["fuzz"]
    lids = np.array(regions.eyes())
    front = skull.middle[2] - 1.0

    def down(p: np.ndarray) -> np.ndarray:
        bare = 1.0 - smooth(0.0, 0.3, near(p, lids, 1.7))
        return bare * (1.0 - regions.lips(p[:, None])[:, 0]) * (p[:, 1] > m[8, 1] - 5.0) * (p[:, 2] > front)

    root, normal = roots(24.0, down, rng)
    flow = np.stack([0.7 * np.sign(root[:, 0]), -np.ones(len(root)), -0.4 * np.ones(len(root))], -1)
    points = _grow(root, normal, flow, rng.uniform(0.05, 0.14, len(root)), 0.35, 0.6, 0.08, who.seed + 4)
    # Down is nearly clear: it takes its colour from the skin and a little from the hair.
    tint = 0.5 * np.array([0.62, 0.50, 0.38]) + 0.5 * np.sqrt(base)
    tint = tint + (np.array([0.10, 0.065, 0.045]) - tint) * smooth(0.25, 0.95, np.array(who.melanin))
    out["fuzz"] = Strands(hairdo.resample(points, 4), normal, tint * rng.uniform(0.7, 1.1, (len(root), 1)))
    out["lashes"] = _lashes(head, np.minimum(base, 0.05), streams["lashes"], who.makeup)
    return out


def widths(who: Person) -> dict[str, float]:
    """Root thickness of each groom's strands in metres, where it is not the usual one."""
    # Fewer strands than on a real head, a little thicker each.
    stubble = who.beard_shape == "stubble"
    return {
        "scalp": haircut.load(who.hair_style).width,
        "beard": 0.00013 if stubble else 0.00011,
        "brows": 0.00008,
        **({"lashes": LASH * (1.0 + 0.15 * who.makeup)} if who.makeup else {}),
    }


def scatter(who: Person) -> dict[str, float]:
    """Share of the light each groom's strands pass on to each other, where it is not the usual one."""
    # Twice as much on the scalp, where it goes forward (`forward` in head.json) and little of it comes back.
    return {"scalp": 2.0, "beard": round(float(np.interp(who.beard_length, [0.4, 1.5], [0.3, 1.0])), 3)}


def dull_scalp(surface: np.ndarray, atlas: Atlas, landmarks: np.ndarray, top: float, who: Person) -> np.ndarray:
    """The skin's surface map (roughness, oil, cavity) under hair: no light gets in there to shine back out."""
    if not haircut.load(who.hair_style).areas:
        return surface
    step = max(1, surface.shape[0] // 1024)
    p = atlas.position[::step, ::step].astype(np.float64)
    cover = hairdo.cover(p.reshape(-1, 3), hairdo.Skull(landmarks, top), who).reshape(p.shape[:2])
    shown = Image.fromarray((1.0 - cover).astype(np.float32))
    out = surface.copy()
    out[..., 1:] = np.round(
        surface[..., 1:] * np.asarray(shown.resize(surface.shape[1::-1], Image.Resampling.BILINEAR))[..., None]
    )
    return out


def shade_scalp(albedo: np.ndarray, atlas: Atlas, landmarks: np.ndarray, top: float, who: Person) -> np.ndarray:
    """Skin (8-bit sRGB) as it shows through hair: darker from the hairs' own roots in it and from the shade under them.
    ``top`` is the height of the crown."""
    skull = hairdo.Skull(landmarks, top)
    step = max(1, albedo.shape[0] // 1024)
    p = atlas.position[::step, ::step].astype(np.float64)
    cover = np.zeros(p.shape[:2]).ravel()
    if haircut.load(who.hair_style).areas:
        cover = hairdo.cover(p.reshape(-1, 3), skull, who)
    if who.beard > 0.0:
        beard = hairdo.beard_growth(p.reshape(-1, 3), skull, Regions(landmarks), who, lips=(0.45, 0.10))
        # A beard hides the skin the more the longer it is.
        cover = np.maximum(cover, float(np.interp(who.beard_length, [0.1, 0.5], [0.72, 0.95])) * beard)
    if who.brows > 0.0:
        brows = _brow_growth(p.reshape(-1, 3), brow_lines(Regions(landmarks), who), who)
        cover = np.maximum(cover, 0.8 * np.sqrt(brows) * brows)
    cover = Image.fromarray(cover.reshape(p.shape[:2]).astype(np.float32))
    cover = np.asarray(cover.resize(albedo.shape[1::-1], Image.Resampling.BILINEAR))[..., None]
    skin = (albedo / 255.0).astype(np.float32) ** 2.2
    grey = _GREY * who.grey + np.array(who.hair_colour) * (1.0 - who.grey)
    # Out of the sun and with less blood in it, a scalp is greyer than the face.
    pale = (skin @ np.array([0.2126, 0.7152, 0.0722], np.float32))[..., None] * np.array([1.12, 0.98, 0.86], np.float32)
    under = (0.45 * skin + 0.55 * pale) * (0.55 * (0.35 + 0.65 * np.sqrt(grey))).astype(np.float32)
    # Bare skin keeps its exact bytes.
    return np.where(cover > 0.001, skin_maps._srgb(skin + (under - skin) * cover), albedo)


def _surface(skins: tuple[Skin, ...], join: neck.Neck | None = None) -> hairdo.Surface:
    """The skin at about 1.5 mm, whatever the size of the atlases, and the body's shoulders for the head's own."""
    points, normals = [], []
    for skin in skins:
        step = max(1, skin.atlas.covered.shape[0] // 256)
        on = skin.atlas.covered[::step, ::step]
        points.append(skin.atlas.position[::step, ::step][on])
        normals.append(skin.atlas.normal[::step, ::step][on])
    if join is not None and join.shoulders is not None:
        stays = [join.place(p)[0] > 0.0 for p in points]
        points = [p[on] for p, on in zip(points, stays, strict=True)] + [join.shoulders[0]]
        normals = [n[on] for n, on in zip(normals, stays, strict=True)] + [join.shoulders[1]]
    return hairdo.Surface(np.concatenate(points).astype(np.float64), np.concatenate(normals).astype(np.float64))


def _share(grey: float, sooner: np.ndarray) -> np.ndarray:
    """Share of grey hairs where grey comes ``sooner`` (0 to 1) than on the rest of the head."""
    return 1.0 - (1.0 - grey) ** (1.0 + 3.0 * sooner)


def brow_lines(regions: Regions, who: Person) -> list[np.ndarray]:
    """The brows' lines: over a strong ridge they lie lower and run straighter than the kit's arch."""
    out = []
    for line in regions.brows():
        t = np.linspace(0.0, 1.0, len(line))[:, None]
        straight = line[0] + (line[-1] - line[0] + [0.0, 0.25, 0.0]) * t
        line = line + 0.45 * who.brow_ridge * (straight - line) * [0.0, 1.0, 0.0]
        out.append(line - [0.0, 0.12 * who.brow_ridge, 0.0])
    return out


def _brow_growth(p: np.ndarray, lines: list[np.ndarray], who: Person) -> np.ndarray:
    """0 to 1: a brow is square and thin by the nose, fullest a third along and runs out to a point."""
    out = np.zeros(len(p))
    noise = Noise(who.seed + 17)
    for line in lines:
        close = np.nonzero(np.linalg.norm(p - line[30], axis=1) < 4.5)[0]
        if not len(close):
            continue
        along, across, _ = _along_brow(p[close], line)
        half = (0.27 + 0.24 * who.brows) * np.interp(
            along, [-0.1, 0.0, 0.3, 0.6, 1.0, 1.08], [0.9, 1, 1, 0.8, 0.35, 0.2]
        )
        edge = np.abs(across) + 0.10 * noise(p[close], 3.0) + 0.07 * noise(p[close], 9.0)
        grows = smooth(1.20, 0.35, edge / half) * smooth(-0.10, 0.10, along + 0.05 * noise(p[close], 2.4))
        grows *= smooth(1.10, 0.92, along) * np.interp(along, [0.0, 0.25, 0.7, 1.0], [0.55, 1.0, 0.95, 0.6])
        out[close] = np.maximum(out[close], grows)
    return out * (0.25 + 0.75 * who.brows)


def _along_brow(p: np.ndarray, line: np.ndarray) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    """Where points are on a brow: 0 by the nose to 1 at the tail (and past both ends), centimetres above its line, and
    the line's direction there."""
    line = line + np.array([0.0, -0.25, 0.0])
    forward = _unit(np.gradient(line, axis=0))
    index = np.linalg.norm(p[:, None] - line[None], axis=-1).argmin(1)
    off = p - line[index]
    along = (
        index / (len(line) - 1) + (off * forward[index]).sum(1) / np.linalg.norm(np.diff(line, axis=0), axis=1).sum()
    )
    up = _unit(np.array([0.0, 1.0, 0.0]) - forward * forward[:, 1:2])
    return along, (off * up[index]).sum(1), forward[index]


def _comb_brows(
    root: np.ndarray, normal: np.ndarray, lines: list[np.ndarray], surface: hairdo.Surface, who: Person,
    rng: np.random.Generator,
) -> np.ndarray:  # fmt: skip
    """Up by the nose, then fanning out along the brow; hairs from above and below meet on its line."""
    side = (root[:, 0] > (lines[0][0, 0] + lines[1][0, 0]) / 2.0).astype(int)
    flow = np.zeros_like(root)
    along, across = np.zeros(len(root)), np.zeros(len(root))
    for i, line in enumerate(lines):
        mine = side == i
        along[mine], across[mine], forward = _along_brow(root[mine], line)
        upright = np.interp(along[mine], [-0.05, 0.12, 0.35, 1.0], [1.5, 0.8, 0.25, 0.0])
        meet = -1.3 * across[mine] * smooth(0.0, 0.3, along[mine])
        flow[mine] = forward + np.array([0.0, 1.0, 0.0]) * (upright + meet)[:, None]
    length = np.interp(along, [0.0, 0.3, 1.0], [0.60, 0.85, 0.55]) * rng.uniform(0.6, 1.05, len(root))
    length *= 0.85 + 0.25 * smooth(45.0, 75.0, np.array(who.age))  # brows grow long with age
    points = _grow(root, normal, flow, length, 0.16, 0.5, 0.05, who.seed + 3)
    return hairdo.lay_out(points, surface, rng.uniform(0.01, 0.09, len(root)))


def _grow_scanned(face: Skin, body: Skin, head: ict_face.Head, who: Person) -> dict[str, Strands]:
    """Short hair as on the photo: the beard too, whatever ``who.beard`` says."""
    seed = who.seed
    rng = np.random.default_rng(seed)
    regions = Regions(head.landmarks)
    m = regions.marks
    base = np.array(who.hair_colour)
    brow_line = m[17:27, 1].mean()
    ears = m[[0, 16]].mean(0)
    crown = np.array([m[27, 0], head.vertices[:11248, 1].max() - 1.5, ears[2] - 8.0])
    out: dict[str, Strands] = {}

    def gather(density, make) -> Strands:
        parts = [make(*skin.roots(density(skin), rng)) for skin in (face, body)]
        return parts[0] + parts[1]

    def scalp_density(skin: Skin) -> np.ndarray:
        p = skin.atlas.position
        side = np.abs(p[..., 0] - m[27, 0])
        back = smooth(ears[2] + 0.5, ears[2] - 1.5, p[..., 2]) * smooth(m[33, 1] - 1.0, m[33, 1] + 1.0, p[..., 1])
        temple = smooth(ears[2] + 3.6, ears[2] + 2.4, p[..., 2]) * smooth(ears[1] - 0.5, ears[1] + 1.0, p[..., 1])
        ear = smooth(0.0, 0.5, side - np.abs(m[[0, 16], 0] - m[27, 0]).mean() - 0.7) * smooth(
            ears[1] + 4.5, ears[1] + 3.0, p[..., 1]
        )
        region = smooth(brow_line + 3.4, brow_line + 4.4, p[..., 1] + 8.0 * (back + temple).clip(0, 1)) * (1.0 - ear)
        region *= smooth(0.30, 0.75, skin.hair) * smooth(m[33, 1] - 2.0, m[33, 1], p[..., 1])
        return 130.0 * region

    def scalp(root: np.ndarray, normal: np.ndarray, skin: np.ndarray) -> Strands:
        flow = root - crown + np.array([0.0, -1.5, 0.8])
        top = smooth(brow_line + 4.5, brow_line + 8.0, root[:, 1])
        length = (0.35 + 0.95 * top) * rng.uniform(0.75, 1.1, len(root))
        points = _grow(root, normal, flow, length, 0.42, 0.5, 0.05, seed + 1)
        return Strands(
            points,
            normal,
            _pigment(len(root), _tone(skin, base, 0.8), 0.10 + 0.12 * (1.0 - top), rng),
        )

    out["scalp"] = gather(scalp_density, scalp)

    def beard_density(skin: Skin) -> np.ndarray:
        region = regions.beard(skin.atlas.position)
        return 115.0 * region * (0.12 + 0.88 * np.sqrt(skin.hair))

    def beard(root: np.ndarray, normal: np.ndarray, skin: np.ndarray) -> Strands:
        flow = np.stack(
            [
                0.35 * np.sign(root[:, 0]) * smooth(0.3, 2.0, np.abs(root[:, 0])),
                -np.ones(len(root)),
                0.15 * np.ones(len(root)),
            ],
            -1,
        )
        chin = near(root, m[[8]], 4.0)
        length = (0.28 + 0.30 * chin) * rng.uniform(0.55, 1.2, len(root))
        points = _grow(root, normal, flow, length, 0.45, 0.9, 0.22, seed + 2)
        return Strands(
            points,
            normal,
            _pigment(len(root), _tone(skin, base, 0.42), 0.14 + 0.22 * chin, rng),
        )

    out["beard"] = gather(beard_density, beard)

    lines = brow_lines(regions, who)

    def brow_density(skin: Skin) -> np.ndarray:
        p = skin.atlas.position
        out_ = np.zeros(p.shape[:2], np.float32)
        close = near(p, np.concatenate([line[::4] for line in lines]), 1.6) > 0.0
        for line in lines:
            shifted = line + np.array([0.0, -0.45, 0.0])
            distance = np.linalg.norm(p[close][:, None] - shifted[None, ::3], axis=-1)
            index, away = distance.argmin(1), distance.min(1)
            along = index / (len(shifted[::3]) - 1)
            half = 0.75 * (1.0 - 0.62 * along) * smooth(-0.12, 0.1, along)
            out_[close] = np.maximum(out_[close], 1.0 - smooth(0.6 * half, 1.05 * half + 1e-3, away))
        return 150.0 * out_ * np.sqrt(skin.hair)

    def brows(root: np.ndarray, normal: np.ndarray, skin: np.ndarray) -> Strands:
        side = np.where(root[:, 0] < m[27, 0], 0, 1)
        flow = np.zeros_like(root)
        for i, line in enumerate(lines):
            mine = side == i
            index = np.linalg.norm(root[mine][:, None] - line[None], axis=-1).argmin(1)
            forward = _unit(np.gradient(line, axis=0))[index]
            along = index[:, None] / (len(line) - 1)
            flow[mine] = forward * (0.45 + 0.6 * along) + np.array([0.0, 1.0, 0.0]) * (0.75 - 1.0 * along)
        length = rng.uniform(0.38, 0.72, len(root))
        points = _grow(root, normal, flow, length, 0.12, 0.4, 0.04, seed + 3)
        return Strands(points, normal, _pigment(len(root), _tone(skin, base, 0.4), 0.06, rng))

    out["brows"] = gather(brow_density, brows)

    def fuzz(root: np.ndarray, normal: np.ndarray, skin: np.ndarray) -> Strands:
        flow = np.stack([0.7 * np.sign(root[:, 0]), -np.ones(len(root)), -0.4 * np.ones(len(root))], -1)
        points = _grow(root, normal, flow, rng.uniform(0.05, 0.14, len(root)), 0.35, 0.6, 0.08, seed + 4)
        return Strands(points, normal, np.array([0.62, 0.50, 0.38]) * rng.uniform(0.7, 1.1, (len(root), 1)))

    def fuzz_density(skin: Skin) -> np.ndarray:
        p = skin.atlas.position
        lids = np.max([near(p, eye[None], 1.7) for eye in regions.eyes()], axis=0)
        return (
            34.0
            * (1.0 - regions.lips(p))
            * (1.0 - smooth(0.0, 0.3, lids))
            * (p[..., 1] > m[8, 1] - 5.0)
            * (p[..., 2] > ears[2] - 3.0)
        )

    out["fuzz"] = gather(fuzz_density, fuzz)
    out["lashes"] = _lashes(head, base, rng)
    return out


def _lashes(head: ict_face.Head, base: np.ndarray, rng: np.random.Generator, mascara: float = 0.0) -> Strands:
    """Lashes along the kit's own lash sheets: three layers on each lid, from the lid's rim to the sheet's edge.
    ``mascara`` (0 to 1) makes them black, fuller and longer."""
    where: dict[tuple[int, int], tuple[list, list]] = {}
    for i in range(*ict_face.LASHES):
        uv = head.uvs[head.face_uvs[i]]
        # Sheets are stacked in v, six to an eye; the eyes share the layout one tile apart or by polygon range.
        key = (int(i >= sum(ict_face.LASHES) // 2), int(uv[:, 1].mean() * 6.0))
        uvs, points = where.setdefault(key, ([], []))
        uvs.extend(uv.tolist())
        points.extend(head.vertices[head.faces[i]].tolist())
    strands = []
    for (_, sheet), (uvs, points) in sorted(where.items()):
        uv, point = np.array(uvs), np.array(points)
        low, high = uv.min(0), uv.max(0)
        surface = LinearNDInterpolator((uv - low) / (high - low), point)
        upper = sheet >= 3
        count = round((88 if upper else 44) * (1.0 + 0.7 * mascara))
        u = (np.arange(count) + rng.uniform(0.1, 0.9, count)) / count
        u = 0.02 + 0.96 * u
        reach = rng.uniform(0.55, 1.0, count) * (0.90 if upper else 0.65)
        reach *= np.interp(u, [0.0, 0.18, 0.82, 1.0], [0.45, 1.0, 1.0, 0.45])  # short at the corners
        reach += mascara * 0.5 * (1.0 - reach)
        # Lashes cross and stick together in little points.
        lean = rng.normal(0.0, 0.012, count) + 0.012 * np.sin(u * count * 0.9)
        t = np.linspace(0.0, 1.0, POINTS)
        across = np.clip(u[:, None] + lean[:, None] * t, 0.001, 0.999)
        sheet_points = surface(
            np.stack([across, 1.0 - np.clip(t[None] * reach[:, None], 0.0, 1.0)], -1).clip(0.001, 0.999)
        )
        strands.append(sheet_points[~np.isnan(sheet_points).any((1, 2))])
    points = np.concatenate(strands)
    normal = np.tile([0.0, 0.0, 1.0], (len(points), 1))
    return Strands(
        points,
        normal,
        np.tile(base * 0.35 * (1.0 - 0.8 * mascara), (len(points), 1)) * rng.uniform(0.7, 1.3, (len(points), 1)),
    )
