/**************************************************************************/
/*  pose_driver_3d.cpp                                                    */
/**************************************************************************/
/*                         This file is part of:                          */
/*                             GODOT ENGINE                               */
/*                        https://godotengine.org                         */
/**************************************************************************/
/* Copyright (c) 2014-present Godot Engine contributors (see AUTHORS.md). */
/* Copyright (c) 2007-2014 Juan Linietsky, Ariel Manzur.                  */
/*                                                                        */
/* Permission is hereby granted, free of charge, to any person obtaining  */
/* a copy of this software and associated documentation files (the        */
/* "Software"), to deal in the Software without restriction, including    */
/* without limitation the rights to use, copy, modify, merge, publish,    */
/* distribute, sublicense, and/or sell copies of the Software, and to     */
/* permit persons to whom the Software is furnished to do so, subject to  */
/* the following conditions:                                              */
/*                                                                        */
/* The above copyright notice and this permission notice shall be         */
/* included in all copies or substantial portions of the Software.        */
/*                                                                        */
/* THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,        */
/* EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF     */
/* MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. */
/* IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY   */
/* CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT,   */
/* TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE      */
/* SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.                 */
/**************************************************************************/

#include "pose_driver_3d.h"

#include "core/object/callable_mp.h"
#include "core/object/class_db.h"
#include "core/templates/hash_set.h"
#include "scene/3d/mesh_instance_3d.h"

// Two poses closer than this (squared chord, about 0.06 degrees) are the same pose.
static constexpr double MIN_DISTANCE_SQUARED = 1e-6;
static constexpr double MIN_PIVOT = 1e-9;

bool PoseDriver3D::_set(const StringName &p_path, const Variant &p_value) {
	const String path = p_path;
	if (!path.begins_with("poses/")) {
		return false;
	}
	const int which = path.get_slicec('/', 1).to_int();
	const String what = path.get_slicec('/', 2);
	ERR_FAIL_INDEX_V(which, (int)poses.size(), false);
	if (what == "blend_shape") {
		set_pose_blend_shape(which, p_value);
	} else if (what == "rotation") {
		set_pose_rotation(which, p_value);
	} else {
		return false;
	}
	return true;
}

bool PoseDriver3D::_get(const StringName &p_path, Variant &r_ret) const {
	const String path = p_path;
	if (!path.begins_with("poses/")) {
		return false;
	}
	const int which = path.get_slicec('/', 1).to_int();
	const String what = path.get_slicec('/', 2);
	ERR_FAIL_INDEX_V(which, (int)poses.size(), false);
	if (what == "blend_shape") {
		r_ret = get_pose_blend_shape(which);
	} else if (what == "rotation") {
		r_ret = get_pose_rotation(which);
	} else {
		return false;
	}
	return true;
}

void PoseDriver3D::_get_property_list(List<PropertyInfo> *p_list) const {
	String shape_hint;
	HashSet<StringName> seen;
	for (MeshInstance3D *mi : _get_mesh_instances()) {
		const Ref<Mesh> mesh = mi->get_mesh();
		for (int i = 0; mesh.is_valid() && i < mesh->get_blend_shape_count(); i++) {
			const StringName shape = mesh->get_blend_shape_name(i);
			if (!seen.has(shape)) {
				seen.insert(shape);
				shape_hint += (shape_hint.is_empty() ? "" : ",") + String(shape);
			}
		}
	}
	for (uint32_t i = 0; i < poses.size(); i++) {
		const String path = "poses/" + itos(i) + "/";
		p_list->push_back(PropertyInfo(Variant::STRING_NAME, path + "blend_shape", PROPERTY_HINT_ENUM_SUGGESTION, shape_hint));
		p_list->push_back(PropertyInfo(Variant::QUATERNION, path + "rotation"));
	}
}

