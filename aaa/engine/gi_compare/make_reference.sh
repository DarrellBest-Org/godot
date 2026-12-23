#!/usr/bin/env bash
# Builds the reference engine: the ray traced final gather as a plain path tracer. Usage: make_reference.sh ENGINE_SOURCE OUT_FILE
# ENGINE_SOURCE is a checkout of aaa/4.7. The shader is put back afterwards; the engine in its bin/ is the reference build.
# What changes: every bounce is traced (no light from the probes), history never fades, and nothing is blurred.
set -euo pipefail

cd "$1"
shader=servers/rendering/renderer_rd/shaders/environment/ray_tracing_gather.glsl
git diff --quiet -- "$shader" || { echo "$shader has local changes; commit or stash them first." >&2; exit 1; }
trap 'git checkout -q -- "$shader"' EXIT
python3 - "$shader" <<'PY'
import sys
from pathlib import Path

shader = Path(sys.argv[1])
text = shader.read_text()
for old, new in (
    ("#define MAX_FRAMES 48.0", "#define MAX_FRAMES 4096.0"),
    ("MAX_PATH_RAYS 3u", "MAX_PATH_RAYS 10u"),
    ("hit.t > near_distance(volume)", "hit.t > 1e6 * near_distance(volume)"),
    ("float changed = smoothstep(2.0, 4.0, abs(area.z - area.x) / deviation);", "float changed = 0.0;"),
    ("\tconst int SAMPLES = 12;", "\tconst int SAMPLES = 1;"),
    (
        "\t\tfloat weight = surface_weight(view_pos, normal, fetch_view_pos(tap_pixel), pixel_size);\n\t\tweight *= normal",
        "\t\tfloat weight = 0.0;\n\t\tweight *= normal",
    ),
):
    if text.count(old) != 1:
        sys.exit(f"The gather has changed, update make_reference.sh: {old!r}")
    text = text.replace(old, new)
shader.write_text(text)
PY
scons platform=linuxbsd target=editor module_mono_enabled=no lto=none -j"$(nproc)"
cp bin/godot.linuxbsd.editor.x86_64 "$2"
