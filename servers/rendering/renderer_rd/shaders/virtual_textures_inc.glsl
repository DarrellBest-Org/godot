// The shader compiler puts lookups of 2D textures in material shaders into these macros. When the texture is a virtual one,
// the texture that is bound is the pool with the pages of many textures, and the table tells where in there the right
// page is. See TexturePageCache.

#ifdef VIRTUAL_TEXTURES_USED

// Arguments of the current lookup. By the time they are set, those that have lookups in them are done with theirs.
vec4 virtual_texture_arg_uv;
vec2 virtual_texture_arg_dx;
vec2 virtual_texture_arg_dy;
float virtual_texture_arg_bias;

// Always return true, so that they can be part of an expression.
bool virtual_texture_set_arguments(vec4 uv, float bias) {
	virtual_texture_arg_uv = uv;
	virtual_texture_arg_bias = bias;
	return true;
}

bool virtual_texture_set_arguments(vec4 uv, vec2 dx, vec2 dy) {
	virtual_texture_arg_uv = uv;
	virtual_texture_arg_dx = dx;
	virtual_texture_arg_dy = dy;
	return true;
}

#endif

#ifdef VIRTUAL_TEXTURES

#define VIRTUAL_TEXTURE_PAGE_SIZE_LOG2 7u
#define VIRTUAL_TEXTURE_PAGE_SIZE 128.0
#define VIRTUAL_TEXTURE_PAGE_BORDER 8.0
#define VIRTUAL_TEXTURE_TILE_SIZE 144.0
#define VIRTUAL_TEXTURE_SMALLEST_MIP_LOG2 2u
// The feedback pass has a lower resolution, see TextureStreaming::FEEDBACK_DOWNSCALE.
#define VIRTUAL_TEXTURE_FEEDBACK_LOD 3.0

// Result of virtual_texture_find(): where to sample the pool. Two mips are blended here, as the pool has none.
vec2 virtual_texture_uv[2];
vec2 virtual_texture_dx[2];
vec2 virtual_texture_dy[2];
float virtual_texture_blend;

struct VirtualTextureTile {
	vec2 origin; // In pixels of the pool.
	uint mip;
	float fade;
};

// Finds the finest loaded page around a position, which goes from 0 to 1, that isn't finer than mip.
VirtualTextureTile virtual_texture_get_tile(uint info, uvec2 size_log2, vec2 position, uint mip) {
	uint side_log2 = max(size_log2.x, size_log2.y) - VIRTUAL_TEXTURE_PAGE_SIZE_LOG2;
	uint square_mip = min(mip, side_log2);
	uint row_log2 = side_log2 - square_mip;
	uint mip_start = ((4u << (2u * side_log2)) - (4u << (2u * row_log2))) / 3u + (mip - square_mip);
	uvec2 page_count = uvec2(1u) << (max(size_log2, uvec2(mip + VIRTUAL_TEXTURE_PAGE_SIZE_LOG2)) - (mip + VIRTUAL_TEXTURE_PAGE_SIZE_LOG2));
	uvec2 page = min(uvec2(position * vec2(uvec2(1u) << (size_log2 - mip)) / VIRTUAL_TEXTURE_PAGE_SIZE), page_count - 1u);

	uint entry = virtual_texture_table.data[(info >> 8u) * 16u + mip_start + (page.y << row_log2) + page.x];
	uint tile_data = virtual_texture_table.data[entry & 0xFFFFu];
	VirtualTextureTile tile;
	tile.origin = vec2(tile_data & 0xFFu, (tile_data >> 8u) & 0xFFu) * VIRTUAL_TEXTURE_TILE_SIZE + VIRTUAL_TEXTURE_PAGE_BORDER;
	tile.mip = entry >> 16u;
	tile.fade = float(tile_data >> 16u) / 65535.0;
	return tile;
}

void virtual_texture_set_lookup(int index, VirtualTextureTile tile, uvec2 size_log2, vec2 pool_size, bool repeat, vec2 position, vec2 dx, vec2 dy) {
	vec2 size = vec2(uvec2(1u) << (size_log2 - tile.mip));
	vec2 texel = position * size;
	if (!repeat) {
		texel = clamp(texel, vec2(0.5), size - 0.5);
	}
	// A position of 1 belongs to the last page.
	vec2 page = min(floor(texel / VIRTUAL_TEXTURE_PAGE_SIZE), max(size / VIRTUAL_TEXTURE_PAGE_SIZE, vec2(1.0)) - 1.0);
	virtual_texture_uv[index] = (tile.origin + texel - page * VIRTUAL_TEXTURE_PAGE_SIZE) / pool_size;

	dx *= size;
	dy *= size;
	float longest = max(length(dx), length(dy));
	// The samples of an anisotropic lookup are spread along the longest gradient, and must stay within the border.
	float limit = min((2.0 * VIRTUAL_TEXTURE_PAGE_BORDER - 2.0) / max(longest, 1e-6), 1.0);
	virtual_texture_dx[index] = dx * limit / pool_size;
	virtual_texture_dy[index] = dy * limit / pool_size;
}

