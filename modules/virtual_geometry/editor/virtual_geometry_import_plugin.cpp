/**************************************************************************/
/*  virtual_geometry_import_plugin.cpp                                    */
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

#include "virtual_geometry_import_plugin.h"

#include "../virtual_mesh.h"
#include "../virtual_mesh_instance_3d.h"
#include "../virtual_multi_mesh_instance_3d.h"

#include "core/io/config_file.h"
#include "core/object/class_db.h"
#include "scene/3d/importer_mesh_instance_3d.h"
#include "scene/3d/mesh_instance_3d.h"
#include "scene/3d/skeleton_3d.h"
#include "scene/animation/animation_player.h"
#include "scene/resources/3d/importer_mesh.h"

static const char *OPTION_ENABLED = "meshes/virtual_geometry";
static const char *OPTION_MIN_TRIANGLES = "meshes/virtual_geometry_min_triangles";
static const char *OPTION_PRESERVE_AREA = "meshes/virtual_geometry_preserve_area";
static const char *OPTION_SKINNED = "meshes/virtual_geometry_skinned";

void VirtualGeometryImportPlugin::get_import_options(const String &p_path, List<ResourceImporter::ImportOption> *r_options) {
	r_options->push_back(ResourceImporter::ImportOption(PropertyInfo(Variant::BOOL, OPTION_ENABLED, PROPERTY_HINT_NONE, "", PROPERTY_USAGE_DEFAULT | PROPERTY_USAGE_UPDATE_ALL_IF_MODIFIED), false));
	r_options->push_back(ResourceImporter::ImportOption(PropertyInfo(Variant::INT, OPTION_MIN_TRIANGLES, PROPERTY_HINT_RANGE, "0,1000000,1,or_greater"), 10000));
	r_options->push_back(ResourceImporter::ImportOption(PropertyInfo(Variant::BOOL, OPTION_PRESERVE_AREA), false));
	r_options->push_back(ResourceImporter::ImportOption(PropertyInfo(Variant::BOOL, OPTION_SKINNED), false));
}

Variant VirtualGeometryImportPlugin::get_option_visibility(const String &p_path, const String &p_scene_import_type, const String &p_option, const HashMap<StringName, Variant> &p_options) const {
	if (p_option == OPTION_ENABLED) {
		return p_scene_import_type == "PackedScene";
	}
	if (p_option == OPTION_MIN_TRIANGLES || p_option == OPTION_PRESERVE_AREA || p_option == OPTION_SKINNED) {
		return p_scene_import_type == "PackedScene" && p_options.has(OPTION_ENABLED) && bool(p_options[OPTION_ENABLED]);
	}
	return Variant();
}

bool VirtualGeometryImportPlugin::_is_enabled(const HashMap<StringName, Variant> &p_options) const {
	// The other import types look for the meshes. The option can still be on
	// there, hidden, when the type was changed.
	return get_scene_import_type() == "PackedScene" && p_options.has(OPTION_ENABLED) && bool(p_options[OPTION_ENABLED]);
}

void VirtualGeometryImportPlugin::_clear() {
	source_meshes.clear();
	built.clear();
	animated.clear();
}

void VirtualGeometryImportPlugin::_collect(Node *p_node) {
	const ImporterMeshInstance3D *instance = Object::cast_to<ImporterMeshInstance3D>(p_node);
	if (instance != nullptr && instance->get_mesh().is_valid() && !source_meshes.has(instance->get_mesh())) {
		source_meshes.push_back(instance->get_mesh());
	}
	for (int i = 0; i < p_node->get_child_count(); i++) {
		_collect(p_node->get_child(i));
	}
}

void VirtualGeometryImportPlugin::_collect_animated(Node *p_node) {
	const AnimationPlayer *player = Object::cast_to<AnimationPlayer>(p_node);
	const Node *root = player != nullptr ? player->get_node_or_null(player->get_root_node()) : nullptr;
	if (root != nullptr) {
		LocalVector<StringName> names;
		player->get_animation_list(&names);
		for (const StringName &name : names) {
			const Ref<Animation> animation = player->get_animation(name);
			for (int i = 0; i < animation->get_track_count(); i++) {
				const NodePath path = animation->track_get_path(i);
				if (path.get_subname_count() == 0) {
					continue;
				}
				const String property = path.get_subname(0);
				if (property == "mesh" || property.begins_with("surface_material_override")) {
					const Node *target = root->get_node_or_null(NodePath(path.get_names(), path.is_absolute()));
					if (target != nullptr) {
						animated.insert(target->get_instance_id());
					}
				}
			}
		}
	}
	for (int i = 0; i < p_node->get_child_count(); i++) {
		_collect_animated(p_node->get_child(i));
	}
}

