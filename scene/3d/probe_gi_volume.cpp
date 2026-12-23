/**************************************************************************/
/*  probe_gi_volume.cpp                                                   */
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

#include "probe_gi_volume.h"

#include "core/config/project_settings.h"
#include "core/object/class_db.h"
#include "core/os/os.h"
#include "core/templates/hash_map.h"
#include "scene/3d/light_3d.h"
#include "scene/3d/mesh_instance_3d.h"
#include "scene/3d/multimesh_instance_3d.h"
#include "scene/main/scene_tree.h"
#include "scene/resources/3d/primitive_meshes.h"
#include "scene/resources/3d/world_3d.h"
#include "scene/resources/atlas_texture.h"
#include "scene/resources/material.h"
#include "scene/resources/mesh.h"
#include "scene/resources/multimesh.h"
#include "servers/rendering/rendering_device.h"
#include "servers/rendering/rendering_server.h"

namespace {

// Matches vec3_to_oct in servers/rendering/renderer_rd/shaders/oct_inc.glsl (result in [0, 1]).
Vector2 vec3_to_oct(Vector3 p_n) {
	p_n /= Math::abs(p_n.x) + Math::abs(p_n.y) + Math::abs(p_n.z);
	Vector2 o(p_n.x, p_n.y);
	if (p_n.z < 0.0) {
		o = Vector2((1.0 - Math::abs(p_n.y)) * (p_n.x >= 0.0 ? 1.0 : -1.0), (1.0 - Math::abs(p_n.x)) * (p_n.y >= 0.0 ? 1.0 : -1.0));
	}
	return o * 0.5 + Vector2(0.5, 0.5);
}

// Surface reflectance for probe rays: a material's base colour (texture sampled at the triangle's centre) and its
// emission. Shader materials are rendered instead (render_shaded_surfaces); where that is not possible, they get their
// "albedo" parameter, or a neutral grey.
struct SurfaceLook {
	Color albedo = Color(0.6, 0.6, 0.6);
	Color emission = Color(0, 0, 0);
	Ref<Image> albedo_image;
	Vector2 uv_scale = Vector2(1, 1);
	Vector2 uv_offset;
	bool two_sided = false;
	bool shaded = false; // A custom shader: only running it tells the colour.
	bool see_through = false; // Glass, water: light passes, so probe rays must not stop on it.

	SurfaceLook() = default;
	explicit SurfaceLook(const Ref<Material> &p_material) {
		Ref<BaseMaterial3D> base = p_material;
		if (base.is_valid()) {
			albedo = base->get_albedo().srgb_to_linear();
			const BaseMaterial3D::Transparency transparency = base->get_transparency();
			see_through = (transparency == BaseMaterial3D::TRANSPARENCY_ALPHA || transparency == BaseMaterial3D::TRANSPARENCY_ALPHA_DEPTH_PRE_PASS) && base->get_albedo().a < 0.9f;
			two_sided = base->get_cull_mode() == BaseMaterial3D::CULL_DISABLED;
			const Vector3 s = base->get_uv1_scale();
			const Vector3 o = base->get_uv1_offset();
			uv_scale = Vector2(s.x, s.y);
			uv_offset = Vector2(o.x, o.y);
			if (base->get_feature(BaseMaterial3D::FEATURE_EMISSION)) {
				emission = base->get_emission().srgb_to_linear() * base->get_emission_energy_multiplier();
			}
			return;
		}
		Ref<ShaderMaterial> shader_material = p_material;
		if (shader_material.is_valid()) {
			// Blended shaders write ALPHA without a scissor or hash threshold (the same test the scene shader uses).
			Ref<Shader> shader = shader_material->get_shader();
			if (shader.is_valid()) {
				shaded = true;
				const String code = shader->get_code();
				see_through = code.contains("ALPHA") && !code.contains("ALPHA_SCISSOR_THRESHOLD") && !code.contains("ALPHA_HASH_SCALE") && !code.contains("depth_prepass_alpha");
			}
			const Variant v = shader_material->get_shader_parameter("albedo");
			if (v.get_type() == Variant::COLOR) {
				albedo = Color(v).srgb_to_linear();
			}
		}
	}

	static Ref<Image> make_albedo_image(const Ref<Texture2D> &p_texture) {
		Ref<Image> img = p_texture->get_image();
		if (img.is_valid() && !img->is_empty()) {
			img = img->duplicate();
			if (img->is_compressed()) {
				img->decompress();
			}
			img->clear_mipmaps();
			img->convert(Image::FORMAT_RGBA8);
			img->resize(32, 32, Image::INTERPOLATE_BILINEAR);
			return img;
		}
		return Ref<Image>();
	}

	Color albedo_at(const Vector2 &p_uv) const {
		Color c = albedo;
		if (albedo_image.is_valid()) {
			Vector2 uv = p_uv * uv_scale + uv_offset;
			uv = Vector2(uv.x - Math::floor(uv.x), uv.y - Math::floor(uv.y));
			const int x = CLAMP(int(uv.x * 32.0), 0, 31);
			const int y = CLAMP(int(uv.y * 32.0), 0, 31);
			c *= albedo_image->get_pixel(x, y).srgb_to_linear();
		}
		return clamp_albedo(c);
	}

