"""World streaming and the floating origin (G6, addons/aaa_world, `aaa world-stream`)."""

from __future__ import annotations

import itertools
import json
import math
from pathlib import Path
from typing import Any

import pytest

from aaa_platform import world
from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

# --- the arithmetic, no Godot ---------------------------------------------------------------------------------------


def test_cells_within_a_radius() -> None:
    assert world.cells_within(50, 50, 100, 49) == {(0, 0)}
    assert world.cells_within(50, 50, 100, 50) == {(i, j) for i in (-1, 0, 1) for j in (-1, 0, 1)} - {
        (-1, -1),
        (-1, 1),
        (1, -1),
        (1, 1),
    }
    assert (-3, 0) in world.cells_within(-150, 50, 100, 60), "cells left of the origin round down"


def test_turnovers_count_only_quick_ones() -> None:
    events = [[0.0, 1, 1, 1], [1.0, 1, 1, 0], [1.5, 1, 1, 1], [9.0, 1, 1, 0], [9.5, 2, 1, 1]]
    assert world.turnovers(events, 2.0) == {"thrash": 1, "reloads": 1}
    assert world.turnovers(events, 0.7) == {"thrash": 0, "reloads": 1}


def test_a_lap_ends_where_it_began() -> None:
    path = world.triangle((100.0, -50.0), 3000.0)
    legs = [math.dist(a, b) for a, b in itertools.pairwise(path)]
    assert path[0] == path[-1] and legs == pytest.approx([1000.0] * 3)
    assert world.centre({"cell_size": 10, "tiles": {"-2,0": "a", "1,0": "b"}}) == (0.0, 5.0)


@pytest.mark.parametrize(
    "flight",
    [
        world.Flight(speed=0),
        world.Flight(speed=float("nan")),
        world.Flight(laps=0),
        world.Flight(budget_ms=0),
        world.Flight(load_radius=float("inf")),
        world.Flight(shift_every=-1),
        world.Flight(shift_near=float("nan")),
    ],
)
def test_bad_flights_are_refused_before_godot_starts(settings: Settings, flight: world.Flight) -> None:
    with pytest.raises(AaaError) as refused:
        Platform(settings).world_stream(flight)
    assert refused.value.code == "bad_request"


def test_an_unload_radius_inside_the_load_radius_is_refused() -> None:
    assert world.Flight(view=500).radii(100) == (600, 700)
    with pytest.raises(AaaError):
        world.Flight(load_radius=600, unload_radius=500).radii(100)


def _run(
    streamer_ms: float = 1.0,
    instantiate_ms: float = 0.5,
    clear: float = 600.0,
    left: int = 1000,
    shift_frame_ms: float = 10.0,
) -> dict[str, Any]:
    columns = ["t", "work_ms", "streamer_ms", "instantiate_ms", "loaded", "in_flight", "queue", "clear_m"]
    columns += ["objects", "memory_mb", "shift_ms", "lap", "late", "moved"]
    frames: list[float] = []
    for index in range(100):
        frames += [index / 60, 2 + streamer_ms, streamer_ms, instantiate_ms, 9, 1, 1, clear, 5000, 80, 0, 1, 0, 0]
    # Frame 50 has an origin shift that moves 40 tiles and leaves 60, which take the two frames after it.
    width = len(columns)
    for index, change in (
        (50, {"work_ms": shift_frame_ms, "shift_ms": 2.0, "late": 60, "moved": 40}),
        (51, {"work_ms": 4.0, "late": 30}),
        (52, {"work_ms": 4.5, "late": 5}),
    ):
        for name, value in change.items():
            frames[index * width + columns.index(name)] = value
    shot = {"loaded": 9, "objects": 5000, "orphans": 0, "memory_mb": 80.0}
    names = ("start", "lap_1", "lap_2")
    return {
        "columns": columns,
        "frames": frames,
        "events": [[0.5, 3, 4, 1, 610.0, 1]],
        "snapshots": [
            {**shot, "name": "empty", "objects": 1000},
            *({**shot, "name": name} for name in names),
            {**shot, "name": "left", "objects": left},
        ],
        "failed": {},
        "shifts": 1,
        "worst_shift_ms": 2.0,
        "renderer": "",
    }


