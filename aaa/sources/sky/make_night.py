"""Makes the night sky's data for `game/addons/aaa_sky/data` from its public sources (credited in its SOURCES.md):

    python sources/sky/make_night.py <download folder> <output folder>

Needs numpy, scipy and the network the first time (about 700 MB of the Moon's mosaic pass by; 12 MB are kept).
It writes raw arrays; `make_night.gd` beside it packs them as Godot Images.
"""

from __future__ import annotations

import json
import struct
import sys
import urllib.request
import zlib
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

import numpy as np
from scipy import ndimage

STARS = "https://raw.githubusercontent.com/ofrohn/d3-celestial/master/data/stars.8.json"
GAIA = "https://stpubdata.s3.amazonaws.com/gaia/gaia_dr3/public/hats/gaia/point_map.fits"
MOON = (
    "https://asc-astropedia.s3.us-west-2.amazonaws.com/Moon/LRO/LROC_WAC/ancillary/LRO_WAC_Mosaic_Global_303ppd_v3.tif"
)
STARS_WIDE = 256  # texels a row
MILKY_WAY_SIZE = (1536, 768)
MILKY_WAY_MOST = 9e-4  # cd/m2, as in stars.gd
MOON_SIZE = (1024, 512)
NSIDE = 256


def fetch(url: str, folder: Path) -> Path:
    path = folder / url.rsplit("/", 1)[1]
    if not path.exists():
        urllib.request.urlretrieve(url, path)
    return path


def stars(folder: Path) -> np.ndarray:
    """Right ascension, declination (degrees), magnitude and B-V of each star, brightest first, padded to whole rows."""
    rows = []
    for star in json.loads(fetch(STARS, folder).read_text())["features"]:
        ascension, declination = star["geometry"]["coordinates"]
        properties = star["properties"]
        rows.append((ascension % 360, declination, properties["mag"], float(properties["bv"] or 0.6)))
    table = np.array(rows, np.float32)
    table = table[np.argsort(table[:, 2], kind="stable")]
    padding = np.tile(np.array([0, 0, 99, 0], np.float32), (-len(table) % STARS_WIDE, 1))
    return np.vstack([table, padding])


def healpix(z: np.ndarray, turn: np.ndarray) -> np.ndarray:
    """The nested HEALPix cell of each direction, by the sine of its declination and its right ascension (radians)."""
    quarter = (turn % (2 * np.pi)) / (np.pi / 2)
    # Between the polar caps.
    rising = np.floor(NSIDE * (0.5 + quarter) - NSIDE * 0.75 * z).astype(int)
    falling = np.floor(NSIDE * (0.5 + quarter) + NSIDE * 0.75 * z).astype(int)
    up, down = rising // NSIDE, falling // NSIDE
    face = np.where(up == down, (up & 3) + 4, np.where(up < down, up & 3, (down & 3) + 8))
    x, y = falling & (NSIDE - 1), NSIDE - 1 - (rising & (NSIDE - 1))
    # On them.
    corner = np.minimum(quarter.astype(int), 3)
    reach = NSIDE * np.sqrt(np.maximum(3 * (1 - np.abs(z)), 0))
    a = np.minimum(((quarter - corner) * reach).astype(int), NSIDE - 1)
    b = np.minimum(((1 - quarter + corner) * reach).astype(int), NSIDE - 1)
    cap, north = np.abs(z) > 2 / 3, z >= 0
    face = np.where(cap, np.where(north, corner, corner + 8), face)
    x = np.where(cap, np.where(north, NSIDE - 1 - b, a), x)
    y = np.where(cap, np.where(north, NSIDE - 1 - a, b), y)
    cell = np.zeros_like(x)
    for bit in range(8):
        cell |= ((x >> bit) & 1) << (2 * bit) | ((y >> bit) & 1) << (2 * bit + 1)
    return np.asarray(face * NSIDE * NSIDE + cell)