	// Real materials reflect at most ~90%; brighter values would make the bounce run away.
	static Color clamp_albedo(const Color &p_color) {
		return Color(MIN(p_color.r, 0.9f), MIN(p_color.g, 0.9f), MIN(p_color.b, 0.9f));
	}
};

// Mesh data as the sink reads it: fetched once per mesh surface, however many instances share it.
struct SurfaceData {
	Array arrays;
	uint64_t format = 0;
	PackedVector3Array verts;
	PackedInt32Array indices;
	PackedVector2Array uvs;
	bool triangles = false;
};

template <typename T>
uint32_t hash_array(const Variant &p_array, uint32_t p_seed) {
	const Vector<T> array = p_array;
	return hash_murmur3_buffer(array.ptr(), array.size() * sizeof(T), p_seed);
}

// Of everything render_shaded_surfaces() takes from a mesh surface.
uint32_t hash_surface(const SurfaceData &p_surface) {
	uint32_t hash = hash_murmur3_one_64(p_surface.format);
	for (int a = 0; a < Mesh::ARRAY_MAX; a++) {
		if (a == Mesh::ARRAY_BONES || a == Mesh::ARRAY_WEIGHTS || a == Mesh::ARRAY_TEX_UV2) {
			continue;
		}
		const Variant &array = p_surface.arrays[a];
		hash = hash_murmur3_one_32(a, hash);
		switch (array.get_type()) {
			case Variant::PACKED_VECTOR3_ARRAY: {
				hash = hash_array<Vector3>(array, hash);
			} break;
			case Variant::PACKED_VECTOR2_ARRAY: {
				hash = hash_array<Vector2>(array, hash);
			} break;
			case Variant::PACKED_COLOR_ARRAY: {
				hash = hash_array<Color>(array, hash);
			} break;
			case Variant::PACKED_FLOAT32_ARRAY: {
				hash = hash_array<float>(array, hash);
			} break;
			case Variant::PACKED_INT32_ARRAY: {
				hash = hash_array<int32_t>(array, hash);
			} break;
			case Variant::PACKED_BYTE_ARRAY: {
				hash = hash_array<uint8_t>(array, hash);
			} break;
			default: {
			} break;
		}
	}
	return hash;
}

// A mesh surface whose shader material has to be rendered to know its colour.
struct ShadeRequest {
	ProbeGIShadedSurface::Key key;
	uint64_t material_hash = 0;
	uint32_t mesh_hash = 0;
	Ref<Material> material;
	const SurfaceData *surface = nullptr; // Owned by GeometrySink::surfaces.
};

// Vertex `p_indices[i]` of every element, for an array with any number of values per vertex.
template <typename T>
Variant expand_vertices(const Variant &p_array, int p_vertex_count, const LocalVector<int> &p_indices) {
	const Vector<T> source = p_array;
	const int width = source.size() / p_vertex_count;
	Vector<T> expanded;
	expanded.resize(p_indices.size() * width);
	T *w = expanded.ptrw();
	const T *r = source.ptr();
	for (uint32_t i = 0; i < p_indices.size(); i++) {
		for (int k = 0; k < width; k++) {
			w[i * width + k] = r[p_indices[i] * width + k];
		}
	}
	return expanded;
}

// Runs the materials of the requested surfaces and reads back what they output. Every sampled triangle gets a cell of a
// few pixels in one shared image, laid out through UV2, and keeps its other vertex data (UV, colors, custom arrays).
// Because the whole triangle is squeezed into its cell, textures are read from the mipmap that averages over it.
void render_shaded_surfaces(const LocalVector<ShadeRequest> &p_requests, ProbeGIShadedSurface::Cache &r_cache) {
	constexpr int CELL = 4; // Pixels.
	constexpr int MAX_SAMPLES = 4096; // Per surface. Denser meshes share one sample between neighbouring triangles.
	constexpr int MAX_CELLS = 512 * 512; // Per image, 2048 pixels wide.

	uint32_t begin = 0;
	while (begin < p_requests.size()) {
		// As many surfaces as fit one mesh and one image.
		LocalVector<int> strides;
		LocalVector<int> samples;
		int cell_count = 0;
		uint32_t end = begin;
		while (end < p_requests.size() && end - begin < uint32_t(RSE::MAX_MESH_SURFACES)) {
			const SurfaceData &surface = *p_requests[end].surface;
			const int tri_count = (surface.indices.is_empty() ? surface.verts.size() : surface.indices.size()) / 3;
			const int stride = MAX(1, Math::division_round_up(tri_count, MAX_SAMPLES));
			const int sample_count = Math::division_round_up(tri_count, stride);
			if (end > begin && cell_count + sample_count > MAX_CELLS) {
				break;
			}
			strides.push_back(stride);
			samples.push_back(sample_count);
			cell_count += sample_count;
			end++;
		}

		const int columns = MAX(1, int(Math::ceil(Math::sqrt(double(cell_count)))));
		const Vector2 cell_uv = Vector2(1.0, 1.0) / columns;
		Ref<ArrayMesh> mesh;
		mesh.instantiate();
		TypedArray<RID> materials;
		int cell = 0;
		for (uint32_t r = begin; r < end; r++) {
			const SurfaceData &surface = *p_requests[r].surface;
			LocalVector<int> indices;
			PackedVector2Array uv2;
			for (int i = 0; i < samples[r - begin]; i++, cell++) {
				const int first = i * strides[r - begin] * 3;
				const Vector2 corner = Vector2(cell % columns, cell / columns) * cell_uv;
				for (int k = 0; k < 3; k++) {
					indices.push_back(surface.indices.is_empty() ? first + k : surface.indices[first + k]);
					uv2.push_back(corner + Vector2(k == 1 ? cell_uv.x : 0.0, k == 2 ? cell_uv.y : 0.0));
				}
			}
			Array arrays;
			arrays.resize(Mesh::ARRAY_MAX);
			const int vertex_count = surface.verts.size();
			for (int a = 0; a < Mesh::ARRAY_MAX; a++) {
				if (a == Mesh::ARRAY_INDEX || a == Mesh::ARRAY_BONES || a == Mesh::ARRAY_WEIGHTS || a == Mesh::ARRAY_TEX_UV2) {
					continue;
				}
				const Variant &source = surface.arrays[a];
				switch (source.get_type()) {
					case Variant::PACKED_VECTOR3_ARRAY: {
						arrays[a] = expand_vertices<Vector3>(source, vertex_count, indices);
					} break;
					case Variant::PACKED_VECTOR2_ARRAY: {
						arrays[a] = expand_vertices<Vector2>(source, vertex_count, indices);
					} break;
					case Variant::PACKED_COLOR_ARRAY: {
						arrays[a] = expand_vertices<Color>(source, vertex_count, indices);
					} break;
					case Variant::PACKED_FLOAT32_ARRAY: {
						arrays[a] = expand_vertices<float>(source, vertex_count, indices);
					} break;
					case Variant::PACKED_BYTE_ARRAY: {
						arrays[a] = expand_vertices<uint8_t>(source, vertex_count, indices);
					} break;
					default: {
					} break;
				}
			}
			arrays[Mesh::ARRAY_TEX_UV2] = uv2;
			uint64_t custom_formats = 0;
			for (int c = 0; c < RSE::ARRAY_CUSTOM_COUNT; c++) {
				custom_formats |= surface.format & (uint64_t(Mesh::ARRAY_FORMAT_CUSTOM_MASK) << (Mesh::ARRAY_FORMAT_CUSTOM_BASE + c * Mesh::ARRAY_FORMAT_CUSTOM_BITS));
			}
			mesh->add_surface_from_arrays(Mesh::PRIMITIVE_TRIANGLES, arrays, TypedArray<Array>(), Dictionary(), BitField<Mesh::ArrayFormat>(custom_formats));
			materials.push_back(p_requests[r].material->get_rid());
		}

		// Empty on renderers that can't do this (the dummy one).
		const TypedArray<Image> images = RS::get_singleton()->bake_render_uv2(mesh->get_rid(), materials, Size2i(columns, columns) * CELL);
		Ref<Image> albedo_image;
		Ref<Image> emission_image;
		if (images.size() > RSE::BAKE_CHANNEL_EMISSION) {
			albedo_image = images[RSE::BAKE_CHANNEL_ALBEDO_ALPHA];
			emission_image = images[RSE::BAKE_CHANNEL_EMISSION];
		}

		cell = 0;
		for (uint32_t r = begin; r < end; r++) {
			ProbeGIShadedSurface shaded;
			shaded.material_hash = p_requests[r].material_hash;
			shaded.mesh_hash = p_requests[r].mesh_hash;
			shaded.stride = strides[r - begin];
			LocalVector<uint16_t> emission_samples;
			bool glows = false;
			if (albedo_image.is_valid() && emission_image.is_valid()) {
				for (int i = 0; i < samples[r - begin]; i++, cell++) {
					const Vector2i origin = Vector2i(cell % columns, cell / columns) * CELL;
					Color albedo(0, 0, 0, 0);
					Color emission(0, 0, 0);
					int covered = 0;
					// Only the pixels whose centre is well inside the triangle.
					for (int y = 0; y < CELL - 1; y++) {
						for (int x = 0; x + y < CELL - 1; x++) {
							const Color c = albedo_image->get_pixel(origin.x + x, origin.y + y);
							if (c.a > 0.0f) {
								albedo += c;
								emission += emission_image->get_pixel(origin.x + x, origin.y + y);
								covered++;
							}
						}
					}
					if (covered > 0) {
						albedo /= covered;
						albedo.a = 1.0;
						emission /= covered;
					}
					shaded.albedo.push_back(albedo.to_rgba32());
					for (int c = 0; c < 3; c++) {
						emission_samples.push_back(Math::make_half_float(emission[c]));
						glows = glows || emission_samples[emission_samples.size() - 1] != 0;
					}
				}
				if (glows) {
					shaded.emission = emission_samples;
				}
			}
			r_cache.insert(p_requests[r].key, shaded);
		}
		begin = end;
	}
}

struct GeometrySink {
	AABB bounds;
	PackedVector3Array triangles;
	PackedColorArray albedo;
	PackedColorArray emission;
	PackedByteArray flags;
	// Decoding a material's albedo texture is the slow part of a rebuild: once per material, not per instance. The
	// Ref<> in the caller (mesh, instance, override) keeps every key alive for the whole rebuild.
	HashMap<const Material *, SurfaceLook> looks;
	const ProbeGIAlbedoImage::Cache *kept_images = nullptr; // Of the last rebuild.
	ProbeGIAlbedoImage::Cache images;
	HashMap<const Mesh *, LocalVector<SurfaceData>> surfaces;

