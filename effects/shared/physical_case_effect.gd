class_name PhysicalCaseEffect
extends EffectBase

## 3D keep-case presentation built from RomM cover_url art, cover palette and
## platform slug. No extra artwork downloads or metadata are required.
##
## Replaces the flat base cover layer while active (EffectStack hides "base" via
## replaces_base_media()), renders the whole projected box + floor shadow inside
## card_size, and supports focus rotation via linked focus overrides on FLOAT
## settings (yaw_deg, pitch_deg, case_scale, gloss_strength, ...).

static func get_allowed_contexts() -> Array[String]:
	return ["base_card", "focus_card"]

static func is_material_shareable() -> bool:
	return false

static func is_theme_adaptive() -> bool:
	return false

var _game: GameResource = null
var _spec: Dictionary = {}
var _resolved_is_flat: bool = false
var _spec_cache_key: String = ""

var _pal_primary: Color = Color(0.35, 0.45, 0.65)
var _pal_secondary: Color = Color(0.20, 0.25, 0.40)
var _pal_tertiary: Color = Color(0.70, 0.40, 0.30)
var _use_game_palette: float = 0.0

var _spine_tex: Texture2D = null
var _spine_tex_key: String = ""
var _palette_signal_source: Object = null
var _effect_alpha: float = 1.0

## Fixed fraction of media height used for unit box height at case_scale = 1.
## Independent of yaw/pitch so rotation never rescales the box to fit a pose.
const BASE_PROJ_FILL: float = 0.80

func _init():
	super._init()
	effect_id = "physical_case"


func _setup_shader() -> void:
	var mat = _material as ShaderMaterial
	mat.shader = preload("res://shaders/card/physical_case.gdshader")


func initialize(container: MediaContainer, settings: Dictionary) -> void:
	super.initialize(container, settings)
	_connect_palette_signal()
	_refresh_game_data()


func rebind_media_container(container: MediaContainer) -> void:
	super.rebind_media_container(container)
	_apply_self_visibility()


func free_rid() -> void:
	_disconnect_palette_signal()
	_spine_tex = null
	_spine_tex_key = ""
	_game = null
	super.free_rid()


func set_visible(value: bool) -> void:
	super.set_visible(value)
	_apply_self_visibility()


var _rs_visible: bool = true

func _apply_self_visibility() -> void:
	_rs_visible = _visible and not _resolved_is_flat
	if _canvas_item_rid.is_valid():
		RenderingServer.canvas_item_set_visible(_canvas_item_rid, _rs_visible)


func set_offset_rect(rect: Rect2) -> void:
	super.set_offset_rect(rect)
	# EffectBase.set_offset_rect writes _visible to RS; restore flat-fallback hiding.
	_apply_self_visibility()


## Expanded fixed draw quad (symmetric around card_size center, independent of
## pose settings) so rotated/expanded cases and floor shadows are never clipped.
func get_draw_rect() -> Rect2:
	var cs := media_container.size if media_container != null else Vector2(202, 270)
	var margin := _draw_margin_for_size(cs)
	return Rect2(-margin, cs + margin * 2.0)


static func _draw_margin_for_size(cs: Vector2) -> Vector2:
	return Vector2(cs.y * 0.75, cs.y * 0.25)


func replaces_base_media() -> bool:
	return _visible and not _resolved_is_flat and media_container != null


func set_game_context(game: GameResource) -> void:
	_game = game
	_refresh_game_data()
	if media_container != null and _material != null:
		_update_shader_params()


func _apply_settings() -> void:
	_refresh_spec()
	_apply_self_visibility()


func _refresh_spec() -> void:
	var model_mode := int(_settings.get("model_mode", 0))
	var fallback_mode := int(_settings.get("fallback_mode", 0))
	var slug := _game.platform_slug if _game != null else ""
	var key := "%s|%d|%d" % [slug, model_mode, fallback_mode]
	if key == _spec_cache_key and not _spec.is_empty():
		return
	_spec_cache_key = key
	var resolved := CaseModelSpec.resolve(slug, model_mode, fallback_mode)
	_spec = CaseModelSpec.spec_for_id(resolved["id"])
	_resolved_is_flat = bool(resolved["is_flat"])


