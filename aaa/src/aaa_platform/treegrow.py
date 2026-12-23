"""Grows a tree from a species recipe: for species nobody has scanned.

The crown is an envelope filled with points that stand for free light. Branches grow towards the points nearest to
them and use them up (space colonisation, Runions et al. 2007), so forks, bends and gaps come out of the competition
instead of a rule. Thickness follows the tips a branch carries (da Vinci's rule, its exponent solved so that the foot
has the recipe's girth). Bark is a scan wrapped round the tubes; leaves are small bent cards of one sprig each
(``sprigs.py``), so a crown of a hundred thousand leaves is twenty thousand cards. Same recipe and seed, same tree.

All lengths are metres, y is up, and the foot of the trunk is the origin.
"""

from __future__ import annotations

import json
from dataclasses import dataclass, replace
from pathlib import Path
from typing import Any

import numpy as np
from PIL import Image
from scipy import ndimage
from scipy.spatial import cKDTree

from aaa_platform import foliage, glb, sprigs
from aaa_platform.errors import AaaError
from aaa_platform.glb import Part

SUNK = 0.35  # metres of trunk under the ground
UP = np.array([0.0, 1.0, 0.0])
GOLDEN = 2.399963  # radians between one sprig and the next round a twig
MAX_STEPS = 400
AIR_CELL = 0.14  # metres: leaves are counted in cubes of this size to find how much sky a point sees
AIR_WAYS = 48  # directions looked in


@dataclass(frozen=True)
class Tree:
    wood: Part
    leaves: Part
    stats: dict[str, float]
    fruit: Part | None = None
    bare_wood: Part | None = None


@dataclass(frozen=True)
class Skeleton:
    """Nodes with their parent's index (-1 at a foot; a parent always comes before its children) and radius."""

    points: np.ndarray
    parent: np.ndarray
    radius: np.ndarray


def mid_recipe(recipe: dict[str, Any]) -> dict[str, Any]:
    """Derives a lighter middle-distance recipe from ``recipe`` while keeping trunk, crown and branching identical
    so the skeleton and silhouette match the near tree for the same seed (55-80% fewer triangles, 4x less texture)."""
    out = dict(recipe)
    out["detail"] = float(recipe.get("detail", 1.0)) * 0.42
    out["wood_simplify"] = float(recipe.get("wood_simplify", 1.0)) * 2.4
    if recipe.get("dead"):
        dead = dict(recipe["dead"])
        # Keep min_radius intact so the trunk and primary snag height match the near model; save tris via coarser tubes.
        dead["peel_flaps"] = max(8, round(float(dead.get("peel_flaps", 30)) * 0.4))
        dead["texture_size"] = min(int(dead.get("texture_size", 512)), 256)
        out["dead"] = dead
        return out
    out["thinnest"] = max(float(recipe.get("thinnest", 0.0)), float(recipe["trunk"]["radius"]) * 0.08, 0.016)
    sp = dict(recipe["sprigs"])
    # Area-preserving card reduction: 34% of sprigs scaled by 1.58x in length keeps ~85% of projected leaf area
    # without pushing the outer crown silhouette past the near tree's spread.
    sp["most"] = max(120, round(float(sp["most"]) * 0.34))
    sp["spacing"] = float(sp["spacing"]) * 1.70
    sp["length"] = float(sp["length"]) * 1.58
    sp["bends"] = 1
    out["sprigs"] = sp
    lv = dict(recipe["leaves"])
    lv["size"] = min(int(lv.get("size", 2048)), 1024)
    out["leaves"] = lv
    if recipe.get("fruit"):
        fr = dict(recipe["fruit"])
        fr["most"] = max(32, round(float(fr["most"]) * 0.40))
        fr["span"] = float(fr["span"]) * 1.25
        fr["size"] = min(int(fr.get("size", 512)), 256)
        out["fruit"] = fr
    return out


def build(recipe_path: Path, out: Path, seed: int = 0, mid: bool = False) -> dict[str, Any]:
    """Grows ``recipe_path``'s species (or its lighter middle-distance LOD when ``mid=True``) and writes a .glb."""
    recipe = read(recipe_path)
    if mid:
        recipe = mid_recipe(recipe)
    bark = _bark(recipe["bark"])
    if recipe.get("dead"):
        tree = grow(recipe, seed, 0.0)
        assert tree.bare_wood is not None
        bare_tex = sprigs.bare_wood_textures(recipe["dead"], int(recipe["dead"].get("texture_size", 512)), seed)
        parts = [
            glb.Surface(f"{out.stem}_bark", tree.wood, *bark),
            glb.Surface(f"{out.stem}_bare_wood", tree.bare_wood, *bare_tex, roughness=0.9),
        ]
    else:
        leaf = sprigs.compose(recipe, recipe_path.parent)
        tree = grow(recipe, seed, float(np.mean(np.asarray(leaf[0].getchannel("A")) > 127)))
        parts = [
            glb.Surface(f"{out.stem}_bark", tree.wood, *bark),
            glb.Surface(f"{out.stem}_leaves", tree.leaves, *leaf, roughness=0.6, cut_out=True),
        ]
        if tree.fruit is not None:
            fruit_tex = sprigs.compose_fruit(recipe, seed)
            rough = float(recipe["fruit"].get("roughness", 0.42))
            parts.append(glb.Surface(f"{out.stem}_fruit", tree.fruit, *fruit_tex, roughness=rough, cut_out=True))
    glb.write(out, out.stem, parts)
    return {"ok": True, "model": str(out), "seed": seed, "bytes": out.stat().st_size, **tree.stats}


def read(path: Path) -> dict[str, Any]:
    try:
        recipe = dict(json.loads(path.read_text(encoding="utf-8")))
        crown, trunk, rules = recipe["crown"], recipe["trunk"], recipe["branching"]
        dead = recipe.get("dead")
        foliage_ok = (
            bool(dead) and dead["min_radius"] > 0 and 0.0 <= float(dead.get("bark_loss", 0.45)) <= 1.0
            if dead
            else (
                all(recipe["sprigs"][key] > 0 for key in ("bearing_radius", "spacing", "length", "most"))
                and len(recipe["sprigs"]["grid"]) == 2
                and bool(recipe["leaves"].get("photos") or recipe["leaves"].get("shapes"))
                and _fruit_ok(recipe.get("fruit"))
            )
        )
        sound = (
            crown["top"] > crown["base"] >= 0
            and crown["radius"] > 0
            and 10 <= crown["points"] <= 100_000
            and len(crown["profile"]) >= 2
            and max(crown["profile"]) > 0
            and trunk["radius"] > rules.get("twig_radius", 0.004) > 0
            and trunk["clear"] > 0
            and 0 < rules["step"] <= rules["influence"]
            and rules["kill"] > rules["step"] / 2
            and recipe["bark"]["width"] > 0
            and recipe["bark"]["height"] > 0
            and foliage_ok
        )
    except FileNotFoundError as error:
        raise AaaError("not_found", f"No recipe at {path}.") from error
    except (OSError, ValueError, KeyError, TypeError) as error:
        raise AaaError("bad_recipe", f"{path.name} is not a tree recipe: {error!r}") from error
    if not sound:
        raise AaaError(
            "bad_recipe",
            f"{path.name}: the crown's top above its base, 10 to 100,000 points, a step no longer than the influence, "
            "a kill distance over half a step, a trunk thicker than a twig, and sizes above zero.",
        )
    return recipe


