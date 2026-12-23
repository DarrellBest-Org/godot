@tool
extends Node3D
## A box of space with its own sound: the room tone heard inside it, how the room reverberates, what the floor
## is made of for footsteps, and (for acoustic propagation) the room volume and wall material. Zones may nest;
## the one with the highest priority (then the smallest) wins. `for_listener` false makes a zone count only for
## footsteps (a puddle, a carpet in a bigger room).

const Acoustics := preload("res://addons/aaa_audio/acoustics.gd")

@export var size := Vector3(4.0, 3.0, 4.0)
@export var priority := 0
@export var surface := ""
@export var for_listener := true
@export var ambience: AudioStream
@export_range(-60.0, 6.0) var ambience_db := -14.0
@export_range(0.0, 1.0) var reverb_room_size := 0.5
@export_range(0.0, 1.0) var reverb_damping := 0.5
@export_range(0.0, 1.0) var reverb_wet := 0.2
## When true, derive Godot reverb parameters (including early-reflection predelay) from room volume and surfaces.
@export var auto_reverb := false
## Surface material of the room's walls (used for both room absorption and direct-path wall transmission loss).
@export var wall_material := "concrete"
## Floor material for room absorption; empty falls back to `surface` (when known) then `wall_material`.
@export var floor_material := ""
## Ceiling material for room absorption; empty falls back to `wall_material`.
@export var ceiling_material := "plaster"
## Wall surface mass density override (kg/m^2) for mass-law transmission loss; 0 uses `wall_material`'s table density.
@export_range(0.0, 2000.0, 1.0, "suffix:kg/m2") var wall_mass_kg_m2 := 0.0
## Optional explicit `{material: area_m2}` table overriding the box's 6 faces (e.g. a pool basin of water + tile).
@export var surface_areas: Dictionary[String, float] = {}


func _enter_tree() -> void:
	add_to_group(&"aaa_audio_zone")


func contains(point: Vector3) -> bool:
	var local := global_transform.affine_inverse() * point
	return absf(local.x) <= size.x * 0.5 and absf(local.y) <= size.y * 0.5 and absf(local.z) <= size.z * 0.5


## Interior volume of the box (m^3).
func volume_m3() -> float:
	return maxf(0.0, size.x * size.y * size.z)


## Surface mass density (kg/m^2) of this room's walls for mass-law transmission loss.
func effective_wall_mass_kg_m2() -> float:
	if wall_mass_kg_m2 > 0.0:
		return wall_mass_kg_m2
	return Acoustics.surface_mass_for(wall_material)


## Surface areas (m^2) by material: `surface_areas` when authored, else the box's floor, ceiling and four walls.
func room_surface_areas() -> Dictionary[String, float]:
	if not surface_areas.is_empty():
		return surface_areas
	var areas: Dictionary[String, float] = {}
	var floor_mat := floor_material
	if floor_mat.is_empty():
		var norm_surface := Acoustics.normalize_material(surface)
		floor_mat = norm_surface if Acoustics.ABSORPTION.has(norm_surface) else wall_material
	var ceil_mat := ceiling_material if not ceiling_material.is_empty() else wall_material
	var floor_area := size.x * size.z
	var wall_area := 2.0 * (size.x + size.z) * size.y
	areas[floor_mat] = float(areas.get(floor_mat, 0.0)) + floor_area
	areas[ceil_mat] = float(areas.get(ceil_mat, 0.0)) + floor_area
	areas[wall_material] = float(areas.get(wall_material, 0.0)) + wall_area
	return areas


## Reverb parameters for `AudioDirector`: computed from Sabine/Eyring when `auto_reverb`, else the authored knobs.
func reverb_params() -> Dictionary:
	if auto_reverb:
		return Acoustics.room_reverb(volume_m3(), room_surface_areas())
	return {
		"auto": false,
		"room_size": reverb_room_size,
		"damping": reverb_damping,
		"wet": reverb_wet,
	}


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
