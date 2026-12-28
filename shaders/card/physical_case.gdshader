shader_type canvas_item;
render_mode blend_mix;

// Fake-3D physical keep-case renderer. Draws a single 2D quad covering card_size
// and analytically ray-intersects a rounded-bevel cuboid in perspective. All
// artwork comes from game_texture (RomM cover_url); spines are synthesized from
// cover palette colors + platform band color + an optional cached title alpha
// strip. The whole projected object and its floor shadow fit inside card_size,
// so EffectCompositor's outer rounded-rect mask never clips it.

uniform vec2 card_size = vec2(202.0, 270.0);
uniform vec2 draw_margin = vec2(0.0, 0.0);
uniform float effect_alpha : hint_range(0.0, 1.0) = 1.0;

uniform sampler2D game_texture : source_color, repeat_disable, filter_linear_mipmap;
uniform vec2 game_texture_size = vec2(256.0, 360.0);

// Loading skeleton shimmer (same style as base_card.gdshader, on front window).
uniform float loading_active : hint_range(0.0, 1.0) = 0.0;
uniform vec4 loading_base_color : source_color = vec4(0.16, 0.15, 0.18, 1.0);
uniform vec4 loading_shimmer_color : source_color = vec4(0.32, 0.31, 0.35, 1.0);

// Case geometry, normalized to box height H = 1.0.
uniform float face_w = 0.71;
uniform float box_depth = 0.074;
uniform vec4 shell_color : source_color = vec4(0.1, 0.11, 0.12, 1.0);
// Alpha 0 means "use platform shell_color".
uniform vec4 shell_color_override : source_color = vec4(0.0, 0.0, 0.0, 0.0);
uniform vec4 band_color : source_color = vec4(0.16, 0.18, 0.22, 1.0);
uniform float band_h = 0.085;

// Pose & camera projection (pushed from PhysicalCaseEffect).
uniform mat3 case_rot = mat3(1.0);      // box-local -> world
uniform mat3 case_rot_inv = mat3(1.0);  // world -> box-local
uniform float cam_dist = 5.0;           // camera z distance in world units
uniform float proj_scale = 200.0;       // pixels per world unit at z = 0
uniform vec2 proj_offset = vec2(0.0);   // screen center offset (pixels, y down)
uniform vec3 cam_origin_local = vec3(0.0, 0.0, 5.0);

// Look settings.

uniform float gloss_strength : hint_range(0.0, 1.0) = 0.38;
uniform float bevel_strength : hint_range(0.0, 1.0) = 0.55;
uniform int spine_mode = 0; // 0 = Palette, 1 = Shell, 2 = Dark
uniform float spine_text_on : hint_range(0.0, 1.0) = 1.0;
uniform float shadow_strength : hint_range(0.0, 1.0) = 0.42;

// Cover palette (game.cover_* when available, GPU mip samples otherwise).
uniform float use_game_palette = 0.0;
uniform vec4 palette_primary : source_color = vec4(0.35, 0.45, 0.65, 1.0);
uniform vec4 palette_secondary : source_color = vec4(0.20, 0.25, 0.40, 1.0);
uniform vec4 palette_tertiary : source_color = vec4(0.70, 0.40, 0.30, 1.0);

// Optional white-on-transparent spine title strip (alpha holds glyph coverage).
// Anisotropic filtering keeps narrow oblique spines crisp instead of smeared.
uniform sampler2D spine_tex : repeat_disable, filter_linear_mipmap_anisotropic;
uniform float spine_tex_ready = 0.0;
uniform float spine_center_u = 0.5;

const float SPINE_TEX_W = 64.0;
const float SPINE_TEX_H = 640.0;


float box2d_sdf(vec2 p, vec2 b, float r) {
	vec2 q = abs(p) - b + vec2(r);
	return length(max(q, vec2(0.0))) + min(max(q.x, q.y), 0.0) - r;
}