void PoseDriver3D::_validate_property(PropertyInfo &p_property) const {
	if (p_property.name == "bone_name") {
		const Skeleton3D *skeleton = get_skeleton();
		p_property.hint = PROPERTY_HINT_ENUM_SUGGESTION;
		p_property.hint_string = skeleton ? String(skeleton->get_concatenated_bone_names()) : String();
	} else if (p_property.name == "bone_axis" && match_mode != MATCH_MODE_DIRECTION) {
		p_property.usage = PROPERTY_USAGE_NO_EDITOR;
	}
}

void PoseDriver3D::_notification(int p_what) {
	switch (p_what) {
		case NOTIFICATION_ENTER_TREE: {
			targets_dirty = true;
		} break;
		case NOTIFICATION_EXIT_TREE: {
			_clear_weights();
		} break;
#ifdef TOOLS_ENABLED
		// The weights are a result, so they are kept out of the saved scene.
		case NOTIFICATION_EDITOR_PRE_SAVE: {
			_clear_weights();
		} break;
		case NOTIFICATION_EDITOR_POST_SAVE: {
			_force_update_skeleton_skin();
		} break;
#endif // TOOLS_ENABLED
	}
}

PackedStringArray PoseDriver3D::get_configuration_warnings() const {
	PackedStringArray warnings = SkeletonModifier3D::get_configuration_warnings();
	const Skeleton3D *skeleton = get_skeleton();
	if (!skeleton) {
		return warnings;
	}
	if (bone < 0 || bone >= skeleton->get_bone_count()) {
		warnings.push_back(RTR("The bone is not set, or the skeleton has no bone with that name."));
		return warnings;
	}
	if (poses.is_empty()) {
		warnings.push_back(RTR("There are no poses, so nothing is driven."));
		return warnings;
	}

	const Quaternion rest = skeleton->get_bone_rest(bone).basis.get_rotation_quaternion();
	int first = 0;
	int second = 0;
	LocalVector<double> unused_inverse;
	double unused_sharpness = 0.0;
	if (_find_matching_poses(rest, first, second)) {
		if (first < 0) {
			warnings.push_back(vformat(RTR("Pose %d is the same as the bone's rest, so nothing is driven. In Direction mode, a twist around the bone axis makes no difference."), second));
		} else {
			warnings.push_back(vformat(RTR("Poses %d and %d are the same, so nothing is driven. In Direction mode, a twist around the bone axis makes no difference."), first, second));
		}
	} else if (!_solve(rest, unused_inverse, unused_sharpness)) {
		warnings.push_back(RTR("The falloff is too wide for poses this close together, so nothing is driven. Lower it, or set it to 0 to have it chosen."));
	}

	bool missing = false;
	const LocalVector<MeshInstance3D *> instances = _get_mesh_instances(&missing);
	if (missing) {
		warnings.push_back(RTR("A path in Meshes does not lead to a MeshInstance3D."));
	}
	for (const Pose &pose : poses) {
		if (pose.blend_shape == StringName()) {
			continue;
		}
		bool found = false;
		for (MeshInstance3D *mi : instances) {
			if (mi->find_blend_shape_by_name(pose.blend_shape) >= 0) {
				found = true;
				break;
			}
		}
		if (!found) {
			warnings.push_back(vformat(RTR("No driven mesh has a blend shape named \"%s\"."), pose.blend_shape));
		}
	}
	return warnings;
}

// Interpolation.

// The squared chord between two poses: 2 * sin(angle / 2), squared. Unlike the angle itself, this is a straight-line
// distance (between points on a sphere, or between rotation matrices), which a Gaussian needs to be always solvable.
double PoseDriver3D::_get_distance_squared(const Quaternion &p_a, const Quaternion &p_b) const {
	if (match_mode == MATCH_MODE_DIRECTION) {
		const Vector3 axis = get_vector_from_bone_axis(bone_axis);
		return p_a.xform(axis).distance_squared_to(p_b.xform(axis));
	}
	const double dot = p_a.dot(p_b); // The sign is lost in the square: q and -q are the same rotation.
	return 4.0 * MAX(0.0, 1.0 - dot * dot);
}

