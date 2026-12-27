/**************************************************************************/
/*  pose_driver_3d.h                                                      */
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

#pragma once

#include "scene/3d/skeleton_modifier_3d.h"

class MeshInstance3D;

// Sets blend shape weights from the pose of one bone, by interpolating between example poses.
class PoseDriver3D : public SkeletonModifier3D {
	GDCLASS(PoseDriver3D, SkeletonModifier3D);

public:
	enum MatchMode {
		MATCH_MODE_DIRECTION,
		MATCH_MODE_ROTATION,
	};

private:
	struct Pose {
		Quaternion rotation;
		StringName blend_shape;
		double weight = 0.0;
	};

	struct ShapeLink {
		int shape = -1; // Index in the mesh.
		uint32_t channel = 0; // Index in `channels`.
	};

	struct Target {
		ObjectID instance;
		ObjectID mesh;
		LocalVector<StringName> shapes; // All names in the mesh, to notice when one is renamed.
		LocalVector<ShapeLink> links;
	};

	// One per different blend shape name, as several poses can use the same one.
	struct Channel {
		StringName name;
		double weight = 0.0;
	};

	String bone_name;
	int bone = -1;
	MatchMode match_mode = MATCH_MODE_DIRECTION;
	BoneAxis bone_axis = BONE_AXIS_PLUS_Y;
	double falloff = 0.0;
	TypedArray<NodePath> meshes;
	LocalVector<Pose> poses;

	// The solved interpolation. Example 0 is the rest pose, example i + 1 is poses[i].
	bool solver_dirty = true;
	bool solved = false;
	double sharpness = 0.0;
	Quaternion solved_rest;
	LocalVector<double> inverse;
	LocalVector<double> kernels;
	LocalVector<double> weights;

	bool targets_dirty = true;
	LocalVector<Target> targets;
	LocalVector<Channel> channels;
	LocalVector<uint32_t> pose_channels;

	double _get_distance_squared(const Quaternion &p_a, const Quaternion &p_b) const;
	bool _find_matching_poses(const Quaternion &p_rest, int &r_first, int &r_second) const;
	bool _solve(const Quaternion &p_rest, LocalVector<double> &r_inverse, double &r_sharpness) const;

	LocalVector<MeshInstance3D *> _get_mesh_instances(bool *r_missing = nullptr) const;
	bool _is_target_current(const Target &p_target, const MeshInstance3D *p_instance) const;
	bool _are_targets_valid() const;
	void _update_targets();
	void _clear_weights();
	void _apply_weights(bool p_targets_checked);

	void _poses_changed();
	void _targets_changed();

protected:
	bool _get(const StringName &p_path, Variant &r_ret) const;
	bool _set(const StringName &p_path, const Variant &p_value);
	void _get_property_list(List<PropertyInfo> *p_list) const;
	void _validate_property(PropertyInfo &p_property) const;
	void _notification(int p_what);
	static void _bind_methods();

	virtual void _set_active(bool p_active) override;
	virtual void _skeleton_changed(Skeleton3D *p_old, Skeleton3D *p_new) override;
	virtual void _validate_bone_names() override;
	virtual void _process_modification(double p_delta) override;

public:
	virtual PackedStringArray get_configuration_warnings() const override;

	void set_bone_name(const String &p_bone_name);
	String get_bone_name() const;
	void set_bone(int p_bone);
	int get_bone() const;

	void set_match_mode(MatchMode p_mode);
	MatchMode get_match_mode() const;

	void set_bone_axis(BoneAxis p_axis);
	BoneAxis get_bone_axis() const;

	void set_falloff(double p_falloff);
	double get_falloff() const;

	void set_meshes(const TypedArray<NodePath> &p_meshes);
	TypedArray<NodePath> get_meshes() const;

	void set_pose_count(int p_count);
	int get_pose_count() const;
	void clear_poses();
	int add_pose(const Quaternion &p_rotation, const StringName &p_blend_shape);

	void set_pose_rotation(int p_index, const Quaternion &p_rotation);
	Quaternion get_pose_rotation(int p_index) const;
	void set_pose_blend_shape(int p_index, const StringName &p_blend_shape);
	StringName get_pose_blend_shape(int p_index) const;

	double get_pose_weight(int p_index) const;
};

VARIANT_ENUM_CAST(PoseDriver3D::MatchMode);
