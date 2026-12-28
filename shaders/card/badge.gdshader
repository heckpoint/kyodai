shader_type canvas_item;

// Small capsule badge. The effect supplies a badge-local rect, so UV covers
// only this capsule rather than the entire media panel.
uniform vec2 badge_size_pixels = vec2(96.0, 20.0);
uniform float badge_inner_radius = 1.0;
uniform vec4 badge_color : source_color = vec4(0.08, 0.08, 0.08, 0.85);
uniform sampler2D icon_texture : source_color;
uniform bool has_icon_texture = false;
uniform vec4 icon_color : source_color = vec4(1.0, 1.0, 1.0, 1.0);
uniform vec4 icon_rect = vec4(0.0, 0.0, 0.0, 0.0); // x, y, width, height in badge-local pixels
uniform float effect_alpha : hint_range(0.0, 1.0) = 1.0;

void fragment() {
	vec2 pixel_pos = UV * badge_size_pixels;
	float radius = min(badge_size_pixels.x, badge_size_pixels.y) * 0.5 * clamp(badge_inner_radius, 0.0, 1.0);
	vec2 q = abs(pixel_pos - badge_size_pixels * 0.5) - (badge_size_pixels * 0.5 - vec2(radius));
	float distance_to_edge = length(max(q, vec2(0.0))) + min(max(q.x, q.y), 0.0) - radius;
	float aa_width = max(fwidth(distance_to_edge), 0.5);
	float alpha = 1.0 - smoothstep(-aa_width, aa_width, distance_to_edge);
	vec4 final_color = vec4(badge_color.rgb, badge_color.a * alpha);

	if (has_icon_texture && icon_rect.z > 0.0 && icon_rect.w > 0.0) {
		vec2 local_pos = pixel_pos - icon_rect.xy;
		if (local_pos.x >= 0.0 && local_pos.x <= icon_rect.z && local_pos.y >= 0.0 && local_pos.y <= icon_rect.w) {
			vec4 tex_sample = texture(icon_texture, local_pos / icon_rect.zw);
			vec4 icon_col = vec4(icon_color.rgb, tex_sample.a * icon_color.a);
			final_color = vec4(mix(final_color.rgb, icon_col.rgb, icon_col.a), max(final_color.a, icon_col.a));
		}
	}

	final_color.a *= effect_alpha;
	COLOR = final_color;
}
