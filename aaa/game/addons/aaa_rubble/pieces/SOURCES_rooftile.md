# Sources of the `rooftile` rubble set

`rooftile.glb` and its three textures are built by `blender/rubble_rooftile.py`. The meshes are generated; the textures
are composed from these Poly Haven scans, all CC0. Single tiles are cut out of the two roof scans along their edges,
straightened, widened back at the foreshortened sides and freed of the baked-in shading of the barrel; their colours are
pulled half way to one clay colour. The dirt runs, pits, sand grain, nail hole, mortar smears, the dark core of the
breaks and the drag marks of the undersides are generated on top.

| Used for | Asset | Author | License |
|---|---|---|---|
| Four weathered barrel faces, the undersides, the moulded edges | [clay_roof_tiles_02](https://polyhaven.com/a/clay_roof_tiles_02) | Amal Kumar | CC0 |
| Two barrel faces with lichen, the S tile's face, the moulded edges | [roof_09](https://polyhaven.com/a/roof_09) | Rob Tuytel | CC0 |
| Broken clay | [castle_brick_broken_06](https://polyhaven.com/a/castle_brick_broken_06) | Rob Tuytel | CC0 |
| Mortar | [concrete_debris](https://polyhaven.com/a/concrete_debris) | Amal Kumar | CC0 |

Atlas scale: 1500 px/m, breaks 2800 px/m. The brick and debris scans are sampled at their real size. The tiles of the two
roof scans are fitted to the size of a Los Angeles mission tile (440 mm long, 250 mm round the arc) and an S tile
(430 mm, 388 mm round the wave), so their grain is not at the scans' own scale.

Mean clay colour of the weathered faces: sRGB (0.575, 0.396, 0.308), averaged in linear light. Vertex colour is white on
fired clay and black on mortar.