	// Triangles waiting for the colour their shader material gives them, by the surface they came from.
	struct ShadedTriangle {
		int triangle = 0; // In the output arrays.
		int source = 0; // In the mesh surface.
	};
	bool render_shaders = true;
	HashMap<ProbeGIShadedSurface::Key, LocalVector<ShadedTriangle>> shaded_triangles;
	LocalVector<ShadeRequest> requests;

	Ref<Image> albedo_image_for(const Ref<BaseMaterial3D> &p_material) {
		const Ref<Texture2D> texture = p_material.is_valid() ? p_material->get_texture(BaseMaterial3D::TEXTURE_ALBEDO) : Ref<Texture2D>();
		if (texture.is_null()) {
			return Ref<Image>();
		}
		ProbeGIAlbedoImage image;
		// The renderer only knows an atlas as a whole, not the part of it this shows.
		if (!Object::cast_to<AtlasTexture>(texture.ptr())) {
			image.material_hash = RS::get_singleton()->material_get_content_hash(p_material->get_rid());
		}
		const ProbeGIAlbedoImage::Cache::ConstIterator kept = kept_images->find(p_material->get_instance_id());
		if (kept && kept->value.material_hash == image.material_hash) {
			image.image = kept->value.image;
		} else {
			image.image = SurfaceLook::make_albedo_image(texture);
		}
		images.insert(p_material->get_instance_id(), image);
		return image.image;
	}

	const SurfaceLook &look_for(const Ref<Material> &p_material) {
		const Material *key = p_material.ptr();
		HashMap<const Material *, SurfaceLook>::Iterator e = looks.find(key);
		if (!e) {
			e = looks.insert(key, SurfaceLook(p_material));
			e->value.albedo_image = albedo_image_for(p_material);
		}
		return e->value;
	}

	const LocalVector<SurfaceData> &surfaces_for(const Ref<Mesh> &p_mesh) {
		HashMap<const Mesh *, LocalVector<SurfaceData>>::Iterator e = surfaces.find(p_mesh.ptr());
		if (e) {
			return e->value;
		}
		LocalVector<SurfaceData> list;
		list.resize(p_mesh->get_surface_count());
		for (int s = 0; s < p_mesh->get_surface_count(); s++) {
			if (p_mesh->surface_get_primitive_type(s) != Mesh::PRIMITIVE_TRIANGLES) {
				continue;
			}
			const Array arrays = p_mesh->surface_get_arrays(s);
			list[s].arrays = arrays;
			list[s].format = p_mesh->surface_get_format(s);
			list[s].verts = arrays[Mesh::ARRAY_VERTEX];
			list[s].indices = arrays[Mesh::ARRAY_INDEX];
			list[s].uvs = arrays[Mesh::ARRAY_TEX_UV];
			list[s].triangles = !list[s].verts.is_empty();
		}
		return surfaces.insert(p_mesh.ptr(), list)->value;
	}

	void add_mesh(const Ref<Mesh> &p_mesh, const Transform3D &p_xform, const MeshInstance3D *p_instance, const Ref<Material> &p_override) {
		const LocalVector<SurfaceData> &list = surfaces_for(p_mesh);
		for (uint32_t s = 0; s < list.size(); s++) {
			const SurfaceData &surface = list[s];
			if (!surface.triangles) {
				continue;
			}
			const PackedVector3Array &verts = surface.verts;
			const PackedInt32Array &indices = surface.indices;
			const PackedVector2Array &uvs = surface.uvs;
			const Ref<Material> material = p_instance ? p_instance->get_active_material(int(s)) : (p_override.is_valid() ? p_override : p_mesh->surface_get_material(int(s)));
			const SurfaceLook &look = look_for(material);
			if (look.see_through) {
				continue;
			}
			LocalVector<ShadedTriangle> *waiting = nullptr;
			ProbeGIShadedSurface::Key key;
			if (look.shaded && render_shaders) {
				key.mesh = p_mesh->get_instance_id();
				key.material = material->get_instance_id();
				key.surface = int(s);
			}
			const int tri_count = indices.is_empty() ? verts.size() / 3 : indices.size() / 3;
			for (int t = 0; t < tri_count; t++) {
				int idx[3];
				for (int k = 0; k < 3; k++) {
					idx[k] = indices.is_empty() ? t * 3 + k : indices[t * 3 + k];
				}
				const Vector3 a = p_xform.xform(verts[idx[0]]);
				const Vector3 b = p_xform.xform(verts[idx[1]]);
				const Vector3 c = p_xform.xform(verts[idx[2]]);
				AABB tri_box(a, Vector3());
				tri_box.expand_to(b);
				tri_box.expand_to(c);
				if (!bounds.intersects_inclusive(tri_box)) {
					continue;
				}
				triangles.push_back(a);
				triangles.push_back(b);
				triangles.push_back(c);
				Vector2 uv;
				if (uvs.size() == verts.size()) {
					uv = (uvs[idx[0]] + uvs[idx[1]] + uvs[idx[2]]) / 3.0;
				}
				if (look.shaded && render_shaders) {
					if (!waiting) {
						HashMap<ProbeGIShadedSurface::Key, LocalVector<ShadedTriangle>>::Iterator e = shaded_triangles.find(key);
						if (!e) {
							e = shaded_triangles.insert(key, LocalVector<ShadedTriangle>());
							requests.push_back({ key, RS::get_singleton()->material_get_content_hash(material->get_rid()), hash_surface(surface), material, &surface });
						}
						waiting = &e->value;
					}
					waiting->push_back({ int(albedo.size()), t });
				}
				albedo.push_back(look.albedo_at(uv));
				emission.push_back(look.emission);
				flags.push_back(look.two_sided ? 1 : 0);
			}
		}
	}

