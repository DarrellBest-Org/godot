# Rendering checks

Uniform sets must not be used after they are gone:

    MALLOC_PERTURB_=165 godot --path tests/checks/rendering

Run it with `--rendering-method mobile` too. Software Vulkan will do (`xvfb-run -a`). It prints OK and exits with 0, or prints FAIL and how many
errors there were. `MALLOC_PERTURB_` (glibc) fills freed memory with junk, so that the crash at exit this looks for does not depend
on luck. The leak warnings at exit are part of the check.
