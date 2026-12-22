@tool
class_name AaaWetnessMap
extends Node3D
## Where rain water stands on one level floor: puddles in its real low spots, damp edges around them, silt where the
## water settles. `aaa wetness <scene>` (the platform's wetness.py) solves the map from the scene's own floor, walls
## and roof openings; this node names the floor area and hands the map to the materials that read it.
##
## The area is `size` meters (X, Z) centred on this node, whose origin lies on the floor plane; no rotation or
## scale. A scene may hold several (a deck, a basin floor), each with its own materials. Re-run `aaa wetness` after
## moving geometry or changing `size`, `cell`, `settlement_*`, `fall`, `rainfall` or `seed`.
##
## The map (RGBA8, linear; columns are world X, rows world Z): R is the fine clearance (water level minus floor
## height, -8..+8 mm as 0..1), G the coarse clearance (-40..+120 mm as 0..1), B the soak (rain and splash) and A the
## silt. Clearance is positive under water and falls through 0 at the shoreline. Uniforms set on each receiver:
## `wetness_map`, `wetness_origin` (min corner x, floor y, min corner z), `wetness_extent` (X, Z meters),
## `wetness_strength` (0 with no map).

## What clearance_at() returns outside the area or with no map (meters).
const OUTSIDE := -1000.0
## Clearance ranges of the R and G channels (meters at 0 and at 1), the same as wetness.py's.
const FINE_MIN := -0.008
const FINE_MAX := 0.008
const COARSE_MIN := -0.04
const COARSE_MAX := 0.12
## How far one step of `strength` above 1 raises the water (meters), the same as wetness.gdshaderinc's.
const STRENGTH_RISE := 0.004

## Size of the floor area (X, Z), centred on this node.
@export var size := Vector2(10.0, 10.0):
	set(value):
		size = value
		_reapply()
## Cell edge of the map. The bake rounds the area up to whole cells.
@export_range(0.005, 0.5, 0.005, "suffix:m") var cell := 0.02:
	set(value):
		cell = value
		_reapply()
## The solved map (the `.png` that `aaa wetness` writes).
@export var map: Texture2D:
	set(value):
		map = value
		_image = null
		_reapply()
## Water level dial handed to the receivers: 1 as solved, each step of 1 raises it 4 mm, 0 dries the floor.
@export_range(0.0, 2.0, 0.01) var strength := 1.0:
	set(value):
		strength = value
		_reapply()
## Undulation the bake adds to the modelled floor, roughly peak to peak: slabs settle, models are flat.
@export_range(0.0, 100.0, 0.1, "suffix:mm") var settlement_mm := 9.0
## Longest wavelength of that undulation; finer ones ride on it.
@export_range(0.1, 50.0, 0.1, "suffix:m") var settlement_scale_m := 2.6
## Meters of drop per meter along +X and +Z, for a floor laid to a drain.
@export var fall := Vector2.ZERO
## How full the low spots are: 0 dry, 1 about full, more spills over.
@export_range(0.0, 1.5, 0.01) var rainfall := 0.6
## Picks the settlement pattern.
@warning_ignore("shadowed_global_identifier")
@export var seed := 0
## Receivers: materials that declare the wetness uniforms. Each belongs to one map (the first to claim it); a second
## map naming it reports an error and leaves it alone.
@export var materials: Array[ShaderMaterial] = []:
	set(value):
		materials = value
		_reapply()

## Which map owns each receiving material: a material can hold only one floor's map.
static var _owners: Dictionary[ShaderMaterial, AaaWetnessMap] = {}

var _receivers: Array[ShaderMaterial] = []
## The map on the CPU, decompressed, for clearance_at().
var _image: Image


func _enter_tree() -> void:
	add_to_group(&"aaa_wetness_map")
	add_to_group(&"aaa_state")
	set_notify_transform(true)
	apply()


func _notification(what: int) -> void:
	if what == NOTIFICATION_TRANSFORM_CHANGED:
		_reapply()


func _exit_tree() -> void:
	for material in _receivers.duplicate():
		_release(material)


## Claims the materials and sets the map's uniforms on each. Returns how many this map holds.
func apply() -> int:
	for material in _receivers.duplicate():
		if not material in materials:
			_release(material)
	for material in materials:
		if material == null or material in _receivers:
			continue
		var holder: Variant = _owners.get(material)
		if is_instance_valid(holder) and holder != self:
			push_error("AaaWetnessMap %s: material %s already belongs to map %s; skipped" % [
				get_path(), material.resource_path, (holder as Node).get_path()])
			continue
		_owners[material] = self
		_receivers.append(material)
	var extent := map_extent()
	var origin := global_position - Vector3(size.x * 0.5, 0.0, size.y * 0.5)
	for material in _receivers:
		material.set_shader_parameter(&"wetness_map", map)
		material.set_shader_parameter(&"wetness_origin", origin)
		material.set_shader_parameter(&"wetness_extent", extent)
		material.set_shader_parameter(&"wetness_strength", strength if map != null else 0.0)
	return _receivers.size()


## Meters the map covers from its min corner: whole cells, so up to a cell more than `size`.
func map_extent() -> Vector2:
	return Vector2(map.get_width(), map.get_height()) * cell if map != null else size


## Water level minus floor height (meters) at a world position's X and Z: the water's depth in a puddle, negative on
## damp or dry floor (clamped at -0.04), OUTSIDE beyond the area, with no map or at strength 0. Height is ignored.
func clearance_at(world: Vector3) -> float:
	var image := _map_image()
	if image == null or strength <= 0.0:
		return OUTSIDE
	var corner := global_position - Vector3(size.x * 0.5, 0.0, size.y * 0.5)
	var at := Vector2(world.x - corner.x, world.z - corner.z) / cell
	if at.x < 0.0 or at.y < 0.0 or at.x > image.get_width() or at.y > image.get_height():
		return OUTSIDE
	at -= Vector2(0.5, 0.5)  # texel centres
	var x := floori(at.x)
	var z := floori(at.y)
	var top := lerpf(_texel(image, x, z), _texel(image, x + 1, z), at.x - x)
	var bottom := lerpf(_texel(image, x, z + 1), _texel(image, x + 1, z + 1), at.x - x)
	return lerpf(top, bottom, at.y - z) + (strength - 1.0) * STRENGTH_RISE


func aaa_get_state() -> Dictionary:
	return {"wetness": {String(name): {
		"receivers": _receivers.size(), "has_map": map != null, "strength": strength,
		"size": [size.x, size.y], "cell": cell, "rainfall": rainfall,
	}}}


func _texel(image: Image, x: int, z: int) -> float:
	var pixel := image.get_pixel(clampi(x, 0, image.get_width() - 1), clampi(z, 0, image.get_height() - 1))
	if pixel.r > 0.0 and pixel.r < 1.0:
		return lerpf(FINE_MIN, FINE_MAX, pixel.r)
	return lerpf(COARSE_MIN, COARSE_MAX, pixel.g)


func _map_image() -> Image:
	if _image == null and map != null:
		_image = map.get_image()
		if _image != null and _image.is_compressed():
			_image.decompress()
	return _image


func _release(material: ShaderMaterial) -> void:
	material.set_shader_parameter(&"wetness_strength", 0.0)
	if _owners.get(material) == self:
		_owners.erase(material)
	_receivers.erase(material)


func _reapply() -> void:
	if is_inside_tree():
		apply()
