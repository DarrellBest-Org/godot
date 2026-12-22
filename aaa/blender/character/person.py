"""What makes one person's head differ from another's: the settings of build_head.py, as a small JSON file.

Everything here is made from numbers and the MIT-licensed face kit: such a head is nobody's likeness and needs no
credit.
"""

from __future__ import annotations

import json
from dataclasses import dataclass, fields
from pathlib import Path

HAIR_STYLES = ("bald", "buzz", "crop", "short", "curly", "coily")
# Share of these: 0 none, 1 most.
SHARES = ("melanin", "redness", "freckles", "grey", "beard", "brows", "oil")


@dataclass(frozen=True)
class Person:
    """``seed`` draws the bones of the face and every random detail."""

    seed: int = 5
    spread: float = 0.8  # how far from the average face, in standard deviations
    age: float = 35.0  # years, 18 to 85
    melanin: float = 0.15  # 0 the palest skin, 1 the darkest
    redness: float = 0.4  # blood showing in cheeks, nose and ears
    freckles: float = 0.2
    oil: float = 0.5
    hair_style: str = "crop"
    hair_colour: tuple[float, float, float] = (0.085, 0.052, 0.034)  # linear
    grey: float = 0.1  # share of hairs that have lost their colour
    brows: float = 0.6  # how full
    beard: float = 0.0  # how dense: 0 clean shaven
    beard_length: float = 0.4  # cm
    iris: tuple[float, float, float] = (0.50, 0.53, 0.48)  # tint, sRGB

    def __post_init__(self) -> None:
        for name in SHARES:
            if not 0.0 <= getattr(self, name) <= 1.0:
                raise ValueError(f"{name} must be 0 to 1, not {getattr(self, name)}")
        if self.hair_style not in HAIR_STYLES:
            raise ValueError(f"hair_style must be one of {', '.join(HAIR_STYLES)}, not {self.hair_style}")
        if not 18.0 <= self.age <= 85.0:
            raise ValueError(f"age must be 18 to 85, not {self.age}")


def load(path: Path) -> Person:
    values = json.loads(path.read_text(encoding="utf-8"))
    unknown = set(values) - {field.name for field in fields(Person)}
    if unknown:
        raise ValueError(f"{path}: unknown settings {', '.join(sorted(unknown))}")
    return Person(**{name: tuple(value) if isinstance(value, list) else value for name, value in values.items()})
