class_name AaaVoronoiFracture
extends RefCounted
## Pure Voronoi fracture of a convex solid into closed, convex chunks.
##
## Clips a convex solid (box dimensions in meters, outward `Array[Plane]`, or a closed convex `Mesh`) by bisector planes
## of neighbouring Voronoi sites. Outer faces keep surface 0 with continuous meter UVs matching the unbroken face; cut
## faces go to surface 1 with planar meter UVs. Deterministic for a given seed.

## Surface index for faces inherited from the unbroken solid.
const SURFACE_OUTER := 0
## Surface index for freshly cut interior faces.
const SURFACE_INNER := 1
## Tag of an outer face that is not a side of a box. Each face's `cut` is the site across it (0 or more), or -1 to -6
## for the box's sides +Z, -Z, +X, -X, +Y, -Y.
const NO_SIDE := -7


## Fractures `solid` (`Vector3` box size in meters centred at the origin, `Array[Plane]` of outward half-spaces, or a
## closed convex `Mesh`) using `seeds` (`int` count or `PackedVector3Array` of local-space sites in meters). Optional
## `cluster` (`{"point": Vector3, "radius": float, "share": float}`) concentrates smaller chunks round an impact point.
## Optional `relief` (`{"amplitude": float, "step": float, "max_edge_divs": int}`) subdivides and displaces interior cut
## surfaces with a deterministic 3D noise field that is identical on both sides of every cut and strictly zero normal to
## outer faces, while leaving `hull_points` as the simple convex hull for collision. When `parallel` is true and called
## from the main thread with 4+ sites, spreads chunk clipping and relief over `WorkerThreadPool.add_group_task`; output
## is byte-identical (`chunks_digest`) to `parallel = false`.
static func fracture(solid: Variant, seeds: Variant, rng_seed: int = 1, cluster: Dictionary = {},
		relief: Dictionary = {}, parallel: bool = true) -> Array[Dictionary]:
	var plan := prepare_plan(solid, seeds, rng_seed, cluster, relief)
	if plan.is_empty():
		return []
	var count := (plan["sites"] as PackedVector3Array).size()
	var slots: Array[Dictionary] = []
	slots.resize(count)
	if parallel and count >= 4 and OS.get_thread_caller_id() == OS.get_main_thread_id():
		var gid := WorkerThreadPool.add_group_task(run_plan_slot.bind(plan, slots), count)
		WorkerThreadPool.wait_for_group_task_completion(gid)
	else:
		for i in count:
			slots[i] = build_chunk_from_plan(plan, i)
	var chunks: Array[Dictionary] = []
	for c in slots:
		if not c.is_empty():
			chunks.append(c)
	return chunks


## Group-task worker entry point: writes chunk `index` of `plan` into pre-sized `slots[index]`.
static func run_plan_slot(index: int, plan: Dictionary, slots: Array[Dictionary]) -> void:
	slots[index] = build_chunk_from_plan(plan, index)


## Builds the immutable fracture plan (`base` polytope, deterministic `sites`, and relief parameters) shared across
## worker tasks so `AaaFractureBody` can run `WorkerThreadPool.add_group_task` without blocking or nesting pool waits.
static func prepare_plan(solid: Variant, seeds: Variant, rng_seed: int = 1, cluster: Dictionary = {},
		relief: Dictionary = {}) -> Dictionary:
	var base := _solid_polytope(solid)
	if base.is_empty():
		return {}
	var bounds := _poly_bounds(base)
	var scale := maxf(bounds.get_longest_axis_size(), 1e-6)
	var sites := _resolve_sites(base, bounds, seeds, rng_seed, cluster, scale * 1e-4)
	if sites.is_empty():
		return {}
	return {
		"base": base, "bounds": bounds, "scale": scale,
		"on_eps": scale * 1e-6, "skip_eps": scale * 1e-5, "min_edge": scale * 2e-6,
		"sites": sites, "relief_params": _make_relief_params(base, bounds, rng_seed, relief),
	}


## Pure, thread-safe per-chunk clipping, relief, and centered surface-array packing for site `index` of `plan`.
static func build_chunk_from_plan(plan: Dictionary, index: int) -> Dictionary:
	var sites: PackedVector3Array = plan["sites"]
	var count := sites.size()
	var base: Dictionary = plan["base"]
	var scale := float(plan["scale"])
	var min_edge := float(plan["min_edge"])
	var relief_params: Dictionary = plan["relief_params"]
	var relief_ctx := _instantiate_relief_ctx(relief_params) if not relief_params.is_empty() else {}
	if count == 1:
		return _finalize_chunk(base, sites[0], min_edge, scale, relief_ctx, 0)
	var on_eps := float(plan["on_eps"])
	var skip_eps := float(plan["skip_eps"])
	var site := sites[index]
	var order: Array = []
	order.resize(count - 1)
	var w := 0
	for j in count:
		if j != index:
			order[w] = [site.distance_squared_to(sites[j]), j]
			w += 1
	order.sort_custom(func(a: Array, b: Array) -> bool: return a[0] < b[0] if a[0] != b[0] else a[1] < b[1])
	var cell := _clone_poly(base)
	var max_r2 := _max_radius_sq(cell["verts"], site)
	for entry: Array in order:
		# Any bisector farther than the cell's farthest vertex cannot clip this cell, nor can later seeds.
		var bound := 2.0 * sqrt(max_r2) + skip_eps * 4.0
		if float(entry[0]) > bound * bound:
			break
		var other := sites[entry[1]]
		var delta := other - site
		var length := delta.length()
		if length <= on_eps:
			continue
		var normal := delta / length
		var plane := Plane(normal, normal.dot((site + other) * 0.5))
		var clipped := _clip_poly(cell, plane, on_eps, skip_eps, SURFACE_INNER, _planar_uv(normal), entry[1])
		if clipped.is_empty():
			return {}
		if not is_same(clipped, cell):
			cell = clipped
			max_r2 = _max_radius_sq(cell["verts"], site)
	return _finalize_chunk(cell, site, min_edge, scale, relief_ctx, index) if not cell.is_empty() else {}


## Generates `count` deterministic site points inside the convex solid bounded by `planes` and `bounds`. When `cluster`
## sets `radius > 0` around `point`, `share` (default 0.6) of sites cluster radially near `point` for smaller pieces.
static func generate_seeds(planes: Array[Plane], bounds: AABB, count: int, rng_seed: int,
		cluster: Dictionary = {}) -> PackedVector3Array:
	var rng := RandomNumberGenerator.new()
	rng.seed = rng_seed
	var scale := maxf(bounds.get_longest_axis_size(), 1e-6)
	var min_sep_sq := (scale * 1e-4) ** 2
	var margin := scale * 1e-4
	var radius := float(cluster.get("radius", 0.0))
	var center: Vector3 = cluster.get("point", bounds.get_center())
	var clustered := roundi(count * clampf(float(cluster.get("share", 0.6)), 0.0, 0.95)) if radius > 0.0 else 0
	var sites := PackedVector3Array()
	for i in count:
		var use_cluster := i < clustered
		var picked := Vector3.ZERO
		var found := false
		for attempt in 192:
			var p: Vector3
			if use_cluster and attempt < 64:
				var z := rng.randf_range(-1.0, 1.0)
				var a := rng.randf() * TAU
				var dir := Vector3(sqrt(maxf(0.0, 1.0 - z * z)) * cos(a), z, sqrt(maxf(0.0, 1.0 - z * z)) * sin(a))
				p = center + dir * (radius * rng.randf() * rng.randf())
			else:
				p = bounds.position + Vector3(rng.randf(), rng.randf(), rng.randf()) * bounds.size
			var pad := -margin if attempt < 64 else 0.0
			var sep := min_sep_sq if attempt < 64 else min_sep_sq * 0.01
			if _inside_planes(p, planes, pad) and _far_enough(p, sites, sep):
				picked = p
				found = true
				break
		if found:
			sites.append(picked)
	return sites


## Outward half-space planes of a box of `size` meters centred at the origin.
static func box_planes(size: Vector3) -> Array[Plane]:
	var h := size * 0.5
	return [
		Plane(Vector3.RIGHT, h.x), Plane(Vector3.LEFT, h.x),
		Plane(Vector3.UP, h.y), Plane(Vector3.DOWN, h.y),
		Plane(Vector3.BACK, h.z), Plane(Vector3.FORWARD, h.z),
	]