void VirtualGeometryImportPlugin::pre_process(Node *p_scene, const HashMap<StringName, Variant> &p_options) {
	_clear();
	if (_is_enabled(p_options)) {
		_collect(p_scene);
	}
}

void VirtualGeometryImportPlugin::post_process(Node *p_scene, const HashMap<StringName, Variant> &p_options) {
	if (_is_enabled(p_options)) {
		_collect_animated(p_scene);
		preserve_area = p_options.has(OPTION_PRESERVE_AREA) && bool(p_options[OPTION_PRESERVE_AREA]);
		convert_skinned = p_options.has(OPTION_SKINNED) && bool(p_options[OPTION_SKINNED]);
		_convert(p_scene, p_scene, p_options.has(OPTION_MIN_TRIANGLES) ? int(p_options[OPTION_MIN_TRIANGLES]) : 0);
		_save_pages();
	}
	_clear();
}

// The clusters get files of their own, so opening the scene doesn't read them.
void VirtualGeometryImportPlugin::_save_pages() {
	int number = 0;
	for (KeyValue<Key, Ref<VirtualMesh>> &E : built) {
		const String path = get_import_file_path(vformat("%d.%s", number, VirtualMeshPages::EXTENSION));
		if (path.is_empty()) {
			return; // Not for a file.
		}
		if (E.value->save_pages(path) != OK) {
			WARN_PRINT(vformat("\"%s\" is stored inside its scene.", E.value->get_name()));
			continue;
		}
		add_import_file(path);
		number++;
	}
}

String VirtualGeometryImportPlugin::get_import_settings_string() const {
	return vformat("virtual_geometry_%d", VirtualGeometryPages::FILE_VERSION);
}

// Not if another engine version wrote the page files: they can't be read.
bool VirtualGeometryImportPlugin::are_import_settings_valid(const String &p_path) const {
	Ref<ConfigFile> config;
	config.instantiate();
	if (config->load(p_path + ".import") != OK) {
		return true; // Others look after that.
	}
	const PackedStringArray files = config->get_value("deps", "files", PackedStringArray());
	for (const String &file : files) {
		if (file.get_extension() == VirtualMeshPages::EXTENSION && !VirtualGeometryPages::is_file_current(file)) {
			return false;
		}
	}
	return true;
}

void VirtualGeometryImportPlugin::_convert(Node *p_scene, Node *p_node, int p_min_triangles) {
	// Children first: converting a node moves them to its replacement.
	for (int i = 0; i < p_node->get_child_count(); i++) {
		_convert(p_scene, p_node->get_child(i), p_min_triangles);
	}
	MeshInstance3D *instance = Object::cast_to<MeshInstance3D>(p_node);
	// Not in scenes that a post-import script put in this one: those are saved on their own.
	if (instance != nullptr && (p_node == p_scene || (p_node->get_owner() == p_scene && p_node->get_scene_file_path().is_empty()))) {
		_convert_mesh(p_scene, instance, p_min_triangles);
	}
}

static int count_triangles(const Array &p_arrays) {
	const PackedInt32Array indices = p_arrays[Mesh::ARRAY_INDEX];
	return (indices.is_empty() ? PackedVector3Array(p_arrays[Mesh::ARRAY_VERTEX]).size() : indices.size()) / 3;
}

