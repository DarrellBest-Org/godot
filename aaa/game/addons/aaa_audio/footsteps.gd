extends Node3D
## Footsteps from how the body really moved. Put it under a CharacterBody3D: each physics frame, after the
## body's move_and_slide, it adds the distance actually covered on the floor and plays a step every stride, so
## steps stop when a wall stops the body and quicken when it runs. They go on over a step down; a longer fall ends in a landing sound.
##
## Sounds are AaaSoundSet resources keyed by surface: "tile" (walk), "tile/run", "tile/land". The surface
## under the feet comes from the floor collider's `aaa_surface` metadata (on it or a parent), else from the
## audio zone around the feet, else `default_surface`. Each step is logged as a harness event "footstep".

const AudioZone := preload("res://addons/aaa_audio/audio_zone.gd")
const TELEPORT_METRES := 1.0  # more than this in one physics frame is a placement, not a step
const DROP_SECONDS := 0.25  # falling for less (30 cm) is a stride down a step or off a heap: still walking

@export var sets: Dictionary[String, Resource] = {}
@export var default_surface := "default"
@export var walk_stride := 0.8
@export var run_stride := 1.3
@export var run_speed := 3.6
@export var min_landing_speed := 2.5
@export var bus := &"SFX"
@export var rng_seed := 1

var _body: CharacterBody3D
var _last_position := Vector3.ZERO
var _travelled := 0.0
var _was_on_floor := true
var _air_seconds := 0.0
var _fall_speed := 0.0
var _rng := RandomNumberGenerator.new()
var _voices: Array[AudioStreamPlayer3D] = []
var _next_voice := 0


func _ready() -> void:
	_body = get_parent() as CharacterBody3D
	if _body == null:
		push_error("Footsteps must be a child of a CharacterBody3D (got %s)." % get_parent())
		set_physics_process(false)
		return
	process_physics_priority = 100  # after the body's own move_and_slide
	_rng.seed = rng_seed
	for i in 3:  # a step can still ring while the next starts
		var voice := AudioStreamPlayer3D.new()
		voice.name = "Voice%d" % i
		voice.bus = bus
		voice.unit_size = 4.0
		add_child(voice)
		_voices.append(voice)
	_last_position = _body.global_position


func _physics_process(delta: float) -> void:
	var now := _body.global_position
	var moved := now - _last_position
	_last_position = now
	var distance := Vector2(moved.x, moved.z).length()
	if distance > TELEPORT_METRES:
		_travelled = 0.0
		return
	_travelled += distance
	if _body.is_on_floor():
		_air_seconds = 0.0
		var landed := not _was_on_floor and _fall_speed >= min_landing_speed
		var landing_speed := _fall_speed
		_was_on_floor = true
		_fall_speed = 0.0
		if landed:
			_travelled = 0.0
			_step("land", landing_speed)
			return
	else:
		_air_seconds += delta
		_fall_speed = maxf(_fall_speed, -_body.velocity.y)
		if _body.velocity.y > 0.0 or _air_seconds > DROP_SECONDS:
			_was_on_floor = false
		if not _was_on_floor:
			return
	var speed := distance / delta
	var running := speed >= run_speed
	var stride := run_stride if running else walk_stride
	if _travelled >= stride:
		_travelled = fmod(_travelled, stride)
		_step("run" if running else "walk", speed)


## The surface under the body: collider metadata first (this frame's floor contacts, else a short ray down from the
## feet: a step on a slope or between contacts has none), then the audio zone at the feet, then the default.
func surface() -> String:
	for i in _body.get_slide_collision_count():
		var hit := _body.get_slide_collision(i)
		if hit.get_normal().y < 0.7:
			continue
		var tagged := _surface_of(hit.get_collider() as Node)
		if not tagged.is_empty():
			return tagged
	var feet := _body.global_position
	var query := PhysicsRayQueryParameters3D.create(feet + Vector3.UP * 0.1, feet + Vector3.DOWN * 0.3)
	query.exclude = [_body.get_rid()]
	var below := _body.get_world_3d().direct_space_state.intersect_ray(query)
	if not below.is_empty():
		var tagged := _surface_of(below["collider"] as Node)
		if not tagged.is_empty():
			return tagged
	var zone := AudioZone.best(get_tree(), _body.global_position, true)
	return String(zone.get(&"surface")) if zone != null else default_surface


func _step(kind: String, speed: float) -> void:
	var under := surface()
	var key := under if kind == "walk" else "%s/%s" % [under, kind]
	var chosen: Resource = null
	for candidate in [key, under, default_surface if kind == "walk" else "%s/%s" % [default_surface, kind], default_surface]:
		if sets.has(candidate):
			chosen = sets[candidate]
			break
	var take := -1
	if chosen != null:
		var voice := _voices[_next_voice]
		_next_voice = (_next_voice + 1) % _voices.size()
		voice.global_position = _body.global_position
		take = chosen.call(&"play_on", voice, _rng)
	var at := _body.global_position
	var harness := get_node_or_null(^"/root/Harness")
	if harness != null:
		harness.call(&"record_event", "footstep", {
			"kind": kind, "surface": under, "speed": snappedf(speed, 0.01), "take": take,
			"position": [snappedf(at.x, 0.001), snappedf(at.y, 0.001), snappedf(at.z, 0.001)],
		})


## The `aaa_surface` metadata of a collider or one of its first few parents, or "" when none has it.
func _surface_of(node: Node) -> String:
	for _depth in 6:
		if node == null:
			return ""
		if node.has_meta(&"aaa_surface"):
			return String(node.get_meta(&"aaa_surface"))
		node = node.get_parent()
	return ""