	// Replaces the guessed colour of shader materials with the real one. `r_cache` ends up with the surfaces in use. Returns how
	// many had to be rendered.
	int shade(ProbeGIShadedSurface::Cache &r_cache) {
		ProbeGIShadedSurface::Cache used;
		LocalVector<ShadeRequest> missing;
		for (const ShadeRequest &request : requests) {
			ProbeGIShadedSurface::Cache::Iterator e = r_cache.find(request.key);
			if (e && e->value.material_hash == request.material_hash && e->value.mesh_hash == request.mesh_hash) {
				used.insert(request.key, e->value);
			} else {
				missing.push_back(request);
			}
		}
		render_shaded_surfaces(missing, used);
		r_cache = used;

		Color *albedo_ptr = albedo.ptrw();
		Color *emission_ptr = emission.ptrw();
		for (const KeyValue<ProbeGIShadedSurface::Key, LocalVector<ShadedTriangle>> &E : shaded_triangles) {
			const ProbeGIShadedSurface &shaded = r_cache[E.key];
			for (const ShadedTriangle &triangle : E.value) {
				const uint32_t sample = triangle.source / shaded.stride;
				if (sample < shaded.albedo.size() && (shaded.albedo[sample] & 0xFF) != 0) {
					albedo_ptr[triangle.triangle] = SurfaceLook::clamp_albedo(Color::hex(shaded.albedo[sample]));
					emission_ptr[triangle.triangle] = shaded.get_emission(sample);
				}
			}
		}
		return missing.size();
	}
};

void collect_geometry(Node *p_node, GeometrySink &r_sink) {
	MeshInstance3D *mi = Object::cast_to<MeshInstance3D>(p_node);
	if (mi && mi->is_visible_in_tree() && mi->get_gi_mode() == GeometryInstance3D::GI_MODE_STATIC && mi->get_mesh().is_valid()) {
		const Transform3D xform = mi->get_global_transform();
		if (r_sink.bounds.intersects(xform.xform(mi->get_mesh()->get_aabb()))) {
			r_sink.add_mesh(mi->get_mesh(), xform, mi, Ref<Material>());
		}
	}
	MultiMeshInstance3D *mmi = Object::cast_to<MultiMeshInstance3D>(p_node);
	if (mmi && mmi->is_visible_in_tree() && mmi->get_gi_mode() == GeometryInstance3D::GI_MODE_STATIC && mmi->get_multimesh().is_valid()) {
		Ref<MultiMesh> mm = mmi->get_multimesh();
		Ref<Mesh> mesh = mm->get_mesh();
		if (mesh.is_valid() && mm->get_transform_format() == MultiMesh::TRANSFORM_3D) {
			const Transform3D base = mmi->get_global_transform();
			const Ref<Material> override_material = mmi->get_material_override();
			const int count = mm->get_visible_instance_count() < 0 ? mm->get_instance_count() : mm->get_visible_instance_count();
			for (int i = 0; i < count; i++) {
				const Transform3D xform = base * mm->get_instance_transform(i);
				if (r_sink.bounds.intersects(xform.xform(mesh->get_aabb()))) {
					r_sink.add_mesh(mesh, xform, nullptr, override_material);
				}
			}
		}
	}
	for (int i = 0; i < p_node->get_child_count(); i++) {
		collect_geometry(p_node->get_child(i), r_sink);
	}
}

template <typename T>
void forget_untracked(T &r_cache) {
	typename T::Iterator E = r_cache.begin();
	while (E) {
		const typename T::Iterator current = E;
		++E;
		if (current->value.material_hash == 0) {
			r_cache.remove(current);
		}
	}
}

} // namespace

Color ProbeGIShadedSurface::get_emission(uint32_t p_sample) const {
	if (emission.is_empty()) {
		return Color(0, 0, 0);
	}
	const uint16_t *e = &emission[p_sample * 3];
	return Color(Math::half_to_float(e[0]), Math::half_to_float(e[1]), Math::half_to_float(e[2]));
}

void ProbeGIVolume::_push_params() {
	RS::get_singleton()->probe_gi_volume_set_params(volume, params);
}

void ProbeGIVolume::_push_transform() {
	RS::get_singleton()->probe_gi_volume_set_transform(volume, get_global_transform());
}

AABB ProbeGIVolume::get_aabb() const {
	return AABB(-params.size * 0.5, params.size);
}

void ProbeGIVolume::rebuild_geometry() {
	// Materials that change without anyone being told (a viewport texture) are read again, but only when asked: a volume that
	// moves would wait for the GPU twice a second.
	forget_untracked(shaded_surfaces);
	forget_untracked(albedo_images);
	_collect_geometry();
}

void ProbeGIVolume::_collect_geometry() {
	geometry_dirty = false;
	if (!is_inside_tree()) {
		return;
	}
	if (custom_geometry) {
		const Transform3D xform = get_global_transform();
		PackedVector3Array world_triangles = custom_triangles;
		Vector3 *w = world_triangles.ptrw();
		for (int i = 0; i < world_triangles.size(); i++) {
			w[i] = xform.xform(w[i]);
		}
		triangle_count = custom_albedo.size();
		RS::get_singleton()->probe_gi_volume_set_geometry(volume, world_triangles, custom_albedo, custom_emission, custom_two_sided);
		refresh_lights();
		return;
	}
	Node *root = has_node(scene_root) ? get_node(scene_root) : nullptr;
	GeometrySink sink;
	sink.kept_images = &albedo_images;
	sink.bounds = get_global_transform().xform(get_aabb()).grow(0.01 + geometry_margin);
	// With hardware ray tracing the renderer reads the colours itself, and this geometry is only a stand-in.
	const RenderingDevice *rd = RD::get_singleton();
	sink.render_shaders = !(rd && rd->has_feature(RD::SUPPORTS_RAY_QUERY) && GLOBAL_GET("rendering/ray_tracing/enabled"));
	if (root) {
		collect_geometry(root, sink);
	}
	rendered_surface_count = sink.shade(shaded_surfaces);
	albedo_images = sink.images;
	triangle_count = sink.albedo.size();
	RS::get_singleton()->probe_gi_volume_set_geometry(volume, sink.triangles, sink.albedo, sink.emission, sink.flags);
	refresh_lights();
}

