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


## Fractures `solid` (`Vector3` box size in meters centred at the origin, `Array[Plane]` of outward half-spaces, or a
## closed convex `Mesh`) using `seeds` (`int` count or `PackedVector3Array` of local-space sites in meters). Optional
## `cluster` (`{"point": Vector3, "radius": float, "share": float}`) concentrates smaller chunks round an impact point.
## Each returned chunk dictionary has `vertices`, `triangles`, `normals`, `uvs`, `triangle_surfaces`, `hull_points`,
## `volume` (m^3), `center_of_mass` (m), `seed` (m), and `bounds` (`AABB`).
static func fracture(solid: Variant, seeds: Variant, rng_seed: int = 1, cluster: Dictionary = {}) -> Array[Dictionary]:
	var base := _solid_polytope(solid)
	if base.is_empty():
		return []
	var bounds := _poly_bounds(base)
	var scale := maxf(bounds.get_longest_axis_size(), 1e-6)
	var on_eps := scale * 1e-6
	var skip_eps := scale * 1e-5
	var sites := _resolve_sites(base, bounds, seeds, rng_seed, cluster, scale * 1e-4)
	if sites.is_empty():
		return []
	if sites.size() == 1:
		var whole := _finalize_chunk(base, sites[0], scale * 2e-6, scale)
		return [whole] if not whole.is_empty() else []
	var chunks: Array[Dictionary] = []
	var count := sites.size()
	for i in count:
		var site := sites[i]
		var order: Array = []
		order.resize(count - 1)
		var w := 0
		for j in count:
			if j != i:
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
			var clipped := _clip_poly(cell, plane, on_eps, skip_eps, SURFACE_INNER, _planar_uv(normal))
			if clipped.is_empty():
				cell = {}
				break
			if not is_same(clipped, cell):
				cell = clipped
				max_r2 = _max_radius_sq(cell["verts"], site)
		if not cell.is_empty():
			var chunk := _finalize_chunk(cell, site, scale * 2e-6, scale)
			if not chunk.is_empty():
				chunks.append(chunk)
	return chunks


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
	return chunk_mesh(_finalize_chunk(_box_polytope(size), Vector3.ZERO, 0.0, scale), material, null, false)