def test_each_gate_fails_on_its_own_defect(tmp_path: Path) -> None:
    flight = world.Flight()

    def failed(**defect: Any) -> list[str]:
        report = world.analyse(_run(**defect), flight, 640.0)
        return [name for name, passed in report["passed"].items() if not passed]

    assert failed() == []
    assert failed(streamer_ms=7.0) == ["budget"]
    assert failed(instantiate_ms=7.0) == ["budget"]
    assert failed(clear=400.0) == ["pop_in"]
    assert failed(left=1030) == ["unload"]
    assert failed(shift_frame_ms=3.0 + world.SHIFT_SLACK_MS + 0.1) == ["shift"]
    assert world.plot(_run(), flight, "test", tmp_path / "plot.png").stat().st_size > 1000


def test_shift_frames_are_reported() -> None:
    shift = world.analyse(_run(), world.Flight(), 640.0)["shift_frames"]
    assert shift["count"] == 1 and shift["ms"] == {"median": 10.0, "p99": 10.0, "worst": 10.0}
    assert shift["worst_over_median_ms"] == 7.0 and shift["worst_over_other_worst_ms"] == 5.5
    assert shift["tiles_moved_at_once"]["worst"] == 40 and shift["tiles_left_for_later"] == 60
    assert shift["catch_up_frames"] == 2 and shift["worst_catch_up_frame_ms"] == 4.5


# --- the add-on -----------------------------------------------------------------------------------------------------


@pytest.mark.godot
def test_streamer_and_floating_origin(settings: Settings) -> None:
    lines = Platform(settings).build("res://addons/aaa_world/world_check.gd")["lines"]
    report = json.loads(next(line for line in lines if line.startswith("BUILD WORLDCHECK "))[17:])

    # After each jump, with two foci and with one: all that is within the load radius, nothing beyond the unload
    # radius, and after a jump far enough for nothing old to be near, exactly the first.
    teleport = report["teleport"]
    size, near, far = teleport["cell"], teleport["load_radius"], teleport["unload_radius"]
    assert len(teleport["stages"]) == 4
    for index, stage in enumerate(teleport["stages"]):
        assert stage["settled"]
        loaded = {tuple(cell) for cell in stage["cells"]}
        within: dict[int, set[tuple[int, int]]] = {}
        for radius in (near, far):
            cells = set().union(*(world.cells_within(x, z, size, radius) for x, z in stage["foci"]))
            within[radius] = {cell for cell in cells if (cell[0] + cell[1]) % 7 != 0}  # the source has no others
        assert within[near] <= loaded <= within[far]
        if index < 2:
            assert loaded == within[near]

    # A focus trembling by 1 m where a tile comes into range: it loads once and stays. Without hysteresis it thrashes.
    assert report["edge"] == {"loads": 1, "unloads": 0, "edge_tile_loaded": True}
    assert report["edge_no_hysteresis"]["unloads"] > 20

    parts = report["tile_parts"]
    assert parts["seen_in_ready"] == 2, "a node with a script goes in whole, so its _ready sees its children"
    assert parts["children"] == 21 and parts["first_child"] == "Door" and parts["unique"] and parts["visible"]
    assert parts["unloaded"] and parts["carried_off_survives"]

    pool = report["pool"]
    assert pool["same"] and pool["unique"] and pool["hits"] == pool["tiles"] == pool["loaded"]
    assert pool["children"] == 21
    failure = report["failure"]
    assert failure == {"settled": True, "failed": 1, "named": True, "loaded": failure["loaded"]}
    assert failure["loaded"] > 0

    # 32-bit coordinates: under 1 mm with the origin moved, over 1 cm at 40 km without.
    print("WORLD precision", report["precision"], "wander", report["wander_mm"])
    for precision in report["precision"]:
        assert precision["shifted"]["vertex_mm"] < 1.0 and precision["shifted"]["walk_mm"] < 1.0
        assert precision["unshifted"]["walk_mm"] > 10.0
    assert report["precision"][-1]["distance_m"] == 40000
    assert report["precision"][-1]["unshifted"]["vertex_mm"] > 10.0
    assert report["tile_place_error_mm"] < 1.0 and report["wander_mm"] < 0.01

    physics = report["physics"]
    print("WORLD physics", physics)
    assert physics["shifts"] == 1 and abs(physics["scene_x"]) < 1.0 and physics["floor_hit"]
    assert physics["flight_error_mm"] < 1.0 and physics["flight_speed"] == pytest.approx(3.0, abs=1e-4)
    # A box on a platform would drop for a tick (0.163 m/s) if the platform came a step late.
    assert physics["at_rest_moved_mm"] < 5.0 and physics["at_rest_speed"] < 0.1

    # Origin shifts that leave tiles for later: none of those is ever seen or near, with a camera that turns 25 degrees
    # a frame, turns round between `_process` and drawing, or has a mirror's camera looking back. In the end all are in
    # place.
    print("WORLD late", report["late"], report["late_mirror"], report["late_short_shift"])
    for late in (report["late"], report["late_mirror"]):
        assert late["most_late"] >= 30, "tiles must be left for later, or this shows nothing"
        assert late["wrong_before_drawing"] > 0, "the turn must bring late tiles into view, or this shows nothing"
        assert late["wrong"] == late["wrong_at_drawing"] == 0
        assert late["place_error_mm"] < 1.0 and late["boxes_moved_mm"] < 5.0
    # After a short shift the old places are near: nothing may be late.
    short = report["late_short_shift"]
    assert short["most_late"] == 0 and short["moved_at_once"] == short["tiles"]
    assert report["orphans"] == 0


