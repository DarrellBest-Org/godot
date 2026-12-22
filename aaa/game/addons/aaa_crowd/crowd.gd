@tool
class_name AaaCrowd
extends Node3D
## Instanced crowd renderer and actor-handover coordinator driven by AaaCrowdSim (G20).
##
## Draws active agents via one MultiMeshInstance3D per body type (packed 20-float stride: 3x4 transform with
## heading rotation and per-instance height scale, RGB tint, and VAT custom data). Multi-surface meshes receive
## one ShaderMaterial per surface (on a light mesh duplicate, never a single `material_override`) carrying over
## each BaseMaterial3D's albedo texture, colour, roughness, metallic and normal map alongside its surface
## `vat_vertex_offset`.
##
## When `threaded` is true (default), simulation steps run on WorkerThreadPool while the main thread blends
## positions, headings and VAT animation phases between the last two finished states and swaps on completion.
## Handover, take-back and simulation mutations wait for any in-flight worker step before touching state.

const VAT_SHADER := preload("res://addons/aaa_crowd/crowd_vat.gdshader")
const VatBake := preload("res://addons/aaa_crowd/vat_bake.gd")
const CrowdSim := preload("res://addons/aaa_crowd/crowd_sim.gd")
const STRIDE := 20

## Viewer distance thresholds in metres, staggered refresh stride and far-band playback scale.
@export_range(1.0, 500.0, 1.0) var slow_distance := 35.0
@export_range(1.0, 1000.0, 1.0) var cull_distance := 80.0
@export_range(1, 16) var slow_stride := 4
@export_range(0.0, 1.0, 0.05) var slow_speed_scale := 0.5
@export var use_distance_lod := true
@export var viewer: Node3D
@export var auto_step := true
## Run simulation steps asynchronously on WorkerThreadPool while interpolating between the last two states.
@export var threaded := true

var sim: CrowdSim = CrowdSim.new()

var _batches: Array[_BodyBatch] = []
var _handed_over: Dictionary = {}  # agent_id (int) -> Node3D
var _cached_visual := PackedFloat32Array()
var _cached_valid := PackedByteArray()
var _sync_tick := 0
var _accumulator := 0.0
var _interp_time := 0.0
var _interp_alpha := 1.0
var _last_stats := {"visible": 0, "slowed": 0, "hidden": 0, "handed_over": 0, "refreshed": 0}


class _BodyBatch extends RefCounted:
	var node: MultiMeshInstance3D
	var materials: Array[ShaderMaterial] = []
	var buffer := PackedFloat32Array()
	var drawn := 0


func _exit_tree() -> void:
	sim.wait_for_step()


## Registers a body type (single- or multi-surface mesh + baked VAT). Each surface receives its own
## ShaderMaterial with its VAT vertex offset and BaseMaterial3D properties carried over. Returns its index.
func add_body_type(mesh: Mesh, vat: VatBake, material: ShaderMaterial = null) -> int:
	var vat_mesh := mesh.duplicate(false) as Mesh
	var surface_count := maxi(vat_mesh.get_surface_count(), 1)
	var mats: Array[ShaderMaterial] = []
	for s in surface_count:
		var mat: ShaderMaterial
		if material != null:
			mat = material.duplicate() as ShaderMaterial if surface_count > 1 else material
			if mat.shader == null:
				mat.shader = VAT_SHADER
		else:
			mat = _surface_material(mesh.surface_get_material(s))
		if vat != null:
			vat.apply(mat, s)
		vat_mesh.surface_set_material(s, mat)
		mats.append(mat)

	var multi := MultiMesh.new()
	multi.transform_format = MultiMesh.TRANSFORM_3D
	multi.use_colors = true
	multi.use_custom_data = true
	multi.mesh = vat_mesh
	var node := MultiMeshInstance3D.new()
	node.name = "CrowdBody_%d" % _batches.size()
	node.multimesh = multi
	node.set_meta(&"aaa_crowd", true)
	add_child(node, false, Node.INTERNAL_MODE_FRONT)

	var batch := _BodyBatch.new()
	batch.node = node
	batch.materials = mats
	_batches.append(batch)
	return _batches.size() - 1


