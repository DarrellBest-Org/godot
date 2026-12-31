# Sourced by run.sh and run_cycles.sh: `shot`, one picture of the test room in one short run.
# Needs xvfb and a Vulkan driver; a software one (lavapipe) is enough. The caller sets $out, an existing folder.

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
project=$(mktemp -d)
trap 'rm -rf "$project"' EXIT
cp "$here"/project.godot "$here"/room.gd "$here"/room.tscn "$here"/../../game/addons/aaa_harness/perf_recorder.gd "$project"

shot() { # engine, name, ray tracing, settings...
	local engine=$1 name=$2 ray_tracing=$3
	shift 3
	printf '[rendering]\nray_tracing/enabled=%s\n' "$ray_tracing" >"$project/override.cfg"
	local screen=(xvfb-run -a -s "-screen 0 2560x1440x24") # A real display (GI_DISPLAY=1) is needed to use most real GPUs.
	[[ ${GI_DISPLAY:-0} == 1 ]] && screen=()
	local profile=()
	[[ ${GI_PERF:-0} != 0 ]] && profile=(--gpu-profile --disable-vsync)
	if ! env GI_OUT="$out/$name" "$@" "${screen[@]}" timeout 900 "$engine" --path "$project" --resolution "${GI_SIZE:-960x540}" \
		--rendering-driver vulkan --audio-driver Dummy "${profile[@]}" >"$out/$name.log" 2>&1; then
		echo "$name failed, see $out/$name.log" >&2
		return 1
	fi
	grep -HE "TRIANGLES|SCRIPT ERROR|^ERROR" "$out/$name.log" || true
}