## Unbroken box mesh with meter-scale UVs identical to fractured outer faces.
static func box_mesh(size: Vector3, material: Material = null) -> ArrayMesh:
	var scale := maxf(maxf(size.x, maxf(size.y, size.z)), 1e-6)
	return chunk_mesh(_finalize_chunk(_box_polytope(size), Vector3.ZERO, 0.0, scale, {}, 0), material, null, false)


## Builds a two-surface ArrayMesh: outer faces on surface 0 (`outer_material`), cut faces on surface 1 (`inner_material`).
## Interior-only chunks carry just the cut surface. When `centered`, vertices shift by `-center_of_mass`. Uses pre-packed
## worker-built surface arrays when available so the main thread does no vertex loops.
static func chunk_mesh(chunk: Dictionary, outer_material: Material = null, inner_material: Material = null,
		centered: bool = true) -> ArrayMesh:
	var mesh := ArrayMesh.new()
	var mats: Array[Material] = [outer_material, inner_material]
	if centered and chunk.has("centered_surfaces"):
		var packed: Array = chunk["centered_surfaces"]
		for surf in [SURFACE_OUTER, SURFACE_INNER]:
			var arr: Array = packed[surf]
			if arr.is_empty():
				continue
			var slot := mesh.get_surface_count()
			mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arr)
			if mats[surf] != null:
				mesh.surface_set_material(slot, mats[surf])
		return mesh
	var verts: PackedVector3Array = chunk["vertices"]
	var tris: PackedInt32Array = chunk["triangles"]
	var normals: PackedVector3Array = chunk["normals"]
	var uvs: PackedVector2Array = chunk["uvs"]
	var uv2s: PackedVector2Array = chunk.get("uv2s", PackedVector2Array())
	var colors: PackedColorArray = chunk.get("colors", PackedColorArray())
	var has_uv2 := uv2s.size() == verts.size()
	var has_col := colors.size() == verts.size()
	var surfs: PackedInt32Array = chunk["triangle_surfaces"]
	var shift: Vector3 = chunk["center_of_mass"] if centered else Vector3.ZERO
	for surf in [SURFACE_OUTER, SURFACE_INNER]:
		var sv := PackedVector3Array()
		var sn := PackedVector3Array()
		var su := PackedVector2Array()
		var su2 := PackedVector2Array()
		var sc := PackedColorArray()
		var si := PackedInt32Array()
		var remap: Dictionary[int, int] = {}
		for t in surfs.size():
			if surfs[t] != surf:
				continue
			for k in 3:
				var idx := tris[t * 3 + k]
				if not remap.has(idx):
					remap[idx] = sv.size()
					sv.append(verts[idx] - shift)
					sn.append(normals[idx])
					su.append(uvs[idx])
					if has_uv2:
						su2.append(uv2s[idx])
					if has_col:
						sc.append(colors[idx])
				si.append(remap[idx])
		if sv.is_empty():
			continue
		var arr := []
		arr.resize(Mesh.ARRAY_MAX)
		arr[Mesh.ARRAY_VERTEX] = sv
		arr[Mesh.ARRAY_NORMAL] = sn
		arr[Mesh.ARRAY_TEX_UV] = su
		if has_uv2:
			arr[Mesh.ARRAY_TEX_UV2] = su2
		if has_col:
			arr[Mesh.ARRAY_COLOR] = sc
		arr[Mesh.ARRAY_INDEX] = si
		var slot := mesh.get_surface_count()
		mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arr)
		if mats[surf] != null:
			mesh.surface_set_material(slot, mats[surf])
	return mesh


## Deterministic SHA-256 hex digest of raw geometry bytes across `chunks`.
static func chunks_digest(chunks: Array[Dictionary]) -> String:
	var ctx := HashingContext.new()
	ctx.start(HashingContext.HASH_SHA256)
	for c in chunks:
		ctx.update((c["vertices"] as PackedVector3Array).to_byte_array())
		ctx.update((c["triangles"] as PackedInt32Array).to_byte_array())
		ctx.update((c["normals"] as PackedVector3Array).to_byte_array())
		ctx.update((c["uvs"] as PackedVector2Array).to_byte_array())
		ctx.update((c["triangle_surfaces"] as PackedInt32Array).to_byte_array())
	return ctx.finish().hex_encode()


static func _resolve_sites(base: Dictionary, bounds: AABB, seeds: Variant, rng_seed: int,
		cluster: Dictionary, eps: float) -> PackedVector3Array:
	if seeds is int:
		var planes: Array[Plane] = []
		for f: Dictionary in base["faces"]:
			planes.append(f["plane"] as Plane)
		return generate_seeds(planes, bounds, maxi(int(seeds), 1), rng_seed, cluster)
	var raw := PackedVector3Array()
	if seeds is PackedVector3Array:
		raw = seeds as PackedVector3Array
	elif seeds is Array:
		for item in seeds:
			raw.append(item as Vector3)
	var out := PackedVector3Array()
	var eps_sq := eps * eps
	for s in raw:
		if _far_enough(s, out, eps_sq):
			out.append(s)
	return out


static func _solid_polytope(solid: Variant) -> Dictionary:
	if solid is Vector3:
		var s := solid as Vector3
		return _box_polytope(s) if s.x > 0.0 and s.y > 0.0 and s.z > 0.0 else {}
	if solid is Mesh:
		return _mesh_polytope(solid as Mesh)
	if solid is Array:
		var planes: Array[Plane] = []
		for item in solid:
			if item is Plane:
				planes.append(item as Plane)
		return _planes_polytope(planes, [])
	return {}


## Centred box polytope wound clockwise seen from outside (Godot front faces) with continuous meter UVs.
static func _box_polytope(size: Vector3) -> Dictionary:
	var h := size * 0.5
	var verts := PackedVector3Array([
		Vector3(-h.x, -h.y, -h.z), Vector3(h.x, -h.y, -h.z), Vector3(h.x, h.y, -h.z), Vector3(-h.x, h.y, -h.z),
		Vector3(-h.x, -h.y, h.z), Vector3(h.x, -h.y, h.z), Vector3(h.x, h.y, h.z), Vector3(-h.x, h.y, h.z),
	])
	var faces: Array[Dictionary] = [
		{"verts": PackedInt32Array([4, 7, 6, 5]), "plane": Plane(Vector3.BACK, h.z), "surface": SURFACE_OUTER, "cut": -1,
				"uv": {"o": Vector3(-h.x, h.y, h.z), "u": Vector3.RIGHT, "v": Vector3.DOWN, "b": Vector2.ZERO}},
		{"verts": PackedInt32Array([1, 2, 3, 0]), "plane": Plane(Vector3.FORWARD, h.z), "surface": SURFACE_OUTER, "cut": -2,
				"uv": {"o": Vector3(h.x, h.y, -h.z), "u": Vector3.LEFT, "v": Vector3.DOWN, "b": Vector2.ZERO}},
		{"verts": PackedInt32Array([5, 6, 2, 1]), "plane": Plane(Vector3.RIGHT, h.x), "surface": SURFACE_OUTER, "cut": -3,
				"uv": {"o": Vector3(h.x, h.y, h.z), "u": Vector3.FORWARD, "v": Vector3.DOWN, "b": Vector2.ZERO}},
		{"verts": PackedInt32Array([0, 3, 7, 4]), "plane": Plane(Vector3.LEFT, h.x), "surface": SURFACE_OUTER, "cut": -4,
				"uv": {"o": Vector3(-h.x, h.y, -h.z), "u": Vector3.BACK, "v": Vector3.DOWN, "b": Vector2.ZERO}},
		{"verts": PackedInt32Array([3, 2, 6, 7]), "plane": Plane(Vector3.UP, h.y), "surface": SURFACE_OUTER, "cut": -5,
				"uv": {"o": Vector3(-h.x, h.y, -h.z), "u": Vector3.RIGHT, "v": Vector3.BACK, "b": Vector2.ZERO}},
		{"verts": PackedInt32Array([0, 4, 5, 1]), "plane": Plane(Vector3.DOWN, h.y), "surface": SURFACE_OUTER, "cut": -6,
				"uv": {"o": Vector3(-h.x, -h.y, h.z), "u": Vector3.RIGHT, "v": Vector3.FORWARD, "b": Vector2.ZERO}},
	]
	return {"verts": verts, "faces": faces}


