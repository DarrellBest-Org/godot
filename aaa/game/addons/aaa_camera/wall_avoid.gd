class_name AaaCameraWallAvoid
extends RefCounted
## Single-shape-cast camera collision resolver with immediate pull-in and exponential recovery.
##
## Sweeps one reusable `SphereShape3D` (`probe_radius` metres) from the rig's pivot to the desired camera position
## using `PhysicsDirectSpaceState3D.cast_motion_into` (zero-allocation path when available, falling back to
## `cast_motion` on Godot 4.7), paired with a reusable zero-radius ray guard (`intersect_ray_into` / `intersect_ray`)
## so bodies overlapping the probe sphere at `pivot` (which `cast_motion` ignores) still block the camera.
## Pull-in is immediate; exponential recovery (`exp(-recover_speed * dt)`) applies only while recovering from an
## actual obstruction so unobstructed cuts, blends, and zoom-outs track `desired_pos` directly.

## Collision probe sphere radius in metres (should exceed camera near plane plus margin).
var probe_radius: float = 0.22:
	set(value):
		if not is_finite(value):
			return
		probe_radius = clampf(value, 0.05, 2.0)
		if _shape != null:
			_shape.radius = probe_radius
## Extra clearance subtracted along the cast direction on contact, in metres.
var skin_width: float = 0.015
## Exponential recovery rate (1/s) when space behind the camera opens back up after a wall hit.
var recover_speed: float = 8.0
## 3D physics collision mask queried for walls and ceilings.
var collision_mask: int = 1
## Whether to collide with Area3D nodes in addition to PhysicsBody3D nodes.
var collide_with_areas: bool = false

## Number of physics shape casts executed during the last `resolve()` call (0 or 1).
var last_frame_casts: int = 0
## Cumulative shape casts executed since creation or last `reset()`.
var total_casts: int = 0
## True if the last `resolve()` call hit an obstruction.
var last_blocked: bool = false
## Unobstructed boom length requested on the last `resolve()` call, in metres.
var last_desired_distance: float = 0.0
## Final resolved boom length on the last `resolve()` call, in metres.
var last_resolved_distance: float = 0.0

var _shape: SphereShape3D
var _query: PhysicsShapeQueryParameters3D
var _ray_query: PhysicsRayQueryParameters3D
var _cast_result: RefCounted = null
var _ray_result: RefCounted = null
var _use_cast_into: bool = false
var _use_ray_into: bool = false
var _exclude: Array[RID] = []
var _has_distance: bool = false
var _recovering: bool = false
var _current_distance: float = 0.0


func _init(p_radius: float = 0.22, p_mask: int = 1) -> void:
	_shape = SphereShape3D.new()
	_shape.radius = probe_radius
	probe_radius = p_radius
	collision_mask = p_mask
	_query = PhysicsShapeQueryParameters3D.new()
	_query.shape = _shape
	_query.collide_with_bodies = true
	_query.collide_with_areas = collide_with_areas
	_query.margin = 0.0
	_query.collision_mask = collision_mask
	_ray_query = PhysicsRayQueryParameters3D.new()
	_ray_query.collide_with_bodies = true
	_ray_query.collide_with_areas = collide_with_areas
	_ray_query.hit_from_inside = true
	_ray_query.hit_back_faces = true
	_ray_query.collision_mask = collision_mask
	if (
		ClassDB.class_exists(&"PhysicsCastMotionResult3D")
		and ClassDB.class_has_method(&"PhysicsDirectSpaceState3D", &"cast_motion_into")
	):
		_cast_result = ClassDB.instantiate(&"PhysicsCastMotionResult3D") as RefCounted
		_use_cast_into = _cast_result != null
	if (
		ClassDB.class_exists(&"PhysicsIntersectRayResult3D")
		and ClassDB.class_has_method(&"PhysicsDirectSpaceState3D", &"intersect_ray_into")
	):
		_ray_result = ClassDB.instantiate(&"PhysicsIntersectRayResult3D") as RefCounted
		_use_ray_into = _ray_result != null


## Replaces the excluded physics RIDs (typically the tracked character body).
func set_exclude_rids(rids: Array[RID]) -> void:
	_exclude.clear()
	for rid: RID in rids:
		if rid.is_valid():
			_exclude.append(rid)
	_query.exclude = _exclude
	_ray_query.exclude = _exclude


## Adds a physics RID to ignore during wall casts.
func add_exclude_rid(rid: RID) -> void:
	if rid.is_valid() and not _exclude.has(rid):
		_exclude.append(rid)
		_query.exclude = _exclude
		_ray_query.exclude = _exclude


## Clears all excluded physics RIDs.
func clear_exclude_rids() -> void:
	_exclude.clear()
	_query.exclude = _exclude
	_ray_query.exclude = _exclude


