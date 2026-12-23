/**************************************************************************/
/*  probe_gi_volume.h                                                     */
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

#include "core/io/image.h"
#include "core/templates/hash_map.h"
#include "core/templates/local_vector.h"
#include "core/variant/typed_array.h"
#include "scene/3d/node_3d.h"
#include "servers/rendering/rendering_server_types.h"

class Light3D;
class MultiMeshInstance3D;

// What a shader material really outputs on one mesh surface: one colour per run of `stride` triangles. Reading it renders
// the surface and waits for the GPU, so it is kept until the material or the mesh changes. As small as the GPU's copy: at
// most 4096 samples of 4 bytes, or 10 where something glows.
struct ProbeGIShadedSurface {
	struct Key {
		ObjectID mesh;
		ObjectID material;
		int surface = 0;

		bool operator==(const Key &p_other) const { return mesh == p_other.mesh && material == p_other.material && surface == p_other.surface; }
		uint32_t hash() const {
			uint32_t h = hash_murmur3_one_64(uint64_t(mesh));
			h = hash_murmur3_one_64(uint64_t(material), h);
			return hash_fmix32(hash_murmur3_one_32(uint32_t(surface), h));
		}
	};
	typedef HashMap<Key, ProbeGIShadedSurface> Cache;

	uint64_t material_hash = 0; // RendererMaterialStorage::material_get_content_hash(). 0: may have changed at any time.
	uint32_t mesh_hash = 0;

	int stride = 1;
	LocalVector<uint32_t> albedo; // Color::to_rgba32(). Alpha 0 where the material drew nothing. Empty if it could not be rendered.
	LocalVector<uint16_t> emission; // Three half floats per sample, or empty if nothing glows.

	Color get_emission(uint32_t p_sample) const;
};

// The small copy of a material's albedo texture that triangles take their colour from. Slow to make: reads the whole texture.
struct ProbeGIAlbedoImage {
	typedef HashMap<ObjectID, ProbeGIAlbedoImage> Cache; // By material.

	uint64_t material_hash = 0; // As above.
	Ref<Image> image;
};

// A box of irradiance probes relit every frame on the GPU (Forward+ only). The probes trace rays against the static
// meshes inside the box, so bounce light follows the sun, lights switching on and off, and walls that are rebuilt
// (call rebuild_geometry() after the meshes change). Visibility per probe stops light leaking through walls.
// With hardware ray tracing on, the rays use the renderer's own scene, moving meshes included. The geometry is
// collected all the same: the renderer falls back to it whenever that scene is empty.
class ProbeGIVolume : public Node3D {
	GDCLASS(ProbeGIVolume, Node3D);

	RID volume;
	RenderingServerTypes::ProbeGIVolumeParams params;
	NodePath scene_root = NodePath("..");
	bool lights_follow = true;

	LocalVector<ObjectID> lights;
	double light_refresh_timer = 0.0;
	int triangle_count = 0;
	int light_count = 0;
	bool geometry_dirty = true;
	int rebuild_delay_frames = 0;
	// Automatic rebuilds (the volume moved or resized) run at most this often, in seconds; rebuild_geometry() is immediate.
	static constexpr double REBUILD_INTERVAL = 0.5;
	double rebuild_cooldown = 0.0;
	// Only what the last rebuild used.
	ProbeGIShadedSurface::Cache shaded_surfaces;
	ProbeGIAlbedoImage::Cache albedo_images;
	int rendered_surface_count = 0;
	float geometry_margin = 10.0f; // A roof or wall outside the box still keeps the sky out.

	// Set by set_custom_geometry(): traced instead of the meshes under scene_root. In the volume's local space.
	bool custom_geometry = false;
	PackedVector3Array custom_triangles;
	PackedColorArray custom_albedo;
	PackedColorArray custom_emission;
	PackedByteArray custom_two_sided;
	// Set by set_custom_lights(): used instead of the lights under scene_root (kept in `lights`).
	bool custom_lights = false;
	bool force_light_shadows = false;

	bool debug_draw_probes = false;
	MultiMeshInstance3D *debug_instance = nullptr;
	double debug_timer = 0.0;
	void _update_debug_probes();

	void _push_params();
	void _push_transform();
	void _collect_lights(Node *p_node);
	void _update_lights();
	void _queue_rebuild();
	void _collect_geometry();

protected:
	void _notification(int p_what);
	static void _bind_methods();

public:
	void set_size(const Vector3 &p_size);
	Vector3 get_size() const;
	void set_probe_counts(const Vector3i &p_counts);
	Vector3i get_probe_counts() const;
	void set_geometry_margin(float p_margin);
	float get_geometry_margin() const;
	void set_energy(float p_energy);
	float get_energy() const;
	void set_normal_bias(float p_bias);
	float get_normal_bias() const;
	void set_view_bias(float p_bias);
	float get_view_bias() const;
	void set_rays_per_probe(int p_rays);
	int get_rays_per_probe() const;
	void set_probes_per_frame(int p_count);
	int get_probes_per_frame() const;
	void set_hysteresis(float p_hysteresis);
	float get_hysteresis() const;
	void set_bounce(float p_bounce);
	float get_bounce() const;
	void set_blend_distance(float p_distance);
	float get_blend_distance() const;
	void set_specular_energy(float p_energy);
	float get_specular_energy() const;
	void set_specular_roughness_start(float p_roughness);
	float get_specular_roughness_start() const;
	void set_sky_energy(float p_energy);
	float get_sky_energy() const;
	void set_scene_root(const NodePath &p_path);
	NodePath get_scene_root() const;
	void set_lights_follow(bool p_follow);
	bool is_lights_follow() const;
	// Small spheres at every probe (after relocation), coloured by what the probe sees; magenta = inside geometry.
	void set_debug_draw_probes(bool p_enable);
	bool is_debug_draw_probes() const;

	// Collects the static meshes in and around the box (GI mode Static) and sends them to the GPU. Call after walls change.
	void rebuild_geometry();
	// Forgets what the probes learned (after a teleport or a large change, so the history does not lag).
	void reset();
	void refresh_lights();
	// The game's own triangles and lights instead of a walk over scene_root: for worlds too large to walk, or proxies.
	void set_custom_geometry(const PackedVector3Array &p_triangles, const PackedColorArray &p_albedo, const PackedColorArray &p_emission = PackedColorArray(), const PackedByteArray &p_two_sided = PackedByteArray());
	void clear_custom_geometry();
	bool has_custom_geometry() const;
	void set_custom_lights(const TypedArray<Light3D> &p_lights);
	void clear_custom_lights();
	bool has_custom_lights() const;
	// Trace a shadow ray for every light, also for those that draw no shadow map.
	void set_force_light_shadows(bool p_force);
	bool is_force_light_shadows() const;
	int get_light_count() const;
	int get_triangle_count() const;
	// How many mesh surfaces the last rebuild rendered, because their shader material or mesh was new or had changed.
	int get_rendered_surface_count() const;
	int get_probe_count() const;
	// Grid position plus the relocation offset the GPU chose (reads back from the GPU: slow).
	Vector3 get_probe_position(int p_index) const;
	// The octahedral irradiance atlas, read back from the GPU (slow; debugging and tests only).
	Ref<Image> get_irradiance_image() const;
	// Irradiance / PI (what a white surface reflects) seen by one probe along a direction, read back from the GPU.
	Color get_probe_irradiance(int p_index, const Vector3 &p_direction) const;

	AABB get_aabb() const;
	PackedStringArray get_configuration_warnings() const override;

	ProbeGIVolume();
	~ProbeGIVolume();
};
