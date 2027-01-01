# AaaTerrain against City of No Angels' own terrain, 31 December 2026

Both terrains in City's project, on City's data: four 2 km tiles of 1 m heights (16 km²), City's real ground material and cover maps, its sea bed, one sun with
shadows, the same camera. City's is its `TerrainView`: a quadtree of meshes built on worker threads. Ours is one `AaaTerrain` a tile, side by side
(`lattice_offset`, `skirt_depth`), with City's ground shader standing on `terrain_ground.gdshaderinc`, `patch_cells` 56, `overview_cells` 500 and
`other_diagonal` on, because City cuts its cells that way. Engine `ce658197`, City main `2d53a392`, RTX PRO 6000, 2560 x 1440, Forward+.

Three grounds: **steep** (tile x2z-10 and its neighbours: 223 to 952 m, two thirds of it steeper than 31 degrees), **coast** (x-10z-1: cliffs, beach and sea), **flat** (x0z0).

All runs are in `results.json`, slow ones too.

Every timing run, alone and in the whole game, was drawn by the RTX PRO 6000: each log says `Using Device #0: NVIDIA`. The read-back of the drawn heights, the collision check and the pictures were made in software, and nothing was timed there.
[`runs.tsv`](runs.tsv) has one row for each of the 61 timing runs, in the order of `results.json`: engine build, renderer, device and garbage collection as its log has them, and the SHA-256
of the log and of the per-frame data. The logs themselves are kept outside the repository. Only the whole game logs its garbage collection.

## How far the drawn ground is from the true height

The drawn height was read back from above for 1.6 km round the camera, at six places on each ground, and compared with the 1 m triangles both terrains
simplify. In pixels as the camera would see it at 1440p, looked at square on, so really a little less:

| Ground | City p95 / p99 | ours, 56 | ours, 64 |
|---|---:|---:|---:|
| steep | 0.71 / 1.29 | 0.66 / 1.18 | 0.55 / 0.98 |
| coast | 0.48 / 0.97 | 0.43 / 0.87 | 0.36 / 0.74 |
| flat | 0.10 / 0.24 | 0.10 / 0.24 | 0.08 / 0.20 |

Within 150 m both are exact to the centimetre. No place was without ground. The largest single error is sometimes ours and sometimes City's (on the flat block 5.9 px against
3.2 px).

## Pictures

Left City, right ours: [steep](steep.jpg), [coast](coast.jpg) (drawn in software at 1600 x 900, with `patch_cells` 64). Mean difference 0.3 to 1.1 of 255. The water is a plain plane in both.

## The terrain alone, on the card

48 runs of 1,800 frames, City and ours in turns, eight of each on each ground. Median of the eight runs:

| Ground | | Frame p50 | GPU p50 | GPU p95 | Triangles | Draws | Video memory |
|---|---|---:|---:|---:|---:|---:|---:|
| steep | City | 1.117 ms | 1.055 | 1.492 | 1.40 M | 102 | 635 MB |
| | ours | 1.041 ms (7% less) | 0.989 | 1.406 | 1.69 M | 59 | 648 MB |
| coast | City | 1.131 ms | 1.072 | 1.457 | 1.38 M | 104 | 634 MB |
| | ours | 1.097 ms (3% less) | 1.030 | 1.416 | 1.81 M | 72 | 644 MB |
| flat | City | 1.067 ms | 0.979 | 1.255 | 1.34 M | 99 | 629 MB |
| | ours | 1.054 ms (1% less) | 0.966 | 1.252 | 1.60 M | 62 | 580 MB |

- Other programs used 21 to 32 of the machine's 32 threads. That is in the frame's p95 (1.9 to 2.5 ms) and p99 (3.8 to 4.2 ms), the same for both. No frame of any run took over 25 ms; the longest was 14 ms with
  ours and 21 ms with City's.
