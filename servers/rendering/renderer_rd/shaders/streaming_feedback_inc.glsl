// The shader compiler wraps the texture coordinates of material shaders in these macros when texture streaming
// is on. They only do something in fragment stages: the feedback pass records how the textures are sampled, and the other
// passes hide mips that have just been loaded or are about to go, so that they fade in and out.

#ifdef STREAMING_FEEDBACK_RECORD

#define STREAMING_NOT_SAMPLED 1e30

// Set by the draw call, see TextureStreaming::get_feedback_params().
#define STREAMING_MATERIAL(m_params) ((m_params) & 0xFFFFu)
#define STREAMING_PHASE(m_params) (((m_params) >> 16) & 0xFFu)
#define STREAMING_ANISOTROPY(m_params) float(1u << (((m_params) >> 24) & 0x7u))
#define STREAMING_IS_TRANSPARENT(m_params) (((m_params) >> 31) != 0u)

// Length in UV units of one step of the sampler, for each texture of the material: the smallest one, and that of the last lookup.
float streaming_uv_per_pixel[STREAMING_FEEDBACK_SLOTS];
float streaming_last_uv_per_pixel[STREAMING_FEEDBACK_SLOTS];
vec2 streaming_dx[STREAMING_FEEDBACK_SLOTS];
#ifdef VIRTUAL_TEXTURES
// Of virtual textures, one of the pages that this pixel samples, 0 for the others.
uint streaming_page[STREAMING_FEEDBACK_SLOTS];
uint streaming_page_count = 0u;
#endif

// Slots outside of the range belong to textures that aren't tracked.
bool streaming_is_tracked(int slot) {
	return slot >= 0 && slot < STREAMING_FEEDBACK_SLOTS;
}

// The mip depends on texels. Counts them as if the texture were a square with the same area, like the CPU does. The
// proportions are the same in every mip, so it doesn't matter which ones are loaded.
void streaming_record_gradients(int slot, bool anisotropic, ivec2 size, vec2 dx, vec2 dy) {
	if (!streaming_is_tracked(slot)) {
		return;
	}
	vec2 proportions = vec2(size) / sqrt(float(size.x) * float(size.y));
	float x = length(dx * proportions);
	float y = length(dy * proportions);
	float longest = max(x, y);
	// An anisotropic sampler takes several samples along the longest axis, from a finer mip.
	float uv_per_pixel = anisotropic ? max(min(x, y), longest / STREAMING_ANISOTROPY(draw_call.uv_offset)) : longest;
	streaming_last_uv_per_pixel[slot] = uv_per_pixel;
	streaming_uv_per_pixel[slot] = min(streaming_uv_per_pixel[slot], uv_per_pixel);
}

vec2 streaming_record_uv(int slot, bool anisotropic, ivec2 size, vec2 uv) {
	streaming_record_gradients(slot, anisotropic, size, dFdx(uv), dFdy(uv));
	return uv;
}

// Texture arrays. All layers have the same mips, so it doesn't matter which one is sampled.
vec3 streaming_record_uv(int slot, bool anisotropic, ivec3 size, vec3 uv) {
	streaming_record_gradients(slot, anisotropic, size.xy, dFdx(uv.xy), dFdy(uv.xy));
	return uv;
}

vec3 streaming_record_proj(int slot, bool anisotropic, ivec2 size, vec3 uv) {
	streaming_record_uv(slot, anisotropic, size, uv.xy / uv.z);
	return uv;
}

vec4 streaming_record_proj(int slot, bool anisotropic, ivec2 size, vec4 uv) {
	streaming_record_uv(slot, anisotropic, size, uv.xy / uv.w);
	return uv;
}

// Comes after the coordinates. A positive bias is recorded too late to save anything, which is on the safe side.
float streaming_record_bias(int slot, float bias) {
	if (streaming_is_tracked(slot)) {
		streaming_uv_per_pixel[slot] = min(streaming_uv_per_pixel[slot], streaming_last_uv_per_pixel[slot] * exp2(bias));
	}
	return bias;
}

