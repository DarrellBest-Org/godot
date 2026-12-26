extends "res://course.gd"
# course.gd, drawn: a figure of capsules (left blue, right orange), green discs under planted feet, the way it went in
# white and the way it means to go in yellow.
#   godot --path . --resolution 960x540 --fixed-fps 60 --write-movie out.avi --script film.gd -- out.json [...]

const LIMBS := [
	["Hips", "Chest", 0.11, 0], ["Chest", "Neck", 0.13, 0], ["Neck", "HeadTop", 0.085, 0],
	["LeftUpperArm", "LeftLowerArm", 0.045, 1], ["LeftLowerArm", "LeftHand", 0.038, 1],
	["RightUpperArm", "RightLowerArm", 0.045, 2], ["RightLowerArm", "RightHand", 0.038, 2],
	["LeftUpperLeg", "LeftLowerLeg", 0.07, 1], ["LeftLowerLeg", "LeftFoot", 0.052, 1], ["LeftFoot", "LeftToesEnd", 0.036, 1],
	["RightUpperLeg", "RightLowerLeg", 0.07, 2], ["RightLowerLeg", "RightFoot", 0.052, 2], ["RightFoot", "RightToesEnd", 0.036, 2],
]
const COLORS := [Color(0.62, 0.64, 0.68), Color(0.2, 0.45, 0.85), Color(0.88, 0.42, 0.16)]
const CAMERA_FROM := Vector3(3.2, 2.0, 3.6)
const GROUND := """
shader_type spatial;
varying vec3 world;
void vertex() { world = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz; }
float grid(vec2 at, float size, float width) {
	vec2 off = abs(fract(at / size - 0.5) - 0.5) * size;
	vec2 edge = fwidth(at) * 0.7 + width;
	return 1.0 - min(smoothstep(0.0, edge.x, off.x), smoothstep(0.0, edge.y, off.y));
}
void fragment() {
	float lines = max(grid(world.xz, 1.0, 0.008), 0.35 * grid(world.xz, 0.25, 0.004));
	ALBEDO = mix(vec3(0.20, 0.22, 0.24), vec3(0.36, 0.39, 0.42), lines);
	ROUGHNESS = 0.9;
}
"""

var limbs: Array[MeshInstance3D] = []
var discs: Array[MeshInstance3D] = []
var walked := ImmediateMesh.new()
var ahead := ImmediateMesh.new()
var points := PackedVector3Array()
var camera := Camera3D.new()
var label := Label.new()


func add_mesh(mesh: Mesh, color: Color, unshaded := false) -> MeshInstance3D:
	var material := StandardMaterial3D.new()
	material.albedo_color = color
	material.roughness = 0.7
	material.cull_mode = BaseMaterial3D.CULL_DISABLED
	if unshaded:
		material.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	var instance := MeshInstance3D.new()
	instance.mesh = mesh
	instance.material_override = material
	root.add_child(instance)
	return instance


func _initialize() -> void:
	super._initialize()
	for limb in LIMBS:
		var capsule := CapsuleMesh.new()
		capsule.radius = limb[2]
		capsule.radial_segments = 20
		limbs.append(add_mesh(capsule, COLORS[limb[3]]))
	for foot in 2:
		var disc := CylinderMesh.new()
		disc.top_radius = 0.09
		disc.bottom_radius = 0.09
		disc.height = 0.004
		discs.append(add_mesh(disc, Color(0.15, 0.75, 0.35), true))
	add_mesh(walked, Color.WHITE, true)
	add_mesh(ahead, Color(1.0, 0.8, 0.1), true)

	var ground := MeshInstance3D.new()
	ground.mesh = PlaneMesh.new()
	ground.mesh.size = Vector2(80, 80)
	var shader := Shader.new()
	shader.code = GROUND
	var material := ShaderMaterial.new()
	material.shader = shader
	ground.material_override = material
	root.add_child(ground)

	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-50, 35, 0)
	sun.shadow_enabled = true
	sun.directional_shadow_max_distance = 25
	root.add_child(sun)
	var world := WorldEnvironment.new()
	world.environment = Environment.new()
	world.environment.background_mode = Environment.BG_COLOR
	world.environment.background_color = Color(0.55, 0.62, 0.7)
	world.environment.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	world.environment.ambient_light_color = Color(0.7, 0.75, 0.85)
	world.environment.ambient_light_energy = 0.6
	root.add_child(world)

	camera.fov = 40
	root.add_child(camera)
	camera.look_at_from_position(CAMERA_FROM, Vector3(0, 0.8, 0))
	camera.make_current()
	label.position = Vector2(16, 10)
	label.add_theme_font_size_override("font_size", 20)
	root.add_child(label)


func draw_way(mesh: ImmediateMesh, way: PackedVector3Array, width: float, height: float) -> void:
	mesh.clear_surfaces()
	var corners := PackedVector3Array()
	for i in way.size() - 1:
		var along := way[i + 1] - way[i]
		var side := Vector3(along.z, 0, -along.x).normalized() * width * 0.5
		for corner in [way[i] - side, way[i] + side, way[i + 1] + side, way[i] - side, way[i + 1] + side, way[i + 1] - side]:
			corners.append(Vector3(corner.x, height, corner.z))
	if corners.is_empty():
		return
	mesh.surface_begin(Mesh.PRIMITIVE_TRIANGLES)
	for corner in corners:
		mesh.surface_add_vertex(corner)
	mesh.surface_end()


func record() -> void:
	super.record()
	for i in LIMBS.size():
		var from := joint(LIMBS[i][0])
		var to := joint(LIMBS[i][1])
		var up := (to - from).normalized()
		var side := up.cross(Vector3(0.13, 0.31, 0.94)).normalized()
		limbs[i].mesh.height = from.distance_to(to) + 2 * LIMBS[i][2]
		limbs[i].global_transform = Transform3D(Basis(side, up, side.cross(up)), (from + to) * 0.5)
	for foot in 2:
		var toe := joint(TOES[foot])
		discs[foot].visible = matcher.has_foot_contact(foot)
		discs[foot].global_position = Vector3(toe.x, 0.004, toe.z)

	var position := skeleton.global_position
	if points.is_empty() or points[-1].distance_to(position) > 0.02:
		points.append(position)
	draw_way(walked, points, 0.03, 0.006)
	var way := PackedVector3Array([position])
	for i in 20:
		way.append(matcher.predict((i + 1) * 0.05).origin)
	draw_way(ahead, way, 0.05, 0.009)
	camera.global_position = camera.global_position.lerp(position + CAMERA_FROM, 0.05)
	label.text = "%s  %.2f s\nwanted %.1f m/s   search %d us" % [
		matcher.get_current_animation(), matcher.get_current_time(), matcher.desired_velocity.length(), matcher.get_last_search_usec()]
