# Rendering checks

Uniform sets must not be used after they are gone:

    MALLOC_PERTURB_=165 godot --path tests/checks/rendering

Run it with `--rendering-method mobile` too. Software Vulkan will do (`xvfb-run -a`). It prints OK and exits with 0, or prints FAIL and how many
errors there were. `MALLOC_PERTURB_` (glibc) fills freed memory with junk, so that the crash at exit this looks for does not depend
on luck. The leak warnings at exit are part of the check.

Where directional shadow splits blend, only the last tenth of a split may look up the next one:

    godot --path tests/checks/rendering res://shadow_split_blend.tscn

It draws the same ground with and without blending and prints OK when they differ only where splits meet. `SHOTS=<folder>` keeps both pictures. Run it with `--rendering-method mobile` and `--rendering-method gl_compatibility` too: each renderer has its own code for this.
