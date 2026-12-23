/**************************************************************************/
/*  virtual_geometry_import_plugin.h                                      */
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

#include "editor/import/3d/resource_importer_scene.h"

class ImporterMesh;
class MeshInstance3D;
class VirtualMesh;

// Import option for 3D scenes: draws their detailed static meshes with
// VirtualMultiMeshInstance3D, and with another option their skinned ones with
// VirtualMeshInstance3D, which follows the skeleton. A mesh with several surfaces
// becomes one node per surface; the first keeps the name and the children of the original.
class VirtualGeometryImportPlugin : public EditorScenePostImportPlugin {
	GDCLASS(VirtualGeometryImportPlugin, EditorScenePostImportPlugin);

	struct Key {
		ObjectID mesh;
		int surface = 0;
		ObjectID material;
		bool operator==(const Key &p_other) const { return mesh == p_other.mesh && surface == p_other.surface && material == p_other.material; }
		uint32_t hash() const { return hash_murmur3_one_64(mesh, hash_murmur3_one_64(material, surface)); }
	};

	// Meshes before compression, to build from exact positions.
	Vector<Ref<ImporterMesh>> source_meshes;
	HashMap<Key, Ref<VirtualMesh>> built; // Shared by nodes with the same mesh.

	HashSet<ObjectID> animated; // Nodes with an animated mesh or material.
	bool preserve_area = false;
	bool convert_skinned = false;

	bool _is_enabled(const HashMap<StringName, Variant> &p_options) const;
	void _clear();
	void _collect(Node *p_node);
	void _collect_animated(Node *p_node);
	void _convert(Node *p_scene, Node *p_node, int p_min_triangles);
	void _save_pages();
	bool _convert_mesh(Node *p_scene, MeshInstance3D *p_instance, int p_min_triangles);

public:
	virtual String get_import_settings_string() const override;
	virtual bool are_import_settings_valid(const String &p_path) const override;
	virtual void get_import_options(const String &p_path, List<ResourceImporter::ImportOption> *r_options) override;
	virtual Variant get_option_visibility(const String &p_path, const String &p_scene_import_type, const String &p_option, const HashMap<StringName, Variant> &p_options) const override;
	virtual void pre_process(Node *p_scene, const HashMap<StringName, Variant> &p_options) override;
	virtual void post_process(Node *p_scene, const HashMap<StringName, Variant> &p_options) override;
};