// Rest is reported as -1.
bool PoseDriver3D::_find_matching_poses(const Quaternion &p_rest, int &r_first, int &r_second) const {
	for (int i = -1; i < (int)poses.size(); i++) {
		for (int j = i + 1; j < (int)poses.size(); j++) {
			if (_get_distance_squared(i < 0 ? p_rest : poses[i].rotation, poses[j].rotation) < MIN_DISTANCE_SQUARED) {
				r_first = i;
				r_second = j;
				return true;
			}
		}
	}
	return false;
}

// Pose space deformation (Lewis et al. 2000): weights that are exactly 1 at their own example and 0 at all others are
// the inverse of the matrix of kernels between the examples, multiplied by the kernels at the current pose.
bool PoseDriver3D::_solve(const Quaternion &p_rest, LocalVector<double> &r_inverse, double &r_sharpness) const {
	const uint32_t n = poses.size() + 1;
	LocalVector<double> m;
	m.resize(n * n);
	double nearest_sum = 0.0;
	for (uint32_t i = 0; i < n; i++) {
		double nearest = 4.0;
		for (uint32_t j = 0; j < n; j++) {
			const double d = i == j ? 0.0 : _get_distance_squared(i == 0 ? p_rest : poses[i - 1].rotation, j == 0 ? p_rest : poses[j - 1].rotation);
			m[i * n + j] = d;
			if (i != j) {
				if (d < MIN_DISTANCE_SQUARED) {
					return false;
				}
				nearest = MIN(nearest, d);
			}
		}
		nearest_sum += Math::sqrt(nearest);
	}

	// The kernel falls to a half at the falloff. Chosen automatically, that is halfway to the nearest example on average.
	const double half = falloff > 0.0 ? 2.0 * Math::sin(MIN(falloff, Math::PI) * 0.5) : 0.5 * nearest_sum / n;
	r_sharpness = Math::log(2.0) / (half * half);
	for (double &value : m) {
		value = Math::exp(-r_sharpness * value);
	}

	// Cholesky: the matrix is symmetric and positive definite. The factor replaces its lower half.
	for (uint32_t i = 0; i < n; i++) {
		for (uint32_t j = 0; j <= i; j++) {
			double sum = m[i * n + j];
			for (uint32_t k = 0; k < j; k++) {
				sum -= m[i * n + k] * m[j * n + k];
			}
			if (i != j) {
				m[i * n + j] = sum / m[j * n + j];
			} else if (sum < MIN_PIVOT) {
				return false;
			} else {
				m[i * n + i] = Math::sqrt(sum);
			}
		}
	}

	r_inverse.resize(n * n);
	for (uint32_t column = 0; column < n; column++) {
		for (uint32_t i = 0; i < n; i++) {
			double sum = i == column ? 1.0 : 0.0;
			for (uint32_t k = 0; k < i; k++) {
				sum -= m[i * n + k] * r_inverse[k * n + column];
			}
			r_inverse[i * n + column] = sum / m[i * n + i];
		}
		for (uint32_t i = n; i-- > 0;) {
			double sum = r_inverse[i * n + column];
			for (uint32_t k = i + 1; k < n; k++) {
				sum -= m[k * n + i] * r_inverse[k * n + column];
			}
			r_inverse[i * n + column] = sum / m[i * n + i];
		}
	}
	return true;
}

// Meshes.

LocalVector<MeshInstance3D *> PoseDriver3D::_get_mesh_instances(bool *r_missing) const {
	LocalVector<MeshInstance3D *> instances;
	if (!meshes.is_empty()) {
		for (int i = 0; i < meshes.size(); i++) {
			const NodePath path = meshes[i];
			MeshInstance3D *mi = path.is_empty() || !is_inside_tree() ? nullptr : Object::cast_to<MeshInstance3D>(get_node_or_null(path));
			if (mi) {
				instances.push_back(mi);
			} else if (r_missing) {
				*r_missing = true;
			}
		}
		return instances;
	}
	const Skeleton3D *skeleton = get_skeleton();
	for (int i = 0; skeleton && i < skeleton->get_child_count(); i++) {
		MeshInstance3D *mi = Object::cast_to<MeshInstance3D>(skeleton->get_child(i));
		if (mi) {
			instances.push_back(mi);
		}
	}
	return instances;
}

