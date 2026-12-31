"""What makes a face a woman's or a man's: the mean difference between them in measured people, carried over to the
face kit's identity shapes.

The means are those of 1,453 women and 2,544 men of the United States (Zhuang and Bradtmiller, Anthrotech for NIOSH,
2004, "Head-and-Face Anthropometric Survey of U.S. Respirator Users", table 8). The kit's shapes come from scans, so
what goes along with a longer face or a wider jaw in real people comes with them. The kit does not
say whom it was scanned from; where its average lies between the sexes is an estimate too.
"""

from __future__ import annotations

import numpy as np

# Two vertices of the kit, "x" for the width between them or "d" for their distance, then the means of women and men,
# in millimetres.
MEASURES = {
    "width at the cheekbones": (3102, 861, "x", 135.1, 143.5),
    "width of the jaw": (1719, 3924, "x", 110.1, 120.4),
    "chin to the root of the nose": (978, 966, "d", 113.4, 122.7),
    "length of the nose": (978, 1147, "d", 48.2, 52.0),
    "width of the nose": (5214, 4749, "x", 33.2, 36.6),
    "how far the nose stands out": (4857, 1147, "d", 19.8, 21.1),
    "width of the mouth": (5708, 6213, "x", 48.0, 51.1),
    "width of the forehead": (2730, 489, "x", 102.9, 105.5),
    "width of the head": (8464, 8189, "x", 146.8, 153.0),
    "length of the head": (2015, 10270, "d", 187.5, 197.3),
    "between the pupils": (21458, 23028, "x", 61.9, 64.5),
}
# What the survey does not have. That these differ is well known; by how much is our estimate, in the kit's standard
# deviations each way: vertices, those they are measured from, the axis (1 up, 2 forward) and how much more men have.
LOOKS = {
    "bone over the eyes": ((2015, 2006, 4206, 126, 2367), (973, 1257, 3475, 1312, 3529), 2, 0.8),
    "eyebrow over the eye": ((1914, 4240), (1537, 3751), 1, -0.7),
    "opening of the eye": ((1537, 3751), (1511, 3725), 1, -0.5),
    "lower lip to chin": ((5841,), (966,), 1, 0.7),
}
# What else a person's ``measures`` can name.
MORE = {"length of the eye": (1507, 1528, "d")}
MIDDLE = 0.35  # how far the kit's average is a man's already: its cheekbones, nose and skull are as wide as men's
NOISE = 0.3  # mm squared: how closely the means are met
KEPT = 0.35  # share of a random face's own way towards one sex that is left once it has a sex


def _sizes(vertices: np.ndarray) -> np.ndarray:
    out = []
    for a, b, kind, *_ in MEASURES.values():
        off = vertices[a] - vertices[b]
        out.append(10.0 * (abs(off[0]) if kind == "x" else np.linalg.norm(off)))
    return np.array(out)


def _looks(vertices: np.ndarray) -> np.ndarray:
    return np.array(
        [10.0 * (vertices[list(a), k].mean() - vertices[list(b), k].mean()) for a, b, k, _ in LOOKS.values()]
    )


def aim(average: np.ndarray, shapes: np.ndarray, weights: np.ndarray, wanted: dict[str, float]) -> np.ndarray:
    """A face's ``weights``, changed as little as gives it these measures: millimetres for those of ``MEASURES`` and
    ``MORE``, standard deviations of the kit from its average for ``LOOKS``."""
    straight = {**{name: value[:3] for name, value in MEASURES.items()}, **MORE}

    def read(vertices: np.ndarray) -> np.ndarray:
        out, looks = [], dict(zip(LOOKS, _looks(vertices), strict=True))
        for name in wanted:
            if name in LOOKS:
                out.append(looks[name])
                continue
            a, b, kind = straight[name]
            off = vertices[a] - vertices[b]
            out.append(10.0 * (abs(off[0]) if kind == "x" else np.linalg.norm(off)))
        return np.array(out)

    slopes = np.array([read(average + 0.5 * move) - read(average - 0.5 * move) for move in shapes]).T
    scale = np.array([np.linalg.norm(row) if name in LOOKS else 1.0 for name, row in zip(wanted, slopes, strict=True)])
    middle = np.array(
        [average_ if name in LOOKS else 0.0 for name, average_ in zip(wanted, read(average), strict=True)]
    )
    rows, goal = slopes / scale[:, None], np.array(list(wanted.values()), float)
    noise = np.diag([0.02 if name in LOOKS else NOISE for name in wanted])
    held = weights
    for _ in range(3):  # distances bend a little
        now = (read(average + np.tensordot(weights, shapes, 1)) - middle) / scale
        left = goal - now + rows @ (weights - held)
        weights = held + rows.T @ np.linalg.solve(rows @ rows.T + noise, left)
    return weights


def ways(average: np.ndarray, shapes: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    """From the middle between the sexes to a man, as weights of the identity ``shapes`` (moves of all vertices): the
    likeliest ones with the measured differences and the looks. Then the directions that tell the sexes apart, as
    columns at right angles."""
    ahead, behind = [average + 0.5 * move for move in shapes], [average - 0.5 * move for move in shapes]
    slopes = np.array([_sizes(a) - _sizes(b) for a, b in zip(ahead, behind, strict=True)]).T
    looks = np.array([_looks(a) - _looks(b) for a, b in zip(ahead, behind, strict=True)]).T
    looks /= np.linalg.norm(looks, axis=1, keepdims=True)
    half = [(man - woman) / 2.0 for *_, woman, man in MEASURES.values()] + [more for *_, more in LOOKS.values()]
    rows = np.vstack([slopes, looks])
    noise = np.diag([NOISE] * len(slopes) + [0.05] * len(looks))
    towards = rows.T @ np.linalg.solve(rows @ rows.T + noise, np.array(half))
    return towards, np.linalg.qr(np.vstack([towards, looks]).T)[0]


def settle(weights: np.ndarray, towards: np.ndarray, telling: np.ndarray, sex: str) -> np.ndarray:
    """A random face's ``weights`` as a woman's or a man's, whatever it was by chance."""
    chance = telling @ (telling.T @ weights)
    return weights - (1.0 - KEPT) * chance + towards * ((1.0 if sex == "male" else -1.0) - MIDDLE)
