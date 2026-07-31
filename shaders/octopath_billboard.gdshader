shader_type spatial;
render_mode cull_disabled, depth_prepass_alpha, diffuse_burley, specular_disabled;

// 2.5D character billboards in the Octopath Traveler idiom.
//
// The quad yaws to face the camera but keeps its own up vector, so sprites
// stand upright in the world and never lie down when the camera tilts. Instead
// of the flat unlit look most billboards get, the normal is bent outward from
// the sprite's centre into a shallow cylinder, which makes the scene's
// directional light wrap around the character and gives the sprite volume.
//
// On top of that: a warm/cool light split matching the terrain, a rim light
// for separation from the background, a selectable outline, and a flash
// channel the simulation drives when the character is in a battle.

uniform sampler2D sprite_texture : source_color, filter_nearest, repeat_disable;
uniform vec4 modulate : source_color = vec4(1.0);
uniform vec4 rim_color : source_color = vec4(1.0, 0.86, 0.62, 1.0);
uniform vec4 shadow_tint : source_color = vec4(0.30, 0.34, 0.58, 1.0);
uniform vec4 outline_color : source_color = vec4(0.05, 0.04, 0.09, 1.0);
uniform float outline_width : hint_range(0.0, 8.0) = 1.0;
uniform float rim_strength : hint_range(0.0, 3.0) = 0.85;
uniform float wrap_amount : hint_range(0.0, 1.0) = 0.65;
uniform float alpha_cut : hint_range(0.0, 1.0) = 0.4;
uniform float flash : hint_range(0.0, 1.0) = 0.0;
uniform vec4 flash_color : source_color = vec4(1.0, 0.35, 0.25, 1.0);
uniform float bob_amount = 0.0;
uniform float bob_speed = 3.0;
uniform float saturation : hint_range(0.0, 2.0) = 1.15;

varying vec2 v_uv;
varying float v_facing;

void vertex() {
	// Y-axis billboard. The sprite's up vector stays world-up no matter how far
	// the camera tilts - only the yaw follows it. Building the basis in world
	// space from the camera's right vector (flattened onto the ground plane)
	// keeps the quad perfectly upright even in a near-top-down shot, where
	// naive view-space billboarding shears the character over.
	vec3 scale = vec3(
		length(MODEL_MATRIX[0].xyz),
		length(MODEL_MATRIX[1].xyz),
		length(MODEL_MATRIX[2].xyz));

	vec3 up = vec3(0.0, 1.0, 0.0);
	vec3 cam_right = INV_VIEW_MATRIX[0].xyz;
	vec3 flat_right = vec3(cam_right.x, 0.0, cam_right.z);
	// Degenerate only if the camera is rolled onto its side; fall back to +X.
	flat_right = length(flat_right) < 0.0001 ? vec3(1.0, 0.0, 0.0) : normalize(flat_right);
	vec3 forward = normalize(cross(flat_right, up));

	MODELVIEW_MATRIX = VIEW_MATRIX * mat4(
		vec4(flat_right * scale.x, 0.0),
		vec4(up * scale.y, 0.0),
		vec4(forward * scale.z, 0.0),
		MODEL_MATRIX[3]);

	VERTEX.y += sin(TIME * bob_speed + MODEL_MATRIX[3].x * 1.7) * bob_amount;

	v_uv = UV;
	// Bend the normal outward across the sprite into a shallow cylinder so the
	// scene's directional light wraps around the character and the flat quad
	// picks up volume instead of reading as a decal.
	vec3 bent_world = normalize(
		forward
		+ flat_right * (UV.x - 0.5) * 2.0 * wrap_amount
		+ up * 0.15);
	NORMAL = normalize((VIEW_MATRIX * vec4(bent_world, 0.0)).xyz);
	v_facing = 1.0;
}

vec3 saturate_color(vec3 c, float amount) {
	float l = dot(c, vec3(0.2126, 0.7152, 0.0722));
	return clamp(mix(vec3(l), c, amount), vec3(0.0), vec3(1.0));
}

void fragment() {
	vec4 tex = texture(sprite_texture, v_uv);

	// Outline: a transparent texel adjacent to an opaque one becomes ink.
	bool is_outline = false;
	if (outline_width > 0.0 && tex.a < alpha_cut) {
		vec2 texel = outline_width / vec2(textureSize(sprite_texture, 0));
		float ring = 0.0;
		ring = max(ring, texture(sprite_texture, v_uv + vec2(texel.x, 0.0)).a);
		ring = max(ring, texture(sprite_texture, v_uv - vec2(texel.x, 0.0)).a);
		ring = max(ring, texture(sprite_texture, v_uv + vec2(0.0, texel.y)).a);
		ring = max(ring, texture(sprite_texture, v_uv - vec2(0.0, texel.y)).a);
		ring = max(ring, texture(sprite_texture, v_uv + texel).a);
		ring = max(ring, texture(sprite_texture, v_uv - texel).a);
		ring = max(ring, texture(sprite_texture, v_uv + vec2(texel.x, -texel.y)).a);
		ring = max(ring, texture(sprite_texture, v_uv + vec2(-texel.x, texel.y)).a);
		is_outline = ring >= alpha_cut;
	}

	if (!is_outline && tex.a < alpha_cut) {
		discard;
	}

	vec3 base = outline_color.rgb;
	vec3 emit = outline_color.rgb * 0.15;

	if (!is_outline) {
		base = saturate_color(tex.rgb * modulate.rgb, saturation);

		// Vertical warm-to-cool ramp: feet sit in the terrain's shadow hue and
		// the head catches the key light, which is what sells the diorama depth.
		float ramp = clamp(v_uv.y, 0.0, 1.0);
		base = mix(base, base * shadow_tint.rgb, ramp * 0.45);

		// Rim light from the silhouette edges.
		float edge = smoothstep(0.34, 0.5, abs(v_uv.x - 0.5));
		vec3 rim = rim_color.rgb * edge * rim_strength;

		base = mix(base, flash_color.rgb, flash * 0.75);
		emit = rim * 0.55 + flash_color.rgb * flash * 0.6;
	}

	ALBEDO = base;
	ALPHA = 1.0;
	ROUGHNESS = 1.0;
	METALLIC = 0.0;
	EMISSION = emit;
	AO_LIGHT_AFFECT = 0.35;
}
