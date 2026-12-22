// A dissolve between two versions of one object, such as a tree's mesh and its impostor. Godot's own range fades
// multiply alpha, so a surface with a cut-out vanishes in one frame half way through instead of fading; here each pixel
// belongs to one version or the other, and more of them change side as the camera backs away.
//
// Both versions include this file, get the same `dissolve` per instance and call lod_dissolved() in fragment():
// discard when it says so. The caller keeps both drawn over the whole range (AaaTreeStand does).

// xyz: the point the distance is measured to, in world space; w: the swap distance, 0 = never.
instance uniform vec4 dissolve = vec4(0.0);
// The dissolve runs over this share of the distance, either side of it.
uniform float dissolve_margin = 0.1;

// Whether this pixel shows the other version. `far`: this is the version for past the distance.
bool lod_dissolved(vec4 swap, vec3 camera, vec2 pixel, bool far) {
	if (swap.w <= 0.0) {
		return false;
	}
	float share = (distance(camera, swap.xyz) / swap.w - 1.0) / (2.0 * dissolve_margin) + 0.5;
	// Interleaved gradient noise (Jimenez, "Next generation post processing in Call of Duty: Advanced Warfare", 2014).
	float noise = fract(52.9829189 * fract(dot(floor(pixel), vec2(0.06711056, 0.00583715))));
	return far ? noise >= share : noise < share;
}
