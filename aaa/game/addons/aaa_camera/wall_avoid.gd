class_name AaaCameraWallAvoid
extends RefCounted
## Single-shape-cast camera collision resolver with immediate pull-in and exponential recovery.
##
## Sweeps one reusable `SphereShape3D` (`probe_radius` metres) from the rig's pivot to the desired camera position
## using `PhysicsDirectSpaceState3D.cast_motion`. Pull-in is immediate so the camera sphere never penetrates a wall;
## recovery when space opens up uses exact exponential smoothing (`exp(-recover_speed * dt)`) bounded above by the
## current unobstructed distance. Reuses its shape and query parameters with zero per-frame GDScript allocations.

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
## Exponential recovery rate (1/s) when space behind the camera opens back up.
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
var _exclude: Array[RID] = []
var _has_distance: bool = false
var _current_distance: float = 0.0


func _init(p_radius: float = 0.22, p_mask: int = 1) -> void:
	_shape = SphereShape3D.new()
	probe_radius = p_radius
	collision_mask = p_mask
	_query = PhysicsShapeQueryParameters3D.new()
	_query.shape = _shape
	_query.collide_with_bodies = true
	_query.collide_with_areas = collide_with_areas
	_query.margin = 0.0
	_query.collision_mask = collision_mask


## Replaces the excluded physics RIDs (typically the tracked character body).
func set_exclude_rids(rids: Array[RID]) -> void:
	_exclude.clear()
	for rid: RID in rids:
		if rid.is_valid():
			_exclude.append(rid)
	_query.exclude = _exclude


## Adds a physics RID to ignore during wall casts.
func add_exclude_rid(rid: RID) -> void:
	if rid.is_valid() and not _exclude.has(rid):
		_exclude.append(rid)
		_query.exclude = _exclude


## Clears all excluded physics RIDs.
func clear_exclude_rids() -> void:
	_exclude.clear()
	_query.exclude = _exclude


## Resets cached recovery distance and per-frame telemetry.
func reset() -> void:
	_has_distance = false
	_current_distance = 0.0
	last_frame_casts = 0
	total_casts = 0
	last_blocked = false
	last_desired_distance = 0.0
	last_resolved_distance = 0.0


## Resolves `desired_pos` against walls in `space` using at most one `cast_motion` shape cast from `pivot`.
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
		last_resolved_distance = 0.0
		return pivot
	var allowed_dist := desired_dist
	if space != null:
		_query.transform = Transform3D(Basis.IDENTITY, pivot)
		_query.motion = motion
		_query.collision_mask = collision_mask
		_query.collide_with_areas = collide_with_areas
		var hit: PackedFloat32Array = space.cast_motion(_query)
		last_frame_casts = 1
		total_casts += 1
		if hit.size() >= 1 and is_finite(hit[0]):
			var safe_frac := clampf(hit[0], 0.0, 1.0)
			if safe_frac < 1.0:
				var skin := maxf(skin_width, 0.0) if is_finite(skin_width) else 0.0
				allowed_dist = maxf(0.0, desired_dist * safe_frac - skin)
				last_blocked = true
	if not _has_distance or allowed_dist <= _current_distance:
		_current_distance = allowed_dist
		_has_distance = true
	else:
		var safe_dt := dt if (is_finite(dt) and dt > 0.0) else 0.0
		var rate := maxf(recover_speed, 0.0) if is_finite(recover_speed) else 0.0
		if rate <= 0.0:
			_current_distance = allowed_dist
		else:
			_current_distance = allowed_dist + (_current_distance - allowed_dist) * exp(-rate * safe_dt)
			if _current_distance > allowed_dist:
				_current_distance = allowed_dist
	last_resolved_distance = _current_distance
	return pivot + (motion / desired_dist) * _current_distance