void ProbeGIVolume::set_custom_geometry(const PackedVector3Array &p_triangles, const PackedColorArray &p_albedo, const PackedColorArray &p_emission, const PackedByteArray &p_two_sided) {
	const int count = p_triangles.size() / 3;
	ERR_FAIL_COND_MSG(p_triangles.size() % 3 != 0, "Custom probe GI geometry needs three vertices per triangle.");
	ERR_FAIL_COND_MSG(p_albedo.size() != count, "Custom probe GI geometry needs one albedo per triangle.");
	ERR_FAIL_COND_MSG(!p_emission.is_empty() && p_emission.size() != count, "Custom probe GI geometry needs one emission per triangle, or none.");
	ERR_FAIL_COND_MSG(!p_two_sided.is_empty() && p_two_sided.size() != count, "Custom probe GI geometry needs one two-sided flag per triangle, or none.");
	custom_geometry = true;
	custom_triangles = p_triangles;
	custom_albedo = p_albedo;
	custom_emission = p_emission;
	if (custom_emission.is_empty()) {
		custom_emission.resize(count);
		custom_emission.fill(Color(0, 0, 0));
	}
	custom_two_sided = p_two_sided;
	if (custom_two_sided.is_empty()) {
		custom_two_sided.resize(count);
		custom_two_sided.fill(0);
	} else {
		uint8_t *flags = custom_two_sided.ptrw();
		for (int i = 0; i < count; i++) {
			flags[i] = flags[i] ? 1 : 0;
		}
	}
	rebuild_geometry();
}

void ProbeGIVolume::clear_custom_geometry() {
	if (!custom_geometry) {
		return;
	}
	custom_geometry = false;
	custom_triangles.clear();
	custom_albedo.clear();
	custom_emission.clear();
	custom_two_sided.clear();
	_queue_rebuild();
}

bool ProbeGIVolume::has_custom_geometry() const {
	return custom_geometry;
}

void ProbeGIVolume::set_custom_lights(const TypedArray<Light3D> &p_lights) {
	custom_lights = true;
	lights.clear();
	for (int i = 0; i < p_lights.size(); i++) {
		const Light3D *light = Object::cast_to<Light3D>(p_lights[i]);
		if (light) {
			lights.push_back(light->get_instance_id());
		}
	}
	if (is_inside_tree()) {
		_update_lights();
	}
}

void ProbeGIVolume::clear_custom_lights() {
	if (custom_lights) {
		custom_lights = false;
		refresh_lights();
	}
}

bool ProbeGIVolume::has_custom_lights() const {
	return custom_lights;
}

void ProbeGIVolume::set_force_light_shadows(bool p_force) {
	force_light_shadows = p_force;
	if (is_inside_tree()) {
		_update_lights();
	}
}

bool ProbeGIVolume::is_force_light_shadows() const {
	return force_light_shadows;
}

int ProbeGIVolume::get_light_count() const {
	return light_count;
}

void ProbeGIVolume::reset() {
	RS::get_singleton()->probe_gi_volume_reset(volume);
}

void ProbeGIVolume::_collect_lights(Node *p_node) {
	if (Object::cast_to<DirectionalLight3D>(p_node) || Object::cast_to<OmniLight3D>(p_node) || Object::cast_to<SpotLight3D>(p_node)) {
		lights.push_back(p_node->get_instance_id());
	}
	for (int i = 0; i < p_node->get_child_count(); i++) {
		_collect_lights(p_node->get_child(i));
	}
}

void ProbeGIVolume::refresh_lights() {
	light_refresh_timer = 0.0;
	if (custom_lights) {
		if (is_inside_tree()) {
			_update_lights();
		}
		return;
	}
	lights.clear();
	if (!is_inside_tree()) {
		return;
	}
	Node *root = has_node(scene_root) ? get_node(scene_root) : nullptr;
	if (root) {
		_collect_lights(root);
	}
	_update_lights();
}

void ProbeGIVolume::_update_lights() {
	const AABB bounds = get_global_transform().xform(get_aabb());
	PackedFloat32Array packed;
	for (const ObjectID &id : lights) {
		Light3D *light = ObjectDB::get_instance<Light3D>(id);
		if (!light || !light->is_inside_tree() || !light->is_visible_in_tree() || light->get_bake_mode() == Light3D::BAKE_DISABLED) {
			continue;
		}
		const float energy = light->get_param(Light3D::PARAM_ENERGY) * light->get_param(Light3D::PARAM_INDIRECT_ENERGY);
		if (energy <= 0.0) {
			continue;
		}
		const Transform3D xform = light->get_global_transform();
		const Vector3 dir = -xform.basis.get_column(2).normalized();
		const Color color = light->get_color().srgb_to_linear() * energy;
		float type = 0.0;
		float range = 0.0;
		float spot_cos = 0.0;
		float spot_attenuation = 0.0;
		if (Object::cast_to<OmniLight3D>(light) || Object::cast_to<SpotLight3D>(light)) {
			range = light->get_param(Light3D::PARAM_RANGE);
			if (!bounds.grow(range).has_point(xform.origin)) {
				continue; // Cannot reach the volume.
			}
			type = 1.0;
			if (Object::cast_to<SpotLight3D>(light)) {
				type = 2.0;
				spot_cos = Math::cos(Math::deg_to_rad(light->get_param(Light3D::PARAM_SPOT_ANGLE)));
				spot_attenuation = light->get_param(Light3D::PARAM_SPOT_ATTENUATION);
			}
		}
		const float entry[16] = {
			(float)xform.origin.x, (float)xform.origin.y, (float)xform.origin.z, type,
			(float)dir.x, (float)dir.y, (float)dir.z, range,
			color.r, color.g, color.b, light->get_param(Light3D::PARAM_ATTENUATION),
			spot_cos, spot_attenuation, (force_light_shadows || light->has_shadow()) ? 1.0f : 0.0f, 0.0f
		};
		for (float f : entry) {
			packed.push_back(f);
		}
	}
	light_count = packed.size() / 16;
	RS::get_singleton()->probe_gi_volume_set_lights(volume, packed);
}

void ProbeGIVolume::_queue_rebuild() {
	geometry_dirty = true;
}

