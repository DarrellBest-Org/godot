// What years leave on a window, with no textures: dust, the runs rain leaves in it, and cracks. Everything is a
// function of a position on the pane in metres (y up), so scale is real and nothing needs UVs.

group_uniforms grime;
/// Film of dust over the pane, in patches.
uniform float dust : hint_range(0.0, 1.0) = 0.0;
/// Vertical runs of dried water: clean in the middle, a mineral line on each side.
uniform float streaks : hint_range(0.0, 1.0) = 0.0;
/// Share of the crack_spacing squares that took a hit; 1 cracks every pane, near its middle.
uniform float cracks : hint_range(0.0, 1.0) = 0.0;
uniform float crack_spacing : hint_range(0.1, 5.0) = 0.9;
uniform vec3 dust_color : source_color = vec3(0.56, 0.53, 0.46);
uniform float grime_seed = 0.0;
group_uniforms;

struct GlassGrime {
	float cover; // 0..1: share of the light the dirt stops
	float crack; // 0..1: on a fracture line
	vec2 tilt;   // how far this shard leans out of the pane's plane (radians, along x and y)
};

float grime_hash(vec2 p) {
	vec3 q = fract(vec3(p.xyx) * vec3(0.1031, 0.1030, 0.0973));
	q += dot(q, q.yzx + 33.33);
	return fract((q.x + q.y) * q.z);
}

float grime_noise(vec2 p) {
	vec2 i = floor(p);
	vec2 f = fract(p);
	f = f * f * (3.0 - 2.0 * f);
	return mix(mix(grime_hash(i), grime_hash(i + vec2(1.0, 0.0)), f.x),
			mix(grime_hash(i + vec2(0.0, 1.0)), grime_hash(i + vec2(1.0, 1.0)), f.x), f.y);
}

float grime_fbm(vec2 p, int octaves) {
	float sum = 0.0;
	float amp = 0.5;
	for (int i = 0; i < octaves; i++) {
		sum += amp * grime_noise(p);
		p = p * 2.03 + vec2(17.1, 9.7);
		amp *= 0.5;
	}
	return sum / (1.0 - amp * 2.0);
}

// One line `width` metres wide seen with pixels `pixel` metres wide: thinner than a pixel it fades, not flickers.
float grime_line(float distance_to_line, float width, float pixel) {
	float drawn = max(width, pixel);
	return (1.0 - smoothstep(0.5 * drawn, 0.5 * drawn + pixel, distance_to_line)) * width / drawn;
}

// x = on a run's bare middle, y = on its mineral edge.
vec2 grime_run(vec2 p) {
	const float LANE = 0.055;
	float lane = floor(p.x / LANE);
	float start = grime_hash(vec2(lane, 3.7 + grime_seed));
	float y = p.y / 1.3 + start * 7.0;
	float cell = floor(y);
	if (grime_hash(vec2(lane, cell + 11.0 + grime_seed)) > 0.55 * streaks) {
		return vec2(0.0);
	}
	float down = 1.0 - fract(y); // 0 where the run starts, 1 at its foot
	float middle = (0.3 + 0.4 * start) * LANE + 0.006 * (grime_noise(vec2(p.y * 9.0, lane)) - 0.5);
	float half_width = mix(0.002, 0.007, grime_hash(vec2(lane, cell))) * (0.7 + 0.6 * down);
	float off = abs(p.x - lane * LANE - middle);
	float ends = smoothstep(0.0, 0.05, down) * (1.0 - smoothstep(0.9, 0.98, down));
	float bare = (1.0 - smoothstep(half_width * 0.7, half_width, off)) * ends;
	float edge = smoothstep(half_width * 0.6, half_width, off) * (1.0 - smoothstep(half_width, half_width * 1.5, off));
	return vec2(bare, edge * ends);
}

// A hit in the glass: a few long, nearly straight cracks running from it and short chords between them close by.
// Returns the line in x and the shard's number in y.
vec2 grime_fracture(vec2 p, float pixel, out float inside) {
	inside = 0.0;
	vec2 cell = floor(p / crack_spacing + 0.5); // a pane's middle is a square's middle
	vec2 id = cell + 31.7 * grime_seed;
	if (cracks <= 0.0 || grime_hash(id + 5.3) >= cracks) {
		return vec2(0.0);
	}
	vec2 centre = (cell + 0.1 * (vec2(grime_hash(id), grime_hash(id + 9.1)) - 0.5)) * crack_spacing;
	float reach = crack_spacing * 0.45;
	vec2 d = p - centre;
	float r = length(d);
	if (r > reach) {
		return vec2(0.0);
	}
	const float SPOKES = 7.0;
	float bend = 0.5 * (grime_noise(vec2(r / crack_spacing * 7.0, id.x)) - 0.5);
	bend += 0.02 * (grime_noise(p * 300.0) - 0.5);
	float turn = (atan(d.y, d.x) / TAU + 0.5) * SPOKES + bend;
	float line = 0.0;
	for (int k = 0; k < 2; k++) {
		// The cracks either side of here, each off its even place and each with its own length.
		float spoke = mod(floor(turn) + float(k), SPOKES);
		float at = float(k) + 0.8 * (grime_hash(id + vec2(spoke, 2.0)) - 0.5);
		float ends = reach * mix(0.15, 1.0, grime_hash(id + vec2(spoke, 7.0)));
		float gap = abs(fract(turn) - at) * TAU / SPOKES * r;
		line = max(line, grime_line(gap, 0.0005, pixel) * (1.0 - smoothstep(ends * 0.7, ends, r)));
	}
	float sector = mod(floor(turn), SPOKES);
	float chord = r * cos((fract(turn) - 0.5) * TAU / SPOKES);
	float ring = 0.0;
	for (int k = 1; k <= 2; k++) {
		float at = reach * 0.13 * float(k) * mix(0.6, 1.4, grime_hash(id + vec2(sector, float(k) * 13.0)));
		if (grime_hash(id + vec2(sector, float(k) * 5.0)) < 0.45) {
			line = max(line, grime_line(abs(chord - at), 0.0004, pixel));
		}
		ring += step(at, chord);
	}
	inside = 1.0 - smoothstep(reach * 0.5, reach * 0.9, r);
	// Crushed white glass where it was struck.
	line = max(line, 0.8 * (1.0 - smoothstep(0.001, 0.005, r)));
	return vec2(line, sector + ring * 17.0 + 1.0);
}

GlassGrime glass_grime(vec2 p) {
	GlassGrime grime;
	vec2 at = p + grime_seed * vec2(13.7, 5.1);
	float film = 0.0;
	if (dust > 0.0) {
		film = dust * (0.18 + 0.75 * smoothstep(0.3, 0.75, grime_fbm(at * 2.3, 4)));
		film *= 0.75 + 0.5 * grime_noise(at * 420.0);
	}
	if (streaks > 0.0) {
		vec2 run = grime_run(at);
		film = film * (1.0 - 0.8 * run.x) + 0.45 * streaks * run.y;
	}
	grime.cover = clamp(film, 0.0, 0.95);
	float inside;
	vec2 pixel = fwidth(p);
	vec2 fracture = grime_fracture(p, max(max(pixel.x, pixel.y), 1e-5), inside);
	grime.crack = fracture.x;
	grime.tilt = 0.03 * inside * (vec2(grime_hash(vec2(fracture.y, 1.0)), grime_hash(vec2(fracture.y, 2.0))) - 0.5);
	return grime;
}
