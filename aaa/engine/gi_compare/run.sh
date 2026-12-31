#!/usr/bin/env bash
# Renders the test room and measures it. Usage: run.sh ENGINE OUT_FOLDER [REFERENCE_FOLDER]
# Each picture is one short run, one at a time. Needs what shot.sh needs.
set -euo pipefail

source "$(dirname "$0")/shot.sh"
engine=$(realpath "$1")
reference=${3:-}
mkdir -p "$2"
out=$(realpath "$2")

if [[ ${GI_REFERENCE:-0} == 1 ]]; then # The engine comes from make_reference.sh.
	shot "$engine" sun true GI_FRAMES="${GI_FRAMES:-400}"
	shot "$engine" sky true GI_FRAMES="${GI_FRAMES:-400}" GI_SUN=0
	exit
fi

for light in sun sky; do
	sun=$([[ $light == sun ]] && echo 1 || echo 0)
	shot "$engine" "${light}_probes" false GI_SUN="$sun" GI_GATHER=0
	shot "$engine" "${light}_gather" false GI_SUN="$sun"
	shot "$engine" "${light}_gather_rt" true GI_SUN="$sun"
	shot "$engine" "${light}_probes_inset" false GI_SUN="$sun" GI_GATHER=0 GI_INSET=1
	if [[ -n $reference ]]; then
		python3 "$here/measure.py" "$reference/$light.png" "$out/${light}"_*.png
	fi
done
