shader_type spatial;
render_mode diffuse_lambert, specular_schlick_ggx, sss_mode_skin;
// A wet eye on a plain eyeball mesh whose origin is the globe's centre and whose gaze is the mesh's +Z.
//
// The cornea is a lens: the view ray is bent where it enters it and followed to the flat iris behind, so the iris has
// depth, slides as the head turns and looks bigger than it is. The surface keeps its own mirror-smooth wet highlight, while
// the iris is lit by the light that got through, brightest on the side away from the lamp, as real irises are.
// AaaSkinScatter softens the white.

/** Distance from the mesh's origin to the front of the cornea, in metres. */
uniform float tip = 0.01335;
/** Radius of the iris, in metres. The cornea in front of it is a dome in proportion. */
uniform float iris_radius = 0.0059;
uniform sampler2D iris_texture : source_color, filter_linear_mipmap_anisotropic, repeat_disable, hint_default_white;
uniform vec4 iris_tint : source_color = vec4(1.0);
/** Pupil radius over iris radius: 0.2 in bright light, 0.65 in the dark. */
uniform float pupil : hint_range(0.1, 0.8) = 0.36;
uniform sampler2D sclera_texture : source_color, filter_linear_mipmap_anisotropic, repeat_disable, hint_default_white;
uniform vec4 sclera_tint : source_color = vec4(1.0);
uniform float wetness_roughness : hint_range(0.0, 0.5) = 0.045;
/** Shade the lids throw on the ball, which shadow maps are too coarse for. x: strength, y: height of the open eye's middle, z: half its height, in eye radii. */
uniform vec3 lid_shade = vec3(0.88, 0.0, 0.33);

const float IRIS_DEPTH = 0.576;  // from the cornea's tip back to the iris, in iris radii
const float IOR = 1.376;
const float PHOTO_PUPIL = 0.32;  // pupil radius in the iris texture
const float WHITE_PROFILE = 2.0;  // of AaaSkinScatter
/** Red light goes deepest into the white of the eye, and some of it never comes back: set against the path tracer. */
const vec3 KEPT = vec3(0.90, 0.98, 1.0);
const vec3 LUMINANCE = vec3(0.2126, 0.7152, 0.0722);

varying vec3 ball;  // position in iris radii
varying vec3 iris_normal;
varying float iris_amount;
varying float glint;  // share of a lamp the lids let through to the wet surface

void vertex() {
	ball = VERTEX / iris_radius;
}

void fragment() {
	mat3 to_view = mat3(normalize((VIEW_MATRIX * MODEL_MATRIX)[0].xyz), normalize((VIEW_MATRIX * MODEL_MATRIX)[1].xyz),
			normalize((VIEW_MATRIX * MODEL_MATRIX)[2].xyz));
	vec3 normal = normalize(NORMAL * to_view);  // object space
	vec3 view = normalize(VIEW * to_view);
	float front = step(0.0, ball.z);
	float off_axis = length(ball.xy);

	// Through the cornea to the iris.
	vec3 ray = refract(-view, normal, 1.0 / IOR);
	float plane = tip / iris_radius - IRIS_DEPTH;
	float travel = max(ball.z - plane, 0.0) / max(-ray.z, 0.2);
	vec2 hit = ball.xy + ray.xy * travel;
	float r = length(hit);
	// The pupil opens by stretching the iris between it and the rim.
	float stretched = r < pupil ? r / pupil * PHOTO_PUPIL : mix(PHOTO_PUPIL, 1.0, (r - pupil) / (1.0 - pupil));
	vec2 iris_uv = 0.5 + 0.5 * hit / max(r, 1e-4) * min(stretched, 1.0) * vec2(1.0, -1.0);
	vec3 iris = texture(iris_texture, iris_uv).rgb * iris_tint.rgb;
	iris *= smoothstep(pupil - 0.03, pupil + 0.035, r);
	iris *= 1.0 - 0.72 * smoothstep(0.80, 1.0, r);  // the dark ring at the rim

	vec3 white = texture(sclera_texture, UV).rgb * sclera_tint.rgb * KEPT;
	// The rim is soft: white tissue thins out over the edge of the iris.
	float cover = front * (1.0 - smoothstep(0.87, 1.06, off_axis));
	iris_amount = cover;

	vec2 opening = ball.xy * iris_radius / tip;
	float up = (opening.y - lid_shade.y) / lid_shade.z;
	float corner = smoothstep(0.55, 0.95, abs(opening.x));
	float shade = 1.0 - lid_shade.x * clamp(smoothstep(-0.1, 1.15, up) + 0.55 * smoothstep(0.5, 1.3, -up) + 0.5 * corner, 0.0, 1.0);

	ALBEDO = mix(white, iris, cover) * shade;
	// A shallow bowl: catches light on the far side, like the caustic a real cornea throws.
	iris_normal = to_view * normalize(vec3(-0.45 * hit, 1.0));
	ROUGHNESS = wetness_roughness;
	SPECULAR = 0.42;  // water on the eye, F0 of 0.028
	glint = 1.0 - 0.95 * max(smoothstep(0.45, 0.85, up), smoothstep(0.7, 1.0, -up));
	AO = 0.85 * mix(1.0, shade, 0.8);
	AO_LIGHT_AFFECT = 0.0;
	float code = 4.0 + WHITE_PROFILE + clamp(dot(ALBEDO, LUMINANCE), 0.02, 0.98);
	SSS_STRENGTH = cover < 0.5 ? -code : 0.0;
}

void light() {
	float facing = max(dot(NORMAL, LIGHT), 0.0);
	vec3 h = normalize(LIGHT + VIEW);
	float nh = max(dot(NORMAL, h), 0.0);
	float nv = max(dot(NORMAL, VIEW), 1e-3);
	float a = max(ROUGHNESS * ROUGHNESS, 0.002);
	float k = nh * nh * (a * a - 1.0) + 1.0;
	float spread = a * a / (PI * k * k);
	float visible = 0.5 / max(mix(2.0 * facing * nv, facing + nv, a), 1e-4);
	float fresnel = 0.028 + 0.972 * pow(1.0 - max(dot(LIGHT, h), 0.0), 5.0);
	SPECULAR_LIGHT += min(spread * visible, 4000.0) * fresnel * facing * glint * ATTENUATION * LIGHT_COLOR;

	float through = max(dot(normalize(iris_normal), LIGHT), 0.0);
	float entering = smoothstep(-0.1, 0.3, dot(NORMAL, LIGHT));
	DIFFUSE_LIGHT += mix(facing, through * entering, iris_amount) / PI * ATTENUATION * LIGHT_COLOR;
}