func _refresh_game_data() -> void:
	_refresh_spec()
	_refresh_palette_vars()
	_sync_spine_texture()
	_apply_self_visibility()


func _refresh_palette_vars() -> void:
	_use_game_palette = 0.0
	if _game == null:
		return
	var c1: Color = _game.cover_primary_color
	var c2: Color = _game.cover_secondary_color
	var c3: Color = _game.cover_tertiary_color
	if c1.a > 0.05:
		_pal_primary = Color(c1.r, c1.g, c1.b, 1.0)
		_use_game_palette = 1.0
		# Secondary/tertiary can occasionally be missing; fall back gracefully.
		_pal_secondary = Color(c2.r, c2.g, c2.b, 1.0) if c2.a > 0.05 else _pal_primary.darkened(0.3)
		_pal_tertiary = Color(c3.r, c3.g, c3.b, 1.0) if c3.a > 0.05 else _pal_primary.lightened(0.3)


func _sync_spine_texture() -> void:
	var want_text := bool(_settings.get("spine_text", true))
	var title := _game.title if _game != null else ""
	var key := CaseSpineTextureCache._normalize_key(title) if want_text else ""
	if key == "":
		_spine_tex = null
		_spine_tex_key = ""
		return
	if key == _spine_tex_key and _spine_tex != null:
		return
	# Never show another game's spine title on a recycled card.
	_spine_tex_key = key
	_spine_tex = CaseSpineTextureCache.request(title, self, &"_on_spine_texture_ready")


func _on_spine_texture_ready(key: String, tex: ImageTexture) -> void:
	if key != _spine_tex_key:
		return
	if not bool(_settings.get("spine_text", true)):
		return
	_spine_tex = tex
	_mark_shader_params_dirty()


func _find_data_manager() -> Node:
	var ml := Engine.get_main_loop()
	if ml is SceneTree:
		var root := (ml as SceneTree).root
		if root != null:
			return root.get_node_or_null("DataManager")
	return null


func _connect_palette_signal() -> void:
	if _palette_signal_source != null and is_instance_valid(_palette_signal_source):
		if _palette_signal_source.has_signal("cover_palette_updated") \
			and not _palette_signal_source.is_connected("cover_palette_updated", _on_cover_palette_updated):
			_palette_signal_source.connect("cover_palette_updated", _on_cover_palette_updated)
		return
	var dm := _find_data_manager()
	if dm != null and dm.has_signal("cover_palette_updated"):
		_palette_signal_source = dm
		dm.connect("cover_palette_updated", _on_cover_palette_updated)


func _disconnect_palette_signal() -> void:
	if _palette_signal_source != null and is_instance_valid(_palette_signal_source):
		if _palette_signal_source.has_signal("cover_palette_updated") \
			and _palette_signal_source.is_connected("cover_palette_updated", _on_cover_palette_updated):
			_palette_signal_source.disconnect("cover_palette_updated", _on_cover_palette_updated)
	_palette_signal_source = null


func _on_cover_palette_updated(url: String) -> void:
	if _game == null or not is_instance_valid(_game):
		return
	if _game.cover_url != url:
		return
	# Pull freshly persisted palette colors once (only for visible matching cards).
	var dm := _palette_signal_source
	if dm != null and dm.has_method("get_game_by_id") and _game.romm_id > 0:
		var fresh = dm.get_game_by_id(_game.romm_id)
		if fresh != null:
			_game.cover_primary_color = fresh.cover_primary_color
			_game.cover_secondary_color = fresh.cover_secondary_color
			_game.cover_tertiary_color = fresh.cover_tertiary_color
			_game.cover_colors_version = fresh.cover_colors_version
	_refresh_palette_vars()
	_mark_shader_params_dirty()