void ProbeGIVolume::_notification(int p_what) {
	switch (p_what) {
		case NOTIFICATION_ENTER_TREE: {
			_push_transform();
			params.enabled = is_visible_in_tree();
			_push_params();
			set_process_internal(true);
		} break;
		case NOTIFICATION_ENTER_WORLD: {
			params.scenario = get_world_3d()->get_scenario();
			_push_params();
		} break;
		case NOTIFICATION_READY: {
			_queue_rebuild();
			rebuild_delay_frames = 3; // Scenes often finish dressing and swapping materials in the frames after ready.
		} break;
		case NOTIFICATION_EXIT_TREE: {
			params.enabled = false;
			_push_params();
			set_process_internal(false);
		} break;
		case NOTIFICATION_VISIBILITY_CHANGED: {
			params.enabled = is_inside_tree() && is_visible_in_tree();
			_push_params();
		} break;
		case NOTIFICATION_TRANSFORM_CHANGED: {
			_push_transform();
			_queue_rebuild();
		} break;
		case NOTIFICATION_INTERNAL_PROCESS: {
			if (debug_draw_probes) {
				debug_timer += get_process_delta_time();
				if (debug_timer > 0.25) {
					debug_timer = 0.0;
					_update_debug_probes();
				}
			}
			if (rebuild_cooldown > 0.0) {
				rebuild_cooldown -= get_process_delta_time();
			}
			if (rebuild_delay_frames > 0) {
				rebuild_delay_frames--;
			} else if (geometry_dirty && rebuild_cooldown <= 0.0) {
				// A moving volume would otherwise collect and upload its geometry every frame.
				_collect_geometry();
				rebuild_cooldown = REBUILD_INTERVAL;
			}
			if (lights_follow) {
				light_refresh_timer += get_process_delta_time();
				if (light_refresh_timer > 1.0) {
					refresh_lights(); // New or removed lights.
				} else {
					_update_lights(); // Moved, dimmed or switched lights.
				}
			}
		} break;
	}
}

#define PARAM_SETGET(m_type, m_name, m_field) \
	void ProbeGIVolume::set_##m_name(m_type p_value) { \
		params.m_field = p_value; \
		if (volume.is_valid()) { \
			_push_params(); \
		} \
	}

PARAM_SETGET(float, energy, energy)
PARAM_SETGET(float, normal_bias, normal_bias)
PARAM_SETGET(float, view_bias, view_bias)
PARAM_SETGET(int, rays_per_probe, rays_per_probe)
PARAM_SETGET(int, probes_per_frame, probes_per_frame)
PARAM_SETGET(float, hysteresis, hysteresis)
PARAM_SETGET(float, bounce, bounce)
PARAM_SETGET(float, blend_distance, blend_distance)
PARAM_SETGET(float, specular_energy, specular_energy)
PARAM_SETGET(float, specular_roughness_start, specular_roughness_start)
PARAM_SETGET(float, sky_energy, sky_energy)

#undef PARAM_SETGET

void ProbeGIVolume::set_size(const Vector3 &p_size) {
	params.size = p_size.maxf(0.01);
	_push_params();
	_queue_rebuild();
	update_gizmos();
}

void ProbeGIVolume::set_probe_counts(const Vector3i &p_counts) {
	params.probe_counts = RenderingServerTypes::ProbeGIVolumeParams::fit_probe_counts(p_counts);
	_push_params();
	update_gizmos();
}

void ProbeGIVolume::set_geometry_margin(float p_margin) {
	geometry_margin = MAX(p_margin, 0.0f);
	_queue_rebuild();
}

float ProbeGIVolume::get_geometry_margin() const {
	return geometry_margin;
}

Vector3 ProbeGIVolume::get_size() const {
	return params.size;
}
Vector3i ProbeGIVolume::get_probe_counts() const {
	return params.probe_counts;
}
float ProbeGIVolume::get_energy() const {
	return params.energy;
}
float ProbeGIVolume::get_normal_bias() const {
	return params.normal_bias;
}
float ProbeGIVolume::get_view_bias() const {
	return params.view_bias;
}
int ProbeGIVolume::get_rays_per_probe() const {
	return params.rays_per_probe;
}
int ProbeGIVolume::get_probes_per_frame() const {
	return params.probes_per_frame;
}
float ProbeGIVolume::get_hysteresis() const {
	return params.hysteresis;
}
float ProbeGIVolume::get_bounce() const {
	return params.bounce;
}
float ProbeGIVolume::get_blend_distance() const {
	return params.blend_distance;
}
float ProbeGIVolume::get_specular_energy() const {
	return params.specular_energy;
}
float ProbeGIVolume::get_specular_roughness_start() const {
	return params.specular_roughness_start;
}
float ProbeGIVolume::get_sky_energy() const {
	return params.sky_energy;
}

void ProbeGIVolume::set_scene_root(const NodePath &p_path) {
	scene_root = p_path;
	_queue_rebuild();
}

NodePath ProbeGIVolume::get_scene_root() const {
	return scene_root;
}

void ProbeGIVolume::set_lights_follow(bool p_follow) {
	lights_follow = p_follow;
}

bool ProbeGIVolume::is_lights_follow() const {
	return lights_follow;
}

int ProbeGIVolume::get_triangle_count() const {
	return triangle_count;
}

int ProbeGIVolume::get_rendered_surface_count() const {
	return rendered_surface_count;
}

int ProbeGIVolume::get_probe_count() const {
	return params.probe_counts.x * params.probe_counts.y * params.probe_counts.z;
}

Vector3 ProbeGIVolume::get_probe_position(int p_index) const {
	ERR_FAIL_INDEX_V(p_index, get_probe_count(), Vector3());
	const Vector3i c = params.probe_counts;
	const Vector3i coord(p_index % c.x, (p_index / c.x) % c.y, p_index / (c.x * c.y));
	const Vector3 spacing = params.size / Vector3(c - Vector3i(1, 1, 1));
	Vector3 pos = get_global_transform().xform(-params.size * 0.5 + Vector3(coord) * spacing);
	Ref<Image> offsets = RS::get_singleton()->probe_gi_volume_get_offsets_image(volume);
	if (offsets.is_valid() && offsets->get_width() == c.x * c.z && offsets->get_height() == c.y) {
		const Color o = offsets->get_pixel(coord.x + coord.z * c.x, coord.y);
		pos += Vector3(o.r, o.g, o.b);
	}
	return pos;
}

void ProbeGIVolume::set_debug_draw_probes(bool p_enable) {
	debug_draw_probes = p_enable;
	if (!p_enable && debug_instance) {
		debug_instance->queue_free();
		debug_instance = nullptr;
	}
	debug_timer = 1.0;
}

bool ProbeGIVolume::is_debug_draw_probes() const {
	return debug_draw_probes;
}