bool PoseDriver3D::_is_target_current(const Target &p_target, const MeshInstance3D *p_instance) const {
	const Ref<Mesh> mesh = p_instance->get_mesh();
	if (mesh.is_null()) {
		return p_target.mesh.is_null();
	}
	if (mesh->get_instance_id() != p_target.mesh || mesh->get_blend_shape_count() != (int)p_target.shapes.size()) {
		return false;
	}
	// A mesh does not say when a blend shape is renamed.
	for (uint32_t i = 0; i < p_target.shapes.size(); i++) {
		if (mesh->get_blend_shape_name(i) != p_target.shapes[i]) {
			return false;
		}
	}
	return true;
}

bool PoseDriver3D::_are_targets_valid() const {
	for (const Target &target : targets) {
		const MeshInstance3D *mi = ObjectDB::get_instance<MeshInstance3D>(target.instance);
		if (!mi || !_is_target_current(target, mi)) {
			return false;
		}
	}
	return true;
}

void PoseDriver3D::_update_targets() {
	_clear_weights();
	targets.clear();
	channels.clear();
	pose_channels.resize(poses.size());

	for (uint32_t i = 0; i < poses.size(); i++) {
		uint32_t channel = 0;
		while (channel < channels.size() && channels[channel].name != poses[i].blend_shape) {
			channel++;
		}
		if (channel == channels.size()) {
			Channel c;
			c.name = poses[i].blend_shape;
			channels.push_back(c);
		}
		pose_channels[i] = channel;
	}

	bool missing = false;
	for (MeshInstance3D *mi : _get_mesh_instances(&missing)) {
		Target target;
		target.instance = mi->get_instance_id();
		const Ref<Mesh> mesh = mi->get_mesh();
		if (mesh.is_valid()) {
			target.mesh = mesh->get_instance_id();
			for (int i = 0; i < mesh->get_blend_shape_count(); i++) {
				target.shapes.push_back(mesh->get_blend_shape_name(i));
			}
		}
		for (uint32_t i = 0; i < channels.size(); i++) {
			ShapeLink link;
			link.channel = i;
			link.shape = channels[i].name == StringName() ? -1 : mi->find_blend_shape_by_name(channels[i].name);
			if (link.shape >= 0) {
				target.links.push_back(link);
			}
		}
		targets.push_back(target); // Also without links, to notice when it gets another mesh.
	}
	targets_dirty = missing; // A path that leads nowhere yet is tried again.
}

void PoseDriver3D::_clear_weights() {
	// A MeshInstance3D keeps its weights by index. After a change of mesh or names they belong to other blend shapes.
	for (const Target &target : targets) {
		MeshInstance3D *mi = ObjectDB::get_instance<MeshInstance3D>(target.instance);
		if (!mi || _is_target_current(target, mi)) {
			continue;
		}
		for (const ShapeLink &link : target.links) {
			if (link.shape < mi->get_blend_shape_count() && mi->get_blend_shape_value(link.shape) == (float)channels[link.channel].weight) {
				mi->set_blend_shape_value(link.shape, 0.0);
			}
		}
	}

	for (Pose &pose : poses) {
		pose.weight = 0.0;
	}
	for (Channel &channel : channels) {
		channel.weight = 0.0;
	}
	_apply_weights(false);
}

