class_name AaaStimulus
extends RefCounted
## Reusable sight or sound stimulus record. `AaaPerceptionManager` pre-allocates a fixed ring buffer of these so
## budgeted noise events (world position in metres, loudness in dB at 1 m, tag, optional source) never allocate per frame.

enum Kind { SIGHT, SOUND }

var kind: int = Kind.SOUND
var position := Vector3.ZERO
## Sound pressure level in dB at 1 m from the source.
var loudness_db := 0.0
var tag := &""
var source: Node3D = null
var time := 0.0  # simulation seconds
var perceived_db := -INF  # dB SPL at listener after distance and wall loss
var path_length_m := 0.0
## Number of walls crossed along the sound travel path.
var walls_crossed := 0
## True when a navigation_map was supplied but not synchronized yet (iteration 0), forcing straight-line fallback.
var nav_fallback := false


## Overwrites every field in place so pooled stimuli are reused without heap allocation.
func reset(
		p_kind: int, p_pos: Vector3, p_db: float, p_tag: StringName, p_src: Node3D, p_time: float) -> void:
	kind = p_kind
	position = p_pos
	loudness_db = p_db
	tag = p_tag
	source = p_src
	time = p_time
	perceived_db = -INF
	path_length_m = 0.0
	walls_crossed = 0
	nav_fallback = false
