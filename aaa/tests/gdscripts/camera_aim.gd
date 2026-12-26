## Test helper: a camera path with `aim_at` set, sampled while its target moves. Prints "AIM <json>": for each
## sample the camera position, its forward and right vectors, and where the target was; then the same path with
## a target straight overhead (the one direction a level horizon cannot hold) and half a degree off it, off-centre (`aim_frame`), with no
## target (the keys' own headings), and what `problem()` says for a target that is not there or is one of the
## path's own keys.
##     godot --headless --path <project> --script camera_aim.gd
extends SceneTree


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var path := Node3D.new()
	path.set_script(load("res://addons/aaa_cinematics/camera_path.gd"))
	path.name = "orbit"
	root.add_child(path)
	# Three keys on a quarter circle, each facing +X: away from the target, so only `aim_at` can turn the camera to it.
	for index in 3:
		var key := Node3D.new()
		key.name = "k%d" % index
		var angle := index * PI / 4.0
		path.add_child(key)
		key.global_transform = Transform3D(Basis(Vector3.UP, -PI / 2.0), Vector3(6.0 * cos(angle), 1.5, 6.0 * sin(angle)))
	var target := Node3D.new()
	target.name = "target"
	root.add_child(target)
	path.set(&"speed", 1.0)
	path.set(&"aim_at", path.get_path_to(target))
	path.set(&"aim_offset", Vector3(0, 0.5, 0))
	path.call(&"rebuild")
	var total: float = path.call(&"duration")
	var rows: Array = []
	for step in 41:
		var at := total * step / 40.0
		target.global_position = Vector3(-1.0 + 2.0 * step / 40.0, 0.2 * sin(step * 0.3), 0.5)  # it moves as the camera does
		rows.append(_row(path.call(&"sample", at), target.global_position))
	# Straight overhead: the aim is vertical.
	target.global_position = (path.call(&"sample", 0.0) as Transform3D).origin + Vector3(0, 4.0, 0) - Vector3(0, 0.5, 0)
	var overhead := _row(path.call(&"sample", 0.0), target.global_position)
	# Half a degree off straight up: the horizon is still level there.
	target.global_position += Vector3(4.0 * tan(deg_to_rad(0.5)), 0, 0)
	var nearly := _row(path.call(&"sample", 0.0), target.global_position)
	var problem_with: String = path.call(&"problem")
	# Off-centre, with a zoom from 60 to 25 degrees: where Godot's own projection puts the target in the picture.
	path.get_node(^"k0").set_meta(&"fov", 60.0)
	path.get_node(^"k2").set_meta(&"fov", 25.0)
	path.set(&"aim_frame", Vector2(0.3, 0.6))
	var view: Camera3D = path.call(&"camera")
	var framed: Array = []
	for keep in [Camera3D.KEEP_HEIGHT, Camera3D.KEEP_WIDTH]:
		view.keep_aspect = keep
		for step in 21:
			target.global_position = Vector3(-1.0 + 2.0 * step / 20.0, 3.0 * sin(step * 0.3), 0.5)
			path.call(&"pose_camera", total * step / 20.0)
			var seen := view.unproject_position(path.call(&"aim_point")) / root.get_visible_rect().size
			framed.append({"at": [seen.x, seen.y], "fov": view.fov, "right_y": view.global_basis.x.y, "up_y": view.global_basis.y.y,
					"behind": view.is_position_behind(path.call(&"aim_point"))})
	# Straight overhead no level camera shows the target at the side: still a real pose.
	target.global_position = (path.call(&"sample", 0.0) as Transform3D).origin + Vector3(0, 3.5, 0)
	var framed_overhead := _row(path.call(&"sample", 0.0), target.global_position)
	# Low in the picture and 80 degrees up: the camera would have to tip over backwards. It stops at straight up.
	path.set(&"aim_frame", Vector2(0.5, 0.8))
	target.global_position += Vector3(4.0 * tan(deg_to_rad(10.0)), 0, 0)
	var framed_high := _row(path.call(&"sample", 0.0), target.global_position)
	view.projection = Camera3D.PROJECTION_ORTHOGONAL
	var problem_flat: String = path.call(&"problem")
	view.projection = Camera3D.PROJECTION_PERSPECTIVE
	path.set(&"aim_frame", Vector2(0.3, 1.2))
	var problem_frame: String = path.call(&"problem")
	path.set(&"aim_frame", Vector2(0.5, 0.5))
	path.set(&"aim_at", NodePath("k1"))
	var problem_own_key: String = path.call(&"problem")
	path.set(&"aim_at", NodePath("../nothing_here"))
	var problem_missing: String = path.call(&"problem")
	path.set(&"aim_at", NodePath(""))
	var plain := _row(path.call(&"sample", 0.0), target.global_position)
	print("AIM ", JSON.stringify({"rows": rows, "overhead": overhead, "plain": plain, "nearly": nearly,
			"framed": framed, "framed_overhead": framed_overhead, "problem_frame": problem_frame,
			"framed_high": framed_high, "problem_flat": problem_flat,
			"problem_own_key": problem_own_key, "problem_with": problem_with,
			"problem_missing": problem_missing, "problem_none": path.call(&"problem")}))
	quit(0)


func _row(pose: Transform3D, target: Vector3) -> Dictionary:
	return {"position": [pose.origin.x, pose.origin.y, pose.origin.z],
			"forward": [-pose.basis.z.x, -pose.basis.z.y, -pose.basis.z.z],
			"right": [pose.basis.x.x, pose.basis.x.y, pose.basis.x.z], "target": [target.x, target.y, target.z],
			"up_y": pose.basis.y.y}