void PoseDriver3D::_apply_weights(bool p_targets_checked) {
	for (const Target &target : targets) {
		MeshInstance3D *mi = ObjectDB::get_instance<MeshInstance3D>(target.instance);
		if (!mi || (!p_targets_checked && !_is_target_current(target, mi))) {
			continue;
		}
		for (const ShapeLink &link : target.links) {
			const float weight = channels[link.channel].weight;
			if (mi->get_blend_shape_value(link.shape) != weight) {
				mi->set_blend_shape_value(link.shape, weight);
			}
		}
	}
}

// Processing.

void PoseDriver3D::_process_modification(double p_delta) {
	const Skeleton3D *skeleton = get_skeleton();
	if (!skeleton) {
		return;
	}
	if (targets_dirty || !_are_targets_valid()) {
		_update_targets();
	}
	if (bone < 0 || bone >= skeleton->get_bone_count() || poses.is_empty()) {
		_clear_weights();
		return;
	}

	const Quaternion rest = skeleton->get_bone_rest(bone).basis.get_rotation_quaternion();
	if (solver_dirty || rest != solved_rest) {
		solved = _solve(rest, inverse, sharpness);
		solved_rest = rest;
		solver_dirty = false;
	}
	if (!solved) {
		_clear_weights();
		return;
	}

	const Quaternion current = skeleton->get_bone_pose_rotation(bone).normalized();
	const uint32_t n = poses.size() + 1;
	kernels.resize(n);
	double nearest = 4.0;
	for (uint32_t i = 0; i < n; i++) {
		kernels[i] = _get_distance_squared(current, i == 0 ? rest : poses[i - 1].rotation);
		nearest = MIN(nearest, kernels[i]);
	}
	for (double &kernel : kernels) {
		kernel = Math::exp(-sharpness * (kernel - nearest)); // Relative to the nearest, so that they cannot all vanish.
	}

	for (Channel &channel : channels) {
		channel.weight = 0.0;
	}
	// The weights are shared out to add up to 1, rest included. Otherwise a correction would fade between examples and
	// past the last one. The sum is at least 1: the matrix times the weights gives the kernels, the nearest of which is
	// 1, and no value in the matrix is above 1.
	double sum = 0.0;
	weights.resize(n);
	for (uint32_t i = 0; i < n; i++) {
		double weight = 0.0;
		for (uint32_t j = 0; j < n; j++) {
			weight += inverse[i * n + j] * kernels[j];
		}
		weights[i] = MAX(weight, 0.0);
		sum += weights[i];
	}
	for (uint32_t i = 1; i < n; i++) {
		const double weight = weights[i] / sum * influence;
		poses[i - 1].weight = weight;
		channels[pose_channels[i - 1]].weight += weight;
	}
	for (Channel &channel : channels) {
		channel.weight = MIN(channel.weight, 1.0);
	}
	_apply_weights(true);
}

void PoseDriver3D::_poses_changed() {
	solver_dirty = true;
	_force_update_skeleton_skin();
	update_configuration_warnings();
}

void PoseDriver3D::_targets_changed() {
	targets_dirty = true;
	_force_update_skeleton_skin();
	update_configuration_warnings();
}

void PoseDriver3D::_set_active(bool p_active) {
	if (!p_active) {
		_clear_weights();
	}
}

void PoseDriver3D::_skeleton_changed(Skeleton3D *p_old, Skeleton3D *p_new) {
	const Callable changed = callable_mp(this, &PoseDriver3D::_targets_changed);
	if (p_old && p_old->is_connected(SNAME("child_order_changed"), changed)) {
		p_old->disconnect(SNAME("child_order_changed"), changed);
	}
	if (p_new && !p_new->is_connected(SNAME("child_order_changed"), changed)) {
		p_new->connect(SNAME("child_order_changed"), changed);
	}
	solver_dirty = true;
	targets_dirty = true;
}

void PoseDriver3D::_validate_bone_names() {
	if (!bone_name.is_empty()) {
		set_bone_name(bone_name);
	} else if (bone != -1) {
		set_bone(bone);
	}
}

// Settings.