func _compute_pose_and_projection() -> Dictionary:
	var yaw_deg := float(_settings.get("yaw_deg", 34.0))
	var pitch_deg := float(_settings.get("pitch_deg", 12.0))
	var perspective := clampf(float(_settings.get("perspective", 0.85)), 0.0, 1.0)
	var case_scale := clampf(float(_settings.get("case_scale", 1.0)), 0.2, 3.0)

	var rot_basis := Basis(Vector3.UP, deg_to_rad(yaw_deg)) * Basis(Vector3.RIGHT, deg_to_rad(pitch_deg))
	var inv_basis := rot_basis.transposed()
	var cam_dist := lerpf(9.0, 2.2, perspective)
	var cs := media_container.size if media_container != null else Vector2(202, 270)

	# Fixed scale anchored to card height and case_scale ONLY — never fitted to
	# current pose width/height, so rotating from spine to front keeps height
	# steady and widens naturally instead of shrinking to fit.
	var proj_scale := cs.y * BASE_PROJ_FILL * case_scale
	# Fixed pivot independent of yaw/pitch/case_scale: pure rigid rotation
	# around box center (local origin) and uniform case_scale about that pivot.
	var proj_offset := Vector2(0.0, -cs.y * 0.02)

	return {
		"rot": rot_basis,
		"inv_rot": inv_basis,
		"cam_dist": cam_dist,
		"proj_scale": proj_scale,
		"proj_offset": proj_offset,
		"cam_origin_local": inv_basis * Vector3(0.0, 0.0, cam_dist),
	}


func _update_shader_params() -> void:
	if not media_container:
		return

	_set_shader_param("card_size", media_container.size)
	_set_shader_param("draw_margin", _draw_margin_for_size(media_container.size))
	_set_shader_param("effect_alpha", _effect_alpha)

	var tex: Texture2D = media_container.texture
	if tex != null:
		_set_shader_param("game_texture", tex)
		_set_shader_param("game_texture_size", Vector2(tex.get_width(), tex.get_height()))
	else:
		_set_shader_param("game_texture", null)
		var fb := get_fallback_texture()
		_set_shader_param("game_texture_size", Vector2(fb.get_width(), fb.get_height()))

	_set_shader_param("loading_active", 1.0 if media_container.loading_active else 0.0)
	var shimmer_base := M3Theme.get_elevation_surface(5)
	_set_shader_param("loading_base_color", shimmer_base)
	_set_shader_param("loading_shimmer_color", shimmer_base.lightened(0.18))

	_set_shader_param("face_w", _spec.get("face_w", 0.71))
	_set_shader_param("box_depth", _spec.get("depth", 0.074))
	_set_shader_param("shell_color", _spec.get("shell", Color("#191b20")))
	_set_shader_param("band_color", _spec.get("band", Color("#242830")))
	_set_shader_param("band_h", _spec.get("band_h", 0.085))

	var custom_shell := bool(_settings.get("override_shell_color", false))
	var sc: Color = _settings.get("shell_color", Color("#1c1f26"))
	_set_shader_param("shell_color_override", Color(sc.r, sc.g, sc.b, 1.0 if custom_shell else 0.0))

	_set_shader_param("gloss_strength", float(_settings.get("gloss_strength", 0.38)))
	_set_shader_param("bevel_strength", float(_settings.get("bevel_strength", 0.55)))
	_set_shader_param("spine_mode", int(_settings.get("spine_mode", 0)))
	_set_shader_param("spine_text_on", 1.0 if bool(_settings.get("spine_text", true)) else 0.0)
	_set_shader_param("shadow_strength", float(_settings.get("shadow_strength", 0.42)))

	_set_shader_param("use_game_palette", _use_game_palette)
	_set_shader_param("palette_primary", _pal_primary)
	_set_shader_param("palette_secondary", _pal_secondary)
	_set_shader_param("palette_tertiary", _pal_tertiary)

	if _spine_tex != null and _spine_tex_key != "":
		_set_shader_param("spine_tex", _spine_tex)
		_set_shader_param("spine_tex_ready", 1.0)
		_set_shader_param("spine_center_u", float(_spine_tex.get_meta("center_u", 0.5)))
	else:
		_set_shader_param("spine_center_u", 0.5)
		_set_shader_param("spine_tex", get_fallback_texture())
		_set_shader_param("spine_tex_ready", 0.0)

	var pose := _compute_pose_and_projection()
	_set_shader_param("case_rot", pose["rot"])
	_set_shader_param("case_rot_inv", pose["inv_rot"])
	_set_shader_param("cam_dist", pose["cam_dist"])
	_set_shader_param("proj_scale", pose["proj_scale"])
	_set_shader_param("proj_offset", pose["proj_offset"])
	_set_shader_param("cam_origin_local", pose["cam_origin_local"])

