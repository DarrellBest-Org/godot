# Sources: brick pieces

`brick.glb`, `brick_albedo.jpg`, `brick_normal.jpg` and `brick_orm.jpg` are made by `aaa/blender/rubble_brick.py`. The
shapes are carved there; the textures are composed from these scans, all from Poly Haven and all CC0:

| Asset | Author | Used for | Link |
|---|---|---|---|
| Medieval Red Brick | Rob Tuytel | long faces, ends and beds of the bricks | https://polyhaven.com/a/medieval_red_brick |
| Red Brick 03 | Rob Tuytel | hard-burnt long faces | https://polyhaven.com/a/red_brick_03 |
| Red Brick | Rob Tuytel | orange long faces and beds | https://polyhaven.com/a/red_brick |
| Castle Brick Broken 06 | Rob Tuytel | broken clay, broken mortar | https://polyhaven.com/a/castle_brick_broken_06 |
| Concrete Debris | Amal Kumar | weathered joint mortar, dust | https://polyhaven.com/a/concrete_debris |

Single bricks are cut out of the wall scans along their own edges and scaled to 203 x 57 mm (ends to 92 x 57 mm). A bed
(203 x 92 mm) is two long faces laid over each other along a ragged line, because no scan shows one. Colours are moved
to Los Angeles common brick and sand mortar; grain, pores, dust and the outline of the mortar left on a face are generated.

Atlas, 2048 square: faces, broken clay and mortar at 2048 pixels per meter with a gutter of 16 pixels; below row 1576
six flat views of every piece at 440 pixels per meter, 16 pixels apart. `<name>` uses the first part. `<name>_far`, and
`<name>_mid` of the lumps, use the views.