static func _planes_polytope(planes: Array[Plane], uv_frames: Array[Dictionary]) -> Dictionary:
	var n := planes.size()
	if n < 4:
		return {}
	var coord_scale := 1e-6
	for pl in planes:
		coord_scale = maxf(coord_scale, absf(pl.d))
	var has_box := false
	var bounds := AABB()
	for i in n:
		for j in range(i + 1, n):
			for k in range(j + 1, n):
				var hit: Variant = planes[i].intersect_3(planes[j], planes[k])
				if hit == null or not (hit as Vector3).is_finite():
					continue
				var p := hit as Vector3
				var check_eps := maxf(p.length(), coord_scale) * 1e-4
				if _inside_planes(p, planes, check_eps):
					bounds = bounds.expand(p) if has_box else AABB(p, Vector3.ZERO)
					has_box = true
	if not has_box:
		return {}
	var scale := maxf(bounds.get_longest_axis_size(), 1e-6)
	var poly := _box_polytope(bounds.size + Vector3.ONE * scale * 4.0)
	var center := bounds.get_center()
	var sv: PackedVector3Array = poly["verts"]
	for i in sv.size():
		sv[i] += center
	poly["verts"] = sv
	for f: Dictionary in poly["faces"]:
		var pl: Plane = f["plane"]
		f["plane"] = Plane(pl.normal, pl.d + pl.normal.dot(center))
	for i in n:
		var uv := uv_frames[i] if i < uv_frames.size() else _planar_uv(planes[i].normal)
		poly = _clip_poly(poly, planes[i], scale * 1e-6, scale * 1e-5, SURFACE_OUTER, uv)
		if poly.is_empty():
			return {}
	return poly


static func _mesh_polytope(mesh: Mesh) -> Dictionary:
	var planes: Array[Plane] = []
	var uv_frames: Array[Dictionary] = []
	var scale := maxf(mesh.get_aabb().get_longest_axis_size(), 1e-6)
	var area_sq := (scale * 1e-6) ** 2
	var d_eps := scale * 1e-4
	for s in mesh.get_surface_count():
		var arrays := mesh.surface_get_arrays(s)
		if arrays.is_empty():
			continue
		var verts: PackedVector3Array = arrays[Mesh.ARRAY_VERTEX]
		var uvs: PackedVector2Array = arrays[Mesh.ARRAY_TEX_UV] if arrays[Mesh.ARRAY_TEX_UV] != null else PackedVector2Array()
		var idx: PackedInt32Array = arrays[Mesh.ARRAY_INDEX] if arrays[Mesh.ARRAY_INDEX] != null else PackedInt32Array()
		@warning_ignore("integer_division")
		var tris := (idx.size() if not idx.is_empty() else verts.size()) / 3
		for t in tris:
			var i0 := idx[t * 3] if not idx.is_empty() else t * 3
			var i1 := idx[t * 3 + 1] if not idx.is_empty() else t * 3 + 1
			var i2 := idx[t * 3 + 2] if not idx.is_empty() else t * 3 + 2
			var cross := (verts[i2] - verts[i0]).cross(verts[i1] - verts[i0])
			if cross.length_squared() <= area_sq:
				continue
			var normal := cross.normalized()
			var d := normal.dot(verts[i0])
			var seen := false
			for existing in planes:
				if existing.normal.dot(normal) > 1.0 - 1e-5 and absf(existing.d - d) <= d_eps:
					seen = true
					break
			if not seen:
				planes.append(Plane(normal, d))
				uv_frames.append(_solve_uv(verts[i0], verts[i1], verts[i2], uvs[i0], uvs[i1], uvs[i2], normal)
						if uvs.size() == verts.size() else _planar_uv(normal))
	return _planes_polytope(planes, uv_frames)


## Clips an indexed convex polytope to `plane.distance_to(p) <= 0`. Vertex signs and edge intersections are shared
## across faces; unmatched on-plane half-edges stitch the closed cap loop, handling degenerate and near-coplanar cuts.
static func _clip_poly(poly: Dictionary, plane: Plane, on_eps: float, skip_eps: float, cap_surf: int,
		cap_uv: Dictionary, cap_cut: int = NO_SIDE) -> Dictionary:
	var verts: PackedVector3Array = poly["verts"]
	var n := verts.size()
	var dist := PackedFloat32Array()
	dist.resize(n)
	var min_d := INF
	var max_d := -INF
	for i in n:
		var d := plane.distance_to(verts[i])
		dist[i] = d
		min_d = minf(min_d, d)
		max_d = maxf(max_d, d)
	if max_d <= skip_eps:
		return poly
	if min_d >= -skip_eps:
		return {}
	var side := PackedInt32Array()
	side.resize(n)
	var on_plane: Dictionary[int, bool] = {}
	for i in n:
		side[i] = -1 if dist[i] < -on_eps else (1 if dist[i] > on_eps else 0)
		if side[i] == 0:
			on_plane[i] = true
	var work := verts.duplicate()
	var edge_cut: Dictionary[Vector2i, int] = {}
	var kept: Array[Dictionary] = []
	var boundary: Dictionary[Vector2i, bool] = {}
	for face: Dictionary in poly["faces"]:
		var fv: PackedInt32Array = face["verts"]
		var has_in := false
		for vi in fv:
			if side[vi] == -1:
				has_in = true
				break
		if not has_in:
			continue
		var out := PackedInt32Array()
		var m := fv.size()
		for i in m:
			var a := fv[i]
			var b := fv[(i + 1) % m]
			if side[a] <= 0 and (out.is_empty() or out[out.size() - 1] != a):
				out.append(a)
			if side[a] * side[b] < 0:
				var key := Vector2i(mini(a, b), maxi(a, b))
				if not edge_cut.has(key):
					var t := clampf(dist[key.x] / (dist[key.x] - dist[key.y]), 0.0, 1.0)
					edge_cut[key] = work.size()
					work.append(work[key.x].lerp(work[key.y], t))
					on_plane[edge_cut[key]] = true
				if out.is_empty() or out[out.size() - 1] != edge_cut[key]:
					out.append(edge_cut[key])
		if out.size() > 1 and out[out.size() - 1] == out[0]:
			out.resize(out.size() - 1)
		if out.size() < 3:
			continue
		kept.append({"verts": out, "plane": face["plane"], "surface": face["surface"], "uv": face["uv"],
				"cut": face["cut"]})
		for i in out.size():
			var u := out[i]
			var w := out[(i + 1) % out.size()]
			if on_plane.has(u) and on_plane.has(w):
				var rev := Vector2i(w, u)
				if boundary.has(rev):
					boundary.erase(rev)
				else:
					boundary[Vector2i(u, w)] = true
	if kept.size() < 3:
		return {}
	if not boundary.is_empty():
		var cap := _chain_cap(boundary, work, plane.normal)
		if cap.size() >= 3:
			kept.append({"verts": cap, "plane": plane, "surface": cap_surf, "uv": cap_uv, "cut": cap_cut})
	return _compact_poly(work, kept) if kept.size() >= 4 else {}


