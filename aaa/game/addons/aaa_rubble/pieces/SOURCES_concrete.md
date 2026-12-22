# Sources of the `concrete` rubble set

`concrete.glb` and its three textures are built by `blender/rubble_concrete.py`. The meshes are generated; the textures
are composed from these Poly Haven scans, all CC0. Every region of the atlas is a tile that repeats without a seam.

| Used for | Asset | Author | Real size | License |
|---|---|---|---|---|
| Broken cement paste, mortar | [rough_concrete](https://polyhaven.com/a/rough_concrete) | Dimitrios Savva | 1.23 m | CC0 |
| Colour of the gravel in the breaks (pebbles shrunk to 5 to 25 mm) | [rock_embedded_concrete](https://polyhaven.com/a/rock_embedded_concrete) | Dimitrios Savva | 2.00 m | CC0 |
| Cast faces | [concrete_wall_009](https://polyhaven.com/a/concrete_wall_009) | Charlotte Baglioni | 1.80 m | CC0 |
| Board-marked undersides | [concrete_layers_02](https://polyhaven.com/a/concrete_layers_02) | Rob Tuytel | 2.00 m | CC0 |
| Concrete block, whole and broken (shrunk to about 0.6 for a block's finer grit) | [gravel_embedded_concrete](https://polyhaven.com/a/gravel_embedded_concrete) | Charlotte Baglioni | 2.00 m | CC0 |

The cast faces are made neutral grey, the breaks and the block brought to measured colours. The shapes of the stones and
their sockets, the steps of the breaks, the pores of the block and the rusty bars are generated.

Atlas scale: 1600 px/m (cast faces 1450, board-marked undersides 1185, bars 1500). Vertex colour is white on cast faces and
black on breaks, block, mortar and steel. The cast faces' mean albedo is 0.56 linear (`scan_color` 0.77 in sRGB).