## Hands agent `agent_id` over to a full `actor` node without a jump in world position or heading.
## Waits for any running worker step and uses the agent's exact current displayed pose.
func hand_over(agent_id: int, actor: Node3D) -> Dictionary:
	sim.wait_for_step()
	if actor == null or agent_id < 0 or agent_id >= sim.count or sim.is_handed_over(agent_id):
		push_error("AaaCrowd: cannot hand over agent %d." % agent_id)
		return {}
	var alpha := _interp_alpha
	var p_xz := sim.prev_positions[agent_id].lerp(sim.positions[agent_id], alpha)
	var p_y := lerpf(sim.prev_heights[agent_id], sim.heights[agent_id], alpha)
	var h := lerp_angle(sim.prev_headings[agent_id], sim.headings[agent_id], alpha)
	sim.prev_positions[agent_id] = p_xz
	sim.positions[agent_id] = p_xz
	sim.prev_heights[agent_id] = p_y
	sim.heights[agent_id] = p_y
	sim.prev_headings[agent_id] = h
	sim.headings[agent_id] = h
	var actor_world := _world_xform() * Transform3D(Basis(Vector3.UP, h), Vector3(p_xz.x, p_y, p_xz.y))
	var placed := Transform3D(actor_world.basis.orthonormalized(), actor_world.origin)
	if actor.is_inside_tree():
		actor.global_transform = placed
	else:
		actor.transform = placed
	sim.set_handed_over(agent_id, true)
	_handed_over[agent_id] = actor
	sync_multimeshes(null, _interp_alpha)
	return {
		"agent_id": agent_id, "position": placed.origin, "heading": atan2(placed.basis.z.x, placed.basis.z.z),
		"velocity": sim.velocities[agent_id], "clip": sim.clips[agent_id], "phase": sim.phases[agent_id],
		"anim_speed": sim.anim_speeds[agent_id], "scale": sim.scales[agent_id], "tint": sim.tints[agent_id],
	}


## Returns a handed-over actor back to the instanced crowd at its exact current world position and heading.
## Waits for any running worker step before restoring state.
func take_back(agent_id: int, clip: int = -1, phase: float = -1.0) -> bool:
	sim.wait_for_step()
	if not _handed_over.has(agent_id):
		push_error("AaaCrowd: agent %d is not handed over." % agent_id)
		return false
	_pull_actor_pose(agent_id, _handed_over[agent_id] as Node3D, 0.0, true)
	if clip >= 0:
		sim.clips[agent_id] = clip
		sim.next_clips[agent_id] = clip
		sim.blends[agent_id] = 0.0
	if phase >= 0.0:
		sim.phases[agent_id] = fposmod(phase, 1.0)
	sim.set_handed_over(agent_id, false)
	_handed_over.erase(agent_id)
	if agent_id < _cached_valid.size():
		_cached_valid[agent_id] = 0
	sync_multimeshes(null, _interp_alpha)
	return true


## Advances the crowd by `delta` seconds. In threaded mode, runs steps on WorkerThreadPool and blends between
## the last two finished states; in synchronous mode, steps directly on the calling thread.
func advance(delta: float, viewer_world: Variant = null) -> int:
	var dt := maxf(delta, 0.0)
	var completed := 0
	if threaded:
		if sim.finish_step_async():
			completed += 1
			_interp_time = 0.0 if sim.step_index == 1 else clampf(_interp_time - sim.fixed_dt, 0.0, sim.fixed_dt)
		_accumulator = minf(_accumulator + dt, sim.fixed_dt * 2.0)
		if sim.step_index > 0:
			_interp_time = minf(_interp_time + dt, sim.fixed_dt)
		if not sim.is_step_running() and _accumulator >= sim.fixed_dt:
			_sync_handed_actors(sim.fixed_dt)
			_accumulator -= sim.fixed_dt
			sim.start_step_async()
		_interp_alpha = clampf(_interp_time / sim.fixed_dt, 0.0, 1.0) if sim.step_index > 0 else 1.0
		_set_vat_elapsed((_interp_alpha - 1.0) * sim.fixed_dt)
	else:
		sim.wait_for_step()
		_accumulator += dt
		while _accumulator >= sim.fixed_dt:
			_sync_handed_actors(sim.fixed_dt)
			sim.step()
			_accumulator -= sim.fixed_dt
			completed += 1
		_interp_alpha = 1.0
		_set_vat_elapsed(_accumulator)
	sync_multimeshes(viewer_world, _interp_alpha)
	return completed


