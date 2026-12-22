# Trees and bushes

**`white_alder.glb` and its `_far` files: CC BY 4.0, a game that ships them must credit "White alder leaves: Zack Abbey,
iNaturalist, CC BY 4.0". Everything else here is CC0 1.0.**

## Scanned (Poly Haven, CC0 1.0)

Light versions of scanned plants, made with `aaa foliage-reduce` (seed 0) from the 1k glTF and the 1k leaf alpha map.
Remake one by downloading its source and running the line below.

`*_far.*` are their stand-ins for distance (`aaa impostor res://foliage/trees/NAME.glb --out res://foliage/trees/NAME_far
--frames 8 --frame-size 256`; 128 for the bush). `tree_small_02.glb` was reduced before the tool wrote one UV set: its
branches' coordinates were moved into the first set in the file (2026-12-22), the geometry and textures are as made.

| Model | Source | Authors | Triangles (from) | Made with |
|---|---|---|---|---|
| `tree_small_02.glb` | [Tree Small 02](https://polyhaven.com/a/tree_small_02) | Rico Cilliers | 99,999 (2,062,487) | `--leaf-triangles 80000 --wood-triangles 20000` |
| `island_tree_01.glb` | [Island Tree 01](https://polyhaven.com/a/island_tree_01) | Rob Tuytel (scanning, processing), Rico Cilliers (cleanup, processing) | 120,000 (1,599,403) | `--leaf-triangles 80000 --wood-triangles 40000` |
| `searsia_lucida_a.glb` | [Searsia Lucida](https://polyhaven.com/a/searsia_lucida) | James Ray Cock (modeling), Jenelle van Heerden (photography) | 19,966 (113,405) | `--only lucida_a --leaf-triangles 14000 --wood-triangles 6000` |

## Grown

`aaa grow-tree ../sources/trees/NAME.json` (seed 0), leaves from photographs of the species, bark from Poly Haven; authors
and links are in `sources/trees/SOURCES.md`. Stand-ins as above, 256 px.

| Model | Species | Height, spread | Triangles | Licence |
|---|---|---|---|---|
| `white_alder.glb` | *Alnus rhombifolia* | 15.1 m, 8.8 m | 78,522 | CC BY 4.0 (leaves: Zack Abbey) |
| `coast_live_oak.glb` | *Quercus agrifolia* | 11.4 m, 16.3 m | 152,230 | CC0 1.0 |
| `western_sycamore.glb` | *Platanus racemosa* | 15.9 m, 13.9 m | 82,886 | CC0 1.0 |