def milky_way(folder: Path) -> np.ndarray:
    """The glow of the stars nobody can see one by one, from Gaia's counts: 8 bits, the root of its brightness."""
    raw = fetch(GAIA, folder).read_bytes()
    end = raw.index(b"END" + b" " * 70, raw.index(b"CDS HEALPix"))
    counts = np.frombuffer(raw, ">i8", 12 * NSIDE * NSIDE, (end // 2880 + 1) * 2880).astype(np.float64)
    counts[29489:29739] /= 3  # these cells are in the file three times over
    width, height = MILKY_WAY_SIZE
    density = np.zeros((height, width))
    for i in range(3):
        for j in range(3):
            turn = (np.arange(width) + (i + 0.5) / 3) / width * 2 * np.pi
            rise = np.pi / 2 - (np.arange(height) + (j + 0.5) / 3) / height * np.pi
            density += counts[healpix(*np.broadcast_arrays(np.sin(rise)[:, None], turn[None]))] / 9
    density /= 41252.96 / counts.size  # stars per square degree
    # Fitted to the known brightness of the poles (3,000 stars, 40 S10) and of Sagittarius (a million, 1,000 S10).
    glow = 40 * (np.maximum(density, 1000) / 3000) ** 0.554 * 8.3e-7
    glow = ndimage.gaussian_filter(glow, 0.8, mode=("nearest", "wrap"))
    return np.asarray((np.sqrt(np.clip(glow / MILKY_WAY_MOST, 0, 1)) * 255).round().astype(np.uint8))


def _part(url: str, start: int, count: int) -> bytes:
    for _ in range(5):
        try:
            wanted = urllib.request.Request(url, headers={"Range": f"bytes={start}-{start + count - 1}"})
            return bytes(urllib.request.urlopen(wanted, timeout=60).read())
        except OSError as failure:
            error = failure
    raise error


def _tiles(offsets: list[int]) -> np.ndarray:
    """Neighbouring 256 px tiles of the mosaic, each reduced to 4 x 4 averages."""
    out = np.zeros((len(offsets), 4, 4), np.float32)
    there = [offset for offset in offsets if offset]
    if there:
        low = min(there)
        data = _part(MOON, low, max(there) - low + 70000)
        for i, offset in enumerate(offsets):
            if offset:
                tile = zlib.decompressobj().decompress(data[offset - low : offset - low + 80000])
                pixels = np.cumsum(np.frombuffer(tile, np.uint8).reshape(256, 256), 1, dtype=np.uint8)
                out[i] = pixels.reshape(4, 64, 4, 64).mean((1, 3))
    return out


def moon(folder: Path) -> np.ndarray:
    """The Moon's ground by longitude (0 in the middle) and latitude, 8 bits; 127.5 is the average."""
    kept = folder / "moon_1706.npy"
    if not kept.exists():
        header = _part(MOON, 0, 65536)
        directory = struct.unpack("<I", header[4:8])[0]
        entries = _part(MOON, directory, 4096)
        tags = {}
        for i in range(struct.unpack("<H", entries[:2])[0]):
            tag, _, count, value = struct.unpack("<HHII", entries[2 + i * 12 : 14 + i * 12])
            tags[tag] = (count, value)
        width, height = tags[256][1], tags[257][1]
        count, at = tags[324]
        offsets = list(struct.unpack(f"<{count}I", _part(MOON, at, count * 4)))
        across, down = (width + 255) // 256, (height + 255) // 256
        rows = [offsets[y * across : (y + 1) * across] for y in range(down)]
        jobs = [row[x : x + 107] for row in rows for x in range(0, across, 107)]
        with ProcessPoolExecutor(12) as pool:
            parts = np.concatenate(list(pool.map(_tiles, jobs)))
        whole = parts.reshape(down, across, 4, 4).transpose(0, 2, 1, 3).reshape(down * 4, across * 4)
        np.save(kept, whole[: height // 64, : width // 64])
    mosaic = np.load(kept)
    width, height = MOON_SIZE
    small = _shrink(mosaic, width, height)
    latitude = 90 - (np.arange(height) + 0.5) / height * 180
    share = small / small[np.abs(latitude) < 55, width // 4 : width * 3 // 4].mean()
    # The mosaic was lit from low down near the poles: there only its relief is kept, not its darkness.
    around = np.maximum(ndimage.gaussian_filter(share, 24, mode=("nearest", "wrap")), 0.05)
    polar = np.clip((np.abs(latitude) - 50) / 20, 0, 1)[:, None]
    share = share * (1 - polar) + polar * 1.05 * (1 + 0.45 * (share / around - 1))
    share = np.clip(share, 0.05, None) ** 0.85
    longitude = (np.arange(width) + 0.5) / width * 2 * np.pi - np.pi
    facing = np.cos(np.radians(latitude))[:, None] * np.cos(longitude)[None]
    seen = np.maximum(facing, 0) * np.cos(np.radians(latitude))[:, None]
    share /= (share * seen).sum() / seen.sum()
    return np.asarray(np.clip(share * 127.5, 0, 255).round().astype(np.uint8))


def _shrink(image: np.ndarray, width: int, height: int) -> np.ndarray:
    """Averages over areas that need not be whole pixels."""
    for axis, size in ((0, height), (1, width)):
        total = np.insert(np.cumsum(image, axis=axis, dtype=np.float64), 0, 0, axis=axis)
        edges = np.linspace(0, image.shape[axis], size + 1)
        low = np.minimum(edges.astype(int), image.shape[axis] - 1)
        part = (edges - low).reshape((-1, 1) if axis == 0 else (1, -1))
        at = total.take(low, axis) * (1 - part) + total.take(low + 1, axis) * part
        image = np.diff(at, axis=axis) / (edges[1] - edges[0])
    return image


def main() -> None:
    folder, out = Path(sys.argv[1]), Path(sys.argv[2])
    for path in (folder, out):
        path.mkdir(parents=True, exist_ok=True)
    stars(folder).astype("<f4").tofile(out / "stars.f32")
    milky_way(folder).tofile(out / "milky_way.u8")
    moon(folder).tofile(out / "moon.u8")


if __name__ == "__main__":
    main()
