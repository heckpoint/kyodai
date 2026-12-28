class_name BadgeEffect
extends EffectBase

## General capsule badge: a small rounded background with optional icon and
## direct font rendering on this effect's own RenderingServer canvas item.
## Programmatic badges (Ports) and Card Designer badge_text use the same path.

var _icon_texture: Texture2D = null
var _text_canvas_item: RID = RID()
var _pill_rect := Rect2()
var _icon_rect := Vector4(0, 0, 0, 0)
var _text_origin := Vector2.ZERO
var _text_width := 0.0
var _font_size := 10
var _font: Font = null
var _effect_alpha := 1.0
var _text_override := ""
var _background_override := Color.TRANSPARENT
var _foreground_override := Color.TRANSPARENT
var _has_content_override := false


static func get_allowed_contexts() -> Array[String]:
	return ["hero", "base_card", "focus_card"]


func _init():
	super._init()
	effect_id = "badge"


func _setup_shader() -> void:
	var mat = _material as ShaderMaterial
	mat.shader = preload("res://shaders/card/badge.gdshader")


func _current_text() -> String:
	if _has_content_override:
		return _text_override
	return str(_settings.get("badge_text", ""))


func _current_background() -> Color:
	if _has_content_override:
		return _background_override
	return _settings.get("badge_color", Color(0.08, 0.08, 0.08, 0.85))


func _current_foreground() -> Color:
	if _has_content_override:
		return _foreground_override
	return _settings.get("text_color", Color.WHITE)


func _font_for_text() -> Font:
	if _font == null:
		_font = M3Theme.load_fonts().get("medium", null)
	return _font


func _apply_settings() -> void:
	# Theme changes may replace the shared font objects and text metrics.
	_font = null
	_recompute_layout()
	_redraw_contents()


func _fit_icon_rect(area: Rect2) -> Vector4:
	if _icon_texture == null or area.size.x <= 0.0 or area.size.y <= 0.0:
		return Vector4.ZERO
	var texture_size := _icon_texture.get_size()
	var texture_aspect := texture_size.x / maxf(texture_size.y, 1.0)
	var area_aspect := area.size.x / area.size.y
	var draw_size := area.size
	if texture_aspect > area_aspect:
		draw_size.y = area.size.x / texture_aspect
	else:
		draw_size.x = area.size.y * texture_aspect
	var origin := area.position + (area.size - draw_size) * 0.5
	return Vector4(origin.x, origin.y, draw_size.x, draw_size.y)


func _recompute_layout() -> void:
	_pill_rect = Rect2()
	_icon_rect = Vector4.ZERO
	_text_width = 0.0
	if not media_container:
		return
	var text := _current_text()
	var font := _font_for_text()
	var scale_value := maxf(0.1, float(_settings.get("badge_size", 1.0)))
	_font_size = maxi(6, int(round(M3Units.dp(10.0) * scale_value)))
	var padding_x := M3Units.dp(6.0) * scale_value
	var padding_y := M3Units.dp(3.0) * scale_value
	var margin := M3Units.dp(6.0) * scale_value
	var text_size := Vector2.ZERO
	if text != "" and font:
		text_size = font.get_string_size(text, HORIZONTAL_ALIGNMENT_LEFT, -1, _font_size)
	var icon_area_width := 0.0
	var icon_aspect := 1.0
	if _icon_texture:
		var texture_size := _icon_texture.get_size()
		icon_aspect = texture_size.x / maxf(texture_size.y, 1.0)
		if text != "":
			icon_area_width = float(_font_size) + M3Units.dp(3.0) * scale_value
	var width := padding_x * 2.0 + text_size.x + icon_area_width
	if text == "" and _icon_texture:
		width = padding_x * 2.0 + float(_font_size) * icon_aspect
	var height := (font.get_height(_font_size) if font else M3Units.dp(14.0) * scale_value) + padding_y * 2.0
	if text == "" and _icon_texture == null:
		return
	var media_size := media_container.size
	if media_size.x <= 0.0 or media_size.y <= 0.0:
		return
	width = minf(width, media_size.x)
	height = minf(height, media_size.y)
	var position_setting := int(_settings.get("badge_position", 0))
	var is_left := position_setting == 0 or position_setting == 2
	var is_top := position_setting == 0 or position_setting == 1
	var x := margin if is_left else media_size.x - width - margin
	var y := margin if is_top else media_size.y - height - margin
	x = clampf(x, 0.0, maxf(0.0, media_size.x - width))
	y = clampf(y, 0.0, maxf(0.0, media_size.y - height))
	_pill_rect = Rect2(Vector2(x, y), Vector2(width, height))
	_text_width = maxf(0.0, width - padding_x * 2.0 - icon_area_width)
	_text_origin = Vector2(
		_pill_rect.position.x + padding_x + icon_area_width + maxf(0.0, (_text_width - text_size.x) * 0.5),
		_pill_rect.position.y + (_pill_rect.size.y - font.get_height(_font_size)) * 0.5 + font.get_ascent(_font_size) if font else 0.0
	)
	if _icon_texture:
		var icon_area := Rect2(
			_pill_rect.position + Vector2(padding_x, padding_y),
			Vector2(maxf(0.0, icon_area_width - M3Units.dp(3.0) * scale_value) if text != "" else _pill_rect.size.x - padding_x * 2.0, _pill_rect.size.y - padding_y * 2.0)
		)
		_icon_rect = _fit_icon_rect(icon_area)