bool VirtualGeometryImportPlugin::_convert_mesh(Node *p_scene, MeshInstance3D *p_instance, int p_min_triangles) {
	const Ref<Mesh> mesh = p_instance->get_mesh();
	if (mesh.is_null() || mesh->get_surface_count() == 0 || mesh->get_blend_shape_count() > 0) {
		return false; // Nothing to draw, or it deforms in a way that isn't supported.
	}
	const bool skinned = p_instance->get_skin().is_valid() || Object::cast_to<Skeleton3D>(p_instance->get_parent()) != nullptr;
	if (skinned && !convert_skinned) {
		return false;
	}
	bool has_bones = false;

	Ref<ImporterMesh> source;
	for (const Ref<ImporterMesh> &E : source_meshes) {
		if (E->has_mesh() && E->get_mesh() == mesh) {
			source = E;
			break;
		}
	}
	const int surface_count = mesh->get_surface_count();
	Vector<Array> surfaces;
	Vector<PackedVector3Array> positions;
	int triangle_count = 0;
	for (int i = 0; i < surface_count; i++) {
		if (mesh->surface_get_primitive_type(i) != Mesh::PRIMITIVE_TRIANGLES) {
			return false;
		}
		Array arrays = source.is_valid() && source->get_surface_count() == surface_count ? source->get_surface_arrays(i) : mesh->surface_get_arrays(i);
		arrays = arrays.duplicate();
		has_bones = has_bones || arrays[Mesh::ARRAY_BONES].get_type() != Variant::NIL;
		for (int custom = Mesh::ARRAY_CUSTOM0; custom <= Mesh::ARRAY_CUSTOM3; custom++) {
			if (arrays[custom].get_type() != Variant::NIL) {
				WARN_PRINT(vformat("\"%s\" has custom vertex data, which virtual geometry leaves out.", p_instance->get_name()));
				arrays[custom] = Variant();
			}
		}
		triangle_count += count_triangles(arrays);
		surfaces.push_back(arrays);
		positions.push_back(arrays[Mesh::ARRAY_VERTEX]);
	}
	if (triangle_count < p_min_triangles || has_bones != skinned) {
		return false;
	}
	if (animated.has(p_instance->get_instance_id()) || !p_instance->get_script().is_null()) {
		print_line(vformat("\"%s\" stays an ordinary mesh: it has a script or an animated mesh or material.", p_instance->get_name()));
		return false;
	}
	if (p_instance == p_scene) {
		WARN_PRINT(vformat("\"%s\" is the root of its scene and can't be turned into virtual geometry.", p_instance->get_name()));
		return false;
	}

	PackedVector3Array seam_positions;
	if (surface_count > 1) {
		seam_positions = VirtualMesh::find_seam_positions(positions);
	}
	Vector<Ref<VirtualMesh>> virtual_meshes;
	for (int i = 0; i < surface_count; i++) {
		const Ref<Material> material = p_instance->get_active_material(i);
		const Key key = { mesh->get_instance_id(), i, material.is_valid() ? material->get_instance_id() : ObjectID() };
		if (!built.has(key)) {
			Ref<VirtualMesh> virtual_mesh;
			virtual_mesh.instantiate();
			if (virtual_mesh->create_from_arrays(surfaces[i], seam_positions, preserve_area) != OK) {
				return false; // Keeps the ordinary mesh; the reason was printed.
			}
			virtual_mesh->set_name(surface_count == 1 ? mesh->get_name() : vformat("%s_%d", mesh->get_name(), i));
			virtual_mesh->set_material(material);
			built[key] = virtual_mesh;
		}
		virtual_meshes.push_back(built[key]);
	}

	TypedArray<Transform3D> transforms;
	transforms.push_back(Transform3D());
	List<PropertyInfo> properties;
	ClassDB::get_property_list("GeometryInstance3D", &properties);
	const Node *skeleton = p_instance->get_node_or_null(p_instance->get_skeleton_path());
	Vector<GeometryInstance3D *> nodes;
	for (const Ref<VirtualMesh> &virtual_mesh : virtual_meshes) {
		VirtualMeshInstance3D *skinned_node = skinned ? memnew(VirtualMeshInstance3D) : nullptr;
		VirtualMultiMeshInstance3D *static_node = skinned ? nullptr : memnew(VirtualMultiMeshInstance3D);
		GeometryInstance3D *node = skinned ? static_cast<GeometryInstance3D *>(skinned_node) : static_node;
		for (const PropertyInfo &property : properties) {
			if ((property.usage & PROPERTY_USAGE_STORAGE) && property.name != "script") {
				node->set(property.name, p_instance->get(property.name));
			}
		}
		if (skinned) {
			skinned_node->set_skin(p_instance->get_skin());
			skinned_node->set_virtual_mesh(virtual_mesh);
		} else {
			static_node->set_instance_transforms(transforms);
			static_node->set_virtual_mesh(virtual_mesh);
		}
		nodes.push_back(node);
	}

	Node *owner = p_instance->get_owner();
	List<StringName> metadata;
	p_instance->get_meta_list(&metadata);
	for (const StringName &name : metadata) {
		nodes[0]->set_meta(name, p_instance->get_meta(name));
	}
	nodes[0]->set_name(p_instance->get_name());
	p_instance->replace_by(nodes[0], true);
	memdelete(p_instance);
	nodes[0]->set_owner(owner);
	for (int i = 1; i < nodes.size(); i++) {
		nodes[i]->set_transform(Transform3D());
		nodes[i]->set_as_top_level(false);
		nodes[i]->set_visible(true); // Follow the first one.
		nodes[i]->set_visibility_parent(NodePath());
		nodes[i]->set_name(vformat("%s_surface_%d", nodes[0]->get_name(), i));
		nodes[0]->add_child(nodes[i], true);
		nodes[i]->set_owner(owner);
	}
	for (int i = 0; skinned && skeleton != nullptr && i < nodes.size(); i++) {
		Object::cast_to<VirtualMeshInstance3D>(nodes[i])->set_skeleton_path(nodes[i]->get_path_to(skeleton));
	}
	return true;
}