void ProbeGIVolume::_update_debug_probes() {
	const Vector3i c = params.probe_counts;
	Ref<Image> irradiance = get_irradiance_image();
	Ref<Image> offsets = RS::get_singleton()->probe_gi_volume_get_offsets_image(volume);
	if (irradiance.is_null() || offsets.is_null() || offsets->get_width() != c.x * c.z || offsets->get_height() != c.y) {
		return;
	}
	if (!debug_instance) {
		debug_instance = memnew(MultiMeshInstance3D);
		debug_instance->set_cast_shadows_setting(GeometryInstance3D::SHADOW_CASTING_SETTING_OFF);
		debug_instance->set_gi_mode(GeometryInstance3D::GI_MODE_DISABLED);
		Ref<MultiMesh> mm;
		mm.instantiate();
		mm->set_transform_format(MultiMesh::TRANSFORM_3D);
		mm->set_use_colors(true);
		Ref<SphereMesh> sphere;
		sphere.instantiate();
		const Vector3 spacing = params.size / Vector3(c - Vector3i(1, 1, 1));
		const float r = MIN(spacing.x, MIN(spacing.y, spacing.z)) * 0.08;
		sphere->set_radius(r);
		sphere->set_height(r * 2.0);
		sphere->set_radial_segments(12);
		sphere->set_rings(6);
		Ref<StandardMaterial3D> m;
		m.instantiate();
		m->set_shading_mode(BaseMaterial3D::SHADING_MODE_UNSHADED);
		m->set_flag(BaseMaterial3D::FLAG_ALBEDO_FROM_VERTEX_COLOR, true);
		sphere->surface_set_material(0, m);
		mm->set_mesh(sphere);
		debug_instance->set_multimesh(mm);
		add_child(debug_instance, false, INTERNAL_MODE_FRONT);
	}
	Ref<MultiMesh> mm = debug_instance->get_multimesh();
	const int count = get_probe_count();
	if (mm->get_instance_count() != count) {
		mm->set_instance_count(count);
	}
	const Vector3 spacing = params.size / Vector3(c - Vector3i(1, 1, 1));
	const Vector3 dirs[6] = { Vector3(1, 0, 0), Vector3(-1, 0, 0), Vector3(0, 1, 0), Vector3(0, -1, 0), Vector3(0, 0, 1), Vector3(0, 0, -1) };
	const Transform3D inv = get_global_transform().affine_inverse();
	for (int i = 0; i < count; i++) {
		const Vector3i coord(i % c.x, (i / c.x) % c.y, i / (c.x * c.y));
		const Vector2i tile(coord.x + coord.z * c.x, coord.y);
		const Color o = offsets->get_pixelv(tile);
		const Vector3 local = -params.size * 0.5 + Vector3(coord) * spacing + inv.basis.xform(Vector3(o.r, o.g, o.b));
		mm->set_instance_transform(i, Transform3D(Basis(), local));
		Color sum;
		float alpha = 0.0;
		for (const Vector3 &d : dirs) {
			const Vector2 oct = vec3_to_oct(d);
			const Color px = irradiance->get_pixelv(tile * 8 + Vector2i(1, 1) + Vector2i(CLAMP(int(oct.x * 6.0), 0, 5), CLAMP(int(oct.y * 6.0), 0, 5)));
			sum += px / 6.0;
			alpha = px.a;
		}
		// Unshaded spheres show the irradiance through the tonemapper, the way a surface would.
		mm->set_instance_color(i, alpha < 0.75 ? Color(1, 0, 1) : Color(sum.r, sum.g, sum.b).linear_to_srgb());
	}
}

Ref<Image> ProbeGIVolume::get_irradiance_image() const {
	return RS::get_singleton()->probe_gi_volume_get_irradiance_image(volume);
}

Color ProbeGIVolume::get_probe_irradiance(int p_index, const Vector3 &p_direction) const {
	ERR_FAIL_INDEX_V(p_index, get_probe_count(), Color());
	Ref<Image> img = get_irradiance_image();
	ERR_FAIL_COND_V(img.is_null(), Color());
	const Vector3i c = params.probe_counts;
	const Vector3i coord(p_index % c.x, (p_index / c.x) % c.y, p_index / (c.x * c.y));
	const Vector2i tile(coord.x + coord.z * c.x, coord.y);
	const Vector2 oct = vec3_to_oct(p_direction.normalized());
	const Vector2i px = tile * 8 + Vector2i(1, 1) + Vector2i(CLAMP(int(oct.x * 6.0), 0, 5), CLAMP(int(oct.y * 6.0), 0, 5));
	if (px.x >= img->get_width() || px.y >= img->get_height()) {
		return Color();
	}
	return img->get_pixelv(px);
}

PackedStringArray ProbeGIVolume::get_configuration_warnings() const {
	PackedStringArray warnings = Node3D::get_configuration_warnings();
	if (OS::get_singleton()->get_current_rendering_method() != "forward_plus") {
		warnings.push_back(RTR("ProbeGIVolume only works with the Forward+ renderer."));
	}
	return warnings;
}