def _fruit_ok(fruit: dict[str, Any] | None) -> bool:
    if fruit is None:
        return True
    return (
        fruit.get("kind") in ("panicle", "umbel")
        and all(fruit[key] > 0 for key in ("span", "berry_radius", "berries", "most"))
        and len(fruit.get("colour", [])) == 3
    )


def _bark(rules: dict[str, Any]) -> tuple[Image.Image, Image.Image]:
    """A bark scan of Poly Haven's, its colour nudged to the species (``saturation``, ``gain``)."""
    colour, normal = foliage.poly_haven({"resolution": "1k", **rules}, ("albedo", "normal"))
    albedo = np.asarray(Image.open(colour).convert("RGB"), np.float32) / 255
    luma = (albedo @ np.array([0.2126, 0.7152, 0.0722], np.float32))[..., None]
    albedo = (luma + (albedo - luma) * rules.get("saturation", 1.0)) * np.asarray(rules.get("gain", [1, 1, 1]))
    picture = Image.fromarray((np.clip(albedo, 0, 1) * 255 + 0.5).astype(np.uint8))
    return picture, Image.open(normal).convert("RGB")


def grow(recipe: dict[str, Any], seed: int = 0, leafy: float = 0.4) -> Tree:
    """``leafy``: the share of a sprig's card its leaves cover."""
    rng = np.random.default_rng(seed)
    skeleton = _skeleton(recipe, rng)
    chains = _chains(skeleton)
    if recipe.get("dead"):
        wood, bare_wood, dead_stats = _dead_wood(skeleton, chains, recipe, rng)
        empty = Part(np.zeros((0, 3)), np.zeros((0, 3)), np.zeros((0, 2)), np.zeros((0, 3), int))
        both = np.concatenate([wood.points, bare_wood.points]) if len(bare_wood.points) else wood.points
        return Tree(
            wood,
            empty,
            {
                "height": round(float(both[:, 1].max()), 3),
                "spread": round(float(np.ptp(both[:, [0, 2]], axis=0).mean()), 3),
                "branches": int(dead_stats["kept_chains"]),
                "sprigs": 0,
                "dead_inner_twigs": 0,
                "fruit_clusters": 0,
                "triangles": len(wood.triangles) + len(bare_wood.triangles),
                **dead_stats,
            },
            bare_wood=bare_wood,
        )
    wood = _tubes(skeleton, chains, recipe, rng)
    leaves, count, dead_inner = _sprigs(skeleton, chains, recipe, rng)
    fruit, fruit_count = _fruit(skeleton, recipe, rng)
    leaves, wood = _in_shade(leaves, leaves, leafy), _in_shade(wood, leaves, leafy)
    if fruit is not None:
        fruit = _in_shade(fruit, leaves, leafy)
    top = max(float(wood.points[:, 1].max()), float(leaves.points[:, 1].max()))
    reach = leaves.points[:, [0, 2]]
    tri_count = len(wood.triangles) + len(leaves.triangles) + (len(fruit.triangles) if fruit is not None else 0)
    return Tree(
        wood,
        leaves,
        {
            "height": round(top, 3),
            "spread": round(float(np.ptp(reach, axis=0).mean()), 3),
            "branches": len(chains),
            "sprigs": count,
            "dead_inner_twigs": dead_inner,
            "fruit_clusters": fruit_count,
            "triangles": tri_count,
        },
        fruit=fruit,
    )


def _unit(v: np.ndarray) -> np.ndarray:
    return np.asarray(v / np.maximum(np.linalg.norm(v, axis=-1, keepdims=True), 1e-9))


def _crown_points(crown: dict[str, Any], rng: np.random.Generator) -> np.ndarray:
    """Free light: points in the envelope, most of them in clumps near its surface, where a real crown holds its
    leaves. ``profile`` is the envelope's radius from the crown's base to its top, as shares of ``radius``."""
    base, top, radius = crown["base"], crown["top"], crown["radius"]
    profile = np.asarray(crown["profile"], float)
    levels = np.linspace(0.0, 1.0, len(profile))
    phase = rng.uniform(0, 2 * np.pi, 3)

    def limit(share: np.ndarray, angle: np.ndarray) -> np.ndarray:
        uneven = sum(np.sin(angle * k + phase[k - 1] + share * 3.0 * k) / k for k in (1, 2, 3)) / 1.8
        return np.asarray(radius * np.interp(share, levels, profile) * (1.0 + crown.get("uneven", 0.15) * uneven))

    def scatter(count: int, shell: float) -> np.ndarray:
        share = rng.uniform(0.0, 1.0, count * 4)
        chance = np.interp(share, levels, profile) ** 2
        share = share[rng.uniform(0, max(float(np.max(chance)), 1e-6), len(share)) < chance][:count]
        angle = rng.uniform(0, 2 * np.pi, len(share))
        out = limit(share, angle) * rng.uniform(shell**2, 1.0, len(share)) ** 0.5
        return np.stack([out * np.cos(angle), base + share * (top - base), out * np.sin(angle)], axis=1)

    total, clumped = int(crown["points"]), crown.get("clumped", 0.6)
    middles = scatter(int(crown.get("clumps", 40)), 0.55)
    pick = middles[rng.integers(0, len(middles), int(total * clumped))]
    size = crown.get("clump_radius", 0.16) * radius
    clumps = pick + rng.normal(0, size / 2, pick.shape) * np.array([1.0, 0.7, 1.0])
    points = np.concatenate([scatter(total - len(clumps), crown.get("shell", 0.3)), clumps])
    return np.asarray(points[points[:, 1] > base * 0.9])


def _stems(recipe: dict[str, Any], rng: np.random.Generator) -> tuple[list[np.ndarray], list[int]]:
    """What stands before the crown takes over: trunks, and the leaders a trunk splits into."""
    trunk, step = recipe["trunk"], recipe["branching"]["step"]
    nodes: list[np.ndarray] = []
    parent: list[int] = []

    def run(start: np.ndarray, at: int, heading: np.ndarray, length: float, wander: float, rise: float) -> int:
        here, last = start, at
        for _ in range(max(1, round(length / step))):
            heading = _unit(heading + rng.normal(0, wander, 3) + UP * rise)
            here = here + heading * step
            nodes.append(here)
            parent.append(last)
            last = len(nodes) - 1
        return last

    turn = rng.uniform(0, 2 * np.pi)
    for stem in range(int(trunk.get("stems", 1))):
        angle = turn + stem * 2 * np.pi / int(trunk.get("stems", 1)) + rng.normal(0, 0.2)
        aside = np.array([np.cos(angle), 0.0, np.sin(angle)])
        lean = np.radians(trunk.get("lean", 0.0)) * rng.uniform(0.6, 1.2)
        foot = aside * (recipe["trunk"]["radius"] * 0.9 if int(trunk.get("stems", 1)) > 1 else 0.0)
        nodes.append(foot)
        parent.append(-1)
        heading = _unit(UP * np.cos(lean) + aside * np.sin(lean))
        fork = run(foot, len(nodes) - 1, heading, trunk["clear"], trunk.get("wander", 0.04), trunk.get("rise", 0.0))
        for leader in range(int(trunk.get("leaders", 0))):
            around = angle + (leader + rng.uniform(-0.25, 0.25)) * 2 * np.pi / int(trunk["leaders"])
            low = np.radians(rng.uniform(*trunk["leader_angle"]))
            away = np.array([np.cos(around), 0.0, np.sin(around)])
            heading = _unit(UP * np.cos(low) + away * np.sin(low))
            length = trunk["leader_length"] * rng.uniform(0.75, 1.2)
            off = fork - min(
                leader, int(trunk["clear"] / step / 3)
            )  # leaders leave one above another, not from a point
            run(nodes[off], off, heading, length, trunk.get("leader_wander", 0.12), trunk.get("leader_rise", 0.02))
    return nodes, parent


