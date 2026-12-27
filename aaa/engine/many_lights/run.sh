#!/bin/bash
# run.sh <godot editor binary> <width>x<height>  (env passes through)
exec timeout ${T:-110} xvfb-run -a -s "-screen 0 1920x1080x24" "$1" --path "$(dirname "$0")" --rendering-driver vulkan --resolution $2 --audio-driver Dummy 2>&1 | grep -v "re-spirv\|OpTypeRayQuery\|^$\|WARNING: lavapipe"
