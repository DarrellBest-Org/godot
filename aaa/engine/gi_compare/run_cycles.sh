#!/usr/bin/env bash
# Measures our engine and stock Godot against Blender Cycles. Usage: run_cycles.sh ENGINE STOCK_GODOT OUT_FOLDER
# AAA_BLENDER is Blender, or a Python with the bpy module. Python needs NumPy and Pillow.
#   GI_LIGHTS="sun sky"  the lights to measure
#   GI_SAMPLES=256       Cycles samples per pixel, for each of its two renders
#   GI_PERF=10 GI_SIZE=2560x1440 GI_DISPLAY=1   also time the passes; only a real graphics card gives real times
# A reference already in OUT_FOLDER is used again. The report refuses it when the room or size has changed.
set -euo pipefail

source "$(dirname "$0")/shot.sh"
engine=$(realpath "$1")
stock=$(realpath "$2")
mkdir -p "$3"
out=$(realpath "$3")
blender=${AAA_BLENDER:?Set AAA_BLENDER to Blender, or to a Python with the bpy module}
[[ $(basename "$blender") == python* ]] && cycles=("$blender") || cycles=("$blender" -b --factory-startup --python-exit-code 1 -P)

failed=0
for light in ${GI_LIGHTS:-sun sky}; do
	sun=$([[ $light == sun ]] && echo 1 || echo 0)
	shot "$engine" "${light}_probes" false GI_SUN="$sun" GI_GATHER=0
	shot "$engine" "${light}_gather" false GI_SUN="$sun"
	shot "$engine" "${light}_gather_rt" true GI_SUN="$sun"
	shot "$engine" "${light}_none" false GI_SUN="$sun" GI_METHOD=none # Its frame time is what the others are compared with.
	for method in none sdfgi voxelgi; do
		shot "$stock" "${light}_stock_$method" false GI_SUN="$sun" GI_METHOD="$method"
	done
	if [[ ! -f $out/cycles_$light/reference.json ]]; then
		"${cycles[@]}" "$here/cycles_room.py" -- "$out/${light}_none.json" "$out/cycles_$light" "${GI_SAMPLES:-256}" \
			>"$out/cycles_$light.log" 2>&1 || { tail -20 "$out/cycles_$light.log" >&2; exit 1; }
	fi
	pictures=()
	for name in none probes gather gather_rt stock_none stock_sdfgi stock_voxelgi; do
		pictures+=("$out/${light}_$name.png")
	done
	python3 "$here/report.py" "$out/cycles_$light" "$out/report_$light" "${pictures[@]}" || failed=1
done
exit "$failed"