static func _chain_cap(boundary: Dictionary[Vector2i, bool], verts: PackedVector3Array, normal: Vector3) -> PackedInt32Array:
	var next_v: Dictionary[int, int] = {}
	var start := -1
	var clean := true
	for e: Vector2i in boundary:
		if next_v.has(e.y):
			clean = false
			break
		next_v[e.y] = e.x
		start = e.y if start == -1 or e.y < start else start
	if clean and start != -1:
		var loop := PackedInt32Array()
		var cur := start
		for _i in next_v.size():
			loop.append(cur)
			cur = next_v.get(cur, -1)
			if cur == start or cur == -1:
				break
		if cur == start and loop.size() == next_v.size():
			return loop
	var ids_map: Dictionary[int, bool] = {}
	for e: Vector2i in boundary:
		ids_map[e.x] = true
		ids_map[e.y] = true
	var ids := ids_map.keys()
	ids.sort()
	if ids.size() < 3:
		return PackedInt32Array()
	var mid := Vector3.ZERO
	for idx: int in ids:
		mid += verts[idx]
	mid /= float(ids.size())
	var uv := _planar_uv(normal)
	var ordered: Array = []
	for idx: int in ids:
		var rel := verts[idx] - mid
		ordered.append([atan2(rel.dot(uv["v"] as Vector3), rel.dot(uv["u"] as Vector3)), idx])
	ordered.sort_custom(func(a: Array, b: Array) -> bool: return a[0] > b[0] if a[0] != b[0] else a[1] < b[1])
	var ring := PackedInt32Array()
	for entry: Array in ordered:
		ring.append(entry[1])
	return ring


static func _compact_poly(verts: PackedVector3Array, faces: Array[Dictionary]) -> Dictionary:
	var remap: Dictionary[int, int] = {}
	var compact := PackedVector3Array()
	var out: Array[Dictionary] = []
	for face in faces:
		var fv: PackedInt32Array = face["verts"]
		var mapped := PackedInt32Array()
		mapped.resize(fv.size())
		for i in fv.size():
			if not remap.has(fv[i]):
				remap[fv[i]] = compact.size()
				compact.append(verts[fv[i]])
			mapped[i] = remap[fv[i]]
		out.append({"verts": mapped, "plane": face["plane"], "surface": face["surface"], "uv": face["uv"],
				"cut": face["cut"]})
	return {"verts": compact, "faces": out}


## Collapses microscopic edges shorter than `min_edge` when doing so preserves closed manifold topology.
static func _collapse_short_edges(poly: Dictionary, min_edge: float) -> Dictionary:
	if min_edge <= 0.0:
		return poly
	var min_sq := min_edge * min_edge
	var verts := (poly["verts"] as PackedVector3Array).duplicate()
	var faces: Array[Dictionary] = poly["faces"]
	var rejected: Dictionary[Vector2i, bool] = {}
	for _pass in 32:
		var best := Vector2i(-1, -1)
		var best_sq := min_sq
		for f in faces:
			var fv: PackedInt32Array = f["verts"]
			for i in fv.size():
				var key := Vector2i(mini(fv[i], fv[(i + 1) % fv.size()]), maxi(fv[i], fv[(i + 1) % fv.size()]))
				var d2 := verts[key.x].distance_squared_to(verts[key.y])
				if not rejected.has(key) and d2 < best_sq:
					best_sq = d2
					best = key
		if best.x == -1:
			break
		var cand := _try_collapse(faces, best.x, best.y)
		if cand.is_empty():
			rejected[best] = true
		else:
			verts[best.x] = (verts[best.x] + verts[best.y]) * 0.5
			faces = cand
	return _compact_poly(verts, faces)


static func _try_collapse(faces: Array[Dictionary], keep: int, drop: int) -> Array[Dictionary]:
	var out: Array[Dictionary] = []
	var half: Dictionary[Vector2i, int] = {}
	for f in faces:
		var mapped := PackedInt32Array()
		for vi in f["verts"] as PackedInt32Array:
			var nv := keep if vi == drop else vi
			if mapped.is_empty() or mapped[mapped.size() - 1] != nv:
				mapped.append(nv)
		if mapped.size() > 1 and mapped[mapped.size() - 1] == mapped[0]:
			mapped.resize(mapped.size() - 1)
		if mapped.size() < 3:
			continue
		for i in mapped.size():
			var e := Vector2i(mapped[i], mapped[(i + 1) % mapped.size()])
			half[e] = half.get(e, 0) + 1
		out.append({"verts": mapped, "plane": f["plane"], "surface": f["surface"], "uv": f["uv"], "cut": f["cut"]})
	if out.size() < 4:
		return []
	for e: Vector2i in half:
		if half[e] != 1 or half.get(Vector2i(e.y, e.x), 0) != 1:
			return []
	return out


## Triangulates a convex polytope and computes exact volume and centre of mass via signed tetrahedra. When `relief`
## is populated, subdivides and displaces interior cut surfaces while preserving the undisplaced convex `hull_points`.
static func _finalize_chunk(poly: Dictionary, site: Vector3, min_edge: float, scale: float, relief_ctx: Dictionary,
		chunk_index: int) -> Dictionary:
	var clean := _collapse_short_edges(poly, min_edge)
	var pverts: PackedVector3Array = clean["verts"]
	var faces: Array[Dictionary] = clean["faces"]
	if pverts.size() < 4 or faces.size() < 4:
		return {}
	var ref := Vector3.ZERO
	for v in pverts:
		ref += v
	ref /= float(pverts.size())
	var volume := 0.0
	var weighted_com := Vector3.ZERO
	for f in faces:
		var fv: PackedInt32Array = f["verts"]
		var p0 := pverts[fv[0]]
		for k in range(1, fv.size() - 1):
			var ra := p0 - ref
			var rb := pverts[fv[k]] - ref
			var rc := pverts[fv[k + 1]] - ref
			var v_tet := ra.dot((rc - ra).cross(rb - ra)) / 6.0
			volume += v_tet
			weighted_com += (ra + rb + rc) * (0.25 * v_tet)
	var min_vol := maxf((scale * 1e-4) ** 3, 1e-18)
	if volume <= min_vol:
		return {}
	var com := ref + weighted_com / volume
	if not relief_ctx.is_empty():
		var relieved := _build_relieved_chunk(clean, site, volume, com, relief_ctx, chunk_index)
		if not relieved.is_empty():
			relieved["support"] = _support_part(clean, volume, chunk_index)
		return relieved
	var vertices := PackedVector3Array()
	var normals := PackedVector3Array()
	var uvs := PackedVector2Array()
	var triangles := PackedInt32Array()
	var tri_surfaces := PackedInt32Array()
	for f in faces:
		var fv: PackedInt32Array = f["verts"]
		var normal: Vector3 = (f["plane"] as Plane).normal
		var surf: int = f["surface"]
		var uv: Dictionary = f["uv"]
		var base := vertices.size()
		for vi in fv:
			var p := pverts[vi]
			var rel := p - (uv["o"] as Vector3)
			vertices.append(p)
			normals.append(normal)
			uvs.append(Vector2(rel.dot(uv["u"] as Vector3), rel.dot(uv["v"] as Vector3)) + (uv["b"] as Vector2))
		for k in range(1, fv.size() - 1):
			triangles.append_array(PackedInt32Array([base, base + k, base + k + 1]))
			tri_surfaces.append(surf)
	if triangles.is_empty():
		return {}
	var chunk := {
		"vertices": vertices, "triangles": triangles, "normals": normals, "uvs": uvs,
		"triangle_surfaces": tri_surfaces, "hull_points": pverts,
		"volume": volume, "center_of_mass": com,
		"seed": site, "bounds": _poly_bounds(clean), "support": _support_part(clean, volume, chunk_index),
	}
	chunk["centered_surfaces"] = _pack_centered_surfaces(chunk)
	return chunk


## What `AaaSupportGraph` needs to know of a piece: the sites across its cut faces with each face's area and outward
## normal, and its polygons on the sides of the box (`skins`, `[side, polygon]`).
static func _support_part(poly: Dictionary, volume: float, index: int) -> Dictionary:
	var verts: PackedVector3Array = poly["verts"]
	var neighbours := PackedInt32Array()
	var areas := PackedFloat32Array()
	var normals := PackedVector3Array()
	var skins: Array = []
	for f: Dictionary in poly["faces"]:
		var cut := int(f["cut"])
		var fv: PackedInt32Array = f["verts"]
		if cut >= 0:
			var twice := Vector3.ZERO
			for k in range(1, fv.size() - 1):
				twice += (verts[fv[k]] - verts[fv[0]]).cross(verts[fv[k + 1]] - verts[fv[0]])
			neighbours.append(cut)
			areas.append(twice.length() * 0.5)
			normals.append((f["plane"] as Plane).normal)
		elif cut > NO_SIDE:
			var polygon := PackedVector3Array()
			for vi in fv:
				polygon.append(verts[vi])
			skins.append([-1 - cut, polygon])
	return {"index": index, "volume": volume, "neighbours": neighbours, "areas": areas, "normals": normals,
			"skins": skins}