func _update_shader_params() -> void:
	if not media_container:
		return
	_set_shader_param("badge_size_pixels", _pill_rect.size)
	_set_shader_param("badge_inner_radius", float(_settings.get("badge_inner_radius", 1.0)))
	_set_shader_param("badge_color", _current_background())
	_set_shader_param("icon_texture", _icon_texture)
	_set_shader_param("has_icon_texture", _icon_texture != null)
	_set_shader_param("icon_color", _settings.get("icon_color", Color.WHITE))
	_set_shader_param("icon_rect", _icon_rect)
	_set_shader_param("effect_alpha", _effect_alpha)


func _ensure_text_canvas_item() -> void:
	if not _text_canvas_item.is_valid():
		_text_canvas_item = RenderingServer.canvas_item_create()
		# Text must not inherit the capsule shader; it needs the font material.
		RenderingServer.canvas_item_set_material(_text_canvas_item, RID())
	if _canvas_item_rid.is_valid():
		RenderingServer.canvas_item_set_parent(_text_canvas_item, _canvas_item_rid)
	RenderingServer.canvas_item_set_draw_index(_text_canvas_item, _z_index + 1)


func free_rid() -> void:
	if _text_canvas_item.is_valid():
		RenderingServer.free_rid(_text_canvas_item)
		_text_canvas_item = RID()
	super.free_rid()


func _redraw_contents() -> void:
	_recompute_layout()
	_update_shader_params()
	ensure_canvas_item(RID())
	_ensure_text_canvas_item()
	RenderingServer.canvas_item_clear(_canvas_item_rid)
	RenderingServer.canvas_item_clear(_text_canvas_item)
	var has_content := _pill_rect.size.x > 0.0 and _pill_rect.size.y > 0.0
	var has_text := false
	if has_content:
		RenderingServer.canvas_item_add_rect(_canvas_item_rid, _pill_rect, Color.WHITE)
		var text := _current_text()
		var font := _font_for_text()
		if text != "" and font:
			has_text = true
			var color := _current_foreground()
			color.a *= _effect_alpha
			font.draw_string(_text_canvas_item, _text_origin, text, HORIZONTAL_ALIGNMENT_LEFT, -1, _font_size, color)
	RenderingServer.canvas_item_set_visible(_canvas_item_rid, is_visible() and has_content)
	RenderingServer.canvas_item_set_visible(_text_canvas_item, is_visible() and has_text)


func set_offset_rect(rect: Rect2) -> void:
	_last_offset_rect = rect
	_redraw_contents()


func set_visible(value: bool) -> void:
	super.set_visible(value)
	_redraw_contents()


func set_effect_alpha(value: float) -> void:
	_effect_alpha = value
	super.set_effect_alpha(value)
	_redraw_contents()


func set_icon_texture(texture: Texture2D) -> void:
	if _icon_texture == texture:
		return
	_icon_texture = texture
	_redraw_contents()


func set_badge_content(text: String, background: Color, foreground: Color, icon: Texture2D = null) -> void:
	_has_content_override = true
	_text_override = text
	_background_override = background
	_foreground_override = foreground
	set_icon_texture(icon)
	_redraw_contents()


func clear_badge_content_override() -> void:
	_has_content_override = false
	_text_override = ""
	_redraw_contents()


func get_badge_text() -> String:
	return _current_text()


func get_badge_rect() -> Rect2:
	return _pill_rect


func get_settings_schema() -> Array[SettingsVar]:
	var schema: Array[SettingsVar] = []
	var Type = SettingsVar.SettingType
	var State = SettingsVar.SettingState

	var text_var = SettingsVar.new(Type.STRING, "", State.ENABLED, "Badge Text")
	text_var.property_name = "badge_text"
	schema.append(text_var)

	var position_var = SettingsVar.new(Type.ENUM, 0, State.ENABLED, "Badge Position", "", 0, 0, 0, ["Top Left", "Top Right", "Bottom Left", "Bottom Right"])
	position_var.property_name = "badge_position"
	schema.append(position_var)

	var size_var = SettingsVar.new(Type.FLOAT, 1.0, State.ENABLED, "Badge Size", "", 0.5, 2.0, 0.1)
	size_var.property_name = "badge_size"
	schema.append(size_var)

	var radius_var = SettingsVar.new(Type.FLOAT, 1.0, State.ENABLED, "Badge Corner Radius", "", 0.0, 1.0, 0.1)
	radius_var.property_name = "badge_inner_radius"
	schema.append(radius_var)

	var badge_color_var = SettingsVar.new(Type.COLOR, Color(0.08, 0.08, 0.08, 0.85), State.ENABLED, "Badge Background Color")
	badge_color_var.property_name = "badge_color"
	schema.append(badge_color_var)

	var text_color_var = SettingsVar.new(Type.COLOR, Color.WHITE, State.ENABLED, "Badge Text Color")
	text_color_var.property_name = "text_color"
	schema.append(text_color_var)

	var icon_padding_var = SettingsVar.new(Type.FLOAT, 0.5, State.ENABLED, "Icon Padding", "", 0.0, 1.0, 0.1)
	icon_padding_var.property_name = "icon_padding"
	schema.append(icon_padding_var)

	var icon_color_var = SettingsVar.new(Type.COLOR, Color.WHITE, State.ENABLED, "Icon Color")
	icon_color_var.property_name = "icon_color"
	schema.append(icon_color_var)

	return schema
