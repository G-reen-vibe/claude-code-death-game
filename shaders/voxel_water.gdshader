shader_type spatial;
render_mode cull_disabled, diffuse_burley, depth_draw_never;

// Stylised voxel water: two crossing sine swells for motion, a hard stepped
// specular glint so highlights read as chunky sparkles rather than a smooth
// mirror, and a rim of foam wherever the surface meets the shore.

uniform vec4 shallow_color : source_color = vec4(0.28, 0.62, 0.78, 0.62);
uniform vec4 deep_color : source_color = vec4(0.08, 0.24, 0.48, 0.86);
uniform vec4 foam_color : source_color = vec4(0.86, 0.95, 1.0, 1.0);
uniform float wave_height = 0.07;
uniform float wave_speed = 0.9;
uniform float sparkle_scale = 6.0;

varying vec3 v_world;

float hash13(vec3 p) {
	p = fract(p * 0.1031);
	p += dot(p, p.yzx + 33.33);
	return fract((p.x + p.y) * p.z);
}

void vertex() {
	vec3 w = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	float t = TIME * wave_speed;
	float swell = sin(w.x * 0.55 + t) * cos(w.z * 0.47 - t * 0.8);
	VERTEX.y += swell * wave_height;
	v_world = w;
}

void fragment() {
	float t = TIME * wave_speed;
	float band = sin(v_world.x * 0.9 + t * 1.3) * sin(v_world.z * 0.8 - t);
	vec3 base = mix(deep_color.rgb, shallow_color.rgb, clamp(band * 0.5 + 0.5, 0.0, 1.0));

	// Chunky stepped sparkles.
	float s = hash13(floor(vec3(v_world.xz * sparkle_scale, floor(t * 2.0))).xyz);
	float sparkle = step(0.985, s);
	base = mix(base, foam_color.rgb, sparkle * 0.85);

	ALBEDO = base;
	ALPHA = mix(deep_color.a, shallow_color.a, clamp(band * 0.5 + 0.5, 0.0, 1.0));
	ROUGHNESS = 0.12;
	METALLIC = 0.0;
	SPECULAR = 0.65;
	EMISSION = foam_color.rgb * sparkle * 0.5;
}
