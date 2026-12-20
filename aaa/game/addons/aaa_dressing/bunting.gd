@tool
class_name AaaBunting
extends Node3D
## A line of triangular pennants hung between two points, sagging as a chain does (a catenary). Each
## pennant takes a colour from the palette, faded and dirtied by a seeded amount, and hangs with a small
## random twist, so a run never repeats. The fabric lets light through from behind (backlight), so the
## flags glow when the sun is behind them. Built at _ready and whenever a property changes in the editor;
## the mesh is not saved with the scene.

@export var start := Vector3(-5.0, 4.0, 0.0):
	set(value):
		start = value
		_rebuild()
@export var end := Vector3(5.0, 4.0, 0.0):
	set(value):
		end = value
		_rebuild()
## Lowest point of the line below the straight chord between its ends, in metres.
@export_range(0.0, 5.0, 0.01) var sag := 0.8:
	set(value):
		sag = value
		_rebuild()
## Distance between pennant centres along the line.
@export_range(0.1, 2.0, 0.01) var spacing := 0.42:
	set(value):
		spacing = value
		_rebuild()
## Width at the top and length of each pennant.
@export var pennant_size := Vector2(0.28, 0.38):
	set(value):
		pennant_size = value
		_rebuild()
@export var palette: PackedColorArray = PackedColorArray([
	Color(0.62, 0.12, 0.10), Color(0.72, 0.52, 0.16), Color(0.14, 0.32, 0.30), Color(0.55, 0.30, 0.12),
]):
	set(value):
		palette = value
		_rebuild()
## 0 = fresh dye, 1 = bleached and grimy.
@export_range(0.0, 1.0, 0.01) var wear := 0.3:
	set(value):
		wear = value
		_rebuild()
## Share of pennants torn off the line.
@export_range(0.0, 0.9, 0.01) var missing := 0.12:
	set(value):
		missing = value
		_rebuild()
@export var bunting_seed := 1:
	set(value):
		bunting_seed = value
		_rebuild()

const ROPE_RADIUS := 0.006
const ROPE_SEGMENTS := 48

var _mesh: MeshInstance3D


func _ready() -> void:
	_rebuild()


## The line's point at t in [0, 1]: the straight chord lowered by a catenary-shaped sag (cosh profile,
## normalised so the ends stay put and the middle drops by `sag`).
func point_at(t: float) -> Vector3:
	var chord := start.lerp(end, t)
	var shape := 2.0  # how sharply the chain curves; the profile is rescaled, so only its form matters
	var c := (cosh(shape * (2.0 * t - 1.0)) - cosh(shape)) / (cosh(shape) - 1.0)
	return chord + Vector3(0.0, c * sag, 0.0)


func pennant_count() -> int:
	return maxi(int(start.distance_to(end) / spacing), 0)


func _rebuild() -> void:
	if not is_inside_tree():
		return
	if _mesh == null:
		_mesh = MeshInstance3D.new()
		_mesh.name = "Mesh"
		_mesh.gi_mode = GeometryInstance3D.GI_MODE_DYNAMIC
		add_child(_mesh, false, Node.INTERNAL_MODE_FRONT)
	var rng := RandomNumberGenerator.new()
	rng.seed = bunting_seed
	var tool := SurfaceTool.new()
	tool.begin(Mesh.PRIMITIVE_TRIANGLES)
	_add_rope(tool)
	var count := pennant_count()
	for i in count:
		var t := (float(i) + 0.5) / float(count)
		var keep := rng.randf() >= missing
		var colour := _worn(palette[rng.randi() % palette.size()] if palette.size() > 0 else Color.WHITE, rng)
		var twist := rng.randf_range(-0.35, 0.35)
		var swing := rng.randf_range(-0.12, 0.12)
		if keep:
			_add_pennant(tool, t, colour, twist, swing)
	tool.generate_normals()
	var material := StandardMaterial3D.new()
	material.vertex_color_use_as_albedo = true
	material.cull_mode = BaseMaterial3D.CULL_DISABLED
	material.roughness = 0.92
	material.backlight_enabled = true
	material.backlight = Color(0.45, 0.38, 0.30)
	tool.set_material(material)
	_mesh.mesh = tool.commit()


func _worn(colour: Color, rng: RandomNumberGenerator) -> Color:
	var amount := clampf(wear + rng.randf_range(-0.2, 0.2), 0.0, 1.0)
	var bleached := colour.lerp(Color(0.78, 0.74, 0.66), amount * 0.55)
	return bleached * (1.0 - amount * 0.35)


func _add_rope(tool: SurfaceTool) -> void:
	tool.set_color(Color(0.22, 0.20, 0.17))
	var across := (end - start).cross(Vector3.UP).normalized()
	if across.is_zero_approx():
		across = Vector3.RIGHT
	for i in ROPE_SEGMENTS:
		var a := point_at(float(i) / ROPE_SEGMENTS)
		var b := point_at(float(i + 1) / ROPE_SEGMENTS)
		for side: Vector3 in [across * ROPE_RADIUS, Vector3.UP * ROPE_RADIUS]:
			_quad(tool, a - side, b - side, b + side, a + side)


func _add_pennant(tool: SurfaceTool, t: float, colour: Color, twist: float, swing: float) -> void:
	var half := pennant_size.x * 0.5 / start.distance_to(end)
	var left := point_at(clampf(t - half, 0.0, 1.0))
	var right := point_at(clampf(t + half, 0.0, 1.0))
	var middle := (left + right) * 0.5
	var along := (right - left).normalized()
	var across := along.cross(Vector3.UP).normalized()
	var down := Vector3.DOWN.rotated(along, swing)
	var tip := middle + down * pennant_size.y + across * sin(twist) * pennant_size.y * 0.5
	tool.set_color(colour)
	tool.add_vertex(left)
	tool.add_vertex(right)
	tool.add_vertex(tip)


func _quad(tool: SurfaceTool, a: Vector3, b: Vector3, c: Vector3, d: Vector3) -> void:
	for v: Vector3 in [a, b, c, a, c, d]:
		tool.add_vertex(v)