void ProbeGIVolume::_bind_methods() {
	ClassDB::bind_method(D_METHOD("set_size", "size"), &ProbeGIVolume::set_size);
	ClassDB::bind_method(D_METHOD("get_size"), &ProbeGIVolume::get_size);
	ClassDB::bind_method(D_METHOD("set_probe_counts", "counts"), &ProbeGIVolume::set_probe_counts);
	ClassDB::bind_method(D_METHOD("get_probe_counts"), &ProbeGIVolume::get_probe_counts);
	ClassDB::bind_method(D_METHOD("set_geometry_margin", "margin"), &ProbeGIVolume::set_geometry_margin);
	ClassDB::bind_method(D_METHOD("get_geometry_margin"), &ProbeGIVolume::get_geometry_margin);
	ClassDB::bind_method(D_METHOD("set_energy", "energy"), &ProbeGIVolume::set_energy);
	ClassDB::bind_method(D_METHOD("get_energy"), &ProbeGIVolume::get_energy);
	ClassDB::bind_method(D_METHOD("set_normal_bias", "bias"), &ProbeGIVolume::set_normal_bias);
	ClassDB::bind_method(D_METHOD("get_normal_bias"), &ProbeGIVolume::get_normal_bias);
	ClassDB::bind_method(D_METHOD("set_view_bias", "bias"), &ProbeGIVolume::set_view_bias);
	ClassDB::bind_method(D_METHOD("get_view_bias"), &ProbeGIVolume::get_view_bias);
	ClassDB::bind_method(D_METHOD("set_rays_per_probe", "rays"), &ProbeGIVolume::set_rays_per_probe);
	ClassDB::bind_method(D_METHOD("get_rays_per_probe"), &ProbeGIVolume::get_rays_per_probe);
	ClassDB::bind_method(D_METHOD("set_probes_per_frame", "count"), &ProbeGIVolume::set_probes_per_frame);
	ClassDB::bind_method(D_METHOD("get_probes_per_frame"), &ProbeGIVolume::get_probes_per_frame);
	ClassDB::bind_method(D_METHOD("set_hysteresis", "hysteresis"), &ProbeGIVolume::set_hysteresis);
	ClassDB::bind_method(D_METHOD("get_hysteresis"), &ProbeGIVolume::get_hysteresis);
	ClassDB::bind_method(D_METHOD("set_bounce", "bounce"), &ProbeGIVolume::set_bounce);
	ClassDB::bind_method(D_METHOD("get_bounce"), &ProbeGIVolume::get_bounce);
	ClassDB::bind_method(D_METHOD("set_blend_distance", "distance"), &ProbeGIVolume::set_blend_distance);
	ClassDB::bind_method(D_METHOD("get_blend_distance"), &ProbeGIVolume::get_blend_distance);
	ClassDB::bind_method(D_METHOD("set_specular_energy", "energy"), &ProbeGIVolume::set_specular_energy);
	ClassDB::bind_method(D_METHOD("get_specular_energy"), &ProbeGIVolume::get_specular_energy);
	ClassDB::bind_method(D_METHOD("set_specular_roughness_start", "roughness"), &ProbeGIVolume::set_specular_roughness_start);
	ClassDB::bind_method(D_METHOD("get_specular_roughness_start"), &ProbeGIVolume::get_specular_roughness_start);
	ClassDB::bind_method(D_METHOD("set_sky_energy", "energy"), &ProbeGIVolume::set_sky_energy);
	ClassDB::bind_method(D_METHOD("get_sky_energy"), &ProbeGIVolume::get_sky_energy);
	ClassDB::bind_method(D_METHOD("set_scene_root", "path"), &ProbeGIVolume::set_scene_root);
	ClassDB::bind_method(D_METHOD("get_scene_root"), &ProbeGIVolume::get_scene_root);
	ClassDB::bind_method(D_METHOD("set_lights_follow", "follow"), &ProbeGIVolume::set_lights_follow);
	ClassDB::bind_method(D_METHOD("is_lights_follow"), &ProbeGIVolume::is_lights_follow);

	ClassDB::bind_method(D_METHOD("set_debug_draw_probes", "enable"), &ProbeGIVolume::set_debug_draw_probes);
	ClassDB::bind_method(D_METHOD("is_debug_draw_probes"), &ProbeGIVolume::is_debug_draw_probes);

	ClassDB::bind_method(D_METHOD("rebuild_geometry"), &ProbeGIVolume::rebuild_geometry);
	ClassDB::bind_method(D_METHOD("reset"), &ProbeGIVolume::reset);
	ClassDB::bind_method(D_METHOD("refresh_lights"), &ProbeGIVolume::refresh_lights);
	ClassDB::bind_method(D_METHOD("set_custom_geometry", "triangles", "albedo", "emission", "two_sided"), &ProbeGIVolume::set_custom_geometry, DEFVAL(PackedColorArray()), DEFVAL(PackedByteArray()));
	ClassDB::bind_method(D_METHOD("clear_custom_geometry"), &ProbeGIVolume::clear_custom_geometry);
	ClassDB::bind_method(D_METHOD("has_custom_geometry"), &ProbeGIVolume::has_custom_geometry);
	ClassDB::bind_method(D_METHOD("set_custom_lights", "lights"), &ProbeGIVolume::set_custom_lights);
	ClassDB::bind_method(D_METHOD("clear_custom_lights"), &ProbeGIVolume::clear_custom_lights);
	ClassDB::bind_method(D_METHOD("has_custom_lights"), &ProbeGIVolume::has_custom_lights);
	ClassDB::bind_method(D_METHOD("set_force_light_shadows", "force"), &ProbeGIVolume::set_force_light_shadows);
	ClassDB::bind_method(D_METHOD("is_force_light_shadows"), &ProbeGIVolume::is_force_light_shadows);
	ClassDB::bind_method(D_METHOD("get_light_count"), &ProbeGIVolume::get_light_count);
	ClassDB::bind_method(D_METHOD("get_triangle_count"), &ProbeGIVolume::get_triangle_count);
	ClassDB::bind_method(D_METHOD("get_rendered_surface_count"), &ProbeGIVolume::get_rendered_surface_count);
	ClassDB::bind_method(D_METHOD("get_probe_count"), &ProbeGIVolume::get_probe_count);
	ClassDB::bind_method(D_METHOD("get_probe_position", "index"), &ProbeGIVolume::get_probe_position);
	ClassDB::bind_method(D_METHOD("get_irradiance_image"), &ProbeGIVolume::get_irradiance_image);
	ClassDB::bind_method(D_METHOD("get_probe_irradiance", "index", "direction"), &ProbeGIVolume::get_probe_irradiance);

	ADD_PROPERTY(PropertyInfo(Variant::VECTOR3, "size", PROPERTY_HINT_NONE, "suffix:m"), "set_size", "get_size");
	ADD_PROPERTY(PropertyInfo(Variant::VECTOR3I, "probe_counts"), "set_probe_counts", "get_probe_counts");
	ADD_PROPERTY(PropertyInfo(Variant::NODE_PATH, "scene_root"), "set_scene_root", "get_scene_root");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "geometry_margin", PROPERTY_HINT_RANGE, "0,100,0.1,or_greater,suffix:m"), "set_geometry_margin", "get_geometry_margin");
	ADD_GROUP("Lighting", "");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "energy", PROPERTY_HINT_RANGE, "0,16,0.01,or_greater"), "set_energy", "get_energy");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "bounce", PROPERTY_HINT_RANGE, "0,1,0.01"), "set_bounce", "get_bounce");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "sky_energy", PROPERTY_HINT_RANGE, "0,4,0.01,or_greater"), "set_sky_energy", "get_sky_energy");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "specular_energy", PROPERTY_HINT_RANGE, "0,4,0.01"), "set_specular_energy", "get_specular_energy");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "specular_roughness_start", PROPERTY_HINT_RANGE, "0,1,0.01"), "set_specular_roughness_start", "get_specular_roughness_start");
	ADD_PROPERTY(PropertyInfo(Variant::BOOL, "lights_follow"), "set_lights_follow", "is_lights_follow");
	ADD_PROPERTY(PropertyInfo(Variant::BOOL, "force_light_shadows"), "set_force_light_shadows", "is_force_light_shadows");
	ADD_GROUP("Update", "");
	ADD_PROPERTY(PropertyInfo(Variant::INT, "rays_per_probe", PROPERTY_HINT_RANGE, "16,512,1"), "set_rays_per_probe", "get_rays_per_probe");
	ADD_PROPERTY(PropertyInfo(Variant::INT, "probes_per_frame", PROPERTY_HINT_RANGE, "0,262144,1"), "set_probes_per_frame", "get_probes_per_frame");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "hysteresis", PROPERTY_HINT_RANGE, "0,0.999,0.001"), "set_hysteresis", "get_hysteresis");
	ADD_GROUP("Sampling", "");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "normal_bias", PROPERTY_HINT_RANGE, "0,1,0.01"), "set_normal_bias", "get_normal_bias");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "view_bias", PROPERTY_HINT_RANGE, "0,1,0.01"), "set_view_bias", "get_view_bias");
	ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "blend_distance", PROPERTY_HINT_RANGE, "0,16,0.01,or_greater,suffix:m"), "set_blend_distance", "get_blend_distance");
	ADD_GROUP("Debug", "");
	ADD_PROPERTY(PropertyInfo(Variant::BOOL, "debug_draw_probes"), "set_debug_draw_probes", "is_debug_draw_probes");
}

ProbeGIVolume::ProbeGIVolume() {
	volume = RS::get_singleton()->probe_gi_volume_create();
	params.enabled = false;
	RS::get_singleton()->probe_gi_volume_set_params(volume, params);
	set_notify_transform(true);
}

ProbeGIVolume::~ProbeGIVolume() {
	ERR_FAIL_NULL(RenderingServer::get_singleton());
	RS::get_singleton()->free_rid(volume);
}
