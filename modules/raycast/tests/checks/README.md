# Occluder checks

Many large occluders that move at once must not freeze the game, and must still hide what is behind them:

    godot --path modules/raycast/tests/checks

It needs the Forward+ renderer; software Vulkan will do (`xvfb-run -a`). The project uses four worker threads whatever the machine
has. It prints OK, or FAIL and what is wrong; a frozen run is ended after 20 seconds. `-- count=400` stays under the number from
which occluders are updated on all worker threads.