## Builds a two-surface ArrayMesh: outer faces on surface 0 (`outer_material`), cut faces on surface 1 (`inner_material`).
## Interior-only chunks carry just the cut surface. When `centered`, vertices shift by `-center_of_mass`.
static func chunk_mesh(chunk: Dictionary, outer_material: Material = null, inner_material: Material = null,
		centered: bool = true) -> ArrayMesh:
	var mesh := ArrayMesh.new()
	var verts: PackedVector3Array = chunk["vertices"]
	var tris: PackedInt32Array = chunk["triangles"]
	var normals: PackedVector3Array = chunk["normals"]
	var uvs: PackedVector2Array = chunk["uvs"]
	var surfs: PackedInt32Array = chunk["triangle_surfaces"]
	var shift: Vector3 = chunk["center_of_mass"] if centered else Vector3.ZERO
	var mats: Array[Material] = [outer_material, inner_material]
	for surf in [SURFACE_OUTER, SURFACE_INNER]:
		var sv := PackedVector3Array()
		var sn := PackedVector3Array()
		var su := PackedVector2Array()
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
				si.append(remap[idx])
		if sv.is_empty():
			continue
		var arr := []
		arr.resize(Mesh.ARRAY_MAX)
		arr[Mesh.ARRAY_VERTEX] = sv
		arr[Mesh.ARRAY_NORMAL] = sn
		arr[Mesh.ARRAY_TEX_UV] = su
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
		{"verts": PackedInt32Array([4, 7, 6, 5]), "plane": Plane(Vector3.BACK, h.z), "surface": SURFACE_OUTER,
				"uv": {"o": Vector3(-h.x, h.y, h.z), "u": Vector3.RIGHT, "v": Vector3.DOWN, "b": Vector2.ZERO}},
		{"verts": PackedInt32Array([1, 2, 3, 0]), "plane": Plane(Vector3.FORWARD, h.z), "surface": SURFACE_OUTER,
				"uv": {"o": Vector3(h.x, h.y, -h.z), "u": Vector3.LEFT, "v": Vector3.DOWN, "b": Vector2.ZERO}},
		{"verts": PackedInt32Array([5, 6, 2, 1]), "plane": Plane(Vector3.RIGHT, h.x), "surface": SURFACE_OUTER,
				"uv": {"o": Vector3(h.x, h.y, h.z), "u": Vector3.FORWARD, "v": Vector3.DOWN, "b": Vector2.ZERO}},
		{"verts": PackedInt32Array([0, 3, 7, 4]), "plane": Plane(Vector3.LEFT, h.x), "surface": SURFACE_OUTER,
				"uv": {"o": Vector3(-h.x, h.y, -h.z), "u": Vector3.BACK, "v": Vector3.DOWN, "b": Vector2.ZERO}},
		{"verts": PackedInt32Array([3, 2, 6, 7]), "plane": Plane(Vector3.UP, h.y), "surface": SURFACE_OUTER,
				"uv": {"o": Vector3(-h.x, h.y, -h.z), "u": Vector3.RIGHT, "v": Vector3.BACK, "b": Vector2.ZERO}},
		{"verts": PackedInt32Array([0, 4, 5, 1]), "plane": Plane(Vector3.DOWN, h.y), "surface": SURFACE_OUTER,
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
		cap_uv: Dictionary) -> Dictionary:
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
		kept.append({"verts": out, "plane": face["plane"], "surface": face["surface"], "uv": face["uv"]})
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
			kept.append({"verts": cap, "plane": plane, "surface": cap_surf, "uv": cap_uv})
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
		out.append({"verts": mapped, "plane": face["plane"], "surface": face["surface"], "uv": face["uv"]})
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
		out.append({"verts": mapped, "plane": f["plane"], "surface": f["surface"], "uv": f["uv"]})
	if out.size() < 4:
		return []
	for e: Vector2i in half:
		if half[e] != 1 or half.get(Vector2i(e.y, e.x), 0) != 1:
			return []
	return out


## Triangulates a convex polytope and computes exact volume and centre of mass via signed tetrahedra.
static func _finalize_chunk(poly: Dictionary, site: Vector3, min_edge: float, scale: float) -> Dictionary:
	var clean := _collapse_short_edges(poly, min_edge)
	var pverts: PackedVector3Array = clean["verts"]
	var faces: Array[Dictionary] = clean["faces"]
	if pverts.size() < 4 or faces.size() < 4:
		return {}
	var ref := Vector3.ZERO
	for v in pverts:
		ref += v
	ref /= float(pverts.size())
	var vertices := PackedVector3Array()
	var normals := PackedVector3Array()
	var uvs := PackedVector2Array()
	var triangles := PackedInt32Array()
	var tri_surfaces := PackedInt32Array()
	var volume := 0.0
	var weighted_com := Vector3.ZERO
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
			var i1 := base + k
			var i2 := base + k + 1
			var ra := vertices[base] - ref
			var rb := vertices[i1] - ref
			var rc := vertices[i2] - ref
			var v_tet := ra.dot((rc - ra).cross(rb - ra)) / 6.0
			volume += v_tet
			weighted_com += (ra + rb + rc) * (0.25 * v_tet)
			triangles.append_array(PackedInt32Array([base, i1, i2]))
			tri_surfaces.append(surf)
	var min_vol := maxf((scale * 1e-4) ** 3, 1e-18)
	if volume <= min_vol or triangles.is_empty():
		return {}
	return {
		"vertices": vertices, "triangles": triangles, "normals": normals, "uvs": uvs,
		"triangle_surfaces": tri_surfaces, "hull_points": pverts,
		"volume": volume, "center_of_mass": ref + weighted_com / volume,
		"seed": site, "bounds": _poly_bounds(clean),
	}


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
				"plane": f["plane"], "surface": f["surface"], "uv": f["uv"]})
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