vec3 sample_loading_shimmer(vec2 uv) {
	float pulse = (sin(TIME * 2.2 * 1.5) * 0.5 + 0.5) * 0.25;
	vec3 dynamic_base = mix(loading_base_color.rgb, loading_shimmer_color.rgb, pulse);
	vec2 sweep_dir = vec2(cos(radians(25.0)), sin(radians(25.0)));
	float proj = dot(uv - vec2(0.5), sweep_dir);
	float sweep_pos = mod(TIME * 2.2, 2.2) - 1.1;
	float norm_dist = (proj - sweep_pos) / 0.3;
	float wave = exp(-0.5 * norm_dist * norm_dist) * 0.8;
	return mix(dynamic_base, loading_shimmer_color.rgb, wave);
}


// Full-bleed front face: center-crop cover across the entire front face with
// no drawn border frame or inner bezel shading. Overflowing edges are cut off.
vec3 sample_cover_window(vec2 uv) {
	if (loading_active > 0.5) {
		return sample_loading_shimmer(uv);
	}
	float tex_aspect = game_texture_size.x / max(game_texture_size.y, 1.0);
	float win_aspect = max(face_w, 1e-3); // front face width (H = 1.0)
	vec2 sc = vec2(1.0);
	if (win_aspect > tex_aspect) {
		sc.y = tex_aspect / win_aspect;
	} else {
		sc.x = win_aspect / tex_aspect;
	}
	vec2 crop_uv = uv * sc + (vec2(1.0) - sc) * 0.5;
	return texture(game_texture, crop_uv).rgb;
}


// View-dependent studio softbox + strip-light reflections in world space, so
// gloss moves across the sleeve as the box rotates on focus. Tuned so the
// reflection lobe of a front-facing case crosses the bands at rest angles.
vec3 apply_sleeve_gloss(vec3 col, vec3 N_w, vec3 V_w, float strength) {
	vec3 Nw = normalize(N_w);
	vec3 R_w = reflect(-V_w, Nw);
	// Diagonal coordinate on reflection sphere across typical case yaw/pitch.
	float d1 = R_w.x * 0.80 + R_w.y * 1.30 - R_w.z * 0.42;
	float band_soft = exp(-pow((d1 - 0.12) / 0.24, 2.0));
	float band_strip = exp(-pow((d1 - 0.52) / 0.045, 2.0));
	float fres = pow(1.0 - clamp(dot(Nw, V_w), 0.0, 1.0), 3.0);

	float sheen = (band_soft * 0.24 + band_strip * 0.38 + fres * 0.28) * strength;
	return 1.0 - (1.0 - col) * (1.0 - clamp(vec3(sheen), 0.0, 1.0));
}


