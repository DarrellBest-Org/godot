@tool
class_name AaaAudioPortal
extends Node3D
## An acoustic opening (doorway, archway, window) joining two audio_zone rooms (or a room and open air).
## Local X is the opening width (m), local Y is its height (m), and local Z is the normal through the opening.
## `open_fraction` runs from 1.0 (fully open) to 0.0 (shut, transmitting only through `door_material` by mass law).

const Acoustics := preload("res://addons/aaa_audio/acoustics.gd")
const AudioZone := preload("res://addons/aaa_audio/audio_zone.gd")

## Width (X) and height (Y) of the opening in metres.
@export var size := Vector2(1.2, 2.2)
## How open the doorway is: 1.0 fully open, 0.0 completely shut.
@export_range(0.0, 1.0, 0.01) var open_fraction := 1.0
## Door leaf material when shut or partially shut (see AaaAcoustics.SURFACE_MASS_KG_M2).
@export var door_material := "wood"
## Surface mass density override (kg/m^2) for the closed door leaf; 0 uses `door_material`'s table density.
@export_range(0.0, 500.0, 0.5, "suffix:kg/m2") var door_mass_kg_m2 := 0.0
## Explicit rooms joined by this opening; leave empty to discover by probing along +/- local Z.
@export var room_a: NodePath
@export var room_b: NodePath
## Distance (m) sampled either side along local Z when auto-discovering rooms.
@export_range(0.05, 4.0, 0.05, "suffix:m") var probe_offset_m := 0.35


func _enter_tree() -> void:
	add_to_group(&"aaa_audio_portal")


## Surface mass density (kg/m^2) of the door leaf when shut.
func effective_mass_kg_m2() -> float:
	if door_mass_kg_m2 > 0.0:
		return door_mass_kg_m2
	return Acoustics.surface_mass_for(door_material)


## Returns the two room nodes joined by this portal (`null` represents outdoors / no audio_zone).
func resolve_rooms(tree: SceneTree) -> Array[Node3D]:
	var node_a: Node3D = get_node_or_null(room_a) as Node3D if not room_a.is_empty() else null
	var node_b: Node3D = get_node_or_null(room_b) as Node3D if not room_b.is_empty() else null
	if room_a.is_empty() or room_b.is_empty():
		var normal := global_transform.basis.z.normalized()
		if room_a.is_empty():
			node_a = AudioZone.best(tree, global_position + normal * probe_offset_m, false)
		if room_b.is_empty():
			node_b = AudioZone.best(tree, global_position - normal * probe_offset_m, false)
	var out: Array[Node3D] = [node_a, node_b]
	return out


## Shortest-path point on a rectangular opening (in local XY, half extents `half_size`) between world points `a` and `b`.
## Uses plane intersection for opposite sides and mirror reflection for same-side paths (zero allocation).
static func clamp_point_between(xform: Transform3D, inv_xform: Transform3D, half_size: Vector2,
		a_world: Vector3, b_world: Vector3) -> Vector3:
	var a := inv_xform * a_world
	var b := inv_xform * b_world
	var za := absf(a.z)
	var zb := absf(b.z)
	var denom := za + zb
	var t := za / denom if denom > 1e-6 else 0.5
	var lx := clampf(lerpf(a.x, b.x, t), -half_size.x, half_size.x)
	var ly := clampf(lerpf(a.y, b.y, t), -half_size.y, half_size.y)
	return xform * Vector3(lx, ly, 0.0)
