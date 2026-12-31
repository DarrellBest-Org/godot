"""The aaa_character add-on (skin scattering, strand hair, AaaHead) and the Blender-side code that makes its heads."""

from __future__ import annotations

import json
import struct
import sys
from pathlib import Path

import numpy as np
import pytest

from aaa_platform.config import Settings
from aaa_platform.errors import AaaError
from aaa_platform.service import Platform

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "blender" / "character"))

import expressions  # noqa: E402
import groom  # noqa: E402
import scan_maps  # noqa: E402

HEAD = "res://slices/portrait/head"


def _edge_response(at_mm: np.ndarray, width: float) -> np.ndarray:
    """How bright a lit half-plane is ``at_mm`` from its edge when light spreads by Burley's diffusion profile, for a
    diffusion width in millimetres: found by scattering many photons, independently of the shader."""
    rng = np.random.default_rng(0)
    count = 400_000
    # Burley's radial density is a quarter exp(-r/d) and three quarters exp(-r/3d), each uniform in angle.
    radius = np.where(rng.random(count) < 0.25, rng.exponential(1.0, count), rng.exponential(3.0, count))
    offset = np.sort(radius * np.cos(rng.random(count) * 2.0 * np.pi))
    return np.searchsorted(offset, at_mm / width) / count


@pytest.mark.godot
@pytest.mark.render
def test_skin_scatters_by_its_profile(settings: Settings, tmp_path: Path) -> None:
    lines = Platform(settings).build("res://addons/aaa_character/skin_check.gd", [str(tmp_path)], rendered=True)[
        "lines"
    ]
    report = json.loads(next(line for line in lines if line.startswith("BUILD SKIN "))[len("BUILD SKIN ") :])
    width, height = report["size"]
    frames = {
        Path(name).stem: np.fromfile(tmp_path / name, np.float32).reshape(height, width, 4)[..., :3]
        for name in report["files"]
    }
    rows = {name: frame.mean(axis=0) for name, frame in frames.items()}
    at = (np.arange(width) + 0.5 - width / 2) / report["pixels_per_mm"]
    sharp = rows["plain"]
    assert sharp[at < 0].max() < 0.001 and abs(sharp[at > 0] - 0.5).max() < 0.002, "not skin: the edge stays sharp"

    for name in ("edge", "far"):  # the same millimetres on the skin, however far away the camera is
        errors = [
            float(np.sqrt(np.mean((rows[name][:, c] - 0.5 * _edge_response(at, d)) ** 2)))
            for c, d in enumerate(report["profile_mm"])
        ]
        print(json.dumps({name: errors}))
        assert max(errors) < 0.015, (name, errors)
    dark_side = rows["edge"][np.searchsorted(at, -1.0)]
    assert dark_side[0] > dark_side[1] > dark_side[2] > 0.0, "red light goes farthest"

    assert np.abs(rows["step"][at < -0.2]).max() < 0.004, "no light jumps a 3 cm gap in depth"
    lit = frames["texture"][:, at > 6.0, 1]
    assert lit.max() / max(lit.min(), 1e-6) > 2.5, "light is blurred, the skin's own texture is not"
    lit = frames["hues"][:, at > 6.0]
    redness = lit[..., 0] / lit[..., 1]
    assert redness.max() / redness.min() > 1.9, "nor are its blotches: 2.0 in the paint"

    # A cone with the sun behind it, from 1 mm at the top to 6 cm: light comes through where it is thin, nowhere else.
    size = report["cone"]
    red = {
        name: np.fromfile(tmp_path / f"{name}.f32", np.float32).reshape(size, size, 4)[:, size // 2, 0]
        for name in ("stray", "fitted")
    }
    thick = np.linspace(1.0, 60.0, size) > 12.0  # millimetres
    print(json.dumps({name: [float(row[thick].max()), float(row[~thick].max())] for name, row in red.items()}))
    assert red["stray"][thick].max() > 0.1, "Godot's own setting draws a red line across thick flesh"
    assert red["fitted"][thick].max() < 0.005
    assert red["fitted"][~thick].max() > 0.05, "a thin part still glows"
    assert report["fitted"] == 1, "a light is changed once"


def _strands(count: int = 40) -> groom.Strands:
    rng = np.random.default_rng(1)
    root = rng.uniform(-8.0, 8.0, (count, 1, 3))
    points = root + np.linspace(0.0, 1.0, groom.POINTS)[None, :, None] * rng.normal(0.0, 1.0, (count, 1, 3))
    normals = rng.normal(size=(count, 3))
    return groom.Strands(points, groom._unit(normals), rng.uniform(0.01, 0.6, (count, 3)))


def test_groom_file_round_trip(tmp_path: Path) -> None:
    strands = _strands()
    ties = np.arange(40) * 1300  # more than 16 bits in the last ones would show a cut
    groom.write(tmp_path / "a.hair", strands, ties)
    points, normals, colours, tied = groom.read(tmp_path / "a.hair")
    assert np.abs(points - strands.points * 0.01).max() < 5e-6  # centimetres in, metres out, 16 bits
    assert np.abs(normals - strands.normals).max() < 0.005
    assert np.abs(colours - strands.colours).max() < 0.01
    assert (tied == ties).all()


def test_hair_inside_a_mass_of_it_gets_little_light() -> None:
    rng = np.random.default_rng(1)
    root = np.concatenate([rng.uniform(-3.0, 3.0, (6_000, 1, 2)), np.zeros((6_000, 1, 1))], 2)
    points = root + np.linspace(0.0, 1.0, 8)[None, :, None] * [0.0, 0.0, 6.0]
    lit = groom.openness(points, 0.0001)
    light = lit[..., 0]
    middle = np.abs(root[:, 0, :2]).max(1) < 1.0
    assert light.min() >= 0.0 and light.max() <= 1.0
    assert light[middle][:, 4].max() < 0.15 < 0.25 < light[middle][:, -1].min(), "dark inside, lit at the ends"
    assert light[~middle][:, 4].max() > 0.3, "and at the sides"
    edge = root[:, 0, 0] > 2.7
    assert lit[edge][:, 4, 1].mean() > 0.15 and abs(lit[edge][:, 4, 2].mean()) < 0.05, "it comes in from the open side"
    few = groom.openness(points[:20], 0.0001)
    assert few[..., 0].min() > 0.95, "single hairs hide nothing"
    skin = np.concatenate([rng.uniform(-3.0, 3.0, (20_000, 2)), np.zeros((20_000, 1))], 1)
    over = groom.openness(points[:20], 0.0001, (skin, np.tile([0.0, 0.0, 1.0], (20_000, 1))))
    assert 0.6 < over[:, 1, 0].mean() < 0.85, "the head hides what lies below: 9 of the 26 ways, fewer near its edge"
    assert over[:, 1, 3].mean() > 0.4, "so light comes from outside"
    # Hair that runs along a round head from a few places on it is not taken for the inside of the head.
    turn = np.linspace(0.0, 1.6, 40)
    way = np.stack([np.sin(turn), np.zeros(40), np.cos(turn)], 1)
    along = np.stack([(9.0 + off) * way for off in np.linspace(0.05, 0.4, 12)])
    held = way[::8]
    assert groom.openness(along, 0.0001, (9.0 * held, held))[..., 0].min() > 0.3


def test_skin_behind_an_ear_is_not_taken_for_a_head_beside_it() -> None:
    # A round head with a bare place for the ear, a strip behind it that faces back, and hair hanging over the ear.
    way = np.random.default_rng(5).normal(size=(20_000, 3))
    way /= np.linalg.norm(way, axis=1, keepdims=True)
    beside = (way[:, 0] > 0.0) & (np.abs(9.0 * way[:, 1]) < 3.0)
    way = way[~(beside & (np.abs(9.0 * way[:, 2] - 2.0) < 2.0))]
    strip = (way[:, 0] > 0.0) & (np.abs(9.0 * way[:, 1]) < 3.0) & (np.abs(9.0 * way[:, 2] + 0.5) < 0.5)
    faces = np.where(strip[:, None], [0.0, 0.0, -1.0], way)
    root = np.stack([np.full(20, 10.5), np.full(20, -4.0), np.linspace(0.5, 1.5, 20)], 1)
    hair = root[:, None] + np.linspace(0.0, 8.0, 20)[None, :, None] * [0.0, 1.0, 0.0]
    round_head = groom.openness(hair, 0.0001, (9.0 * way, way))[..., 0]
    with_ear = groom.openness(hair, 0.0001, (9.0 * way, faces))[..., 0]
    assert with_ear.min() > 0.9 * round_head.min()


def _hair_frames(settings: Settings, folder: Path, hair: groom.Strands, width: float = 0.0) -> dict[str, np.ndarray]:
    """hair_check.gd's frames, each as the colour at every height of its left and its right patch: (2, height, 3)."""
    groom.write(folder / "a.hair", hair, np.zeros(len(hair.points), int), width)
    lines = Platform(settings).build(
        "res://addons/aaa_character/hair_check.gd", [str(folder / "a.hair"), str(folder)], rendered=True
    )["lines"]
    report = json.loads(next(line for line in lines if line.startswith("BUILD HAIR "))[len("BUILD HAIR ") :])
    across, height = report["size"]
    frames = {}
    for name in ("roots", "before", "behind", "fewer"):
        frame = np.fromfile(folder / name, np.float32).reshape(height, across, 4)[..., :3]
        half = across // 4 if name == "fewer" else 20  # single strands show there, so all of the patch counts
        frames[name] = np.stack([frame[:, at - half : at + half].mean(1) for at in (across // 4, 3 * across // 4)])
    return frames


def _upright(layers: int, skin: list[float]) -> groom.Strands:
    """A sheet of blond hair 4 cm wide and 10 cm high, its front at z = 0 and its layers 2.5 mm apart."""
    x, z = (at.ravel() for at in np.meshgrid(np.linspace(-2.0, 2.0, 60), -0.25 * np.arange(layers)))
    root = np.stack([x, np.zeros(x.size), z], 1)
    points = root[:, None] + np.linspace(0.0, 10.0, 12)[None, :, None] * [0.0, 1.0, 0.0]
    return groom.Strands(points, np.tile(skin, (x.size, 1)), np.tile([0.40, 0.22, 0.10], (x.size, 1)))


@pytest.mark.godot
@pytest.mark.render
def test_hair_is_darker_and_redder_at_the_roots_and_glows_with_a_lamp_behind(
    settings: Settings, tmp_path: Path
) -> None:
    frames = _hair_frames(settings, tmp_path, _upright(1, [0.0, 1.0, 0.0]))
    plain, grown = frames["roots"]
    height = len(plain)
    low, high = int(0.97 * height), int(0.1 * height)
    assert plain[low] == pytest.approx(plain[high], rel=0.03), "one colour, unless asked for"
    assert grown[high] == pytest.approx(plain[high], rel=0.03), "the ends keep theirs"
    assert grown[low].sum() < 0.6 * plain[low].sum(), "darker at the root"
    assert grown[low, 0] / grown[low, 2] > 1.25 * plain[low, 0] / plain[low, 2], "and redder"
    even, forward = frames["behind"][:, height // 2].sum(1) / frames["before"][:, height // 2].sum(1)
    assert even < 1.3, "to all sides alike, unless asked for"
    assert forward > 4.0, "light goes on through the hair more than back"


@pytest.mark.godot
@pytest.mark.render
def test_hair_combed_over_the_head_is_lit_where_it_lies(settings: Settings, tmp_path: Path) -> None:
    # Rooted on the far side of the head, as the hair of a bun is, and lit from this side.
    lit = _hair_frames(settings, tmp_path, _upright(5, [0.0, 0.0, -1.0]), 3e-4)["before"][0].sum(1)
    height = len(lit)
    assert lit[int(0.2 * height)] > 0.02, "far from its root it lies over skin that the lamp reaches"
    assert lit[int(0.97 * height)] < 0.1 * lit[int(0.2 * height)], "the head hides the lamp from its root"


@pytest.mark.godot
@pytest.mark.render
def test_fewer_strands_cover_as_much(settings: Settings, tmp_path: Path) -> None:
    every, few = _hair_frames(settings, tmp_path, _upright(1, [0.0, 1.0, 0.0]))["fewer"].sum(-1).mean(-1)
    assert every > 0.1, "there is hair to compare"
    assert few == pytest.approx(every, rel=0.12), "a quarter of the strands, four times as wide"


@pytest.fixture(scope="module")
def face() -> tuple[Path, list[str]]:
    folder = ROOT / "game" / "slices" / "portrait" / "head"
    return folder, json.loads((folder / "head.json").read_text(encoding="utf-8"))["expressions"]


def _lid_gap(rig: expressions.Face, folder: Path, side: int) -> float:
    """How far open (m) the middle of an eye is, from the kit vertices nearest its lid landmarks."""
    marks = np.array(json.loads((folder / "head.json").read_text(encoding="utf-8"))["landmarks"])
    rest, moved = rig.rest, rig.moved
    at = [int(np.linalg.norm(rest - marks[n], axis=1).argmin()) for n in ((37, 38, 41, 40), (43, 44, 47, 46))[side]]
    return float(moved[at[:2], 1].mean() - moved[at[2:], 1].mean())


def test_a_blink_closes_the_eye_and_only_that_one(face: tuple[Path, list[str]]) -> None:
    folder, names = face
    opened = expressions.read(folder / "head.rig", {}, names)
    blink = expressions.read(folder / "head.rig", {"eyeBlink_L": 1.0}, names)
    assert _lid_gap(opened, folder, 1) > 0.003
    assert abs(_lid_gap(blink, folder, 1)) < 0.0004, "shut, and the lids do not cross"
    assert _lid_gap(blink, folder, 0) == pytest.approx(_lid_gap(opened, folder, 0), abs=1e-5)
    for eye in json.loads((folder / "head.json").read_text(encoding="utf-8"))["eyes"]:
        away = np.linalg.norm(blink.moved - eye["centre"], axis=1)[np.abs(blink.moved - blink.rest).max(axis=1) > 0.002]
        assert away.min() > 0.9 * eye["tip"], "no lid goes through the eyeball"


def test_folds_follow_the_expression(face: tuple[Path, list[str]]) -> None:
    folder, names = face
    marks = np.array(json.loads((folder / "head.json").read_text(encoding="utf-8"))["landmarks"])
    forehead, frown = marks[[19, 24]].mean(0) + np.array([0.0, 0.028, 0.0]), marks[[21, 22]].mean(0)

    def folded(at: np.ndarray, *shapes: str) -> float:
        rig = expressions.read(folder / "head.rig", dict.fromkeys(shapes, 1.0), names)
        flat = np.linalg.norm((rig.rest - at)[:, :2], axis=1)
        return float(rig.folded[(flat < 0.012) & (rig.rest[:, 2] > at[2] - 0.03)].mean())

    raised, lowered = ("browInnerUp_L", "browInnerUp_R"), ("browDown_L", "browDown_R")
    assert folded(forehead, *raised) > 0.5, "raised brows crease the forehead"
    assert folded(frown, *lowered) > 0.5, "lowered ones crease the skin between them"
    assert folded(forehead, *lowered) < 0.1 and folded(frown, *raised) < 0.1, "and not the other way round"
    assert folded(forehead) == folded(forehead, "jawOpen") == 0.0


def test_beard_goes_with_the_jaw(face: tuple[Path, list[str]]) -> None:
    folder, names = face
    corners, rest, moved, _ = expressions.read(folder / "head.rig", {"jawOpen": 0.7}, names)
    points, _, _, ties = groom.read(folder / "beard.hair")
    carried = expressions.follow(points, rest[corners[ties]], moved[corners[ties]])
    patch = np.linalg.norm(moved[corners[ties]] - rest[corners[ties]], axis=2)
    root = np.linalg.norm(carried[:, 0] - points[:, 0], axis=1)
    assert root.max() > 0.01, "the chin drops"
    outside = np.maximum(root - patch.max(axis=1), patch.min(axis=1) - root)
    assert outside.max() < 0.0005, "roots move with the corners of their patch of skin"
    lengths = [np.linalg.norm(np.diff(p, axis=1), axis=2).sum(axis=1) for p in (points, carried)]
    assert np.allclose(lengths[0], lengths[1], rtol=1e-6), "hair does not stretch"


@pytest.mark.godot
def test_head_is_put_together(settings: Settings, tmp_path: Path) -> None:
    good = tmp_path / "good.hair"
    row = _upright(1, [0.0, 1.0, 0.0])  # 60 strands on 4 cm, one after the other in the file as grooms have them
    groom.write(good, row, np.zeros(60, int))
    result = Platform(settings).build("res://addons/aaa_character/head_check.gd", [HEAD, str(good)])
    line = next(line for line in result["lines"] if line.startswith("BUILD HEAD "))
    report = json.loads(line[len("BUILD HEAD ") :])

    assert report["meshes"]["Skin"] == ["skin.gdshader", "skin.gdshader"]
    assert set(report["meshes"]["Teeth"] + report["meshes"]["Mouth"]) == {"mouth.gdshader"}
    assert report["meshes"]["EyeL"] == report["meshes"]["EyeR"] == ["eye.gdshader"]
    assert report["meshes"]["Garment"] == ["cloth.gdshader"]
    assert set(report["hair"]) == {"Scalp", "Beard", "Brows", "Fuzz", "Lashes"}
    folder = settings.project / "slices" / "portrait" / "head"
    for name, triangles in report["hair"].items():
        strands, points = struct.unpack_from("<II", (folder / f"{name.lower()}.hair").read_bytes(), 4)
        built = strands if name in ("Brows", "Lashes") else int(strands / 4 + 0.5)
        assert triangles == built * (points - 1) * 2, f"{name}: a quarter, unless a game asks for more"
        assert report["close_up"][name] == strands * (points - 1) * 2, f"{name}: all of them close up"
    assert report["children_after_rebuild"] == report["children"] == 1, "building again replaces the head"

    whole = 60 * (row.points.shape[1] - 1) * 2
    assert report["grooms"] == [[whole, whole // 2, whole // 4]]
    roots = np.array(report["roots"])
    assert len(roots) == 15 and np.ptp(roots) > 0.034, "from all over the head, not its first quarter"
    assert np.diff(roots).max() < 0.006, "no bare patch between them"

    face = report["face"]
    assert len(face["expressions"]) == 55
    assert face["smile"] == {"mouthSmile_L": 0.75}
    assert face["by_property"] == 0.5
    assert face["gaze_at_point"][0] == pytest.approx(45.0, abs=6.0)
    assert face["eye_turned"] == pytest.approx([20.0, 10.0], abs=0.1)
    follow = {f"eyeLook{way}": strength for way, strength in
              (("Out_L", 20 / 35), ("In_R", 20 / 35), ("Up_L", 10 / 35), ("Up_R", 10 / 35))}  # fmt: skip
    assert face["lids_follow"] == pytest.approx(follow, abs=1e-3)
    blinks = np.array(face["blinks"])
    starts = int(np.sum((blinks[1:] > 0.5) & (blinks[:-1] <= 0.5)))
    assert 3 <= starts <= 12 and blinks.max() == 1.0, "20 s of life: some blinks, each a full one"
    assert np.mean(blinks > 0.01) < 0.25, "the eyes are open most of the time"
    assert face["at_rest"] == {}
    assert face["neck_still"] is False
    assert face["neck_turned"] == [True, *(pytest.approx(v, abs=1e-5) for v in (0.025, -0.1, 0.05 * 3**0.5 / 2))]


@pytest.mark.godot
@pytest.mark.parametrize(("damage", "complaint"), [("short", "is damaged"), ("alien", "is not a face rig")])
def test_bad_rigs_are_refused(
    settings: Settings, tmp_path: Path, face: tuple[Path, list[str]], damage: str, complaint: str
) -> None:
    path = tmp_path / "bad.rig"
    data = (face[0] / "head.rig").read_bytes()
    path.write_bytes(data[:-5000] if damage == "short" else b"NOPE" + data[4:])
    with pytest.raises(AaaError) as refused:
        Platform(settings).build("res://addons/aaa_character/head_check.gd", [HEAD, str(path)])
    assert complaint in json.dumps(refused.value.to_dict())


@pytest.mark.godot
@pytest.mark.parametrize(("damage", "complaint"), [("short", "is damaged"), ("alien", "is not a groom")])
def test_bad_grooms_are_refused(settings: Settings, tmp_path: Path, damage: str, complaint: str) -> None:
    path = tmp_path / "bad.hair"
    groom.write(path, _strands(40), np.zeros(40, int))
    data = path.read_bytes()
    path.write_bytes(data[:-6] if damage == "short" else b"NOPE" + data[4:])
    with pytest.raises(AaaError) as refused:
        Platform(settings).build("res://addons/aaa_character/head_check.gd", [HEAD, str(path)])
    assert complaint in json.dumps(refused.value.to_dict())


def test_delight_takes_the_light_out_of_a_photo() -> None:
    rng = np.random.default_rng(2)
    normal = rng.normal(size=(200, 200, 3))
    normal[..., 2] = np.abs(normal[..., 2])
    normal /= np.linalg.norm(normal, axis=-1, keepdims=True)
    # Even skin, lit warm from the upper left: an uneven, orange photo.
    shading = np.exp(0.5 * normal @ np.array([-0.6, 0.6, 0.5]))[..., None]
    photo = (scan_maps.SKIN_ALBEDO * np.array([1.5, 0.9, 0.5]) * shading).astype(np.float32)
    light = scan_maps.fit_light(photo, normal, np.ones((200, 200), bool))
    out = scan_maps.delight(photo, normal, light)

    def spread(image: np.ndarray) -> float:
        return float(np.log2(image.mean(-1)).std())

    assert spread(out) < 0.15 * spread(photo), (spread(out), spread(photo))
    assert np.allclose(np.median(out, axis=(0, 1)), scan_maps.SKIN_ALBEDO, rtol=0.05)