## Packs centered surface arrays `[outer, inner]` on the worker thread so main-thread `chunk_mesh()` skips remapping.
static func _pack_centered_surfaces(chunk: Dictionary) -> Array:
	var verts: PackedVector3Array = chunk["vertices"]
	var tris: PackedInt32Array = chunk["triangles"]
	var normals: PackedVector3Array = chunk["normals"]
	var uvs: PackedVector2Array = chunk["uvs"]
	var uv2s: PackedVector2Array = chunk.get("uv2s", PackedVector2Array())
	var colors: PackedColorArray = chunk.get("colors", PackedColorArray())
	var has_uv2 := uv2s.size() == verts.size()
	var has_col := colors.size() == verts.size()
	var surfs: PackedInt32Array = chunk["triangle_surfaces"]
	var shift: Vector3 = chunk["center_of_mass"]
	var out: Array = [[], []]
	for surf in [SURFACE_OUTER, SURFACE_INNER]:
		var sv := PackedVector3Array()
		var sn := PackedVector3Array()
		var su := PackedVector2Array()
		var su2 := PackedVector2Array()
		var sc := PackedColorArray()
		var si := PackedInt32Array()
		var remap: Dictionary[int, int] = {}
		for t in surfs.size():
			if surfs[t] != surf:
				continue
			for k in 3:
				var idx := tris[t * 3 + k]
				if not remap.has(idx):
					remap[idx] = sv.size()
					sv.append(verts[idx] - shift)
					sn.append(normals[idx])
					su.append(uvs[idx])
					if has_uv2:
						su2.append(uv2s[idx])
					if has_col:
						sc.append(colors[idx])
				si.append(remap[idx])
		if sv.is_empty():
			continue
		var arr := []
		arr.resize(Mesh.ARRAY_MAX)
		arr[Mesh.ARRAY_VERTEX] = sv
		arr[Mesh.ARRAY_NORMAL] = sn
		arr[Mesh.ARRAY_TEX_UV] = su
		if has_uv2:
			arr[Mesh.ARRAY_TEX_UV2] = su2
		if has_col:
			arr[Mesh.ARRAY_COLOR] = sc
		arr[Mesh.ARRAY_INDEX] = si
		out[surf] = arr
	return out


## Immutable relief parameters safe to share across worker threads without shared mutable noise objects.
static func _make_relief_params(base: Dictionary, bounds: AABB, rng_seed: int, relief: Dictionary) -> Dictionary:
	var amp := float(relief.get("amplitude", 0.0))
	if amp <= 0.0:
		return {}
	var min_dim := minf(bounds.size.x, minf(bounds.size.y, bounds.size.z))
	amp = minf(amp, maxf(min_dim * 0.11, 1e-4))
	var step := maxf(float(relief.get("step", 0.065)), min_dim * 0.08)
	var outer_planes: Array[Plane] = []
	for f: Dictionary in base["faces"]:
		outer_planes.append(f["plane"] as Plane)
	return {
		"amplitude": amp, "step": step,
		"max_edge_divs": maxi(int(relief.get("max_edge_divs", 6)), 1),
		"border_fade": minf(0.08, maxf(min_dim * 0.25, 1e-4)),
		"normal_fade": minf(0.055, maxf(min_dim * 0.25, 1e-4)),
		"depth_fade": minf(0.045, maxf(min_dim * 0.20, 1e-4)),
		"outer_planes": outer_planes, "seed": rng_seed,
	}


## Per-chunk thread-local relief context with its own FastNoiseLite instances and vertex displacement cache.
static func _instantiate_relief_ctx(params: Dictionary) -> Dictionary:
	var rng_seed := int(params["seed"])
	var fbm_noise := FastNoiseLite.new()
	fbm_noise.seed = rng_seed + 101
	fbm_noise.noise_type = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
	fbm_noise.frequency = 5.2
	fbm_noise.fractal_type = FastNoiseLite.FRACTAL_FBM
	fbm_noise.fractal_octaves = 3
	fbm_noise.fractal_lacunarity = 2.2
	fbm_noise.fractal_gain = 0.5
	var ridge_noise := FastNoiseLite.new()
	ridge_noise.seed = rng_seed + 173
	ridge_noise.noise_type = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
	ridge_noise.frequency = 11.5
	ridge_noise.fractal_type = FastNoiseLite.FRACTAL_RIDGED
	ridge_noise.fractal_octaves = 2
	var rock_noise := FastNoiseLite.new()
	rock_noise.seed = rng_seed + 211
	rock_noise.noise_type = FastNoiseLite.TYPE_CELLULAR
	rock_noise.frequency = 22.0
	rock_noise.cellular_distance_function = FastNoiseLite.DISTANCE_EUCLIDEAN
	rock_noise.cellular_return_type = FastNoiseLite.RETURN_DISTANCE2_SUB
	rock_noise.fractal_type = FastNoiseLite.FRACTAL_NONE
	var ctx := params.duplicate(false)
	ctx["fbm"] = fbm_noise
	ctx["ridge"] = ridge_noise
	ctx["rock"] = rock_noise
	ctx["disp_cache"] = {}
	var dists := PackedFloat32Array()
	dists.resize((params["outer_planes"] as Array).size())
	ctx["dists"] = dists
	return ctx


## Deterministic C1-continuous 3D displacement vector at intact-solid position `p` (m), cached per unique `p` within
## one chunk so vertices shared across adjacent faces evaluate noise only once.
static func _displace_point(p: Vector3, ctx: Dictionary) -> Array:
	var cache: Dictionary = ctx["disp_cache"]
	var cached: Variant = cache.get(p)
	if cached != null:
		return cached as Array
	var planes: Array[Plane] = ctx["outer_planes"]
	var n_planes := planes.size()
	var dists: PackedFloat32Array = ctx["dists"]
	var d_min := INF
	var d_second := INF
	for i in n_planes:
		var d := maxf(0.0, -planes[i].distance_to(p))
		dists[i] = d
		if d < d_min:
			d_second = d_min
			d_min = d
		elif d < d_second:
			d_second = d
	if d_second <= 1e-5:
		var zero_res := [Vector3.ZERO, d_min]
		cache[p] = zero_res
		return zero_res
	var fbm_n: FastNoiseLite = ctx["fbm"]
	var ridge_n: FastNoiseLite = ctx["ridge"]
	var rock_n: FastNoiseLite = ctx["rock"]
	var broad := Vector3(
		clampf(fbm_n.get_noise_3d(p.x, p.y, p.z) * 2.1, -1.0, 1.0),
		clampf(fbm_n.get_noise_3d(p.x + 37.3, p.y - 19.7, p.z + 53.1) * 2.1, -1.0, 1.0),
		clampf(fbm_n.get_noise_3d(p.x - 29.1, p.y + 41.9, p.z - 13.7) * 2.1, -1.0, 1.0),
	)
	var ridge := Vector3(
		ridge_n.get_noise_3d(p.x + 7.1, p.y - 11.3, p.z + 5.9),
		ridge_n.get_noise_3d(p.x - 17.3, p.y + 9.7, p.z - 21.1),
		ridge_n.get_noise_3d(p.x + 23.7, p.y + 13.1, p.z + 19.3),
	)
	var crag := Vector3(
		rock_n.get_noise_3d(p.x, p.y, p.z),
		rock_n.get_noise_3d(p.x + 17.9, p.y + 23.3, p.z - 11.7),
		rock_n.get_noise_3d(p.x - 13.1, p.y - 29.7, p.z + 19.3),
	)
	var border_mask := smoothstep(0.0, float(ctx["border_fade"]), d_second)
	var depth_scale := lerpf(0.50, 1.0, smoothstep(0.0, float(ctx["depth_fade"]), d_min))
	var v := (broad * 0.62 + ridge * 0.24 + crag * 0.14) * (float(ctx["amplitude"]) * border_mask * depth_scale)
	var n_fade := float(ctx["normal_fade"])
	for i in n_planes:
		var d_pl := dists[i]
		if d_pl >= n_fade:
			continue
		var pn := planes[i].normal
		var comp := v.dot(pn)
		if d_pl <= 1e-5:
			v -= pn * comp
		else:
			var damped := comp * smoothstep(0.0, n_fade, d_pl)
			if damped > 0.45 * d_pl:
				damped = 0.45 * d_pl
			v += pn * (damped - comp)
	var res := [v, d_min]
	cache[p] = res
	return res


