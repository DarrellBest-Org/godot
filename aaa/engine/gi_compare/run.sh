#!/usr/bin/env bash
# Renders the test room and measures it. Usage: run.sh ENGINE OUT_FOLDER [REFERENCE_FOLDER]
# Each picture is one short run, one at a time. Needs xvfb and a Vulkan driver; a software one (lavapipe) is enough.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
engine=$(realpath "$1")
out=$2
reference=${3:-}
mkdir -p "$out"
out=$(realpath "$out")
project=$(mktemp -d)
trap 'rm -rf "$project"' EXIT
cp "$here"/project.godot "$here"/room.gd "$here"/room.tscn "$project"

shot() { # name, ray tracing, settings...
	local name=$1 ray_tracing=$2
	shift 2
	printf '[rendering]\nray_tracing/enabled=%s\n' "$ray_tracing" >"$project/override.cfg"
	env GI_OUT="$out/$name" "$@" xvfb-run -a -s "-screen 0 1280x720x24" timeout 900 "$engine" --path "$project" \
		--resolution 960x540 --rendering-driver vulkan --audio-driver Dummy >"$out/$name.log" 2>&1
	grep -HE "TRIANGLES|SCRIPT ERROR|^ERROR" "$out/$name.log" || true
}

if [[ ${GI_REFERENCE:-0} == 1 ]]; then # The engine comes from make_reference.sh.
	shot sun true GI_FRAMES="${GI_FRAMES:-400}"
	shot sky true GI_FRAMES="${GI_FRAMES:-400}" GI_SUN=0
	exit
fi

for light in sun sky; do
	sun=$([[ $light == sun ]] && echo 1 || echo 0)
	shot "${light}_probes" false GI_SUN="$sun" GI_GATHER=0
	shot "${light}_gather" false GI_SUN="$sun"
	shot "${light}_gather_rt" true GI_SUN="$sun"
	shot "${light}_probes_inset" false GI_SUN="$sun" GI_GATHER=0 GI_INSET=1
	if [[ -n $reference ]]; then
		python3 "$here/measure.py" "$reference/$light.png" "$out/${light}"_*.png
	fi
done
