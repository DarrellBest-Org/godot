"""What makes one person's head differ from another's: the settings of build_head.py, as a small JSON file.

Everything here is made from numbers and the MIT-licensed face kit: such a head is nobody's likeness and needs no
credit.
"""

from __future__ import annotations

import json
from dataclasses import dataclass, field, fields
from pathlib import Path

HAIRLINE_SHAPES = ("rounded", "straight", "peak", "m_shaped")
BEARD_SHAPES = ("full", "stubble", "moustache", "goatee")
# Share of these: 0 none, 1 most.
SHARES = (
    "melanin",
    "redness",
    "freckles",
    "grey",
    "beard",
    "brows",
    "brow_ridge",
    "lips",
    "lean",
    "oil",
    "receding",
    "hairline",
    "makeup",
    "symmetry",
)

# What a file that gives a sex gets for these unless it gives them too.
BY_SEX = {
    "female": {"brow_ridge": 0.08, "lips": 0.58, "lean": 0.3, "brows": 0.45},
    "male": {"brow_ridge": 0.6, "lips": 0.36, "lean": 0.42, "brows": 0.72},
}


@dataclass(frozen=True)
class Person:
    """``seed`` draws the bones of the face and every random detail."""

    seed: int = 5
    sex: str = ""  # "female", "male", or nothing for a face between the two; load() then has other defaults
    spread: float = 0.8  # how far from the average face, in standard deviations
    age: float = 35.0  # years, 18 to 85
    melanin: float = 0.15  # 0 the palest skin, 1 the darkest
    redness: float = 0.4  # blood showing in cheeks, nose and ears
    freckles: float = 0.2
    oil: float = 0.5
    hair_style: str = "crop"  # a cut in cuts/, or the path of a JSON file like those (from a person's file: beside it)
    # Linear. Near (0.006, 0.005, 0.0045) is black, (0.017, 0.0095, 0.006) dark brown, (0.10, 0.035, 0.012) red,
    # (0.36, 0.19, 0.08) blond.
    hair_colour: tuple[float, float, float] = (0.085, 0.052, 0.034)
    hair_length: float = 0.0  # cm on top of the head; 0 is the style's own
    parting: float = 0.45  # cuts that have one: -1 far on the wearer's right, 0 in the middle, 1 far on the left
    hairline: float = 0.5  # front hairline height: 0 low forehead, 0.5 average, 1 high
    hairline_shape: str = "rounded"  # front contour: rounded, straight, peak (widow's peak) or m_shaped
    receding: float = 0.0  # 0 a full hairline, 0.4 bare temples, 1 a wreath above the ears
    brow_ridge: float = 0.4  # how far the bone over the eyes stands out: about 0.1 for women, 0.5 to 1 for men
    lips: float = 0.5  # how full: about 0.2 for many men, 0.7 for full ones
    lean: float = 0.4  # how little fat there is on the cheeks: 1 shows the cheekbones and hollows under them
    grey: float = 0.1  # share of hairs that have lost their colour
    brows: float = 0.6  # how full
    beard: float = 0.0  # how dense: 0 clean shaven
    beard_length: float = 0.4  # cm
    beard_shape: str = "full"
    iris: tuple[float, float, float] = (0.50, 0.53, 0.48)  # tint, sRGB
    symmetry: float = 0.0  # 0 a face whose halves differ as in most people, 1 a mirror image
    measures: dict[str, float] = field(default_factory=dict)  # sizes the face must have, by their names in sexes.py
    makeup: float = 0.0  # 0 a bare face, 0.4 for the day, 0.8 for a camera
    lipstick: tuple[float, float, float] = (0.28, 0.075, 0.07)  # linear; shows as strongly as the makeup

    def __post_init__(self) -> None:
        for name in SHARES:
            if not 0.0 <= getattr(self, name) <= 1.0:
                raise ValueError(f"{name} must be 0 to 1, not {getattr(self, name)}")
        if self.sex not in ("", *BY_SEX):
            raise ValueError(f"sex must be one of {', '.join(BY_SEX)} or nothing, not {self.sex}")
        import haircut  # it needs skin_maps, which needs this module

        haircut.load(self.hair_style)  # says what is wrong with it
        if self.hairline_shape not in HAIRLINE_SHAPES:
            raise ValueError(f"hairline_shape must be one of {', '.join(HAIRLINE_SHAPES)}, not {self.hairline_shape}")
        if self.beard_shape not in BEARD_SHAPES:
            raise ValueError(f"beard_shape must be one of {', '.join(BEARD_SHAPES)}, not {self.beard_shape}")
        for name, low, high in (("hair_length", 0.0, 60.0), ("beard_length", 0.05, 20.0), ("parting", -1.0, 1.0)):
            if not low <= getattr(self, name) <= high:
                raise ValueError(f"{name} must be {low:g} to {high:g}, not {getattr(self, name)}")
        if len(self.hair_colour) != 3 or not all(0.0 <= c <= 1.0 for c in self.hair_colour):
            raise ValueError(f"hair_colour must be three numbers from 0 to 1, not {self.hair_colour}")
        if len(self.lipstick) != 3 or not all(0.0 <= c <= 1.0 for c in self.lipstick):
            raise ValueError(f"lipstick must be three numbers from 0 to 1, not {self.lipstick}")
        import sexes

        unknown = set(self.measures) - {*sexes.MEASURES, *sexes.LOOKS, *sexes.MORE}
        if unknown:
            raise ValueError(f"measures: there is no {', '.join(sorted(unknown))}")
        if not 18.0 <= self.age <= 85.0:
            raise ValueError(f"age must be 18 to 85, not {self.age}")


def load(path: Path) -> Person:
    values = json.loads(path.read_text(encoding="utf-8"))
    unknown = set(values) - {one.name for one in fields(Person)}
    if unknown:
        raise ValueError(f"{path}: unknown settings {', '.join(sorted(unknown))}")
    if str(values.get("hair_style", "")).endswith(".json"):
        values["hair_style"] = str(path.parent / values["hair_style"])
    values = BY_SEX.get(values.get("sex", ""), {}) | values
    return Person(**{name: tuple(value) if isinstance(value, list) else value for name, value in values.items()})