## Rebuilds per-body MultiMesh buffers, blending positions and headings between `prev_*` and current state
## by `alpha` in [0, 1] with zero per-agent heap allocations.
func sync_multimeshes(viewer_world: Variant = null, alpha: float = 1.0) -> Dictionary:
	var bodies := _batches.size()
	if bodies == 0:
		return _last_stats
	var n := sim.count
	if _cached_valid.size() != n:
		_cached_valid.resize(n)
		_cached_valid.fill(0)
		_cached_visual.resize(n * STRIDE)
	for batch in _batches:
		batch.drawn = 0
		if batch.buffer.size() < n * STRIDE:
			batch.buffer.resize(n * STRIDE)

	var v_world: Variant = _resolve_viewer_world(viewer_world) if (use_distance_lod and cull_distance > 0.0) else null
	var use_lod := v_world != null
	var viewer_local := _world_xform().affine_inverse() * (v_world as Vector3) if use_lod else Vector3.ZERO
	var vx := viewer_local.x
	var vy := viewer_local.y
	var vz := viewer_local.z
	var slow_sq := slow_distance * slow_distance
	var cull_sq := cull_distance * cull_distance
	var visible := 0
	var slowed := 0
	var hidden := 0
	var handed := 0
	var refreshed := 0
	var stride := maxi(slow_stride, 1)
	var blend_prev := alpha < 0.9999
	var inv_a := 1.0 - alpha
	var pos := sim.positions
	var p_pos := sim.prev_positions
	var hts := sim.heights
	var p_hts := sim.prev_heights
	var hdgs := sim.headings
	var p_hdgs := sim.prev_headings
	var flgs := sim.flags
	var btypes := sim.body_types
	var scls := sim.scales
	var tnts := sim.tints
	var clps := sim.clips
	var nclps := sim.next_clips
	var blnds := sim.blends
	var phs := sim.phases
	var asps := sim.anim_speeds

	for i in n:
		var f := flgs[i]
		if (f & CrowdSim.FLAG_ACTIVE) == 0:
			continue
		if (f & CrowdSim.FLAG_HANDED_OVER) != 0:
			handed += 1
			continue
		var pi := pos[i]
		var px := pi.x
		var pz := pi.y
		var py := hts[i]
		if blend_prev:
			var p0 := p_pos[i]
			px = p0.x * inv_a + px * alpha
			pz = p0.y * inv_a + pz * alpha
			py = p_hts[i] * inv_a + py * alpha
		var is_slow := false
		if use_lod:
			var dx := px - vx
			var dy := py - vy
			var dz := pz - vz
			var d_sq := dx * dx + dy * dy + dz * dz
			if d_sq > cull_sq:
				hidden += 1
				continue
			is_slow = d_sq > slow_sq
			slowed += int(is_slow)

		var batch := _batches[clampi(btypes[i], 0, bodies - 1)]
		var dst := batch.drawn * STRIDE
		batch.drawn += 1
		var should_refresh := (not is_slow) or _cached_valid[i] == 0 or (_sync_tick + i) % stride == 0
		if should_refresh:
			var h := lerp_angle(p_hdgs[i], hdgs[i], alpha) if blend_prev else hdgs[i]
			var ch := cos(h)
			var sh := sin(h)
			var sy := scls[i]
			var tint := tnts[i]
			var c_packed := float(clampi(clps[i], 0, 63) + clampi(nclps[i], 0, 63) * 256)
			var c_speed := asps[i] * (slow_speed_scale if is_slow else 1.0)
			var c_phase := phs[i]
			var c_blend := clampf(blnds[i], 0.0, 1.0)
			batch.buffer[dst + 0] = ch
			batch.buffer[dst + 1] = 0.0
			batch.buffer[dst + 2] = sh
			batch.buffer[dst + 3] = px
			batch.buffer[dst + 4] = 0.0
			batch.buffer[dst + 5] = sy
			batch.buffer[dst + 6] = 0.0
			batch.buffer[dst + 7] = py
			batch.buffer[dst + 8] = -sh
			batch.buffer[dst + 9] = 0.0
			batch.buffer[dst + 10] = ch
			batch.buffer[dst + 11] = pz
			batch.buffer[dst + 12] = tint.r
			batch.buffer[dst + 13] = tint.g
			batch.buffer[dst + 14] = tint.b
			batch.buffer[dst + 15] = tint.a
			batch.buffer[dst + 16] = c_packed
			batch.buffer[dst + 17] = c_phase
			batch.buffer[dst + 18] = c_speed
			batch.buffer[dst + 19] = c_blend
			if is_slow:
				var off := i * STRIDE
				for k in STRIDE:
					_cached_visual[off + k] = batch.buffer[dst + k]
				_cached_valid[i] = 1
			refreshed += 1
		else:
			var off := i * STRIDE
			for k in STRIDE:
				batch.buffer[dst + k] = _cached_visual[off + k]
		visible += 1

	for batch in _batches:
		var multi := batch.node.multimesh
		if multi.instance_count < batch.drawn:
			multi.instance_count = maxi(batch.drawn, n)
		if multi.instance_count > 0:
			if batch.buffer.size() != multi.instance_count * STRIDE:
				batch.buffer.resize(multi.instance_count * STRIDE)
			multi.buffer = batch.buffer
		multi.visible_instance_count = batch.drawn

	_sync_tick += 1
	_last_stats = {"visible": visible, "slowed": slowed, "hidden": hidden, "handed_over": handed, "refreshed": refreshed}
	return _last_stats