void fragment() {
	// Symmetric draw_rect around card_size (same convention as drop_shadow).
	vec2 total_size = card_size + draw_margin * 2.0;
	vec2 p_px = UV * total_size - total_size * 0.5 - proj_offset;

	// World-space perspective ray from camera at (0, 0, cam_dist).
	vec3 P_w = vec3(p_px.x / proj_scale, -p_px.y / proj_scale, 0.0);
	vec3 cam_w = vec3(0.0, 0.0, cam_dist);
	vec3 rd_w = normalize(P_w - cam_w);

	// Box-local ray (box centered at local origin, height = 1.0).
	vec3 ro = cam_origin_local;
	vec3 rd = normalize(case_rot_inv * rd_w);

	vec3 B = vec3(face_w, 1.0, box_depth) * 0.5;
	vec3 safe_rd = vec3(
		abs(rd.x) < 1e-6 ? 1e-6 : rd.x,
		abs(rd.y) < 1e-6 ? 1e-6 : rd.y,
		abs(rd.z) < 1e-6 ? 1e-6 : rd.z
	);
	vec3 inv_rd = 1.0 / safe_rd;
	vec3 t0 = (-B - ro) * inv_rd;
	vec3 t1 = (B - ro) * inv_rd;
	vec3 tmin_v = min(t0, t1);
	vec3 tmax_v = max(t0, t1);
	float t_enter = max(max(max(tmin_v.x, tmin_v.y), tmin_v.z), 0.0);
	float t_exit = min(min(tmax_v.x, tmax_v.y), tmax_v.z);
	bool hit = (t_exit >= t_enter) && (t_exit > 0.0);

	// Ground-projected soft shadow on floor plane below box (world y = -0.525):
	// a tight contact shadow hugging the base plus a directional cast shadow.
	vec3 L_w = normalize(vec3(-0.35, 0.72, 0.60));
	float shadow_a = 0.0;
	if (shadow_strength > 0.001 && rd_w.y < -0.012) {
		float ground_y = -0.52;
		float tg = (ground_y - cam_w.y) / rd_w.y;
		vec3 Pg = cam_w + rd_w * tg;
		float soft_px = max(card_size.y * 0.022, 4.0);

		// Contact footprint directly beneath box base.
		vec3 sl_c = case_rot_inv * Pg;
		float d_c = box2d_sdf(sl_c.xz, vec2(B.x, B.z), 0.016);
		float px_c = proj_scale * (cam_dist / max(cam_dist - Pg.z, 0.5));
		float contact = 1.0 - smoothstep(-soft_px * 0.3, soft_px * 1.1, d_c * px_c);

		// Directional cast shadow shifted along light direction.
		vec3 Ps = Pg + L_w * (0.18 / L_w.y);
		vec3 sl = case_rot_inv * Ps;
		float d_s = box2d_sdf(sl.xz, vec2(B.x, B.z), 0.02);
		float px_at_g = proj_scale * (cam_dist / max(cam_dist - Ps.z, 0.5));
		float cast_s = 1.0 - smoothstep(-soft_px * 0.4, soft_px * 1.8, d_s * px_at_g);

		shadow_a = max(contact * 0.85, cast_s * 0.55) * shadow_strength;
		shadow_a *= smoothstep(0.012, 0.09, -rd_w.y);
	}

	vec3 col = vec3(0.0);
	float box_a = 0.0;

	if (hit) {
		vec3 hp = ro + rd * t_enter;

		// Face id from dominant entry plane: 0 front, 1 left spine, 2 right side,
		// 3 top, 4 bottom.
		int face_id = 0;
		if (abs(tmin_v.z - t_enter) < 1e-4) {
			face_id = (hp.z >= 0.0) ? 0 : 5; // 5 = back
		} else if (abs(tmin_v.x - t_enter) < 1e-4) {
			face_id = (hp.x < 0.0) ? 1 : 2;
		} else {
			face_id = (hp.y >= 0.0) ? 3 : 4;
		}

		// Face-local 2D coordinates, half extents, normal, and tangent basis.
		vec2 f2 = hp.xy;
		vec2 B2 = B.xy;
		vec3 N_face = vec3(0.0, 0.0, 1.0);
		vec3 T1 = vec3(1.0, 0.0, 0.0);
		vec3 T2 = vec3(0.0, 1.0, 0.0);

		if (face_id == 1) {
			f2 = vec2(hp.z, hp.y);
			B2 = vec2(B.z, B.y);
			N_face = vec3(-1.0, 0.0, 0.0);
			T1 = vec3(0.0, 0.0, 1.0);
			T2 = vec3(0.0, 1.0, 0.0);
		} else if (face_id == 2) {
			f2 = vec2(-hp.z, hp.y);
			B2 = vec2(B.z, B.y);
			N_face = vec3(1.0, 0.0, 0.0);
			T1 = vec3(0.0, 0.0, -1.0);
			T2 = vec3(0.0, 1.0, 0.0);
		} else if (face_id == 3) {
			f2 = hp.xz;
			B2 = B.xz;
			N_face = vec3(0.0, 1.0, 0.0);
			T1 = vec3(1.0, 0.0, 0.0);
			T2 = vec3(0.0, 0.0, 1.0);
		} else if (face_id == 4) {
			f2 = hp.xz;
			B2 = B.xz;
			N_face = vec3(0.0, -1.0, 0.0);
			T1 = vec3(1.0, 0.0, 0.0);
			T2 = vec3(0.0, 0.0, -1.0);
		} else if (face_id == 5) {
			f2 = -hp.xy;
			B2 = B.xy;
			N_face = vec3(0.0, 0.0, -1.0);
			T1 = vec3(-1.0, 0.0, 0.0);
			T2 = vec3(0.0, 1.0, 0.0);
		}

		vec3 hp_w = case_rot * hp;
		float px_per_unit = proj_scale * (cam_dist / max(cam_dist - hp_w.z, 0.5));

		vec2 d2 = B2 - abs(f2);
		float edge_min = min(d2.x, d2.y);
		float edge_px = edge_min * px_per_unit;
		float cov = clamp(edge_px + 0.5, 0.0, 1.0);

		// Smooth bevel normal bent toward nearest face edges.
		float bw = 0.011;
		float wx = clamp(1.0 - d2.x / bw, 0.0, 1.0);
		float wy = clamp(1.0 - d2.y / bw, 0.0, 1.0);
		vec3 bend = T1 * (sign(f2.x) * wx * wx) + T2 * (sign(f2.y) * wy * wy);
		vec3 N_loc = normalize(N_face + bend * mix(0.0, 1.75, bevel_strength));

		vec3 L_loc = normalize(case_rot_inv * L_w);
		vec3 V_loc = normalize(cam_origin_local - hp);
		vec3 V_w = normalize(cam_w - hp_w);
		vec3 N_w = normalize(case_rot * N_loc);
		vec3 H_loc = normalize(L_loc + V_loc);

		vec3 shell_eff = shell_color_override.a > 0.001 ? shell_color_override.rgb : shell_color.rgb;
		float ndl = clamp(dot(N_loc, L_loc), 0.0, 1.0);
		float ndh = max(dot(N_loc, H_loc), 0.0);
		float spec_tight = pow(ndh, 72.0);
		float spec_soft = pow(ndh, 10.0) * 0.25;

		if (face_id == 0) {
			// Front face: pure full-bleed cover art right to the outer edge.
			vec2 front_uv = vec2(hp.x / (2.0 * B.x) + 0.5, 0.5 - hp.y);
			col = sample_cover_window(front_uv);

			// Plastic sleeve gloss + specular only (never a bezel border/band).
			col = apply_sleeve_gloss(col, N_w, V_w, gloss_strength);
			float pl_spec = (spec_tight * 0.35 + spec_soft * 0.15) * (0.3 + 0.7 * gloss_strength);
			col = 1.0 - (1.0 - col) * (1.0 - clamp(vec3(pl_spec), vec3(0.0), vec3(1.0)));
			// Subtle outer-edge catch-light strictly inside bevel width (bw = 0.011).
			col += vec3(max(dot(N_loc, L_loc) - 0.75, 0.0) * 0.5 * bevel_strength);
		} else if (face_id == 1) {
			// Left spine: palette / shell / dark gradient + band + title alpha.
			float su = clamp(hp.z / box_depth + 0.5, 0.0, 1.0);
			float sv = clamp(0.5 - hp.y, 0.0, 1.0);

			vec3 p1 = palette_primary.rgb;
			vec3 p2 = palette_secondary.rgb;
			if (use_game_palette < 0.5) {
				p1 = textureLod(game_texture, vec2(0.5, 0.22), 5.0).rgb;
				p2 = textureLod(game_texture, vec2(0.5, 0.78), 5.0).rgb;
			}

			if (spine_mode == 0) {
				col = mix(p1, p2, smoothstep(0.0, 1.0, sv));
			} else if (spine_mode == 1) {
				col = shell_eff;
			} else {
				col = mix(vec3(0.11, 0.12, 0.14), p1, 0.22);
			}

			// ONE ink color for the entire spine, from sv-independent background
			// reference color (never varies along spine height).
			vec3 bg_ref = mix(p1, p2, 0.5);
			if (spine_mode == 1) {
				bg_ref = shell_eff;
			} else if (spine_mode == 2) {
				bg_ref = mix(vec3(0.11, 0.12, 0.14), p1, 0.22);
			}
			float mid_lum = dot(bg_ref, vec3(0.299, 0.587, 0.114));
			vec3 spine_ink = (mid_lum > 0.5) ? vec3(0.09, 0.10, 0.12) : vec3(0.98, 0.98, 0.99);

			// Console band at top of spine.
			float band_dist_px = (band_h - sv) * px_per_unit;
			float band_mask = clamp(band_dist_px + 0.5, 0.0, 1.0);
			vec3 band_col = band_color.rgb;
			if (spine_mode == 1) {
				band_col = shell_eff * 0.78;
			} else if (spine_mode == 2) {
				band_col = shell_eff * 0.62;
			}
			// Keep band distinct from body when body happens to match closely.
			col = mix(col, band_col, band_mask);
			float div_px = abs(band_dist_px);
			float div_line = 1.0 - smoothstep(0.4, 1.4, div_px);
			col = mix(col, band_col + vec3(0.25), div_line * 0.30);

			// Fine edge pinstripes / side shading along spine borders.
			float side_px = min(su, 1.0 - su) * box_depth * px_per_unit;
			float side_dark = 1.0 - smoothstep(0.5, 3.5, side_px);
			col *= (1.0 - side_dark * 0.24);

			// Convex spine curvature shading on background first (before ink).
			float curve_sh = mix(0.82, 1.04, sin(su * 3.14159265));
			vec3 N_sp = normalize(N_loc + T1 * ((su - 0.5) * 0.4));
			col *= curve_sh * mix(0.88, 1.04, clamp(dot(N_sp, L_loc), 0.0, 1.0));

			// Square-texel spine text mapping: u and v advance at identical physical
			// scale on the 3D spine face (no horizontal stretch, works at any depth/yaw).
			if (spine_text_on > 0.5 && spine_tex_ready > 0.5) {
				float body_top = band_h + 0.018;
				float body_bot = 0.975;
				float body_h = max(body_bot - body_top, 0.05);
				float tv = (sv - body_top) / body_h;
				float tv_mask = smoothstep(0.0, 0.008, tv) * smoothstep(1.0, 0.992, tv);
				// Full texture height maps to body_h world units; square texels mean
				// full texture width maps to body_h * (SPINE_TEX_W / SPINE_TEX_H).
				float tex_world_w = body_h * (SPINE_TEX_W / SPINE_TEX_H);
				float tu = spine_center_u + (su - 0.5) * (box_depth / max(tex_world_w, 1e-4));
				float tu_mask = smoothstep(0.0, 0.02, tu) * smoothstep(1.0, 0.98, tu);
				float glyph_a = texture(spine_tex, vec2(clamp(tu, 0.0, 1.0), clamp(tv, 0.0, 1.0))).a * tv_mask * tu_mask * spine_text_on;
				col = mix(col, spine_ink, clamp(glyph_a, 0.0, 1.0));
			}

			// Thin plastic sleeve sheen over both ink and background.
			float sp_spec = (pow(max(dot(N_sp, H_loc), 0.0), 48.0) * 0.2) * (0.4 + 0.6 * gloss_strength);
			col = 1.0 - (1.0 - col) * (1.0 - vec3(clamp(sp_spec, 0.0, 1.0)));
			col = apply_sleeve_gloss(col, normalize(case_rot * N_sp), V_w, gloss_strength * 0.45);
		} else {
			// Plastic thickness faces: right open edge, top, bottom, back.
			col = shell_eff * mix(0.62, 1.10, ndl);
			if (face_id == 3) {
				col *= 1.06; // subtle top sky bounce
			} else if (face_id == 4) {
				col *= 0.80;
			}
			// Crisp plastic bevel catch-light + specular.
			col += vec3(max(dot(N_loc, L_loc) - 0.55, 0.0) * 0.85 * (0.4 + 0.6 * bevel_strength));
			float pl_spec = (spec_tight * 0.75 + spec_soft * 0.8) * (0.35 + 0.65 * gloss_strength);
			col = 1.0 - (1.0 - col) * (1.0 - clamp(vec3(pl_spec), vec3(0.0), vec3(1.0)));
			// Subtle reflection streak on thickness for molded plastic feel.
			float th_sheen = smoothstep(0.55, 0.98, dot(reflect(-V_w, N_w), normalize(vec3(-0.3, 0.5, 0.8)))) * 0.16 * gloss_strength;
			col = min(col + vec3(th_sheen), vec3(1.0));
		}

		box_a = cov;
	}

	float final_box_a = box_a * effect_alpha;
	float out_a = final_box_a + shadow_a * (1.0 - final_box_a);
	if (out_a <= 0.002) {
		discard;
	}
	// Porter-Duff source-over with black floor shadow behind the box.
	vec3 out_rgb = col * final_box_a / max(out_a, 1e-5);
	COLOR = vec4(out_rgb, out_a);
}
