#!/usr/bin/env bash
# Isolated diagnostic fixture; requires a prebuilt City assembly and cached Godot.NET.Sdk 4.7.2.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
AAA="$(cd "$HERE/../.." && pwd)"
: "${GODOT_BIN:?Set GODOT_BIN to the pinned custom Godot Mono executable}"
: "${DOTNET_ROOT:?Set DOTNET_ROOT to a local .NET 8 SDK}"
: "${CITY_BIN:?Set CITY_BIN to the existing City assembly output directory}"
: "${CITY_TERRAIN_DIR:?Set CITY_TERRAIN_DIR to the hydrated City godot/world/tiles directory}"
MODE="${1:-paced}"
OUT="${2:-$(mktemp -d -t pr309-matched.XXXXXX)}"
mkdir -p "$OUT"; OUT="$(cd "$OUT" && pwd)"
WORK="$(mktemp -d -t pr309-harness.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT
export CITY_TERRAIN_DIR DOTNET_ROOT
export PATH="$DOTNET_ROOT:$PATH"
cp "$HERE"/{Bench.cs,TerrainBench.csproj,Bench.tscn,project.godot,compare_baseline.gdshader} "$WORK/"
mkdir "$WORK/addons"
cp -a "${TERRAIN_ADDON:-$AAA/game/addons/aaa_terrain}" "$WORK/addons/aaa_terrain"
if [[ "$MODE" != headless ]]; then
  # The common unshaded contour material isolates geometry/streaming, not production shading performance.
  # Keep the candidate vertex and all terrain-loading code intact; replace only fragment/render mode in the scratch copy.
  python3 - "$WORK/addons/aaa_terrain/shaders/terrain.gdshader" <<'PY'
import sys
from pathlib import Path
p=Path(sys.argv[1]);s=p.read_text().replace("render_mode blend_mix, depth_draw_opaque, cull_back, world_vertex_coords;","render_mode unshaded, depth_draw_opaque, cull_back, world_vertex_coords;")
s=s[:s.index("void fragment() {")]+"""void fragment() {
    float v = clamp(v_local_pos.y / 150.0, 0.0, 1.0);
    float stripe = smoothstep(0.05, 0.15, abs(fract(v_local_pos.y / 5.0) - 0.5));
    ALBEDO = mix(vec3(0.14, 0.24, 0.12), vec3(0.64, 0.53, 0.32), v) * mix(0.72,1.0,stripe);
}
"""
p.write_text(s)
PY
fi
cd "$WORK"
dotnet build --nologo -v:q -p:CityBin="$CITY_BIN" -p:NuGetAudit=false --ignore-failed-sources
"$GODOT_BIN" --headless --editor --path . --import > "$OUT/import.log" 2>&1
case "$MODE" in
  paced) RENDER=(--rendering-method forward_plus --rendering-driver vulkan --fullscreen --resolution 2560x1440); EXTRA=(--paced) ;;
  uncapped) RENDER=(--rendering-method forward_plus --rendering-driver vulkan --resolution 2560x1440); EXTRA=() ;;
  headless) RENDER=(--headless); EXTRA=() ;;
  *) echo "Usage $0 paced|uncapped|headless OUTPUT_DIR" >&2; exit 2 ;;
esac
for item in A:baseline B:clipmap C:clipmap D:baseline; do
  label="${item%:*}"; backend="${item#*:}"
  "$GODOT_BIN" --path . "${RENDER[@]}" -- --mode="$backend" --out="$OUT/$label-$backend" --patch=32 "${EXTRA[@]}" > "$OUT/$label-$backend.log" 2>&1
done
(cd "$OUT"; python3 "$HERE/fidelity.py")
echo "Raw measurements and captures: $OUT"
