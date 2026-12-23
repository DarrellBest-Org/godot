# Virtual geometry checks

Picture checks for a change to this module, next to its unit tests (`--test --test-case="*VirtualGeometry*"`). They need the
Forward+ renderer; software Vulkan will do (`xvfb-run -a`). `compare.py` needs numpy and Pillow, and exits with 1 on a defect.

Culling must not change the picture:

    godot --path modules/virtual_geometry/tests/checks cull.tscn -- out=/tmp/cull
    python3 modules/virtual_geometry/tests/checks/compare.py cull /tmp/cull

It draws a made-up boulder; `mesh=FILE.glb` draws another mesh. `msaa`, `scale=0.6`, `skew` and `xray` cover antialiasing, render
scale, uneven node scale and a material that shows through walls.

Skinned meshes must follow their skeleton without cracks, in poses of the model's own animations:

    godot --path modules/virtual_geometry/tests/checks characters.tscn -- out=/tmp/characters /path/to/animated.glb
    python3 modules/virtual_geometry/tests/checks/compare.py characters /tmp/characters

The `CUT` lines it prints are the triangles drawn in each view.

Skinned meshes streamed from a file of pages must look like those in memory, in five poses:

    godot --path modules/virtual_geometry/tests/checks skinned_pages.tscn -- out=/tmp/skinned_pages influences=8
    python3 modules/virtual_geometry/tests/checks/compare.py pages /tmp/skinned_pages

It draws a made-up arm; `/path/to/animated.glb` draws a character instead. The `squeezed` pictures have too little memory and
are not compared.