## Subdivides cut faces (and shared outer boundary edges, preventing T-junctions) symmetrically so neighbouring chunks
## share their displaced cut surface identically, then computes facet-leaning concrete normals and relief metadata.
static func _build_relieved_chunk(clean: Dictionary, site: Vector3, volume: float, com: Vector3,
		ctx: Dictionary, chunk_index: int) -> Dictionary:
	var pverts: PackedVector3Array = clean["verts"]
	var faces: Array[Dictionary] = clean["faces"]
	var step := float(ctx["step"])
	var max_divs := int(ctx["max_edge_divs"])
	var amp := maxf(float(ctx["amplitude"]), 1e-4)
	var chunk_rand := fposmod(sin(float(chunk_index + 1) * 12.9898 + float(ctx["seed"]) * 78.233) * 43758.5453, 1.0)

	# Mark every edge incident to at least one inner cut face so outer faces receive the same boundary splits.
	var inner_edges: Dictionary[Vector2i, bool] = {}
	for f in faces:
		if int(f["surface"]) != SURFACE_INNER:
			continue
		var fv: PackedInt32Array = f["verts"]
		for i in fv.size():
			var a := fv[i]
			var b := fv[(i + 1) % fv.size()]
			inner_edges[Vector2i(mini(a, b), maxi(a, b))] = true

	var vertices := PackedVector3Array()
	var normals := PackedVector3Array()
	var uvs := PackedVector2Array()
	var uv2s := PackedVector2Array()
	var colors := PackedColorArray()
	var triangles := PackedInt32Array()
	var tri_surfaces := PackedInt32Array()
	# Per-vertex smooth-normal accumulation on inner faces only (keyed by quantized undisplaced position).
	var inner_smooth: Dictionary[Vector3i, Vector3] = {}
	var ipos := PackedVector3Array()
	var iuv := PackedVector2Array()
	var iuv2 := PackedVector2Array()
	var icol := PackedColorArray()
	var ikey: Array[Vector3i] = []
	var itris := PackedInt32Array()

	for f in faces:
		var fv: PackedInt32Array = f["verts"]
		var surf: int = f["surface"]
		var plane_n: Vector3 = (f["plane"] as Plane).normal
		var uv: Dictionary = f["uv"]
		var boundary := PackedVector3Array()
		for i in fv.size():
			var ia := fv[i]
			var ib := fv[(i + 1) % fv.size()]
			var pa := pverts[ia]
			var pb := pverts[ib]
			boundary.append(pa)
			if inner_edges.has(Vector2i(mini(ia, ib), maxi(ia, ib))):
				var divs := clampi(ceili(pa.distance_to(pb) / step), 1, max_divs)
				if divs > 1:
					var swapped := _vec_less(pb, pa)
					var p0 := pb if swapped else pa
					var p1 := pa if swapped else pb
					for k in range(1, divs):
						var t := float(divs - k if swapped else k) / float(divs)
						boundary.append(p0.lerp(p1, t))
		var center := _canonical_centroid(pverts, fv)
		if surf == SURFACE_OUTER:
			var oc_pos := center + (_displace_point(center, ctx)[0] as Vector3)
			var c_idx := _append_vertex(vertices, normals, uvs, uv2s, colors, oc_pos, plane_n, uv, Vector2.ZERO,
					Color(chunk_rand, 0.0, 0.0, 1.0))
			var b_start := vertices.size()
			for p in boundary:
				var op := p + (_displace_point(p, ctx)[0] as Vector3)
				_append_vertex(vertices, normals, uvs, uv2s, colors, op, plane_n, uv, Vector2.ZERO,
						Color(chunk_rand, 0.0, 0.0, 1.0))
			var blen := boundary.size()
			for i in blen:
				triangles.append_array(PackedInt32Array([c_idx, b_start + i, b_start + (i + 1) % blen]))
				tri_surfaces.append(SURFACE_OUTER)
			continue

		# Inner cut face: canonical hex-lattice 2D Delaunay triangulation (isotropic, no radial starburst, identical on both sides).
		_triangulate_inner_face(pverts, fv, boundary, center, plane_n, uv, step, amp, chunk_rand, ctx,
				ipos, iuv, iuv2, icol, ikey, itris)

	# In relieved chunks, vertices[0..outer_v_end) are SURFACE_OUTER and [outer_v_end..end) are SURFACE_INNER, so
	# centered surface arrays pack directly by slice with zero dictionary remapping.
	var outer_v_end := vertices.size()
	var outer_t_end := triangles.size()
	@warning_ignore("integer_division")
	var itri_count := itris.size() / 3
	var facet_normals := PackedVector3Array()
	facet_normals.resize(itri_count)
	for t in itri_count:
		var i0 := itris[t * 3]
		var i1 := itris[t * 3 + 1]
		var i2 := itris[t * 3 + 2]
		var cross := (ipos[i2] - ipos[i0]).cross(ipos[i1] - ipos[i0])
		if cross.length_squared() <= 1e-18:
			facet_normals[t] = Vector3.ZERO
			continue
		for idx in [i0, i1, i2]:
			var k := ikey[idx]
			inner_smooth[k] = inner_smooth.get(k, Vector3.ZERO) + cross
		facet_normals[t] = cross.normalized()
	for t in itri_count:
		var fn := facet_normals[t]
		if fn == Vector3.ZERO:
			continue
		var base_v := vertices.size()
		for k in 3:
			var src := itris[t * 3 + k]
			var smooth_n: Vector3 = inner_smooth.get(ikey[src], fn)
			var blended := fn.lerp(smooth_n.normalized() if smooth_n.length_squared() > 1e-18 else fn, 0.55).normalized()
			vertices.append(ipos[src])
			normals.append(blended)
			uvs.append(iuv[src])
			uv2s.append(iuv2[src])
			colors.append(icol[src])
		triangles.append_array(PackedInt32Array([base_v, base_v + 1, base_v + 2]))
		tri_surfaces.append(SURFACE_INNER)

	var disp_bounds := AABB(vertices[0], Vector3.ZERO)
	for i in range(1, vertices.size()):
		disp_bounds = disp_bounds.expand(vertices[i])
	var chunk := {
		"vertices": vertices, "triangles": triangles, "normals": normals, "uvs": uvs,
		"uv2s": uv2s, "colors": colors,
		"triangle_surfaces": tri_surfaces, "hull_points": pverts,
		"volume": volume, "center_of_mass": com,
		"seed": site, "bounds": disp_bounds,
	}
	chunk["centered_surfaces"] = _pack_split_surfaces(vertices, normals, uvs, uv2s, colors, triangles,
			outer_v_end, outer_t_end, com)
	return chunk