void PoseDriver3D::set_bone_name(const String &p_bone_name) {
	bone_name = p_bone_name;
	const Skeleton3D *skeleton = get_skeleton();
	if (skeleton) {
		bone = skeleton->find_bone(bone_name);
	}
	_poses_changed();
}

String PoseDriver3D::get_bone_name() const {
	return bone_name;
}

void PoseDriver3D::set_bone(int p_bone) {
	bone = p_bone;
	const Skeleton3D *skeleton = get_skeleton();
	if (skeleton) {
		if (bone < 0 || bone >= skeleton->get_bone_count()) {
			bone = -1;
		} else {
			bone_name = skeleton->get_bone_name(bone);
		}
	}
	_poses_changed();
}

int PoseDriver3D::get_bone() const {
	return bone;
}

void PoseDriver3D::set_match_mode(MatchMode p_mode) {
	match_mode = p_mode;
	_poses_changed();
	notify_property_list_changed();
}

PoseDriver3D::MatchMode PoseDriver3D::get_match_mode() const {
	return match_mode;
}

void PoseDriver3D::set_bone_axis(BoneAxis p_axis) {
	bone_axis = p_axis;
	_poses_changed();
}

SkeletonModifier3D::BoneAxis PoseDriver3D::get_bone_axis() const {
	return bone_axis;
}

void PoseDriver3D::set_falloff(double p_falloff) {
	falloff = MAX(0.0, p_falloff);
	_poses_changed();
}

double PoseDriver3D::get_falloff() const {
	return falloff;
}

void PoseDriver3D::set_meshes(const TypedArray<NodePath> &p_meshes) {
	meshes = p_meshes;
	_targets_changed();
	notify_property_list_changed();
}

TypedArray<NodePath> PoseDriver3D::get_meshes() const {
	return meshes;
}

void PoseDriver3D::set_pose_count(int p_count) {
	ERR_FAIL_COND(p_count < 0);
	poses.resize(p_count);
	_targets_changed();
	_poses_changed();
	notify_property_list_changed();
}

int PoseDriver3D::get_pose_count() const {
	return poses.size();
}

void PoseDriver3D::clear_poses() {
	set_pose_count(0);
}

int PoseDriver3D::add_pose(const Quaternion &p_rotation, const StringName &p_blend_shape) {
	const int index = poses.size();
	set_pose_count(index + 1);
	set_pose_rotation(index, p_rotation);
	set_pose_blend_shape(index, p_blend_shape);
	return index;
}

void PoseDriver3D::set_pose_rotation(int p_index, const Quaternion &p_rotation) {
	ERR_FAIL_INDEX(p_index, (int)poses.size());
	ERR_FAIL_COND_MSG(Math::is_zero_approx(p_rotation.length_squared()), "The rotation of a pose must not be a zero quaternion.");
	poses[p_index].rotation = p_rotation.normalized();
	_poses_changed();
}

Quaternion PoseDriver3D::get_pose_rotation(int p_index) const {
	ERR_FAIL_INDEX_V(p_index, (int)poses.size(), Quaternion());
	return poses[p_index].rotation;
}

void PoseDriver3D::set_pose_blend_shape(int p_index, const StringName &p_blend_shape) {
	ERR_FAIL_INDEX(p_index, (int)poses.size());
	poses[p_index].blend_shape = p_blend_shape;
	_targets_changed();
}

StringName PoseDriver3D::get_pose_blend_shape(int p_index) const {
	ERR_FAIL_INDEX_V(p_index, (int)poses.size(), StringName());
	return poses[p_index].blend_shape;
}

double PoseDriver3D::get_pose_weight(int p_index) const {
	ERR_FAIL_INDEX_V(p_index, (int)poses.size(), 0.0);
	return poses[p_index].weight;
}

