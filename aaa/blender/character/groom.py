"""Grows strands on a head and writes them as .hair files for the AaaHair node (its header describes the format).

Where hair grows and what colour it is come from the skin maps: on a scanned person the photo shows the hairline, the
beard's edge and the grey in it, so the strands stand where the real ones did. Lengths and directions follow anatomy.
Kit space in, metres out.
"""

from __future__ import annotations

import struct
from dataclasses import dataclass
from pathlib import Path

import ict_face
import numpy as np
import skin_maps
from scipy.interpolate import LinearNDInterpolator
from skin_maps import Atlas, Noise, Regions, near, smooth

POINTS = 6


@dataclass
class Strands:
    points: np.ndarray  # (n, POINTS, 3), centimetres in kit space
    normals: np.ndarray
    colours: np.ndarray  # linear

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
        at = np.nonzero(rng.random(chance.shape) < chance)
        shift = rng.uniform(-0.5, 0.5, (len(at[0]), 2))
        position = self.atlas.position[at]
        position = (
            position
            + np.gradient(self.atlas.position, axis=0)[at] * shift[:, :1]
            + np.gradient(self.atlas.position, axis=1)[at] * shift[:, 1:]
        )
        return position, self.atlas.normal[at], self.colour[at]


def write(path: Path, strands: Strands, ties: np.ndarray) -> None:
    """``ties``: the rig triangle each strand follows (its low byte in byte 3, its high byte in byte 7)."""
    points = strands.points * 0.01
    low = points.min((0, 1))
    size = np.maximum(points.max((0, 1)) - low, 1e-6)
    head = np.zeros((len(points), 8), np.uint8)
    head[:, :3] = skin_maps._srgb(strands.colours)
    head[:, 3], head[:, 7] = ties & 255, ties >> 8
    head[:, 4:7] = (strands.normals * 127).round().astype(np.int8).view(np.uint8)
    body = ((points - low) / size * 65535 + 0.5).astype("<u2")
    path.write_bytes(
        b"AHR2" + struct.pack("<II6f", len(points), points.shape[1], *low, *size) + head.tobytes() + body.tobytes()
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


def _pigment(count: int, base: np.ndarray, grey: np.ndarray | float, rng: np.random.Generator) -> np.ndarray:
    """Hair colours around ``base`` (one, or one per strand); a ``grey`` share of the strands has lost its pigment."""
    colour = base * rng.lognormal(0.0, 0.28, (count, 1))
    white = rng.random(count) < grey
    colour[white] = np.array([0.50, 0.47, 0.43]) * rng.uniform(0.6, 1.1, (white.sum(), 1))
    return np.clip(colour, 0.002, 0.9)


def grow(
    face: Skin,
    body: Skin,
    head: ict_face.Head,
    seed: int,
    *,
    colour: tuple[float, float, float] = (0.085, 0.052, 0.034),
) -> dict[str, Strands]:
    """``scalp``, ``beard``, ``brows``, ``lashes`` and ``fuzz`` for one head."""
    rng = np.random.default_rng(seed)
    regions = Regions(head.landmarks)
    m = regions.marks
    base = np.array(colour)
    scanned = face.hair is not None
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
        front = smooth(brow_line + 4.6, brow_line + 5.8, p[..., 1] + 0.25 * np.maximum(side - 3.0, 0.0))
        back = smooth(ears[2] + 0.5, ears[2] - 1.5, p[..., 2]) * smooth(m[33, 1] - 1.0, m[33, 1] + 1.0, p[..., 1])
        temple = smooth(ears[2] + 3.6, ears[2] + 2.4, p[..., 2]) * smooth(ears[1] - 0.5, ears[1] + 1.0, p[..., 1])
        ear = smooth(0.0, 0.5, side - np.abs(m[[0, 16], 0] - m[27, 0]).mean() - 0.7) * smooth(
            ears[1] + 4.5, ears[1] + 3.0, p[..., 1]
        )
        region = np.maximum(np.maximum(front, back), temple) * (1.0 - ear)
        if scanned:
            region = smooth(brow_line + 3.4, brow_line + 4.4, p[..., 1] + 8.0 * (back + temple).clip(0, 1)) * (
                1.0 - ear
            )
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
            _pigment(len(root), _tone(skin, base, 0.8) if scanned else base, 0.10 + 0.12 * (1.0 - top), rng),
        )

    out["scalp"] = gather(scalp_density, scalp)

    def beard_density(skin: Skin) -> np.ndarray:
        region = regions.beard(skin.atlas.position)
        return 115.0 * region * (0.12 + 0.88 * np.sqrt(skin.hair) if scanned else 1.0)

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
            _pigment(
                len(root), _tone(skin, base, 0.42) if scanned else base * [1.45, 1.25, 1.1], 0.14 + 0.22 * chin, rng
            ),
        )

    out["beard"] = gather(beard_density, beard)

    lines = regions.brows()

    def brow_density(skin: Skin) -> np.ndarray:
        p = skin.atlas.position
        out_ = np.zeros(p.shape[:2], np.float32)
        close = near(p, np.concatenate([line[::4] for line in lines]), 1.6) > 0.0
        for line in lines:
            shifted = line + np.array([0.0, -0.45 if scanned else -0.18, 0.0])
            distance = np.linalg.norm(p[close][:, None] - shifted[None, ::3], axis=-1)
            index, away = distance.argmin(1), distance.min(1)
            along = index / (len(shifted[::3]) - 1)
            half = (0.75 if scanned else 0.52) * (1.0 - 0.62 * along) * smooth(-0.12, 0.1, along)
            out_[close] = np.maximum(out_[close], 1.0 - smooth(0.6 * half, 1.05 * half + 1e-3, away))
        return 150.0 * out_ * (np.sqrt(skin.hair) if scanned else 1.0)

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
        return Strands(
            points, normal, _pigment(len(root), _tone(skin, base, 0.4) if scanned else base * 1.1, 0.06, rng)
        )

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


def _lashes(head: ict_face.Head, base: np.ndarray, rng: np.random.Generator) -> Strands:
    """Lashes along the kit's own lash sheets: three layers on each lid, from the lid's rim to the sheet's edge."""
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
        count = 58 if upper else 30
        u = (np.arange(count) + rng.uniform(0.1, 0.9, count)) / count
        u = 0.02 + 0.96 * u
        reach = rng.uniform(0.60, 1.0, count) * (0.62 if upper else 0.55)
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
    return Strands(points, normal, np.tile(base * 0.35, (len(points), 1)) * rng.uniform(0.7, 1.3, (len(points), 1)))
