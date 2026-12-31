"""The look behind tests/data/grade/look_v1.cube, in closed form: what the table stands for before it is a table.

An ASC CDL (slope, offset, power per channel, then saturation) on sRGB values, as a colourist's primary wheels do. Its
numbers keep every colour between 0 and 1, so nothing in it depends on how a tool clips. After a change, write the files
again under a new version number: ``python -m tests.grade_look tests/data/grade``."""

from __future__ import annotations

import sys
from pathlib import Path

import numpy as np

from aaa_platform import colour_chart

SLOPE = np.array([0.93, 0.9, 0.82])
OFFSET = np.array([0.02, 0.015, 0.06])
POWER = np.array([1.15, 1.05, 0.95])
SATURATION = 0.8
LUMA = np.array([0.2126, 0.7152, 0.0722])
TABLE_SIZE = 17


def look(colours: np.ndarray) -> np.ndarray:
    graded = (colours * SLOPE + OFFSET) ** POWER
    grey = (graded @ LUMA)[..., None]
    return grey + (graded - grey) * SATURATION


def write(folder: Path) -> None:
    axis = np.linspace(0.0, 1.0, TABLE_SIZE)
    blue, green, red = np.meshgrid(axis, axis, axis, indexing="ij")
    table = look(np.stack([red, green, blue], axis=-1))
    colour_chart.write_cube(folder / "look_v1.cube", table, "AAA look v1")
    colour_chart.chart().save(folder / "chart_v1.png", optimize=True)


if __name__ == "__main__":
    write(Path(sys.argv[1]))