def _skeleton(recipe: dict[str, Any], rng: np.random.Generator) -> Skeleton:
    rules = recipe["branching"]
    step, influence, kill = rules["step"], rules["influence"], rules["kill"]
    light = _crown_points(recipe["crown"], rng)
    nodes, parent = _stems(recipe, rng)
    points, parents = np.asarray(nodes), np.asarray(parent)
    pull = np.array([0.0, rules.get("lift", 0.0), 0.0])
    for _ in range(MAX_STEPS):
        if not len(light):
            break
        far, near = cKDTree(points).query(light)
        light, near, far = light[far > kill], near[far > kill], far[far > kill]
        reached = far < influence
        if not len(light):
            break
        if not reached.any():  # nobody sees light yet: the closest node reaches for it
            closest = int(np.argmin(far))
            reached = np.arange(len(light)) == closest
        towards = np.zeros_like(points)
        np.add.at(towards, near[reached], _unit(light[reached] - points[near[reached]]))
        growing = np.unique(near[reached])
        inward = np.where(parents[growing] >= 0, parents[growing], growing)
        ahead = _unit(points[growing] - points[inward])
        # A twig keeps some of its own heading, wavers, and bends up (light) or down (weight).
        heading = _unit(towards[growing]) + ahead * rules.get("stiffness", 0.3) + pull
        outer_droop = float(rules.get("outer_droop", 0.0))
        if outer_droop > 0.0:
            radial = np.hypot(points[growing, 0], points[growing, 2]) / recipe["crown"]["radius"]
            heading = heading - UP * (outer_droop * np.clip((radial - 0.55) / 0.45, 0.0, 1.0)[:, None])
        heading = _unit(heading + rng.normal(0, rules.get("gnarl", 0.1), heading.shape))
        fresh = points[growing] + heading * step
        room = cKDTree(points).query(fresh)[0] > step * 0.45  # two opposed points pull a node to and fro for ever
        if not room.any():
            break
        points = np.concatenate([points, fresh[room]])
        parents = np.concatenate([parents, growing[room]])
    outer_weeps = int(rules.get("outer_weeps", 0))
    if outer_weeps > 0:
        crown = recipe["crown"]
        childless = np.ones(len(parents), bool)
        childless[parents[parents >= 0]] = False
        radial = np.hypot(points[:, 0], points[:, 2])
        tips = np.flatnonzero(
            childless
            & (radial > crown["radius"] * 0.58)
            & (points[:, 1] > crown["base"] + (crown["top"] - crown["base"]) * 0.12)
        )
        for _ in range(outer_weeps):
            if not len(tips):
                break
            out = _unit(np.stack([points[tips, 0], np.zeros(len(tips)), points[tips, 2]], axis=1))
            weep = _unit(-UP * 0.8 + out * 0.32 + rng.normal(0, rules.get("gnarl", 0.12) * 0.6, (len(tips), 3)))
            fresh = points[tips] + weep * (step * 0.85)
            start = len(points)
            points = np.concatenate([points, fresh])
            parents = np.concatenate([parents, tips])
            tips = np.arange(start, len(points))
    return Skeleton(points, parents, _radii(parents, recipe))


def _radii(parent: np.ndarray, recipe: dict[str, Any]) -> np.ndarray:
    tips = np.zeros(len(parent))
    childless = np.ones(len(parent), bool)
    childless[parent[parent >= 0]] = False
    tips[childless] = 1.0
    for node in range(len(parent) - 1, -1, -1):
        if parent[node] >= 0:
            tips[parent[node]] += tips[node]
    foot, tip = recipe["trunk"]["radius"], recipe["branching"].get("twig_radius", 0.004)
    most = float(np.max(tips))
    exponent = np.log(max(most, 2.0)) / np.log(foot / tip)
    return np.asarray(tip * tips ** (1.0 / exponent))


def _chains(skeleton: Skeleton) -> list[np.ndarray]:
    """Runs of nodes that make one tube each: at a fork the thickest child carries on, the others start their own
    tube at the fork's node, inside the wood."""
    children: list[list[int]] = [[] for _ in skeleton.parent]
    starts = []
    for node, up in enumerate(skeleton.parent):
        if up < 0:
            starts.append((node, -1))
        else:
            children[up].append(node)
    chains = []
    while starts:
        node, inside = starts.pop()
        run = [inside] if inside >= 0 else []
        while True:
            run.append(node)
            if not children[node]:
                break
            order = sorted(children[node], key=lambda child: -skeleton.radius[child])
            starts += [(child, node) for child in order[1:]]
            node = order[0]
        chains.append(np.asarray(run))
    return chains


def _smooth(points: np.ndarray, rounds: int) -> np.ndarray:
    """Takes the lattice's kinks out of a branch; its ends stay where they are."""
    points = points.copy()
    for _ in range(rounds):
        if len(points) > 2:
            points[1:-1] = points[1:-1] * 0.5 + (points[:-2] + points[2:]) * 0.25
    return points


def _frames(points: np.ndarray) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    """Heading, and two sides that do not twist along the way (parallel transport)."""
    heading = _unit(np.gradient(points, axis=0))
    side = np.zeros_like(points)
    first = np.cross(heading[0], UP if abs(heading[0][1]) < 0.9 else np.array([1.0, 0.0, 0.0]))
    side[0] = _unit(first)
    for i in range(1, len(points)):
        side[i] = _unit(side[i - 1] - heading[i] * (side[i - 1] @ heading[i]))
    return heading, side, np.cross(heading, side)


