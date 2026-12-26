extends Node3D
## Example 4 x 4 km terrain scene built from generated heights: rolling hills, a steep cliff face for triplanar rock,
## a flattened pad, a painted sand path, a masked cave hole, and localized collision around `ProbeBody`.


const Terrain := preload("res://addons/aaa_terrain/terrain.gd")


static func demo_height(x: float, z: float) -> float:
	var hills := (
		42.0 * sin(x * 0.004) * cos(z * 0.0036)
		+ 18.0 * sin(x * 0.008 + 0.7)
		+ 14.0 * cos(z * 0.009 - 0.4)
		+ 6.0 * sin((x - z) * 0.011)
	)
	# Steep escarpment near x = 1980 m (> 50 deg slope) to exercise triplanar projection.
	var cliff := 28.0 * tanh((x - 1980.0) / 14.0)
	return hills + cliff + 35.0


func _ready() -> void:
	var terrain := get_node("Terrain") as Terrain
	if terrain == null:
		return
	terrain.set_generator(demo_height)
	var pad_h := terrain.height_at(2060.0, 2060.0)
	terrain.flatten_rect(Rect2(2052.0, 2052.0, 16.0, 16.0), pad_h, 1.0, 0.25)
	terrain.paint_rect(Rect2(2020.0, 2056.0, 60.0, 8.0), 2, 0.9, 1.0, 0.2)
	terrain.set_hole_rect(Rect2(2036.0, 2036.0, 10.0, 10.0), true)

	var probe := get_node_or_null("ProbeBody") as Node3D
	if probe != null:
		probe.position.y = terrain.height_at(probe.position.x, probe.position.z) + 1.0
		terrain.add_collision_body(probe)

	var cam := get_node_or_null("view_1_valley") as Camera3D
	if cam != null:
		terrain.flush_streaming(cam.global_position)