- By the card's time ours was quicker in all 8 pairs of runs on the steep ground, in 6 of 8 at the coast and in 5 of 8 on the flat one. So: quicker on steep ground, no slower elsewhere.
- Ours stands sooner after a start (1.5 to 2.0 s against 2.5 to 3.1 s) and takes 100 to 270 MB more of the process's memory: it keeps the heights as floats besides City's own copy.

## At a steady 40 m/s

A drive of 60 s over the steep ground at 40 m/s, held at 60 frames a second (16.67 ms), the terrain alone, in ms:

| Terrain, in the order run | p50 | p95 | p99 | Longest | Over 25 ms | Over 17.7 ms | Longest GPU |
|---|---:|---:|---:|---:|---:|---:|---:|
| ours (first run) | 16.67 | 16.69 | 16.72 | 19.91 | 0 | 1 | 2.10 |
| City | 16.67 | 18.21 | 19.40 | 20.22 | 0 | 263 | 2.11 |
| ours | 16.67 | 17.75 | 19.12 | 21.04 | 0 | 189 | 1.79 |
| ours | 16.67 | 16.70 | 16.73 | 18.75 | 0 | 1 | 1.65 |
| City | 16.67 | 16.97 | 17.78 | 20.07 | 0 | 42 | 2.24 |

No frame took over 25 ms with either terrain. The longest was 21.0 ms with ours and 20.2 ms with City's. The number of frames over 17.7 ms differs as much between two runs of one terrain as between the terrains, so it does not show which is steadier.

## The whole game

Rides of 90 s through the finished city at 22 m/s, MEDIUM, 1440p, everything on, City's ground swapped for ours in every near tile:

| Place | | Frame mean | p95 | p99 | Over 50 ms | GPU |
|---|---|---:|---:|---:|---:|---:|
| hills | City | 8.08, 8.26 ms | 11.4, 11.7 | 13.2, 13.6 | 0, 0 | 7.5, 7.6 |
| | ours | 8.09, 8.14 ms | 11.4, 11.4 | 13.3, 13.2 | 0, 0 | 7.4, 7.5 |
| downtown | City | 10.3, 15.2 ms | 18.3, 25.9 | 25.7, 34.6 | 6, 8 | 4.8, 4.8 |
| | ours | 11.5, 15.0 ms | 20.5, 26.0 | 28.2, 36.6 | 0, 6 | 4.9, 4.8 |

- In the hills the typical frame is the same (mean, p95 and p99). The longest frames are not settled by two rides each. Downtown the machine's other work grew from 23 to 53 threads during the four rides and hides one; the card's time is the same.
- The longest frame of the eight rides is ours, 355 ms, once, downtown: 338 ms of it was garbage collection in .NET, a full one. Each of the four downtown rides had one full collection, two with each terrain, and only this one held a frame that long. The longest frame with City's was 73 ms. One case cannot tell whether our terrain has a part in it.
- Main thread: ours takes 0.08 ms a frame in the hills, City's 0.03. Worker threads: 0.15 s for the ride against 0.7 s, as nothing is meshed again while you move.
- These rides were made just before the last change (`0d06022e9f`), and have not been repeated on it. It moved the far map's textures off the main thread. Before it, taking in a tile stopped the main thread for up to 16 ms; after it, 1 to 5 ms. Placing a new tile's
  patches the first time takes up to 10 ms.

## Collision

City has no collision shapes for its ground; its simulation reads the heights. So this compares where a body stands on our `HeightMapShape3D` with the height City's players walk on:
8,000 points on the steep ground: median 0.3 mm, p99 1.3 mm, at most 2.6 mm. 6,130 points at the coast: p99 1.1 mm, at most 131 mm, along the waterline, where the drawn ground is
smoothed and the simulation's is not. Making all shapes within 60 m of a body at once, as after a jump, takes 16 ms; while moving it is one shape a frame.

## Not covered

- An RTX 3080, the reference card.
- Ground dug by players in the whole game: it is wired up, but no hole was dug in these rides.
- Repeating it needs City's private project: the parts that go into its files are not in this repository. `../run.sh` compares the two on City's compiled assembly, with a plain material.