vec2 streaming_record_dx(int slot, vec2 dx) {
	if (streaming_is_tracked(slot)) {
		streaming_dx[slot] = dx;
	}
	return dx;
}

vec2 streaming_record_dy(int slot, bool anisotropic, ivec2 size, vec2 dy) {
	if (streaming_is_tracked(slot)) {
		streaming_record_gradients(slot, anisotropic, size, streaming_dx[slot], dy);
	}
	return dy;
}

vec2 streaming_record_dy(int slot, bool anisotropic, ivec3 size, vec2 dy) {
	return streaming_record_dy(slot, anisotropic, size.xy, dy);
}

void streaming_feedback_begin() {
	for (int i = 0; i < STREAMING_FEEDBACK_SLOTS; i++) {
		streaming_uv_per_pixel[i] = STREAMING_NOT_SAMPLED;
#ifdef VIRTUAL_TEXTURES
		streaming_page[i] = 0u;
#endif
	}
}

// Each pixel has room for one texture. Neighboring pixels, and the same pixel in the next pass, take another one.
uvec2 streaming_feedback_end(uint params, uint streamed_slots) {
	uvec2 pixel = uvec2(gl_FragCoord.xy);
	uint first = pixel.x + pixel.y * 3u + STREAMING_PHASE(params);
	for (uint i = 0u; i < uint(STREAMING_FEEDBACK_SLOTS); i++) {
		uint slot = (first + i) % uint(STREAMING_FEEDBACK_SLOTS);
		if ((streamed_slots & (1u << slot)) != 0u && streaming_uv_per_pixel[slot] < STREAMING_NOT_SAMPLED) {
#ifdef VIRTUAL_TEXTURES
			if (streaming_page[slot] != 0u) {
				return uvec2((STREAMING_MATERIAL(params) << 5) | slot, streaming_page[slot]);
			}
#endif
			return uvec2((STREAMING_MATERIAL(params) << 5) | slot, floatBitsToUint(max(streaming_uv_per_pixel[slot], 1e-9)));
		}
	}
	return uvec2(0u);
}

#define STREAMING_UV(m_slot, m_anisotropic, m_sampler, m_uv) streaming_record_uv(m_slot, m_anisotropic, textureSize(m_sampler, 0), m_uv)
#define STREAMING_PROJ(m_slot, m_anisotropic, m_sampler, m_uv) streaming_record_proj(m_slot, m_anisotropic, textureSize(m_sampler, 0), m_uv)
#define STREAMING_BIAS(m_slot, m_anisotropic, m_sampler, m_bias) streaming_record_bias(m_slot, m_bias)
#define STREAMING_DX(m_slot, m_anisotropic, m_sampler, m_dx, m_dy) streaming_record_dx(m_slot, m_dx)
#define STREAMING_DY(m_slot, m_anisotropic, m_sampler, m_dy) streaming_record_dy(m_slot, m_anisotropic, textureSize(m_sampler, 0), m_dy)
#define STREAMING_NO_BIAS(m_slot, m_sampler)
#define STREAMING_SLOT_PARAM(m_name) , int m_name
#define STREAMING_SLOT_ARG(m_slot) , m_slot

#elif defined(STREAMING_FADE)

// Arguments of a lookup that a later argument needs. They are evaluated from left to right.
vec2 streaming_lod_uv;
vec2 streaming_lod_dy;

vec2 streaming_keep_uv(vec2 uv) {
	streaming_lod_uv = uv;
	return uv;
}

vec3 streaming_keep_uv(vec3 uv) {
	streaming_lod_uv = uv.xy;
	return uv;
}

vec3 streaming_keep_proj(vec3 uv) {
	streaming_lod_uv = uv.xy / uv.z;
	return uv;
}