def _tubes(skeleton: Skeleton, chains: list[np.ndarray], recipe: dict[str, Any], rng: np.random.Generator) -> Part:
    bark, trunk = recipe["bark"], recipe["trunk"]
    detail, thinnest = recipe.get("detail", 1.0), recipe.get("thinnest", 0.0)
    points, normals, uvs, triangles = [], [], [], []
    at = 0
    for chain in chains:
        line = _smooth(skeleton.points[chain], recipe["branching"].get("smooth", 2))
        size = skeleton.radius[chain].copy()
        foot = skeleton.parent[chain[0]] < 0
        if not foot:  # the first node is the parent's: start at this branch's own girth
            inside, size[0] = size[0], min(size[1], size[0])
        if size.max() < thinnest:
            continue
        reach = np.concatenate([[0.0], np.cumsum(np.linalg.norm(np.diff(line, axis=0), axis=1))])
        size = _eased(size, reach)
        if not foot:  # the collar: a branch widens where it leaves the wood it grew from
            size = np.minimum(size * (1.0 + 0.7 * np.exp(-reach / (3.0 * size[0]))), max(inside, float(size[0])))
        size[-1] *= 0.5
        keep = _worth_keeping(line, size, float(recipe.get("wood_simplify", 1.0)))
        line, size = line[keep], size[keep]
        if foot:
            line, size = _denser_foot(line, size)
        sides = int(np.clip(round(3 + 26 * detail * float(size.max()) ** 0.62), 3, 28))
        heading, side, other = _frames(line)
        angle = np.linspace(0, 2 * np.pi, sides + 1)
        ring = np.cos(angle)[None, :, None] * side[:, None] + np.sin(angle)[None, :, None] * other[:, None]
        width = np.repeat(size[:, None], sides + 1, axis=1)
        if foot:
            low = np.exp(-np.maximum(line[:, 1], 0.0) / trunk.get("flare_height", 0.4))[:, None]
            lobes = int(trunk.get("roots", 5))
            wave = 0.5 + 0.5 * np.cos(lobes * angle + rng.uniform(0, 6.28) + 0.6 * np.sin(angle + rng.uniform(0, 6.28)))
            width = width * (1.0 + trunk.get("flare", 0.4) * low * (0.45 + 0.9 * wave[None]))
        around = max(1, round(2 * np.pi * float(np.median(size)) / bark["width"]))
        along = np.concatenate([[0.0], np.cumsum(np.linalg.norm(np.diff(line, axis=0), axis=1))]) / bark["height"]
        ring_points = line[:, None] + ring * width[:, :, None]
        slope = np.gradient(size, np.maximum(along * bark["height"], np.arange(len(size)) * 1e-6))
        facing = _unit(ring - heading[:, None] * np.clip(slope, -1.0, 1.0)[:, None, None])
        points.append(ring_points.reshape(-1, 3))
        normals.append(facing.reshape(-1, 3))
        u = np.broadcast_to(angle / (2 * np.pi) * around + rng.uniform(), (len(line), sides + 1))
        v = np.broadcast_to((along + rng.uniform())[:, None], u.shape)
        uvs.append(np.stack([u, -v], axis=2).reshape(-1, 2))
        rows, columns = np.meshgrid(np.arange(len(line) - 1), np.arange(sides), indexing="ij")
        a = at + (rows * (sides + 1) + columns).reshape(-1)
        b, c, d = a + 1, a + sides + 1, a + sides + 2
        triangles += [np.stack([a, c, b], axis=1), np.stack([b, c, d], axis=1)]
        at += len(line) * (sides + 1)
    faces = np.concatenate(triangles)
    every, facing = np.concatenate(points), np.concatenate(normals)
    # glTF's front is counter-clockwise: turn the faces that look into the wood.
    corner = every[faces]
    out = np.einsum("ij,ij->i", np.cross(corner[:, 1] - corner[:, 0], corner[:, 2] - corner[:, 0]), facing[faces[:, 0]])
    faces[out < 0] = faces[out < 0][:, ::-1]
    return Part(every, facing, np.concatenate(uvs), faces)