## Returns the active physics probe sphere radius in metres.
func get_probe_shape_radius() -> float:
	return _shape.radius


## Resets cached recovery distance and per-frame telemetry.
func reset() -> void:
	_has_distance = false
	_recovering = false
	_current_distance = 0.0
	last_frame_casts = 0
	total_casts = 0
	last_blocked = false
	last_desired_distance = 0.0
	last_resolved_distance = 0.0


## Resolves `desired_pos` against walls in `space` using at most one shape cast from `pivot`.
func resolve(space: PhysicsDirectSpaceState3D, pivot: Vector3, desired_pos: Vector3, dt: float) -> Vector3:
	last_frame_casts = 0
	last_blocked = false
	if not pivot.is_finite():
		return desired_pos if desired_pos.is_finite() else Vector3.ZERO
	if not desired_pos.is_finite():
		return pivot
	var motion := desired_pos - pivot
	var desired_dist := motion.length()
	last_desired_distance = desired_dist
	if desired_dist <= 1e-5:
		_current_distance = 0.0
		_has_distance = true
		_recovering = false
		last_resolved_distance = 0.0
		return pivot
	var dir := motion / desired_dist
	var allowed_dist := desired_dist
	if space != null:
		var skin := maxf(skin_width, 0.0) if is_finite(skin_width) else 0.0
		_query.transform = Transform3D(Basis.IDENTITY, pivot)
		_query.motion = motion
		_query.collision_mask = collision_mask
		_query.collide_with_areas = collide_with_areas
		var safe_frac := 1.0
		if _use_cast_into:
			if bool(space.call(&"cast_motion_into", _query, _cast_result)):
				var raw_sf: Variant = _cast_result.get(&"safe_fraction")
				if raw_sf is float or raw_sf is int:
					safe_frac = float(raw_sf)
		else:
			var hit: PackedFloat32Array = space.cast_motion(_query)
			if hit.size() >= 1:
				safe_frac = hit[0]
		last_frame_casts = 1
		total_casts += 1
		if is_finite(safe_frac):
			var clamped_sf := clampf(safe_frac, 0.0, 1.0)
			if clamped_sf < 1.0:
				allowed_dist = maxf(0.0, desired_dist * clamped_sf - skin)
				last_blocked = true
		# Zero-radius ray guard over [pivot, allowed_dist] catches bodies overlapping the sphere at `pivot`.
		if allowed_dist > 1e-5:
			_ray_query.from = pivot
			_ray_query.to = pivot + dir * allowed_dist
			_ray_query.collision_mask = collision_mask
			_ray_query.collide_with_areas = collide_with_areas
			var ray_hit := false
			var ray_pos := Vector3.ZERO
			var ray_nrm := Vector3.ZERO
			if _use_ray_into:
				if bool(space.call(&"intersect_ray_into", _ray_query, _ray_result)):
					ray_hit = true
					var rp: Variant = _ray_result.get(&"position")
					var rn: Variant = _ray_result.get(&"normal")
					if rp is Vector3:
						ray_pos = rp as Vector3
					if rn is Vector3:
						ray_nrm = rn as Vector3
			else:
				var rdict: Dictionary = space.intersect_ray(_ray_query)
				if not rdict.is_empty():
					ray_hit = true
					var rp: Variant = rdict.get("position", Vector3.ZERO)
					var rn: Variant = rdict.get("normal", Vector3.ZERO)
					if rp is Vector3:
						ray_pos = rp as Vector3
					if rn is Vector3:
						ray_nrm = rn as Vector3
			if ray_hit and ray_pos.is_finite():
				var ray_dist := pivot.distance_to(ray_pos)
				var cos_inc := 1.0
				if ray_nrm.is_finite() and ray_nrm.length_squared() > 1e-8:
					cos_inc = absf(dir.dot(ray_nrm.normalized()))
				var backoff := (probe_radius + skin) / maxf(cos_inc, 0.25)
				var ray_allowed := maxf(0.0, ray_dist - backoff)
				if ray_allowed < allowed_dist:
					allowed_dist = ray_allowed
					last_blocked = true
	if last_blocked:
		_recovering = true
	if not _has_distance or allowed_dist <= _current_distance or not _recovering:
		_current_distance = allowed_dist
		_has_distance = true
		if not last_blocked:
			_recovering = false
	else:
		var safe_dt := dt if (is_finite(dt) and dt > 0.0) else 0.0
		var rate := maxf(recover_speed, 0.0) if is_finite(recover_speed) else 0.0
		if rate <= 0.0:
			_current_distance = allowed_dist
			_recovering = false
		else:
			_current_distance = allowed_dist + (_current_distance - allowed_dist) * exp(-rate * safe_dt)
			if _current_distance >= allowed_dist - 1e-4:
				_current_distance = allowed_dist
				_recovering = false
	last_resolved_distance = _current_distance
	return pivot + dir * _current_distance
