/**************************************************************************/
/*  register_types.cpp                                                    */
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

#include "register_types.h"

#include "virtual_geometry_culler.h"
#include "virtual_mesh.h"
#include "virtual_mesh_instance_3d.h"
#include "virtual_mesh_pages.h"
#include "virtual_multi_mesh_instance_3d.h"

#include "core/config/project_settings.h"
#include "core/object/class_db.h"

static Ref<ResourceFormatLoaderVirtualMeshPages> pages_loader;
static Ref<ResourceFormatSaverVirtualMeshPages> pages_saver;

#ifdef TOOLS_ENABLED
#include "editor/editor_node.h"
#include "editor/export/editor_export.h"
#include "editor/virtual_geometry_export_plugin.h"
#include "editor/virtual_geometry_import_plugin.h"

static void _editor_init() {
	Ref<VirtualGeometryImportPlugin> plugin;
	plugin.instantiate();
	ResourceImporterScene::add_post_importer_plugin(plugin);

	Ref<VirtualGeometryExportPlugin> export_plugin;
	export_plugin.instantiate();
	EditorExport::get_singleton()->add_export_plugin(export_plugin);
}
#endif

void initialize_virtual_geometry_module(ModuleInitializationLevel p_level) {
#ifdef TOOLS_ENABLED
	if (p_level == MODULE_INITIALIZATION_LEVEL_EDITOR) {
		EditorNode::add_init_callback(_editor_init);
		return;
	}
#endif
	if (p_level != MODULE_INITIALIZATION_LEVEL_SCENE) {
		return;
	}
	GLOBAL_DEF(PropertyInfo(Variant::INT, "rendering/virtual_geometry/streaming/budget_mb", PROPERTY_HINT_RANGE, "0,16384,1,or_greater,suffix:MiB"), 1024);

	GDREGISTER_CLASS(VirtualMesh);
	GDREGISTER_CLASS(VirtualMeshPages);
	GDREGISTER_CLASS(VirtualMeshInstance3D);
	GDREGISTER_CLASS(VirtualMultiMeshInstance3D);

	pages_loader.instantiate();
	ResourceLoader::add_resource_format_loader(pages_loader);
	pages_saver.instantiate();
	ResourceSaver::add_resource_format_saver(pages_saver);
}

void uninitialize_virtual_geometry_module(ModuleInitializationLevel p_level) {
	if (p_level != MODULE_INITIALIZATION_LEVEL_SCENE) {
		return;
	}
	VirtualGeometryCuller::finish_reads();
	ResourceLoader::remove_resource_format_loader(pages_loader);
	pages_loader.unref();
	ResourceSaver::remove_resource_format_saver(pages_saver);
	pages_saver.unref();
}