def _dead_wood(
    skeleton: Skeleton, chains: list[np.ndarray], recipe: dict[str, Any], rng: np.random.Generator
) -> tuple[Part, Part, dict[str, float]]:
    """Standing dead snag: fine twigs pruned off, limbs snapped into jagged splinters, bark patched off and peeling."""
    bark, trunk, dead = recipe["bark"], recipe["trunk"], recipe["dead"]
    detail = float(recipe.get("detail", 1.0))
    min_r = float(dead["min_radius"])
    break_chance = float(dead.get("break_chance", 0.75))
    bark_loss = float(dead.get("bark_loss", 0.45))
    flap_budget = int(dead.get("peel_flaps", 30))

    b_pts, b_nrm, b_uv, b_tri = [], [], [], []
    w_pts, w_nrm, w_uv, w_tri = [], [], [], []
    b_at, w_at = 0, 0
    kept, broken, flaps = 0, 0, 0
    min_tip = float("inf")
    flap_sites: list[tuple[np.ndarray, np.ndarray, np.ndarray, np.ndarray, float]] = []

    for chain in chains:
        line = _smooth(skeleton.points[chain], recipe["branching"].get("smooth", 2))
        size = skeleton.radius[chain].copy()
        foot = skeleton.parent[chain[0]] < 0
        if not foot:
            inside, size[0] = size[0], min(size[1], size[0])
        # Prune every fine twig below min_radius: a standing snag keeps only stout limbs and stubs.
        thick = size >= min_r
        if not thick.any():
            continue
        last_thick = int(len(thick) - 1 - np.argmax(thick[::-1]))
        if last_thick < 1:
            continue
        line, size = line[: last_thick + 1], size[: last_thick + 1]
        # Snap off outer portions of limbs (and optionally the main snag top) for irregular broken ends.
        if foot and dead.get("broken_top", True) and len(line) > 4:
            cut = max(3, round(len(line) * float(rng.uniform(0.76, 0.90))))
            line, size = line[:cut], size[:cut]
            broken += 1
        elif not foot and len(line) > 3 and rng.uniform() < break_chance:
            cut = max(2, round(len(line) * float(rng.uniform(0.58, 0.88))))
            line, size = line[:cut], size[:cut]
            broken += 1
        else:
            broken += 1
        kept += 1
        reach = np.concatenate([[0.0], np.cumsum(np.linalg.norm(np.diff(line, axis=0), axis=1))])
        size = _eased(size, reach)
        if not foot:
            size = np.minimum(size * (1.0 + 0.65 * np.exp(-reach / (3.0 * size[0]))), max(inside, float(size[0])))
        size = np.maximum(size, min_r)
        min_tip = min(min_tip, float(size[-1]))
        keep = _worth_keeping(line, size, float(recipe.get("wood_simplify", 1.0)))
        line, size = line[keep], size[keep]
        if foot:
            line, size = _denser_foot(line, size)
        sides = int(np.clip(round(4 + 24 * detail * float(size.max()) ** 0.62), 4, 24))
        heading, side, other = _frames(line)
        angle = np.linspace(0, 2 * np.pi, sides + 1)
        ring = np.cos(angle)[None, :, None] * side[:, None] + np.sin(angle)[None, :, None] * other[:, None]
        width = np.repeat(size[:, None], sides + 1, axis=1)
        if foot:
            low = np.exp(-np.maximum(line[:, 1], 0.0) / trunk.get("flare_height", 0.4))[:, None]
            lobes = int(trunk.get("roots", 5))
            wave = 0.5 + 0.5 * np.cos(lobes * angle + rng.uniform(0, 6.28))
            width = width * (1.0 + trunk.get("flare", 0.4) * low * (0.45 + 0.9 * wave[None]))
        around = max(1, round(2 * np.pi * float(np.median(size)) / bark["width"]))
        along = np.concatenate([[0.0], np.cumsum(np.linalg.norm(np.diff(line, axis=0), axis=1))]) / bark["height"]
        slope = np.gradient(size, np.maximum(along * bark["height"], np.arange(len(size)) * 1e-6))
        facing = _unit(ring - heading[:, None] * np.clip(slope, -1.0, 1.0)[:, None, None])
        u = np.broadcast_to(angle / (2 * np.pi) * around + rng.uniform(), (len(line), sides + 1))
        v = np.broadcast_to((along + rng.uniform())[:, None], u.shape)
        uv = np.stack([u, -v], axis=2).reshape(-1, 2)

        # Split faces into retained bark vs exposed bare wood (inset radially by bark thickness).
        rows, columns = np.meshgrid(np.arange(len(line) - 1), np.arange(sides), indexing="ij")
        a = (rows * (sides + 1) + columns).reshape(-1)
        quads = np.stack([a, a + sides + 1, a + 1, a + 1, a + sides + 1, a + sides + 2], axis=1).reshape(-1, 2, 3)
        mid_along = (along[rows] + along[rows + 1]) * 0.5
        mid_ang = (angle[columns] + angle[columns + 1]) * 0.5
        ph = rng.uniform(0.0, 2 * np.pi, 3)
        patch = (
            np.sin(mid_along * 2.1 + ph[0]) * np.cos(mid_ang + ph[1])
            + 0.6 * np.sin(mid_along * 4.5 + mid_ang * 2.0 + ph[2])
        ).reshape(-1)
        is_bare = patch < np.quantile(patch, bark_loss) if len(patch) > 1 else np.zeros(len(patch), bool)
        bark_pts = (line[:, None] + ring * width[:, :, None]).reshape(-1, 3)
        inset = np.minimum(0.012, width * 0.14)
        bare_pts = (line[:, None] + ring * np.maximum(width - inset, 0.005)[:, :, None]).reshape(-1, 3)
        if (~is_bare).any():
            b_pts.append(bark_pts)
            b_nrm.append(facing.reshape(-1, 3))
            b_uv.append(uv)
            b_tri.append(quads[~is_bare].reshape(-1, 3) + b_at)
            b_at += len(bark_pts)
        if is_bare.any():
            w_pts.append(bare_pts)
            w_nrm.append(facing.reshape(-1, 3))
            w_uv.append(uv)
            w_tri.append(quads[is_bare].reshape(-1, 3) + w_at)
            w_at += len(bare_pts)
        # Collect anchor sites for peeling bark flaps along stout trunk and primary limbs (~2 per metre).
        if size.max() >= 0.06 and len(line) > 2:
            for r_idx in range(len(line) - 1):
                if size[r_idx] < 0.06:
                    continue
                seg_len = float(np.linalg.norm(line[r_idx + 1] - line[r_idx]))
                for sub in range(max(1, round(seg_len / 0.55))):
                    frac = (sub + float(rng.uniform(0.15, 0.85))) / max(1, round(seg_len / 0.55))
                    pos = line[r_idx] * (1.0 - frac) + line[r_idx + 1] * frac
                    if pos[1] <= 0.35:
                        continue
                    r_here = float(size[r_idx] * (1.0 - frac) + size[r_idx + 1] * frac)
                    ang = float(rng.uniform(0.0, 2 * np.pi))
                    rad_dir = np.cos(ang) * side[r_idx] + np.sin(ang) * other[r_idx]
                    tang_dir = -np.sin(ang) * side[r_idx] + np.cos(ang) * other[r_idx]
                    flap_sites.append((pos, heading[r_idx], rad_dir, tang_dir, r_here))

        # Jagged splintered wood cap closing the broken end of the limb (on the bare_wood surface).
        tip_r = float(size[-1])
        prong = rng.uniform(0.55, 2.25, sides) * tip_r
        base_ring = line[-1] + ring[-1, :sides] * max(tip_r - min(0.012, tip_r * 0.14), 0.005)
        jagged = base_ring + heading[-1] * prong[:, None]
        apex = line[-1] + heading[-1] * (tip_r * 1.1)
        cap_pts = np.vstack([base_ring, jagged, apex[None]])
        cap_nrm = np.vstack([ring[-1, :sides], _unit(ring[-1, :sides] * 0.6 + heading[-1] * 0.8), heading[-1][None]])
        cap_uv = np.zeros((len(cap_pts), 2))
        cap_uv[:sides, 0] = np.linspace(0.0, 1.0, sides, endpoint=False)
        cap_uv[sides : 2 * sides, 0] = cap_uv[:sides, 0]
        cap_uv[sides : 2 * sides, 1] = 0.5
        cap_uv[-1] = [0.5, 1.0]
        idx = np.arange(sides)
        nxt = (idx + 1) % sides
        cap_tri = np.vstack(
            [
                np.stack([idx, nxt, sides + idx], axis=1),
                np.stack([nxt, sides + nxt, sides + idx], axis=1),
                np.stack([sides + idx, sides + nxt, np.full(sides, 2 * sides)], axis=1),
            ]
        )
        w_pts.append(cap_pts)
        w_nrm.append(cap_nrm)
        w_uv.append(cap_uv)
        w_tri.append(cap_tri + w_at)
        w_at += len(cap_pts)

    # Peeling bark flaps curling radially off the trunk and primary limbs.
    if flap_sites and flap_budget > 0:
        picks = rng.permutation(len(flap_sites))[: min(flap_budget, len(flap_sites))]
        for pick in picks:
            center, h_dir, r_dir, t_dir, r_local = flap_sites[int(pick)]
            flap_w = min(r_local * 0.55, float(rng.uniform(0.055, 0.13)))
            flap_l = float(rng.uniform(0.18, 0.42))
            curl = float(rng.uniform(0.035, 0.085))
            ts = np.array([0.0, 0.38, 0.72, 1.0])
            f_pts, f_nrm, f_uv = [], [], []
            for t in ts:
                lift = curl * (t**1.8)
                down = -h_dir * (flap_l * t)
                mid = center + r_dir * (r_local + 0.004 + lift) + down
                for s_sign, u_val in ((-0.5, 0.0), (0.5, 0.35)):
                    f_pts.append(mid + t_dir * (s_sign * flap_w))
                    f_nrm.append(_unit(r_dir - h_dir * (0.4 * t)))
                    f_uv.append([u_val, t * 0.4])
            f_tri = np.array([[0, 2, 1], [1, 2, 3], [2, 4, 3], [3, 4, 5], [4, 6, 5], [5, 6, 7]])
            b_pts.append(np.asarray(f_pts))
            b_nrm.append(np.asarray(f_nrm))
            b_uv.append(np.asarray(f_uv))
            b_tri.append(f_tri + b_at)
            b_at += len(f_pts)
            flaps += 1

    def _finish(
        pts_l: list[np.ndarray], nrm_l: list[np.ndarray], uv_l: list[np.ndarray], tri_l: list[np.ndarray]
    ) -> Part:
        if not tri_l:
            return Part(np.zeros((0, 3)), np.zeros((0, 3)), np.zeros((0, 2)), np.zeros((0, 3), int), np.zeros((0, 2)))
        every, facing = np.concatenate(pts_l), np.concatenate(nrm_l)
        faces = np.concatenate(tri_l)
        corner = every[faces]
        out = np.einsum(
            "ij,ij->i", np.cross(corner[:, 1] - corner[:, 0], corner[:, 2] - corner[:, 0]), facing[faces[:, 0]]
        )
        faces[out < 0] = faces[out < 0][:, ::-1]
        return Part(every, facing, np.concatenate(uv_l), faces, np.zeros((len(every), 2)))

    bark_part = _finish(b_pts, b_nrm, b_uv, b_tri)
    bare_part = _finish(w_pts, w_nrm, w_uv, w_tri)
    total_tri = max(len(bark_part.triangles) + len(bare_part.triangles), 1)
    return (
        bark_part,
        bare_part,
        {
            "kept_chains": float(kept),
            "broken_limbs": float(broken),
            "peel_flaps": float(flaps),
            "bare_wood_share": round(len(bare_part.triangles) / total_tri, 3),
            "min_tip_radius": round(0.0 if min_tip == float("inf") else min_tip, 4),
        },
    )


