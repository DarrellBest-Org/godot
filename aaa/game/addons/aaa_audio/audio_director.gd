extends Node
## Room sound for the listener (the current camera): finds the audio zone it is in, crossfades that zone's
## room tone in and the last one out, and moves the reverb on `reverb_bus` to the zone's settings. One per
## scene. Zone changes are logged as harness events "audio_zone".

const AudioZone := preload("res://addons/aaa_audio/audio_zone.gd")

@export var fade_seconds := 1.5
@export var ambience_bus := &"Ambience"
@export var reverb_bus := &"SFX"
## Used where no zone holds the listener (outdoors, say).
@export_range(0.0, 1.0) var open_reverb_wet := 0.0

var current: Node3D = null
var _beds: Dictionary[Node3D, AudioStreamPlayer] = {}
var _reverb: AudioEffectReverb = null
var _reverb_target: Dictionary = {}
var _base_predelay_msec := 150.0
var _base_predelay_feedback := 0.4
var _settled := false


func _ready() -> void:
	var index := AudioServer.get_bus_index(reverb_bus)
	if index >= 0:
		for effect_index in AudioServer.get_bus_effect_count(index):
			_reverb = AudioServer.get_bus_effect(index, effect_index) as AudioEffectReverb
			if _reverb != null:
				_base_predelay_msec = _reverb.predelay_msec
				_base_predelay_feedback = _reverb.predelay_feedback
				break


func _physics_process(delta: float) -> void:
	var camera := get_viewport().get_camera_3d()
	if camera == null:
		return
	var zone := AudioZone.best(get_tree(), camera.global_position, false)
	if zone != current or not _settled:
		_enter(zone)
	var step := delta / maxf(fade_seconds, 0.01)
	for bed_zone in _beds:
		var bed := _beds[bed_zone]
		var target := 1.0 if bed_zone == current else 0.0
		var level := move_toward(db_to_linear(bed.volume_db) / db_to_linear(bed_zone.get(&"ambience_db")), target, step)
		bed.volume_db = linear_to_db(maxf(level, 0.0001)) + float(bed_zone.get(&"ambience_db"))
		if level <= 0.0001 and bed.playing:
			bed.stop()
	if _reverb != null:
		var wet: float = _reverb_target.get("wet", open_reverb_wet) if current != null else open_reverb_wet
		_reverb.wet = move_toward(_reverb.wet, wet, step)
		if current != null:
			_reverb.room_size = move_toward(_reverb.room_size, float(_reverb_target.get("room_size", 0.5)), step)
			_reverb.damping = move_toward(_reverb.damping, float(_reverb_target.get("damping", 0.5)), step)
		var target_ms: float = float(_reverb_target.get("predelay_msec", _base_predelay_msec)) \
				if current != null else _base_predelay_msec
		var target_fb: float = float(_reverb_target.get("predelay_feedback", _base_predelay_feedback)) \
				if current != null else _base_predelay_feedback
		_reverb.predelay_msec = move_toward(_reverb.predelay_msec, target_ms, step * 500.0)
		_reverb.predelay_feedback = move_toward(_reverb.predelay_feedback, target_fb, step)


func _enter(zone: Node3D) -> void:
	current = zone
	_settled = true
	_reverb_target = zone.call(&"reverb_params") if zone != null and zone.has_method(&"reverb_params") else {}
	if zone != null and zone.get(&"ambience") != null and not _beds.has(zone):
		var bed := AudioStreamPlayer.new()
		bed.name = "Bed_%s" % zone.name
		var stream: AudioStream = zone.get(&"ambience")
		if &"loop" in stream:
			stream.set(&"loop", true)
		bed.stream = stream
		bed.bus = ambience_bus
		bed.volume_db = -80.0
		add_child(bed)
		_beds[zone] = bed
	if zone != null and _beds.has(zone) and not _beds[zone].playing:
		_beds[zone].play()
	var harness := get_node_or_null(^"/root/Harness")
	if harness != null:
		harness.call(&"record_event", "audio_zone", {
			"zone": String(zone.name) if zone != null else "",
			"ambience": zone.get(&"ambience").resource_path if zone != null and zone.get(&"ambience") != null else "",
			"reverb_wet": _reverb_target.get("wet", open_reverb_wet) if zone != null else open_reverb_wet,
			"reverb_room_size": _reverb_target.get("room_size", 0.0) if zone != null else 0.0,
		})


func aaa_get_state() -> Dictionary:
	return {"audio.zone": String(current.name) if current != null else ""}


func _enter_tree() -> void:
	add_to_group(&"aaa_state")