void PoseDriver3D::_bind_methods() {
	ClassDB::bind_method(D_METHOD("set_bone_name", "bone_name"), &PoseDriver3D::set_bone_name);
	ClassDB::bind_method(D_METHOD("get_bone_name"), &PoseDriver3D::get_bone_name);
	ClassDB::bind_method(D_METHOD("set_bone", "bone"), &PoseDriver3D::set_bone);
	ClassDB::bind_method(D_METHOD("get_bone"), &PoseDriver3D::get_bone);
	ClassDB::bind_method(D_METHOD("set_match_mode", "mode"), &PoseDriver3D::set_match_mode);
	ClassDB::bind_method(D_METHOD("get_match_mode"), &PoseDriver3D::get_match_mode);
	ClassDB::bind_method(D_METHOD("set_bone_axis", "axis"), &PoseDriver3D::set_bone_axis);
	ClassDB::bind_method(D_METHOD("get_bone_axis"), &PoseDriver3D::get_bone_axis);
	ClassDB::bind_method(D_METHOD("set_falloff", "falloff"), &PoseDriver3D::set_falloff);
	ClassDB::bind_method(D_METHOD("get_falloff"), &PoseDriver3D::get_falloff);
	ClassDB::bind_method(D_METHOD("set_meshes", "meshes"), &PoseDriver3D::set_meshes);
	ClassDB::bind_method(D_METHOD("get_meshes"), &PoseDriver3D::get_meshes);

	ClassDB::bind_method(D_METHOD("set_pose_count", "count"), &PoseDriver3D::set_pose_count);
	ClassDB::bind_method(D_METHOD("get_pose_count"), &PoseDriver3D::get_pose_count);
	ClassDB::bind_method(D_METHOD("clear_poses"), &PoseDriver3D::clear_poses);
	ClassDB::bind_method(D_METHOD("add_pose", "rotation", "blend_shape"), &PoseDriver3D::add_pose);
	ClassDB::bind_method(D_METHOD("set_pose_rotation", "index", "rotation"), &PoseDriver3D::set_pose_rotation);
	ClassDB::bind_method(D_METHOD("get_pose_rotation", "index"), &PoseDriver3D::get_pose_rotation);
	ClassDB::bind_method(D_METHOD("set_pose_blend_shape", "index", "blend_shape"), &PoseDriver3D::set_pose_blend_shape);
	ClassDB::bind_method(D_METHOD("get_pose_blend_shape", "index"), &PoseDriver3D::get_pose_blend_shape);
	ClassDB::bind_method(D_METHOD("get_pose_weight", "index"), &PoseDriver3D::get_pose_weight);

	ADD_PROPERTY(PropertyInfo(Variant::STRING, "bone_name"), "set_bone_name", "get_bone_name");
	ADD_PROPERTY(PropertyInfo(Variant::INT, "bone", PROPERTY_HINT_NONE, "", PROPERTY_USAGE_NO_EDITOR), "set_bone", "get_bone");
	ADD_PROPERTY(PropertyInfo(Variant::INT, "match_mode", PROPERTY_HINT_ENUM, "Direction,Rotation"), "set_match_mode", "get_match_mode");
	ADD_PROPERTY(PropertyInfo(Variant::INT, "bone_axis", PROPERTY_HINT_ENUM, SkeletonModifier3D::get_hint_bone_axis()), "set_bone_axis", "get_bone_axis");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "falloff", PROPERTY_HINT_RANGE, "0,180,0.1,radians_as_degrees"), "set_falloff", "get_falloff");
	ADD_PROPERTY(PropertyInfo(Variant::ARRAY, "meshes", PROPERTY_HINT_TYPE_STRING, vformat("%d/%d:%s", Variant::NODE_PATH, PROPERTY_HINT_NODE_PATH_VALID_TYPES, "MeshInstance3D")), "set_meshes", "get_meshes");
	ADD_ARRAY_COUNT("Poses", "pose_count", "set_pose_count", "get_pose_count", "poses/");

	BIND_ENUM_CONSTANT(MATCH_MODE_DIRECTION);
	BIND_ENUM_CONSTANT(MATCH_MODE_ROTATION);
}