def _eased(size: np.ndarray, reach: np.ndarray) -> np.ndarray:
    """Spreads the drop in girth at a fork along the wood, about as far as it is thick: wood swells into a fork, it
    does not step. ``reach`` is each node's distance along the branch."""
    near = np.exp(-0.5 * ((reach[:, None] - reach[None]) / (1.4 * size[:, None])) ** 2)
    return np.asarray(np.exp(near @ np.log(size) / near.sum(axis=1)))


def _worth_keeping(line: np.ndarray, size: np.ndarray, simplify: float = 1.0) -> np.ndarray:
    """Drops nodes a straight, even stretch does not need: those that stand off the line between their kept
    neighbours by less than an eighth of the branch's radius, within five in a row."""
    keep, last = [0], 0
    span_cap = max(5, round(5 * simplify))
    for i in range(1, len(line) - 1):
        span = line[i + 1] - line[last]
        off = np.max(np.linalg.norm(np.cross(line[last + 1 : i + 1] - line[last], _unit(span)), axis=1))
        if (
            off > (size[i] * 0.35 + 0.002) * simplify
            or i - last >= span_cap
            or abs(size[i + 1] - size[last]) > size[last] * 0.3 * simplify
        ):
            keep.append(i)
            last = i
    return np.asarray([*keep, len(line) - 1])