## Fast slice-based packing for relieved chunks where outer vertices precede inner vertices without overlap.
static func _pack_split_surfaces(verts: PackedVector3Array, normals: PackedVector3Array, uvs: PackedVector2Array,
		uv2s: PackedVector2Array, colors: PackedColorArray, tris: PackedInt32Array,
		outer_v_end: int, outer_t_end: int, shift: Vector3) -> Array:
	var out: Array = [[], []]
	if outer_t_end > 0 and outer_v_end > 0:
		var ov := PackedVector3Array()
		ov.resize(outer_v_end)
		for i in outer_v_end:
			ov[i] = verts[i] - shift
		var oarr := []
		oarr.resize(Mesh.ARRAY_MAX)
		oarr[Mesh.ARRAY_VERTEX] = ov
		oarr[Mesh.ARRAY_NORMAL] = normals.slice(0, outer_v_end)
		oarr[Mesh.ARRAY_TEX_UV] = uvs.slice(0, outer_v_end)
		oarr[Mesh.ARRAY_TEX_UV2] = uv2s.slice(0, outer_v_end)
		oarr[Mesh.ARRAY_COLOR] = colors.slice(0, outer_v_end)
		oarr[Mesh.ARRAY_INDEX] = tris.slice(0, outer_t_end)
		out[SURFACE_OUTER] = oarr
	var inner_v_count := verts.size() - outer_v_end
	var inner_t_count := tris.size() - outer_t_end
	if inner_t_count > 0 and inner_v_count > 0:
		var iv := PackedVector3Array()
		iv.resize(inner_v_count)
		for i in inner_v_count:
			iv[i] = verts[outer_v_end + i] - shift
		var ii := PackedInt32Array()
		ii.resize(inner_t_count)
		for i in inner_t_count:
			ii[i] = tris[outer_t_end + i] - outer_v_end
		var iarr := []
		iarr.resize(Mesh.ARRAY_MAX)
		iarr[Mesh.ARRAY_VERTEX] = iv
		iarr[Mesh.ARRAY_NORMAL] = normals.slice(outer_v_end)
		iarr[Mesh.ARRAY_TEX_UV] = uvs.slice(outer_v_end)
		iarr[Mesh.ARRAY_TEX_UV2] = uv2s.slice(outer_v_end)
		iarr[Mesh.ARRAY_COLOR] = colors.slice(outer_v_end)
		iarr[Mesh.ARRAY_INDEX] = ii
		out[SURFACE_INNER] = iarr
	return out


## Triangulates one convex inner cut face on a canonical hex lattice via 64-bit Bowyer-Watson Delaunay so both sides of
## every shared cut plane generate bit-identical triangles (with opposite winding) and zero starburst poles.
static func _triangulate_inner_face(pverts: PackedVector3Array, fv: PackedInt32Array, boundary: PackedVector3Array,
		center: Vector3, plane_n: Vector3, uv: Dictionary, step: float, amp: float, chunk_rand: float,
		ctx: Dictionary, ipos: PackedVector3Array, iuv: PackedVector2Array, iuv2: PackedVector2Array,
		icol: PackedColorArray, ikey: Array[Vector3i], itris: PackedInt32Array) -> void:
	var n_can := plane_n if _vec_less(Vector3.ZERO, plane_n) else -plane_n
	var frame := _planar_uv(n_can)
	var u_can: Vector3 = frame["u"]
	var v_can: Vector3 = frame["v"]
	var d_can := center.dot(n_can)
	var c2 := Vector2(center.dot(u_can), center.dot(v_can))

	# Canonical inward 2D half-spaces of the original convex polygon.
	var poly_a: Array[Vector2] = []
	var poly_in: Array[Vector2] = []
	var min_x := INF
	var max_x := -INF
	var min_y := INF
	var max_y := -INF
	for i in fv.size():
		var pa := pverts[fv[i]]
		var pb := pverts[fv[(i + 1) % fv.size()]]
		var a2 := Vector2(pa.dot(u_can), pa.dot(v_can))
		var b2 := Vector2(pb.dot(u_can), pb.dot(v_can))
		min_x = minf(min_x, a2.x)
		max_x = maxf(max_x, a2.x)
		min_y = minf(min_y, a2.y)
		max_y = maxf(max_y, a2.y)
		var edge := b2 - a2
		if edge.length_squared() > 1e-12:
			var en := edge.normalized()
			var inn := Vector2(-en.y, en.x)
			if (c2 - a2).dot(inn) < 0.0:
				inn = -inn
			poly_a.append(a2)
			poly_in.append(inn)

	# Collect boundary points plus global-aligned hex-lattice interior points strictly inside the polygon.
	var items: Array = []  # [x_f64, y_f64, raw_v3]
	for bp in boundary:
		items.append([bp.dot(u_can), bp.dot(v_can), bp])
	var margin := step * 0.44
	var row_step := step * 0.8660254037844386
	var j0 := floori(min_y / row_step)
	var j1 := ceili(max_y / row_step)
	for j in range(j0, j1 + 1):
		var py := float(j) * row_step
		var x_off := 0.5 * step if (j & 1) != 0 else 0.0
		var i0 := floori((min_x - x_off) / step)
		var i1 := ceili((max_x - x_off) / step)
		for i in range(i0, i1 + 1):
			var px := float(i) * step + x_off
			var q := Vector2(px, py)
			var inside := true
			for e in poly_a.size():
				if (q - poly_a[e]).dot(poly_in[e]) < margin:
					inside = false
					break
			if inside:
				items.append([px, py, u_can * px + v_can * py + n_can * d_can])

	# Canonical sort makes Bowyer-Watson insertion order bit-identical on both sides of the cut plane.
	items.sort_custom(func(a: Array, b: Array) -> bool:
		if a[0] != b[0]:
			return float(a[0]) < float(b[0])
		return float(a[1]) < float(b[1]))

	var n_pts := items.size()
	var xs := PackedFloat64Array()
	var ys := PackedFloat64Array()
	var ids := PackedInt32Array()
	xs.resize(n_pts + 3)
	ys.resize(n_pts + 3)
	ids.resize(n_pts)
	for i in n_pts:
		xs[i] = float(items[i][0])
		ys[i] = float(items[i][1])
		var raw: Vector3 = items[i][2]
		var disp := _displace_point(raw, ctx)
		var dvec: Vector3 = disp[0]
		var v_uv2 := Vector2(float(disp[1]), clampf(dvec.dot(plane_n) / amp, -1.0, 1.0))
		ids[i] = _append_inner(ipos, iuv, iuv2, icol, ikey, raw + dvec, raw, uv, v_uv2,
				Color(chunk_rand, 0.5, 1.0, 1.0))

	# Super-triangle enclosing the face in CCW order (indices n_pts, n_pts+1, n_pts+2).
	var span := maxf(maxf(max_x - min_x, max_y - min_y), step) * 4.0
	var mx := (min_x + max_x) * 0.5
	var my := (min_y + max_y) * 0.5
	xs[n_pts] = mx - span * 2.0
	ys[n_pts] = my - span
	xs[n_pts + 1] = mx + span * 2.0
	ys[n_pts + 1] = my - span
	xs[n_pts + 2] = mx
	ys[n_pts + 2] = my + span * 2.5

	# Sweep-line Bowyer-Watson in 64-bit float with flat arrays (zero per-triangle allocations, active front ~O(sqrt(n))).
	var ta := PackedInt32Array([n_pts])
	var tb := PackedInt32Array([n_pts + 1])
	var tc := PackedInt32Array([n_pts + 2])
	var tcx := PackedFloat64Array([0.0])
	var tcy := PackedFloat64Array([0.0])
	var tr2 := PackedFloat64Array([INF])
	var tmax := PackedFloat64Array([INF])
	var done_a := PackedInt32Array()
	var done_b := PackedInt32Array()
	var done_c := PackedInt32Array()
	var ea := PackedInt32Array()
	var eb := PackedInt32Array()

	for pi in n_pts:
		var px := xs[pi]
		var py := ys[pi]
		ea.resize(0)
		eb.resize(0)
		var w := 0
		var active := ta.size()
		for k in active:
			var a := ta[k]
			var b := tb[k]
			var c := tc[k]
			if px > tmax[k]:
				done_a.append(a)
				done_b.append(b)
				done_c.append(c)
				continue
			var r2 := tr2[k]
			var inside := false
			if r2 == INF:
				inside = _in_circumcircle(xs[a], ys[a], xs[b], ys[b], xs[c], ys[c], px, py)
			else:
				var ddx := px - tcx[k]
				var ddy := py - tcy[k]
				var dist2 := ddx * ddx + ddy * ddy
				if absf(dist2 - r2) <= r2 * 1e-7 + 1e-12:
					inside = _in_circumcircle(xs[a], ys[a], xs[b], ys[b], xs[c], ys[c], px, py)
				else:
					inside = dist2 < r2
			if inside:
				ea.append(a)
				eb.append(b)
				ea.append(b)
				eb.append(c)
				ea.append(c)
				eb.append(a)
			else:
				if w != k:
					ta[w] = a
					tb[w] = b
					tc[w] = c
					tcx[w] = tcx[k]
					tcy[w] = tcy[k]
					tr2[w] = r2
					tmax[w] = tmax[k]
				w += 1
		ta.resize(w)
		tb.resize(w)
		tc.resize(w)
		tcx.resize(w)
		tcy.resize(w)
		tr2.resize(w)
		tmax.resize(w)
		# Cancel opposite directed edges of the bad-triangle cavity in O(k^2) with tiny k (~6-18), zero heap allocs.
		var ecount := ea.size()
		for ei in ecount:
			var u := ea[ei]
			var v := eb[ei]
			var shared := false
			for ej in ecount:
				if ej != ei and ea[ej] == v and eb[ej] == u:
					shared = true
					break
			if shared:
				continue
			var ax := xs[u]
			var ay := ys[u]
			var bx := xs[v]
			var by := ys[v]
			var area := (bx - ax) * (py - ay) - (by - ay) * (px - ax)
			var n0 := u
			var n1 := v
			if area < 0.0:
				n0 = v
				n1 = u
				var tx := ax
				ax = bx
				bx = tx
				var ty := ay
				ay = by
				by = ty
			ta.append(n0)
			tb.append(n1)
			tc.append(pi)
			var dxb := bx - ax
			var dyb := by - ay
			var dxc := px - ax
			var dyc := py - ay
			var denom := 2.0 * (dxb * dyc - dyb * dxc)
			if absf(denom) <= 1e-18:
				tcx.append(0.0)
				tcy.append(0.0)
				tr2.append(INF)
				tmax.append(INF)
			else:
				var lb2 := dxb * dxb + dyb * dyb
				var lc2 := dxc * dxc + dyc * dyc
				var ux := (dyc * lb2 - dyb * lc2) / denom
				var uy := (dxb * lc2 - dxc * lb2) / denom
				var cr2 := ux * ux + uy * uy
				var ccx := ax + ux
				tcx.append(ccx)
				tcy.append(ay + uy)
				tr2.append(cr2)
				tmax.append(ccx + sqrt(cr2) * (1.0 + 1e-8) + 1e-9)

	for k in ta.size():
		done_a.append(ta[k])
		done_b.append(tb[k])
		done_c.append(tc[k])

	var flip_wind := n_can.dot(plane_n) < 0.0
	var want_flip := flip_wind if u_can.cross(v_can).dot(n_can) < 0.0 else not flip_wind
	for k in done_a.size():
		var a := done_a[k]
		var b := done_b[k]
		var c := done_c[k]
		if a >= n_pts or b >= n_pts or c >= n_pts:
			continue
		var area2 := absf((xs[b] - xs[a]) * (ys[c] - ys[a]) - (ys[b] - ys[a]) * (xs[c] - xs[a]))
		if area2 <= 1e-11:
			continue
		if want_flip:
			itris.append_array(PackedInt32Array([ids[a], ids[c], ids[b]]))
		else:
			itris.append_array(PackedInt32Array([ids[a], ids[b], ids[c]]))


