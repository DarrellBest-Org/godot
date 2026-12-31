// The ground of `AaaTerrain`: its height maps, and where a clipmap vertex stands. For `terrain.gdshader`, and for a game's own ground
// shader (`AaaTerrain.ground_material`): give it `render_mode world_vertex_coords`, include this, and in `vertex()` call
//
//     vec2 local_xz;
//     VERTEX = terrain_vertex(VERTEX, MODEL_MATRIX, local_xz);
//
// `local_xz` is metres from the terrain node, `terrain_height(local_xz)` the ground there, `terrain_map(local_xz)` its normal and hole.
group_uniforms terrain;
uniform vec2 terrain_origin = vec2(0.0, 0.0);
uniform vec2 terrain_size = vec2(4096.0, 4096.0);
uniform vec3 node_origin = vec3(0.0);   // the terrain node's world position
uniform vec2 lattice_offset = vec2(0.0);
uniform float skirt_depth = 0.0;
uniform bool any_holes = false;   // since the terrain was made
uniform ivec2 grid_size = ivec2(32, 32);
uniform int tile_cells = 128;
uniform int patch_cells = 8;
uniform float cell_size = 1.0;
uniform vec2 camera_local_xz = vec2(0.0, 0.0);

group_uniforms maps;
uniform sampler2D page_table : filter_nearest, repeat_disable;
uniform sampler2DArray height_array : filter_nearest, repeat_disable;
uniform sampler2DArray normal_hole_array : filter_linear, repeat_disable;
uniform sampler2DArray weight_a_array : filter_linear, repeat_disable;
uniform sampler2DArray weight_b_array : filter_linear, repeat_disable;

uniform sampler2D overview_height : filter_nearest, repeat_disable;
uniform sampler2D overview_normal_hole : filter_linear, repeat_disable;
uniform sampler2D overview_weight_a : filter_linear, repeat_disable;
uniform sampler2D overview_weight_b : filter_linear, repeat_disable;
uniform int overview_cells = 256;

float bilerp_layer(int layer, vec2 cell_pos, int cells) {
	vec2 p = clamp(cell_pos, vec2(0.0), vec2(float(cells)));
	ivec2 p0 = min(ivec2(floor(p)), ivec2(cells - 1));
	ivec2 p1 = p0 + ivec2(1);
	vec2 f = p - vec2(p0);
	float h00 = texelFetch(height_array, ivec3(p0.x, p0.y, layer), 0).r;
	float h10 = texelFetch(height_array, ivec3(p1.x, p0.y, layer), 0).r;
	float h01 = texelFetch(height_array, ivec3(p0.x, p1.y, layer), 0).r;
	float h11 = texelFetch(height_array, ivec3(p1.x, p1.y, layer), 0).r;
	return mix(mix(h00, h10, f.x), mix(h01, h11, f.x), f.y);
}

float bilerp_overview(vec2 world_rel) {
	vec2 p = clamp(world_rel * float(overview_cells), vec2(0.0), vec2(float(overview_cells)));
	ivec2 p0 = min(ivec2(floor(p)), ivec2(overview_cells - 1));
	ivec2 p1 = p0 + ivec2(1);
	vec2 f = p - vec2(p0);
	float h00 = texelFetch(overview_height, ivec2(p0.x, p0.y), 0).r;
	float h10 = texelFetch(overview_height, ivec2(p1.x, p0.y), 0).r;
	float h01 = texelFetch(overview_height, ivec2(p0.x, p1.y), 0).r;
	float h11 = texelFetch(overview_height, ivec2(p1.x, p1.y), 0).r;
	return mix(mix(h00, h10, f.x), mix(h01, h11, f.x), f.y);
}

float terrain_height(vec2 xz) {
	float tile_world = float(tile_cells) * cell_size;
	vec2 rel = (xz - terrain_origin) / tile_world;
	vec2 tile_f = clamp(floor(rel), vec2(0.0), vec2(grid_size - ivec2(1)));
	ivec2 tile_ij = ivec2(tile_f);
	int slot = int(round(texelFetch(page_table, tile_ij, 0).r));
	if (slot > 0) {
		vec2 cell_pos = (rel - tile_f) * float(tile_cells);
		return bilerp_layer(slot, cell_pos, tile_cells);
	}
	vec2 world_rel = clamp((xz - terrain_origin) / terrain_size, vec2(0.0), vec2(1.0));
	return bilerp_overview(world_rel);
}

// A clipmap patch's vertex at its place on the ground. The patch's scale holds its level: x the metres between two vertices, y 1 for
// a level that morphs into the next.
vec3 terrain_vertex(vec3 world, mat4 model, out vec2 local_xz) {
	float step_m = model[0][0];
	vec2 xz = world.xz - node_origin.xz;
	vec2 grid_idx = round((xz - terrain_origin - lattice_offset) / step_m);
	vec2 parity = grid_idx - 2.0 * floor(grid_idx * 0.5);
	float patch_world = step_m * float(patch_cells);
	vec2 d_vec = abs(xz - camera_local_xz);
	float cheb = max(d_vec.x, d_vec.y);
	float m_start = 3.1 * patch_world;
	float m_end = 3.9 * patch_world;
	float alpha = clamp((cheb - m_start) / (m_end - m_start), 0.0, 1.0) * step(0.75, model[1][1]);
	vec2 morphed = xz - alpha * parity * step_m;
	local_xz = clamp(morphed, terrain_origin, terrain_origin + terrain_size);
	float h = terrain_height(local_xz);
	// The first vertices past the edge stand on it; those behind them hang down and close the gap to a neighbour drawn coarser.
	vec2 out_by = abs(xz - clamp(xz, terrain_origin, terrain_origin + terrain_size));
	if (max(out_by.x, out_by.y) > step_m * 1.001) h -= skirt_depth;
	return vec3(local_xz.x, h, local_xz.y) + node_origin;
}

// The ground's own normal (x and z, from -1 to 1) and whether it is a hole (over 0.5) at a place. In `vertex()` it is far cheaper than
// taking the normal from heights.
vec3 terrain_map(vec2 xz) {
	vec2 rel = (xz - terrain_origin) / (float(tile_cells) * cell_size);
	vec2 tile_f = clamp(floor(rel), vec2(0.0), vec2(grid_size - ivec2(1)));
	int slot = int(round(texelFetch(page_table, ivec2(tile_f), 0).r));
	vec4 nh;
	if (slot > 0) {
		vec2 tile_uv = (clamp(rel - tile_f, vec2(0.0), vec2(1.0)) * float(tile_cells) + 0.5) / float(tile_cells + 1);
		nh = textureLod(normal_hole_array, vec3(tile_uv, float(slot)), 0.0);
	} else {
		vec2 world_rel = clamp((xz - terrain_origin) / terrain_size, vec2(0.0), vec2(1.0));
		nh = textureLod(overview_normal_hole, (world_rel * float(overview_cells) + 0.5) / float(overview_cells + 1), 0.0);
	}
	return vec3(nh.rg * 2.0 - 1.0, nh.a);
}

// Whether the ground is a hole here, for `fragment()` to discard. Costs nothing until a first hole is made.
bool terrain_hole(vec2 xz) {
	return any_holes && terrain_map(xz).z > 0.5;
}