@pytest.mark.godot
def test_flight_through_a_synthetic_city(settings: Settings) -> None:
    platform = Platform(settings)
    report = platform.world_stream(world.Flight(distance=1500, laps=2))
    print("WORLD flight", json.dumps({key: value for key, value in report.items() if key != "flight"}))
    assert len(json.loads(Path(report["manifest"]).read_text())["tiles"]) == 1600
    assert report["passed"] == dict.fromkeys(("budget", "pop_in", "thrash", "unload", "tiles", "shift"), True)
    assert report["instantiate_ms"]["worst"] <= report["streamer_limit_ms"] == 6.0
    assert report["tiles"]["loads"] > report["tiles"]["settled"] > 80, "the flight must turn tiles over"
    # An origin shift moves the tiles in view and near, and no more. The time (gate `shift`) is at most 16 ms over the
    # median frame: the worst seen was 12.5, and 21 to 31 with every tile moved at once.
    shift = report["shift_frames"]
    assert shift["count"] >= 15
    assert shift["tiles_moved_at_once"]["worst"] <= 55 and shift["tiles_left_for_later"] >= 50
    assert abs(report["objects_lap_on_lap"]) <= 0.02, "back at the start with the same tiles, the same objects"
    assert abs(report["objects_after_leaving"]) <= 0.02
    assert Path(report["plot"]).is_file()

    naive = platform.world_stream(world.Flight(distance=1500, laps=1, naive=True, shift_near=math.inf))
    print("WORLD naive", naive["streamer_ms"], naive["frames_over_streamer_budget"], naive["shift_frames"])
    assert naive["streamer_ms"]["p99"] > report["streamer_ms"]["p99"]
    assert naive["shift_frames"]["tiles_moved_at_once"]["worst"] > 100
    assert naive["shift_frames"]["ms"]["median"] > 1.5 * shift["ms"]["median"]