## Exact 64-bit circumcircle predicate: true when (px, py) lies strictly inside the circumcircle of CCW (a, b, c).
static func _in_circumcircle(ax: float, ay: float, bx: float, by: float, cx: float, cy: float,
		px: float, py: float) -> bool:
	var adx := ax - px
	var ady := ay - py
	var bdx := bx - px
	var bdy := by - py
	var cdx := cx - px
	var cdy := cy - py
	var al := adx * adx + ady * ady
	var bl := bdx * bdx + bdy * bdy
	var cl := cdx * cdx + cdy * cdy
	return adx * (bdy * cl - cdy * bl) - ady * (bdx * cl - cdx * bl) + al * (bdx * cdy - bdy * cdx) > 0.0


static func _append_inner(ipos: PackedVector3Array, iuv: PackedVector2Array, iuv2: PackedVector2Array,
		icol: PackedColorArray, ikey: Array[Vector3i], pos: Vector3, raw: Vector3, uv: Dictionary,
		uv2: Vector2, col: Color) -> int:
	var idx := ipos.size()
	var rel := pos - (uv["o"] as Vector3)
	ipos.append(pos)
	iuv.append(Vector2(rel.dot(uv["u"] as Vector3), rel.dot(uv["v"] as Vector3)) + (uv["b"] as Vector2))
	iuv2.append(uv2)
	icol.append(col)
	ikey.append(_pos_key(raw))
	return idx


static func _append_vertex(vertices: PackedVector3Array, normals: PackedVector3Array, uvs: PackedVector2Array,
		uv2s: PackedVector2Array, colors: PackedColorArray, pos: Vector3, normal: Vector3, uv: Dictionary,
		uv2: Vector2, col: Color) -> int:
	var idx := vertices.size()
	var rel := pos - (uv["o"] as Vector3)
	vertices.append(pos)
	normals.append(normal)
	uvs.append(Vector2(rel.dot(uv["u"] as Vector3), rel.dot(uv["v"] as Vector3)) + (uv["b"] as Vector2))
	uv2s.append(uv2)
	colors.append(col)
	return idx


## Bit-identical centroid independent of polygon winding order.
static func _canonical_centroid(pverts: PackedVector3Array, fv: PackedInt32Array) -> Vector3:
	var pts: Array[Vector3] = []
	pts.resize(fv.size())
	for i in fv.size():
		pts[i] = pverts[fv[i]]
	pts.sort_custom(_vec_less)
	var sum := Vector3.ZERO
	for p in pts:
		sum += p
	return sum / float(maxi(pts.size(), 1))


static func _vec_less(a: Vector3, b: Vector3) -> bool:
	if a.x != b.x:
		return a.x < b.x
	if a.y != b.y:
		return a.y < b.y
	return a.z < b.z


static func _pos_key(p: Vector3) -> Vector3i:
	return Vector3i(roundi(p.x * 1e5), roundi(p.y * 1e5), roundi(p.z * 1e5))


static func _planar_uv(normal: Vector3) -> Dictionary:
	var u := (Vector3.UP if absf(normal.y) < 0.9 else Vector3.RIGHT).cross(normal).normalized()
	return {"o": Vector3.ZERO, "u": u, "v": normal.cross(u).normalized(), "b": Vector2.ZERO}


static func _solve_uv(a: Vector3, b: Vector3, c: Vector3, uva: Vector2, uvb: Vector2, uvc: Vector2, n: Vector3) -> Dictionary:
	var x1 := (b - a).length()
	if x1 <= 1e-8:
		return _planar_uv(n)
	var t := (b - a) / x1
	var bit := n.cross(t).normalized()
	var x2 := (c - a).dot(t)
	var y2 := (c - a).dot(bit)
	if absf(y2) <= 1e-8:
		return _planar_uv(n)
	var du1 := uvb - uva
	var du2 := uvc - uva
	return {
		"o": a, "b": uva,
		"u": t * (du1.x / x1) + bit * ((du2.x - du1.x * x2 / x1) / y2),
		"v": t * (du1.y / x1) + bit * ((du2.y - du1.y * x2 / x1) / y2),
	}


static func _clone_poly(poly: Dictionary) -> Dictionary:
	var faces: Array[Dictionary] = []
	for f: Dictionary in poly["faces"]:
		faces.append({"verts": (f["verts"] as PackedInt32Array).duplicate(),
				"plane": f["plane"], "surface": f["surface"], "uv": f["uv"], "cut": f["cut"]})
	return {"verts": (poly["verts"] as PackedVector3Array).duplicate(), "faces": faces}


static func _poly_bounds(poly: Dictionary) -> AABB:
	var verts: PackedVector3Array = poly["verts"]
	var box := AABB(verts[0], Vector3.ZERO)
	for i in range(1, verts.size()):
		box = box.expand(verts[i])
	return box


static func _max_radius_sq(verts: PackedVector3Array, site: Vector3) -> float:
	var best := 0.0
	for v in verts:
		best = maxf(best, v.distance_squared_to(site))
	return best


static func _inside_planes(p: Vector3, planes: Array[Plane], eps: float) -> bool:
	for pl in planes:
		if pl.distance_to(p) > eps:
			return false
	return true


static func _far_enough(p: Vector3, sites: PackedVector3Array, min_sep_sq: float) -> bool:
	for s in sites:
		if p.distance_squared_to(s) < min_sep_sq:
			return false
	return true
