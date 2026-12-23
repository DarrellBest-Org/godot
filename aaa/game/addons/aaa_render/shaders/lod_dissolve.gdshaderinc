// A dissolve between two versions of one object, such as a tree's mesh and its impostor. Godot's own range fades
// multiply alpha, so a surface with a cut-out vanishes in one frame half way through instead of fading; here each pixel
// belongs to one version or the other, and more of them change side as the camera backs away.
//
// Both versions include this file, get the same `dissolve` per instance, call dissolve_share() in vertex() with the
// viewer's camera (MAIN_CAM_INV_VIEW_MATRIX[3].xyz) and hand the result to lod_dissolved() in fragment(): discard when
// it says so. The shadow pass does the same, by the viewer's distance and not the light's, or both versions would cast
// their whole shadow through the handover and the ground would show the two on top of each other. The caller keeps both
// drawn over the whole range (AaaTreeStand does).

// xyz: the point the distance is measured to, in world space; w: the swap-out distance, 0 = never.
instance uniform vec4 dissolve = vec4(0.0);
// Optional swap-in distance from a nearer LOD (0 = already visible from distance 0). Uses the exact complementary
// noise test to the nearer LOD's swap-out, so near and mid never draw at 100% opacity together or cast double shadows.
instance uniform float dissolve_in = 0.0;
// The dissolve runs over this share of the distance, either side of it.
uniform float dissolve_margin = 0.1;

// How much of the object has changed to the version for past the distance, 0..1 and beyond. `far`: this is that version.
float dissolve_share(vec4 swap, vec3 viewer, bool far) {
	if (swap.w <= 0.0) {
		return far ? 1.0 : 0.0;  // never handed over: whichever version asks is all there
	}
	return (distance(viewer, swap.xyz) / swap.w - 1.0) / (2.0 * dissolve_margin) + 0.5;
}

// Share of fade-in from a nearer version at `dissolve_in` (returns 1.0 when `dissolve_in <= 0.0`, i.e. always in).
float dissolve_in_share(vec4 swap, float near_swap, vec3 viewer) {
	return near_swap > 0.0 ? dissolve_share(vec4(swap.xyz, near_swap), viewer, true) : 1.0;
}

// Whether this pixel shows the other version.
bool lod_dissolved(float share, vec2 pixel, bool far) {
	// Interleaved gradient noise (Jimenez, "Next generation post processing in Call of Duty: Advanced Warfare", 2014).
	float noise = fract(52.9829189 * fract(dot(floor(pixel), vec2(0.06711056, 0.00583715))));
	return far ? noise >= share : noise < share;
}
