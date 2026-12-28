class_name CaseSpineTextureCache
extends Node

## Shared offscreen spine-title strip baker for PhysicalCaseEffect.
##
## Renders a white-on-transparent title strip once per unique game title using
## one shared hidden SubViewport (one bake per frame max) and caches the
## resulting mipmapped ImageTexture in a bounded LRU. Effects receive only the
## glyph alpha channel (spine_tex.a) and apply palette + lighting in-shader, so
## palette or theme changes never invalidate the cache.
##
## Safe with pooled cards: listeners are held by WeakRef and cleaned on free_rid.

const TEX_W: int = 64
const TEX_H: int = 640
const MAX_CACHE: int = 96
const SPINE_FONT: Font = preload("res://assets/fonts/MPLUS1-VariableFont_wght.ttf")

static var _shared: CaseSpineTextureCache = null

var _viewport: SubViewport = null
var _label: Label = null
var _cache: Dictionary = {} # key -> ImageTexture
var _lru: Array[String] = []
var _queue: Array[String] = []
var _jobs: Dictionary = {} # key -> {title: String, listeners: Array}
var _baking: bool = false


static func request(title: String, requester: Object, method: StringName) -> ImageTexture:
	var key := _normalize_key(title)
	if key == "" or requester == null:
		return null
	# Dummy/headless renderers cannot read back GPU render targets.
	if DisplayServer.get_name() == "headless":
		return null

	var baker := _ensure_instance()
	if baker == null:
		return null
	return baker._request_local(key, title, requester, method)


static func _normalize_key(title: String) -> String:
	return title.replace("\n", " ").replace("\r", " ").strip_edges()


static func _ensure_instance() -> CaseSpineTextureCache:
	if is_instance_valid(_shared):
		return _shared
	var ml := Engine.get_main_loop()
	if not ml is SceneTree:
		return null
	var tree := ml as SceneTree
	if tree.root == null:
		return null
	_shared = CaseSpineTextureCache.new()
	_shared.name = "CaseSpineTextureCache"
	_shared.process_mode = Node.PROCESS_MODE_ALWAYS
	tree.root.add_child(_shared)
	return _shared


func _ready() -> void:
	_viewport = SubViewport.new()
	_viewport.name = "SpineBakeViewport"
	_viewport.size = Vector2i(TEX_W, TEX_H)
	_viewport.transparent_bg = true
	_viewport.disable_3d = true
	_viewport.gui_disable_input = true
	_viewport.msaa_2d = Viewport.MSAA_DISABLED
	_viewport.use_hdr_2d = false
	_viewport.render_target_clear_mode = SubViewport.CLEAR_MODE_ALWAYS
	_viewport.render_target_update_mode = SubViewport.UPDATE_DISABLED

	var n2d := Node2D.new()
	n2d.position = Vector2(TEX_W * 0.5, 14.0)
	n2d.rotation = PI * 0.5
	_viewport.add_child(n2d)

	_label = Label.new()
	_label.position = Vector2(0.0, -28.0)
	_label.size = Vector2(TEX_H - 28.0, 56.0)
	_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
	_label.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	_label.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	_label.clip_text = true
	var bold_font := FontVariation.new()
	bold_font.base_font = SPINE_FONT
	bold_font.variation_embolden = 0.4
	_label.add_theme_font_override("font", bold_font)
	_label.add_theme_font_size_override("font_size", 46)
	_label.add_theme_color_override("font_color", Color.WHITE)
	_label.add_theme_color_override("font_outline_color", Color.WHITE)
	_label.add_theme_constant_override("outline_size", 2)
	n2d.add_child(_label)

	add_child(_viewport)


func _exit_tree() -> void:
	if _shared == self:
		_shared = null
	_jobs.clear()
	_queue.clear()
	_cache.clear()
	_lru.clear()


func _request_local(key: String, clean_title: String, requester: Object, method: StringName) -> ImageTexture:
	if _cache.has(key):
		var tex: ImageTexture = _cache[key]
		_lru.erase(key)
		_lru.append(key)
		return tex

	if _jobs.has(key):
		var listeners: Array = _jobs[key]["listeners"]
		var already := false
		for l in listeners:
			if l is Dictionary:
				var ref_obj = l["ref"].get_ref()
				if ref_obj == requester:
					already = true
					break
		if not already:
			listeners.append({"ref": weakref(requester), "method": method})
	else:
		_jobs[key] = {
			"title": _normalize_key(clean_title),
			"listeners": [{"ref": weakref(requester), "method": method}],
		}
		_queue.append(key)
	return null


func _process(_delta: float) -> void:
	if _baking or _queue.is_empty() or _viewport == null or _label == null:
		return
	var key: String = _queue.pop_front()
	if not _jobs.has(key):
		return
	_bake(key)


func _bake(key: String) -> void:
	_baking = true
	if not _jobs.has(key) or not is_instance_valid(_viewport) or not is_instance_valid(_label):
		_baking = false
		return

	_label.text = _jobs[key]["title"]
	_viewport.render_target_update_mode = SubViewport.UPDATE_ONCE
	# UPDATE_ONCE renders on the next frame; one extra frame guarantees the GPU
	# readback sees the completed render target (same pattern as ShaderPrewarmer).
	await get_tree().process_frame
	await get_tree().process_frame

	if not is_inside_tree() or not is_instance_valid(_viewport):
		_baking = false
		return

	var tex: ImageTexture = null
	var img := _viewport.get_texture().get_image()
	if img != null and not img.is_empty() and img.get_width() > 0 and img.get_height() > 0:
		if img.get_format() != Image.FORMAT_RGBA8:
			img.convert(Image.FORMAT_RGBA8)
		# Keep fixed strip dimensions: shader maps texture with square world texels.
		var center_u := 0.5
		var used := img.get_used_rect()
		if used.size.x > 0 and used.size.y > 0:
			center_u = clampf((float(used.position.x) + float(used.size.x) * 0.5) / float(TEX_W), 0.1, 0.9)
		img.generate_mipmaps()
		tex = ImageTexture.create_from_image(img)
		tex.set_meta("center_u", center_u)

	_viewport.render_target_update_mode = SubViewport.UPDATE_DISABLED

	if tex != null:
		_cache[key] = tex
		_lru.erase(key)
		_lru.append(key)
		while _lru.size() > MAX_CACHE:
			var oldest: String = _lru.pop_front()
			_cache.erase(oldest)

	if _jobs.has(key):
		var listeners: Array = _jobs[key]["listeners"]
		_jobs.erase(key)
		if tex != null:
			for l in listeners:
				if l is Dictionary and l["ref"] is WeakRef:
					var obj = l["ref"].get_ref()
					if obj != null and obj.has_method(l["method"]):
						obj.call(l["method"], key, tex)

	_baking = false