func set_effect_alpha(value: float) -> void:
	_effect_alpha = value
	super.set_effect_alpha(value)


func get_settings_schema() -> Array[SettingsVar]:
	var schema: Array[SettingsVar] = []
	var Type = SettingsVar.SettingType
	var State = SettingsVar.SettingState

	var model_var := SettingsVar.new(Type.ENUM, 0, State.ENABLED, "Case Model", "Auto picks a physical case from the game's platform", 0, 0, 1, CaseModelSpec.MODEL_MODE_OPTIONS)
	model_var.property_name = "model_mode"
	schema.append(model_var)

	var fallback_var := SettingsVar.new(Type.ENUM, 0, State.ENABLED, "Other Platforms", "What to show for cartridge/unmapped platforms in Auto mode", 0, 0, 1, ["DVD Keep Case", "Flat Cover"])
	fallback_var.property_name = "fallback_mode"
	fallback_var.metadata["visible_if"] = {"property": "model_mode", "values": [0]}
	schema.append(fallback_var)

	var yaw_var := SettingsVar.new(Type.FLOAT, 34.0, State.ENABLED, "Rotation (Yaw)", "Positive turns the left spine toward you (+90 = pure spine view); negative shows the open side edge (-90)", -90.0, 90.0, 0.5)
	yaw_var.property_name = "yaw_deg"
	schema.append(yaw_var)

	var pitch_var := SettingsVar.new(Type.FLOAT, 12.0, State.ENABLED, "Tilt (Pitch)", "Positive tilts the top toward you, showing the top edge", -25.0, 25.0, 0.5)
	pitch_var.property_name = "pitch_deg"
	schema.append(pitch_var)

	var persp_var := SettingsVar.new(Type.FLOAT, 0.85, State.ENABLED, "Perspective", "0 = near-orthographic, 1 = strong perspective foreshortening", 0.0, 1.0, 0.01)
	persp_var.property_name = "perspective"
	schema.append(persp_var)

	var scale_var := SettingsVar.new(Type.FLOAT, 1.0, State.ENABLED, "Size", "Uniform scale of the 3D case (independent of rotation)", 0.4, 1.6, 0.01)
	scale_var.property_name = "case_scale"
	schema.append(scale_var)

	var gloss_var := SettingsVar.new(Type.FLOAT, 0.38, State.ENABLED, "Sleeve Gloss", "Plastic sleeve reflection intensity", 0.0, 1.0, 0.01)
	gloss_var.property_name = "gloss_strength"
	schema.append(gloss_var)

	var bevel_var := SettingsVar.new(Type.FLOAT, 0.55, State.ENABLED, "Edge Bevel", "Rounded plastic edge highlight strength", 0.0, 1.0, 0.01)
	bevel_var.property_name = "bevel_strength"
	schema.append(bevel_var)

	var spine_var := SettingsVar.new(Type.ENUM, 0, State.ENABLED, "Spine Style", "How synthesized spines are colored", 0, 0, 1, ["Palette", "Shell Color", "Dark"])
	spine_var.property_name = "spine_mode"
	schema.append(spine_var)

	var stext_var := SettingsVar.new(Type.BOOL, true, State.ENABLED, "Spine Title", "Print the game title vertically along synthesized spines", 0, 0, 0)
	stext_var.property_name = "spine_text"
	schema.append(stext_var)

	var custom_var := SettingsVar.new(Type.BOOL, false, State.ENABLED, "Custom Plastic Color", "Override the platform's case plastic color", 0, 0, 0)
	custom_var.property_name = "override_shell_color"
	schema.append(custom_var)

	var shell_var := SettingsVar.new(Type.COLOR, Color("#1c1f26"), State.ENABLED, "Plastic Color", "Case plastic tint when Custom Plastic Color is enabled", 0, 0, 0)
	shell_var.property_name = "shell_color"
	shell_var.metadata["visible_if"] = {"property": "override_shell_color", "values": [true]}
	schema.append(shell_var)

	var shadow_var := SettingsVar.new(Type.FLOAT, 0.42, State.ENABLED, "Shadow Strength", "Floor shadow opacity beneath the case", 0.0, 1.0, 0.01)
	shadow_var.property_name = "shadow_strength"
	schema.append(shadow_var)

	return schema
