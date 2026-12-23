# Trees and bushes

**`white_alder.glb` and its `_far` files are CC BY 4.0. Everything else here is CC0 1.0.** A game that ships the alder must
carry this credit:

> White alder leaves from photographs by Zack Abbey (iNaturalist [8858883](https://www.inaturalist.org/photos/8858883),
> [8858884](https://www.inaturalist.org/photos/8858884)), [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/),
> changed: cropped, leaves cut out, light evened, recoloured, arranged into sprigs on a grown tree.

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
and links are in `sources/trees/SOURCES.md`. Stand-ins as above, 256 px, with
the default shade density (4.5; four carry it themselves).

| Model | Species | Height, spread | Triangles | Licence |
|---|---|---|---|---|
| `white_alder.glb` | *Alnus rhombifolia* | 15.1 m, 8.8 m | 78,522 | CC BY 4.0 (leaves: Zack Abbey) |
| `coast_live_oak.glb` | *Quercus agrifolia* | 11.4 m, 16.3 m | 152,230 | CC0 1.0 |
| `western_sycamore.glb` | *Platanus racemosa* | 15.9 m, 13.9 m | 82,886 | CC0 1.0 |
| `fremont_cottonwood.glb` | *Populus fremontii* | 15.3 m, 16.7 m | 75,666 | CC0 1.0 |
| `toyon.glb` | *Heteromeles arbutifolia* | 5.9 m, 5.7 m | 19,098 | CC0 1.0 |
| `western_redbud.glb` | *Cercis occidentalis* | 5.1 m, 6.1 m | 16,112 | CC0 1.0 |
| `blue_elderberry.glb` | *Sambucus cerulea* | 7.0 m, 8.5 m | 20,666 | CC0 1.0 |
| `hollyleaf_cherry.glb` | *Prunus ilicifolia* | 6.9 m, 5.8 m | 24,588 | CC0 1.0 |
| `california_black_walnut.glb` | *Juglans californica* | 8.9 m, 11.3 m | 28,244 | CC0 1.0 |