vec4 streaming_keep_proj(vec4 uv) {
	streaming_lod_uv = uv.xy / uv.w;
	return uv;
}

// The bias with which a lookup that would read mip lod + bias doesn't go below min_lod.
float streaming_limit_bias(float min_lod, float lod, float bias) {
	return bias + max(min_lod - (lod + bias), 0.0);
}

// The same for explicit gradients. Returns the first one, and keeps the second one for the next argument.
vec2 streaming_limit_gradients(float min_lod, bool anisotropic, ivec2 size, vec2 dx, vec2 dy) {
	float scale = 1.0;
	if (min_lod > 0.0) {
		float x = length(dx * vec2(size));
		float y = length(dy * vec2(size));
		float longest = max(x, y);
		// The highest anisotropy there is. With less, the lookup is a little blurrier than needed until the fade ends.
		// A mipmap bias of the sampler isn't included: with upscalers, up to that much of the finest mip shows at once.
		float texels_per_pixel = anisotropic ? max(min(x, y), longest / 16.0) : longest;
		scale = exp2(max(min_lod - log2(max(texels_per_pixel, 1e-6)), 0.0));
	}
	streaming_lod_dy = dy * scale;
	return dx * scale;
}

// Slots outside of the range belong to textures that aren't tracked. A negative index doesn't compile, even if it isn't used.
#define STREAMING_MIN_LOD(m_slot) ((m_slot) >= 0 && (m_slot) < STREAMING_FEEDBACK_SLOTS ? material.streaming_min_lods[max(m_slot, 0) >> 2][max(m_slot, 0) & 3] : 0.0)

#define STREAMING_UV(m_slot, m_anisotropic, m_sampler, m_uv) streaming_keep_uv(m_uv)
#define STREAMING_PROJ(m_slot, m_anisotropic, m_sampler, m_uv) streaming_keep_proj(m_uv)
#define STREAMING_BIAS(m_slot, m_anisotropic, m_sampler, m_bias) (STREAMING_MIN_LOD(m_slot) > 0.0 ? streaming_limit_bias(STREAMING_MIN_LOD(m_slot), textureQueryLod(m_sampler, streaming_lod_uv).y, m_bias) : float(m_bias))
#define STREAMING_NO_BIAS(m_slot, m_sampler) , STREAMING_BIAS(m_slot, false, m_sampler, 0.0)
#define STREAMING_DX(m_slot, m_anisotropic, m_sampler, m_dx, m_dy) streaming_limit_gradients(STREAMING_MIN_LOD(m_slot), m_anisotropic, textureSize(m_sampler, 0).xy, m_dx, m_dy)
#define STREAMING_DY(m_slot, m_anisotropic, m_sampler, m_dy) streaming_lod_dy
#define STREAMING_SLOT_PARAM(m_name) , int m_name
#define STREAMING_SLOT_ARG(m_slot) , m_slot

#else

#define STREAMING_UV(m_slot, m_anisotropic, m_sampler, m_uv) m_uv
#define STREAMING_PROJ(m_slot, m_anisotropic, m_sampler, m_uv) m_uv
#define STREAMING_BIAS(m_slot, m_anisotropic, m_sampler, m_bias) m_bias
#define STREAMING_DX(m_slot, m_anisotropic, m_sampler, m_dx, m_dy) m_dx
#define STREAMING_DY(m_slot, m_anisotropic, m_sampler, m_dy) m_dy
#define STREAMING_NO_BIAS(m_slot, m_sampler)
#ifdef VIRTUAL_TEXTURES
#define STREAMING_SLOT_PARAM(m_name) , int m_name
#define STREAMING_SLOT_ARG(m_slot) , m_slot
#else
#define STREAMING_SLOT_PARAM(m_name)
#define STREAMING_SLOT_ARG(m_slot)
#endif

#endif

#include "virtual_textures_inc.glsl"
