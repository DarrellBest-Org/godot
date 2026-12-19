@tool
extends Node3D
## A box of space with its own sound: the room tone heard inside it, how the room reverberates, and what the
## floor is made of for footsteps. Zones may nest; the one with the highest priority (then the smallest) wins.
## `for_listener` false makes a zone count only for footsteps (a puddle, a carpet in a bigger room).

@export var size := Vector3(4.0, 3.0, 4.0)
@export var priority := 0
@export var surface := ""
@export var for_listener := true
@export var ambience: AudioStream
@export_range(-60.0, 6.0) var ambience_db := -14.0
@export_range(0.0, 1.0) var reverb_room_size := 0.5
@export_range(0.0, 1.0) var reverb_damping := 0.5
@export_range(0.0, 1.0) var reverb_wet := 0.2


func _ready() -> void:
	add_to_group(&"aaa_audio_zone")


func contains(point: Vector3) -> bool:
	var local := global_transform.affine_inverse() * point
	return absf(local.x) <= size.x * 0.5 and absf(local.y) <= size.y * 0.5 and absf(local.z) <= size.z * 0.5


## The zone that governs `point`: for the listener (room tone, reverb) or for footsteps (a set surface).
static func best(tree: SceneTree, point: Vector3, for_footsteps: bool) -> Node3D:
	var chosen: Node3D = null
	for node in tree.get_nodes_in_group(&"aaa_audio_zone"):
		var zone := node as Node3D
		if zone == null or not zone.call(&"contains", point):
			continue
		if for_footsteps and String(zone.get(&"surface")).is_empty():
			continue
		if not for_footsteps and not zone.get(&"for_listener"):
			continue
		if chosen == null or _beats(zone, chosen):
			chosen = zone
	return chosen


static func _beats(a: Node3D, b: Node3D) -> bool:
	var pa: int = a.get(&"priority")
	var pb: int = b.get(&"priority")
	if pa != pb:
		return pa > pb
	var sa: Vector3 = a.get(&"size")
	var sb: Vector3 = b.get(&"size")
	return sa.x * sa.y * sa.z < sb.x * sb.y * sb.z
