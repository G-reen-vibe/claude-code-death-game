shader_type spatial;
render_mode cull_back, diffuse_burley, specular_disabled;

// Voxel terrain shading in the HD-2D idiom the brief asks for: flat saturated
// albedo carried by baked per-vertex ambient occlusion, with lit and shadowed
// areas pushed apart in hue (warm key, cool shadow) rather than just in value.
// That hue split, plus the post pass in the WorldEnvironment (heavy bloom and
// a tilt-shift depth of field), is what gives Octopath its diorama look.

uniform float ao_strength : hint_range(0.0, 1.0) = 0.68;
uniform vec4 shadow_tint : source_color = vec4(0.24, 0.30, 0.52, 1.0);
uniform vec4 light_tint : source_color = vec4(1.06, 1.00, 0.90, 1.0);
uniform float saturation : hint_range(0.0, 2.5) = 1.22;
uniform float grain : hint_range(0.0, 0.2) = 0.035;
uniform float height_fade_start = 2.0;
uniform float height_fade_power : hint_range(0.0, 2.0) = 0.35;

varying vec3 v_world;
varying float v_ao;
varying vec3 v_albedo;

float hash13(vec3 p) {
	p = fract(p * 0.1031);
	p += dot(p, p.yzx + 33.33);
	return fract((p.x + p.y) * p.z);
}

vec3 saturate_color(vec3 c, float amount) {
	float l = dot(c, vec3(0.2126, 0.7152, 0.0722));
	return clamp(mix(vec3(l), c, amount), vec3(0.0), vec3(1.0));
}

void vertex() {
	v_world = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	v_ao = COLOR.a;
	v_albedo = COLOR.rgb;
}

void fragment() {
	vec3 albedo = saturate_color(v_albedo, saturation);

	// Baked corner occlusion, deepened towards the shadow hue instead of black.
	float ao = mix(1.0, v_ao, ao_strength);
	vec3 occluded = mix(albedo * shadow_tint.rgb, albedo, ao);

	// Upward faces catch the key light's warmth.
	float up = clamp(NORMAL.y * 0.5 + 0.5, 0.0, 1.0);
	occluded = mix(occluded, occluded * light_tint.rgb, up * 0.75);

	// Deep geometry sinks slightly towards the shadow hue so the arena floor
	// reads as a lower plane than the plateau even under flat lighting.
	float depth_fade = clamp((v_world.y - height_fade_start) * 0.02, -0.35, 0.35);
	occluded = mix(occluded * shadow_tint.rgb, occluded, clamp(0.9 + depth_fade, 0.0, 1.0));

	// A touch of per-fragment grain breaks up the large flat faces.
	float g = (hash13(floor(v_world * 4.0)) - 0.5) * grain;

	ALBEDO = clamp(occluded + g, vec3(0.0), vec3(1.0));
	ROUGHNESS = 0.96;
	METALLIC = 0.0;
	SPECULAR = 0.05;
	AO = mix(1.0, v_ao, 0.6);
	AO_LIGHT_AFFECT = 0.7;
}