func stats() -> Dictionary:
	return _last_stats.duplicate()


func body_multimesh(body_type: int) -> MultiMesh:
	return _batches[body_type].node.multimesh


func body_materials(body_type: int) -> Array[ShaderMaterial]:
	return _batches[body_type].materials


func _physics_process(delta: float) -> void:
	if not Engine.is_editor_hint() and auto_step:
		advance(delta)


func _set_vat_elapsed(seconds: float) -> void:
	for batch in _batches:
		for mat in batch.materials:
			mat.set_shader_parameter(&"vat_elapsed", seconds)


func _sync_handed_actors(dt: float) -> void:
	for agent_id: int in _handed_over:
		var actor: Node3D = _handed_over[agent_id]
		if is_instance_valid(actor):
			_pull_actor_pose(agent_id, actor, dt, false)


func _pull_actor_pose(agent_id: int, actor: Node3D, dt: float, snap_prev: bool) -> void:
	var actor_world := actor.global_transform if actor.is_inside_tree() else actor.transform
	var local_xf := _world_xform().affine_inverse() * actor_world
	var new_xz := Vector2(local_xf.origin.x, local_xf.origin.z)
	if dt > 1e-6:
		sim.velocities[agent_id] = (new_xz - sim.positions[agent_id]) / dt
	sim.positions[agent_id] = new_xz
	sim.heights[agent_id] = local_xf.origin.y
	var fwd := local_xf.basis.z
	if fwd.x * fwd.x + fwd.z * fwd.z > 1e-10:
		sim.headings[agent_id] = atan2(fwd.x, fwd.z)
	if snap_prev:
		sim.prev_positions[agent_id] = new_xz
		sim.prev_heights[agent_id] = local_xf.origin.y
		sim.prev_headings[agent_id] = sim.headings[agent_id]


func _world_xform() -> Transform3D:
	return global_transform if is_inside_tree() else transform


func _resolve_viewer_world(explicit: Variant) -> Variant:
	if explicit is Vector3:
		return explicit
	if viewer != null and is_instance_valid(viewer):
		return viewer.global_position if viewer.is_inside_tree() else viewer.position
	var cam := get_viewport().get_camera_3d() if is_inside_tree() else null
	return cam.global_position if cam != null else null


static func _surface_material(source: Material) -> ShaderMaterial:
	var mat := ShaderMaterial.new()
	mat.shader = VAT_SHADER
	if source is BaseMaterial3D:
		var base := source as BaseMaterial3D
		if base.albedo_texture != null:
			mat.set_shader_parameter(&"albedo_texture", base.albedo_texture)
		mat.set_shader_parameter(&"albedo_tint", base.albedo_color)
		mat.set_shader_parameter(&"roughness", base.roughness)
		mat.set_shader_parameter(&"metallic", base.metallic)
		if base.normal_enabled and base.normal_texture != null:
			mat.set_shader_parameter(&"normal_texture", base.normal_texture)
			mat.set_shader_parameter(&"normal_scale", base.normal_scale)
			mat.set_shader_parameter(&"use_normal_map", true)
		else:
			mat.set_shader_parameter(&"use_normal_map", false)
	return mat