def _denser_foot(line: np.ndarray, size: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    """More rings over the lowest metre, where the trunk flares into its roots, and a last one under the ground, so
    a leaning trunk or a slope never shows its cut end."""
    along = np.concatenate([[0.0], np.cumsum(np.linalg.norm(np.diff(line, axis=0), axis=1))])
    wanted = np.unique(np.concatenate([np.array([0.0, 0.06, 0.14, 0.25, 0.4, 0.6, 0.85]), along]))
    wanted = wanted[wanted <= along[-1]]
    denser = np.stack([np.interp(wanted, along, line[:, k]) for k in range(3)], axis=1)
    below = denser[:1] - UP * SUNK
    return np.concatenate([below, denser]), np.interp(np.concatenate([[0.0], wanted]), along, size)


def _sprigs(
    skeleton: Skeleton, chains: list[np.ndarray], recipe: dict[str, Any], rng: np.random.Generator
) -> tuple[Part, int, int]:
    """A card per sprig along every twig, turned round it by the golden angle, faces to the sky and outwards."""
    rules, crown = recipe["sprigs"], recipe["crown"]
    seats, headings, turns = [], [], []
    for chain in chains:
        line = skeleton.points[chain]
        thin = skeleton.radius[chain] <= rules["bearing_radius"]
        thin[0] = thin[0] and len(chain) < 3
        if not thin.any():
            continue
        first = int(np.argmax(thin))
        line = line[max(first - 1, 0) :]
        lengths = np.concatenate([[0.0], np.cumsum(np.linalg.norm(np.diff(line, axis=0), axis=1))])
        count = max(1, round(lengths[-1] / rules["spacing"]))
        where = lengths[-1] * (1.0 - (np.arange(count) + rng.uniform(0, 0.6, count)) / count)
        where[0] = lengths[-1]
        heading = _unit(np.gradient(line, axis=0)) if len(line) > 1 else UP[None]
        seats.append(np.stack([np.interp(where, lengths, line[:, k]) for k in range(3)], axis=1))
        headings.append(np.stack([np.interp(where, lengths, heading[:, k]) for k in range(3)], axis=1))
        turns.append(np.arange(count) * GOLDEN + rng.uniform(0, 6.28))
    seat, along, turn = np.concatenate(seats), _unit(np.concatenate(headings)), np.concatenate(turns)
    bare_inner = float(rules.get("bare_inner", 0.0))
    if bare_inner > 0.0:
        mid_y = (crown["base"] + crown["top"]) * 0.5
        half_h = max((crown["top"] - crown["base"]) * 0.5, 0.5)
        shell = np.sqrt(
            (seat[:, 0] ** 2 + seat[:, 2] ** 2) / (crown["radius"] ** 2) + ((seat[:, 1] - mid_y) / half_h) ** 2
        )
        kept = shell >= bare_inner
        if kept.any():
            seat, along, turn = seat[kept], along[kept], turn[kept]
    if len(seat) > rules["most"]:
        chosen = np.sort(rng.permutation(len(seat))[: rules["most"]])
        seat, along, turn = seat[chosen], along[chosen], turn[chosen]
    # Count thin wood tips inside the crown that bear no sprig (dead inner twigs).
    childless = np.ones(len(skeleton.parent), bool)
    childless[skeleton.parent[skeleton.parent >= 0]] = False
    twig_tips = skeleton.points[
        childless & (skeleton.radius <= rules["bearing_radius"]) & (skeleton.points[:, 1] >= crown["base"])
    ]
    dead_inner = int((cKDTree(seat).query(twig_tips)[0] > rules["spacing"] * 2.0).sum()) if len(twig_tips) else 0
    count = len(seat)
    side = _unit(np.cross(along, np.where(np.abs(along[:, 1:2]) < 0.9, UP, np.array([1.0, 0.0, 0.0]))))
    other = np.cross(along, side)
    aside = side * np.cos(turn)[:, None] + other * np.sin(turn)[:, None]
    narrow, wide = rules["angle"]
    spread = np.radians(rng.uniform(narrow, wide, count))[:, None]
    middle = np.array([0.0, (crown["base"] * 0.7 + crown["top"] * 0.3), 0.0])
    outward = _unit(seat - middle)
    ahead = _unit(along * np.cos(spread) + aside * np.sin(spread) + UP * rules.get("lift", 0.0) + outward * 0.2)
    # The blade's face: the sky and the outside, with enough scatter that no two sprigs glint together.
    face = UP * rules.get("sky", 0.7) + outward * 0.5 + rng.normal(0, rules.get("scatter", 0.45), (count, 3))
    across = _unit(np.cross(ahead, face))
    face = np.cross(across, ahead)
    length = rules["length"] * rng.uniform(0.75, 1.2, count)
    width = length * rules.get("aspect", 1.0)
    droop = rules.get("droop", 0.15) * rng.uniform(0.4, 1.6, count)
    cup = rules.get("cup", 0.12) * rng.uniform(0.0, 1.5, count)
    # Rows of three: the card folds up a little at its sides and, with ``bends`` above 1, bends down along its length.
    bends = int(rules.get("bends", 2))
    u, v = (g.reshape(-1) for g in np.meshgrid([-1.0, 0.0, 1.0], np.linspace(0.0, 1.0, bends + 1)))
    place = (
        seat[:, None]
        + across[:, None] * (u[None] * width[:, None] * 0.5)[:, :, None]
        + ahead[:, None] * (v[None] * length[:, None])[:, :, None]
        + face[:, None] * (np.abs(u)[None] * (cup * width)[:, None] * 0.5)[:, :, None]
        - UP * (v[None] ** 2 * (droop * length)[:, None])[:, :, None]
    )
    blade = _unit(face[:, None] - across[:, None] * (u[None] * cup[:, None])[:, :, None])
    soft = rules.get("round", 0.45)  # share of the bunch's and the crown's own roundness in the shading
    open_air = _open_air(place.reshape(-1, 3), rules.get("bunch", 0.45)).reshape(place.shape)
    normal = _unit(blade * (1 - soft) + _unit(open_air + _unit(place - middle) * 0.35) * soft)
    columns, rows = rules["grid"]
    cell = rng.integers(0, columns * rows, count)
    mirror = np.where(rng.uniform(size=count) < 0.5, -1.0, 1.0)
    cu = (u[None] * mirror[:, None] * 0.5 + 0.5 + (cell % columns)[:, None]) / columns
    cv = (1.0 - v[None] + (cell // columns)[:, None]) / rows
    pair = np.array([[0, 1, 4], [0, 4, 3], [1, 2, 5], [1, 5, 4]])
    grid = np.concatenate([pair + 3 * row for row in range(bends)])
    faces = (grid[None] + np.arange(count)[:, None, None] * len(u)).reshape(-1, 3)
    points = place.reshape(-1, 3)
    corner = points[faces]
    turned = np.einsum(
        "ij,ij->i",
        np.cross(corner[:, 1] - corner[:, 0], corner[:, 2] - corner[:, 0]),
        np.repeat(face, len(grid), axis=0),
    )
    faces[turned < 0] = faces[turned < 0][:, ::-1]
    return Part(points, normal.reshape(-1, 3), np.stack([cu, cv], axis=2).reshape(-1, 2), faces), count, dead_inner


def _fruit(skeleton: Skeleton, recipe: dict[str, Any], rng: np.random.Generator) -> tuple[Part | None, int]:
    """Outer sunlit fruit clusters: crossed hanging panicles (toyon) or flat-topped horizontal umbels (elderberry)."""
    rules = recipe.get("fruit")
    if not rules:
        return None, 0
    crown = recipe["crown"]
    childless = np.ones(len(skeleton.parent), bool)
    childless[skeleton.parent[skeleton.parent >= 0]] = False
    mid_y = (crown["base"] + crown["top"]) * 0.5
    half_h = max((crown["top"] - crown["base"]) * 0.5, 0.5)
    pts = skeleton.points
    shell = np.sqrt((pts[:, 0] ** 2 + pts[:, 2] ** 2) / (crown["radius"] ** 2) + ((pts[:, 1] - mid_y) / half_h) ** 2)
    outer = childless & (shell >= float(rules.get("min_shell", 0.58))) & (pts[:, 1] >= crown["base"] + 0.3)
    seats = pts[outer]
    if not len(seats):
        seats = pts[childless]
    most = int(rules["most"])
    if len(seats) > most:
        seats = seats[np.sort(rng.permutation(len(seats))[:most])]
    count = len(seats)
    columns, rows = rules.get("grid", [2, 2])
    cell = rng.integers(0, columns * rows, count)
    outward = _unit(seats - np.array([0.0, mid_y, 0.0]))
    span = float(rules["span"]) * rng.uniform(0.78, 1.22, count)
    all_pts: list[np.ndarray] = []
    all_nrm: list[np.ndarray] = []
    all_uv: list[np.ndarray] = []
    all_tri: list[np.ndarray] = []
    quad_uv = np.array([[0.0, 0.0], [1.0, 0.0], [1.0, 1.0], [0.0, 1.0]])
    quad_tri = np.array([[0, 1, 2], [0, 2, 3]])
    for i in range(count):
        base = seats[i] + outward[i] * (span[i] * 0.35)
        u0, v0 = (cell[i] % columns) / columns, (cell[i] // columns) / rows
        uv = np.stack([u0 + quad_uv[:, 0] / columns, v0 + quad_uv[:, 1] / rows], axis=1)
        s = float(span[i])
        yaw = float(rng.uniform(0.0, 2 * np.pi))
        if rules["kind"] == "panicle":
            # Two crossed vertical cards hanging down from the twig tip (red berry panicle).
            down = _unit(-UP * 0.92 + outward[i] * 0.25 + rng.normal(0.0, 0.08, 3))
            side = _unit(np.cross(down, np.array([np.cos(yaw), 0.0, np.sin(yaw)])))
            other = _unit(np.cross(down, side))
            h = s * 1.18
            for axis, face_n in ((side, other), (other, side)):
                corners = np.stack(
                    [
                        base - axis * (s * 0.5),
                        base + axis * (s * 0.5),
                        base + axis * (s * 0.5) + down * h,
                        base - axis * (s * 0.5) + down * h,
                    ]
                )
                nrm = np.repeat(_unit(outward[i] * 0.65 + face_n * 0.35)[None], 4, axis=0)
                at = len(all_pts) * 4
                all_pts.append(corners)
                all_nrm.append(nrm)
                all_uv.append(uv)
                all_tri.append(quad_tri + at)
        else:
            # Flat-topped circular umbel head: horizontal top disc + slight secondary plane below, facing sky/outward.
            up = _unit(UP * 0.88 + outward[i] * 0.3 + rng.normal(0.0, 0.06, 3))
            side = _unit(np.cross(up, np.array([np.cos(yaw), 0.0, np.sin(yaw)])))
            other = _unit(np.cross(up, side))
            for layer, lift, scale in ((0, 0.0, 1.0), (1, -s * 0.08, 0.78)):
                half = s * 0.5 * scale
                c = base + up * lift
                a, b = (side, other) if layer == 0 else (_unit(side + other), _unit(other - side))
                corners = np.stack(
                    [c - a * half - b * half, c + a * half - b * half, c + a * half + b * half, c - a * half + b * half]
                )
                nrm = np.repeat(up[None], 4, axis=0)
                at = len(all_pts) * 4
                all_pts.append(corners)
                all_nrm.append(nrm)
                all_uv.append(uv)
                all_tri.append(quad_tri + at)
    return Part(
        np.concatenate(all_pts), np.concatenate(all_nrm), np.concatenate(all_uv), np.concatenate(all_tri)
    ), count


def _open_air(points: np.ndarray, bunch: float) -> np.ndarray:
    """Which way each point's leaves thin out, 0 to 1 long: out of the bunch it sits in, however the bunches lie.
    ``bunch`` is the size in metres of the smallest bunch that counts."""
    cell = bunch / 2
    low = points.min(axis=0) - 4 * cell
    at = (points - low) / cell
    shape = np.ceil(at.max(axis=0)).astype(int) + 5
    leaves = np.histogramdd(at, bins=[np.arange(n + 1) for n in shape])[0]
    thick = ndimage.gaussian_filter(leaves, 1.5)
    slope = np.stack(np.gradient(thick), axis=-1)
    away = -np.stack([ndimage.map_coordinates(slope[..., k], at.T - 0.5, order=1) for k in range(3)], axis=1)
    size = np.linalg.norm(away, axis=1, keepdims=True)
    return np.asarray(away / np.maximum(size, np.percentile(size, 60)))


def _in_shade(part: Part, leaves: Part, leafy: float) -> Part:
    """``part`` with how much of the sky before it the crown hides, 0 to 1, as the x of its second UVs: what no
    screen-space shade can know, and what makes the inside of a crown dark. Leaves that face every way let through
    exp(-area / 2) of what crosses them (Beer's law, as in plant science's leaf area index)."""
    corner = leaves.points[leaves.triangles]
    area = np.linalg.norm(np.cross(corner[:, 1] - corner[:, 0], corner[:, 2] - corner[:, 0]), axis=1) / 2 * leafy
    low = leaves.points.min(axis=0) - 2 * AIR_CELL
    shape = np.ceil((leaves.points.max(axis=0) - low) / AIR_CELL).astype(int) + 2
    bins = [np.arange(n + 1) for n in shape]
    thick = np.histogramdd((corner.mean(axis=1) - low) / AIR_CELL, bins=bins, weights=area)[0].astype(np.float32)
    thick = ndimage.gaussian_filter(thick, 0.7) / np.float32(AIR_CELL**2 * 2)  # what one cube takes off, as an exponent
    turn = np.arange(AIR_WAYS) * GOLDEN
    height = 1.0 - (2 * np.arange(AIR_WAYS) + 1) / AIR_WAYS
    ways = np.stack([np.cos(turn), height, np.sin(turn)], axis=1)
    ways[:, [0, 2]] *= np.sqrt(1.0 - height**2)[:, None]
    seen, whole = np.zeros(len(part.points), np.float32), np.zeros(len(part.points), np.float32)
    start = (part.points - low) / AIR_CELL
    for way in ways:
        facing = np.maximum(part.normals @ way, 0.0).astype(np.float32)
        passed = np.zeros(len(start), np.float32)
        going = np.flatnonzero(facing)
        for step in range(1, int(np.linalg.norm(shape))):
            at = np.floor(start[going] + way * step).astype(int)
            inside = np.all((at >= 0) & (at < shape), axis=1)
            going, at = going[inside], at[inside]
            if not len(going):
                break
            passed[going] += thick[at[:, 0], at[:, 1], at[:, 2]]
        seen += facing * np.exp(-passed)
        whole += facing
    hidden = 1.0 - seen / np.maximum(whole, 1e-6)
    return replace(part, second_uvs=np.stack([hidden, np.zeros_like(hidden)], axis=1))


def crown_metrics(tree: Tree, recipe: dict[str, Any], leafy: float = 0.4) -> dict[str, float]:
    """Side-view geometry checks on a grown tree: interior open sky (Beer-Lambert transmittance through projected leaf
    cards and opaque wood) and outline irregularity (perimeter-to-circle ratio, > 1.15 means not a smooth lollipop)."""
    crown = recipe["crown"]
    pixel = max(0.08, float(crown["radius"]) / 56.0)
    bary = np.array(
        [
            [1 / 3, 1 / 3, 1 / 3],
            [0.6, 0.2, 0.2],
            [0.2, 0.6, 0.2],
            [0.2, 0.2, 0.6],
            [0.5, 0.5, 0.0],
            [0.5, 0.0, 0.5],
            [0.0, 0.5, 0.5],
        ],
        dtype=np.float32,
    )
    all_pts = np.concatenate([tree.wood.points, tree.leaves.points]) if len(tree.leaves.points) else tree.wood.points
    r_max = float(np.hypot(all_pts[:, 0], all_pts[:, 2]).max()) + 2 * pixel
    y_min, y_max = float(crown["base"]), float(all_pts[:, 1].max()) + 2 * pixel
    nx = max(16, int(np.ceil(2 * r_max / pixel)))
    ny = max(16, int(np.ceil((y_max - y_min) / pixel)))
    x_edges = np.linspace(-r_max, r_max, nx + 1)
    y_edges = np.linspace(y_min, y_max, ny + 1)
    skies, irreg = [], []
    wood_tri = tree.wood.points[tree.wood.triangles]
    leaf_tri = tree.leaves.points[tree.leaves.triangles] if len(tree.leaves.triangles) else np.zeros((0, 3, 3))
    for angle in (0.0, np.pi * 0.25, np.pi * 0.5, np.pi * 0.75):
        c, s = np.cos(angle), np.sin(angle)
        wood_x = wood_tri[..., 0] * c + wood_tri[..., 2] * s
        wood_y = wood_tri[..., 1]
        wx = (wood_x[:, :, None] * bary.T[None, :, :]).sum(axis=1).reshape(-1)
        wy = (wood_y[:, :, None] * bary.T[None, :, :]).sum(axis=1).reshape(-1)
        wood_area = 0.5 * np.abs(
            (wood_x[:, 1] - wood_x[:, 0]) * (wood_y[:, 2] - wood_y[:, 0])
            - (wood_x[:, 2] - wood_x[:, 0]) * (wood_y[:, 1] - wood_y[:, 0])
        )
        wood_tau = np.histogram2d(
            wx, wy, bins=(x_edges, y_edges), weights=np.repeat(wood_area / (len(bary) * pixel**2), len(bary))
        )[0]
        if len(leaf_tri):
            lx = leaf_tri[..., 0] * c + leaf_tri[..., 2] * s
            ly = leaf_tri[..., 1]
            leaf_area = 0.5 * np.abs(
                (lx[:, 1] - lx[:, 0]) * (ly[:, 2] - ly[:, 0]) - (lx[:, 2] - lx[:, 0]) * (ly[:, 1] - ly[:, 0])
            )
            px = (lx[:, :, None] * bary.T[None, :, :]).sum(axis=1).reshape(-1)
            py = (ly[:, :, None] * bary.T[None, :, :]).sum(axis=1).reshape(-1)
            leaf_tau = np.histogram2d(
                px,
                py,
                bins=(x_edges, y_edges),
                weights=np.repeat(leaf_area * leafy / (len(bary) * pixel**2), len(bary)),
            )[0]
        else:
            leaf_tau = np.zeros_like(wood_tau)
        occupied = (wood_tau > 0.35) | (leaf_tau > 0.14)
        if occupied.sum() < 20:
            continue
        close_px = max(2, round(0.55 / pixel))
        filled = ndimage.binary_fill_holes(ndimage.binary_closing(occupied, iterations=close_px))
        interior = ndimage.binary_erosion(filled, iterations=2)
        sky_map = np.where(wood_tau > 0.5, 0.0, np.exp(-leaf_tau))
        if interior.any():
            skies.append(float(sky_map[interior].mean()))
        # Measure outline irregularity on the true crown outline (1-px close only) using Cauchy-Crofton perimeter.
        outline = np.pad(ndimage.binary_fill_holes(ndimage.binary_closing(occupied, iterations=1)), 1)
        hv = float((outline[1:, :] != outline[:-1, :]).sum() + (outline[:, 1:] != outline[:, :-1]).sum())
        diag = float((outline[1:, 1:] != outline[:-1, :-1]).sum() + (outline[1:, :-1] != outline[:-1, 1:]).sum())
        perim = (np.pi / 8.0) * (hv + diag / np.sqrt(2.0))
        area = float(outline.sum())
        irreg.append(perim / max(2.0 * np.sqrt(np.pi * area), 1.0))
    return {
        "open_sky": round(float(np.mean(skies)) if skies else 1.0, 4),
        "irregularity": round(float(np.mean(irreg)) if irreg else 1.0, 3),
    }
