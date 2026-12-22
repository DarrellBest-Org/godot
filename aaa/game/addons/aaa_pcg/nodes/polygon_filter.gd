class_name AaaPcgPolygonFilter
extends "res://addons/aaa_pcg/pcg_node.gd"
## Keeps points inside (`keep_inside = true`) or outside (`keep_inside = false`) any of the closed XZ `polygons`
## (each polygon is a `PackedVector2Array` of world `(x, z)` vertices in metres; concave shapes are supported).

@export var input: StringName = &""
## Closed XZ polygons in world metres.
@export var polygons: Array[PackedVector2Array] = []
## True keeps points inside at least one polygon; false keeps points outside every polygon.
@export var keep_inside := true


func input_specs() -> Dictionary:
	return {"input": [input, &"points"]}


func evaluate(region: Rect2, _ctx: Dictionary, eval_input: Callable) -> PcgPoints:
	var pts: PcgPoints = eval_input.call(input, region)
	var valid_polys: Array[PackedVector2Array] = []
	var boxes: Array[Rect2] = []
	for poly in polygons:
		if poly.size() < 3:
			continue
		var box := Rect2(poly[0], Vector2.ZERO)
		for k in range(1, poly.size()):
			box = box.expand(poly[k])
		valid_polys.append(poly)
		boxes.append(box.grow(PcgPoints.coord_eps(box)))
	var keep := PackedInt32Array()
	for i in pts.size():
		var p := Vector2(pts.positions[i].x, pts.positions[i].z)
		var inside := false
		for k in valid_polys.size():
			if boxes[k].has_point(p) and Geometry2D.is_point_in_polygon(p, valid_polys[k]):
				inside = true
				break
		if inside == keep_inside:
			keep.append(i)
	return pts.subset(keep)