// Always returns true, so that it can be part of an expression.
bool virtual_texture_find(int slot, uint info, bool anisotropic, bool repeat, vec2 pool_size, vec2 uv, vec2 dx, vec2 dy, float bias) {
	uvec2 size_log2 = uvec2(info & 0xFu, (info >> 4u) & 0xFu);
	vec2 size = vec2(uvec2(1u) << size_log2);
	vec2 sampler_params = unpackHalf2x16(implementation_data.virtual_texture_sampler);

	float x = length(dx * size);
	float y = length(dy * size);
	float longest = max(x, y);
	float texels_per_pixel = anisotropic ? max(min(x, y), longest / sampler_params.y) : longest;
	float lod = log2(max(texels_per_pixel, 1e-6)) + bias + sampler_params.x;
	uint last_mip = min(size_log2.x, size_log2.y) - VIRTUAL_TEXTURE_SMALLEST_MIP_LOG2;
	vec2 position = repeat ? fract(uv) : clamp(uv, vec2(0.0), vec2(1.0));

#ifdef STREAMING_FEEDBACK_RECORD
	if (streaming_is_tracked(slot)) {
		// A material can sample the same texture several times. Pick one of the lookups, a different one in each pass.
		streaming_page_count++;
		uvec2 pixel = uvec2(gl_FragCoord.xy);
		uint random = (pixel.x * 73856093u ^ pixel.y * 19349663u ^ (STREAMING_PHASE(draw_call.uv_offset) * 32u + streaming_page_count) * 83492791u) >> 8u;
		if (streaming_page[slot] == 0u || random % streaming_page_count == 0u) {
			uint mip = uint(clamp(lod - VIRTUAL_TEXTURE_FEEDBACK_LOD + VIRTUAL_TEXTURE_MIP_BIAS, 0.0, float(last_mip)));
			vec2 page_count = max(vec2(uvec2(1u) << (size_log2 - mip)) / VIRTUAL_TEXTURE_PAGE_SIZE, vec2(1.0));
			uvec2 page = uvec2(min(position * page_count, page_count - 1.0));
			streaming_page[slot] = 0x80000000u | (mip << 24u) | (page.y << 12u) | page.x;
		}
		streaming_uv_per_pixel[slot] = 0.0;
	}
#endif

	// Pages that aren't there, or not quite, limit how fine a mip can be. Coarser pages can be new as well.
	lod = clamp(lod, 0.0, float(last_mip));
	VirtualTextureTile tile;
	for (int i = 0; i < 4; i++) {
		tile = virtual_texture_get_tile(info, size_log2, position, uint(lod));
		float finest_lod = min(float(tile.mip) + 1.0 - tile.fade, float(last_mip));
		if (finest_lod <= lod) {
			break;
		}
		lod = finest_lod;
	}
	virtual_texture_set_lookup(0, tile, size_log2, pool_size, repeat, position, dx, dy);
	virtual_texture_blend = fract(lod);
	if (virtual_texture_blend > 0.0) {
		tile = virtual_texture_get_tile(info, size_log2, position, uint(lod) + 1u);
		virtual_texture_set_lookup(1, tile, size_log2, pool_size, repeat, position, dx, dy);
	}
	return true;
}

bool virtual_texture_find(int slot, uint info, bool anisotropic, bool repeat, vec2 pool_size, vec2 uv, float bias) {
	return virtual_texture_find(slot, info, anisotropic, repeat, pool_size, uv, dFdx(uv), dFdy(uv), bias);
}

vec2 virtual_texture_project(vec3 uv) {
	return uv.xy / uv.z;
}

vec2 virtual_texture_project(vec4 uv) {
	return uv.xy / uv.w;
}

// 0 if the slot has another kind of texture. A negative index doesn't compile, even if it isn't used.
#define VIRTUAL_TEXTURE_INFO(m_slot) ((m_slot) >= 0 && (m_slot) < STREAMING_FEEDBACK_SLOTS ? material.virtual_textures[max(m_slot, 0) >> 2][max(m_slot, 0) & 3] : 0u)
#define VIRTUAL_TEXTURE_SAMPLE(m_sampler) (virtual_texture_blend > 0.0 ? mix(textureGrad(m_sampler, virtual_texture_uv[0], virtual_texture_dx[0], virtual_texture_dy[0]), textureGrad(m_sampler, virtual_texture_uv[1], virtual_texture_dx[1], virtual_texture_dy[1]), virtual_texture_blend) : textureGrad(m_sampler, virtual_texture_uv[0], virtual_texture_dx[0], virtual_texture_dy[0]))

// m_set_arguments is a call of virtual_texture_set_arguments(), and m_code the lookup in a texture of another kind.
#define VIRTUAL_TEXTURE(m_slot, m_anisotropic, m_repeat, m_sampler, m_set_arguments, m_uv, m_code) (m_set_arguments && VIRTUAL_TEXTURE_INFO(m_slot) != 0u && virtual_texture_find(m_slot, VIRTUAL_TEXTURE_INFO(m_slot), m_anisotropic, m_repeat, vec2(textureSize(m_sampler, 0)), m_uv, virtual_texture_arg_bias) ? VIRTUAL_TEXTURE_SAMPLE(m_sampler) : m_code)
#define VIRTUAL_TEXTURE_GRAD(m_slot, m_anisotropic, m_repeat, m_sampler, m_set_arguments, m_uv, m_code) (m_set_arguments && VIRTUAL_TEXTURE_INFO(m_slot) != 0u && virtual_texture_find(m_slot, VIRTUAL_TEXTURE_INFO(m_slot), m_anisotropic, m_repeat, vec2(textureSize(m_sampler, 0)), m_uv, virtual_texture_arg_dx, virtual_texture_arg_dy, 0.0) ? VIRTUAL_TEXTURE_SAMPLE(m_sampler) : m_code)

#else

// Vertex stages.
#define VIRTUAL_TEXTURE(m_slot, m_anisotropic, m_repeat, m_sampler, m_set_arguments, m_uv, m_code) (m_set_arguments ? m_code : vec4(0.0))
#define VIRTUAL_TEXTURE_GRAD(m_slot, m_anisotropic, m_repeat, m_sampler, m_set_arguments, m_uv, m_code) (m_set_arguments ? m_code : vec4(0.0))

#endif
