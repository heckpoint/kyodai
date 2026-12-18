class_name HeroImage
extends Control

const FSM := preload("res://managers/system_manager/filesystem_sub_manager.gd")
const MAX_HERO_TEXTURE_SIZE: int = 1024

var _current_game: GameResource = null
var _gray_texture: ImageTexture = null
var _current_texture: Texture2D = null
var _effect_stack: EffectStack = null
var _media_container: MediaContainer = null

var _current_image_task_id: int = -1
var _loading_game_id: String = ""
var _retry_count: int = 0
var _load_generation: int = 0
var _retry_pending: bool = false
# True while a hero texture decode is in flight and no previous cover is on
# screen; drives the effect stack's skeleton shimmer.
var _is_loading: bool = false

func _ready():
	# Create gray fallback texture
	_create_gray_texture()

	_setup_effect_stack()

	# Show gray initially
	clear()

func _setup_effect_stack():
	# Create MediaContainer and EffectStack
	_media_container = MediaContainer.new()

	_effect_stack = EffectStack.new()
	_effect_stack.set_parent_rid(get_canvas_item())
	# The node-less stack has no geometry of its own, so clipping against it
	# would hide everything. The base shader handles the rounded corners.
	_effect_stack.set_clip_children(false)
	# Load configuration
	_load_effect_config()

func _load_effect_config():
	if not _effect_stack:
		return

	var config = {}
	if DataManager:
		var config_setting = DataManager.get_setting("hero_effect_config")
		if config_setting and config_setting.value is Dictionary:
			config = config_setting.value

	_media_container.corner_radius_ratio = config.get("corner_radius", 0.06)
	_media_container.effect_settings = config.get("effects", [])
	_effect_stack.initialize(_media_container, _media_container.effect_settings, "hero")
	_effect_stack.set_loading(_is_loading)

func _notification(what: int) -> void:
	if what == NOTIFICATION_ENTER_TREE and _retry_pending:
		_schedule_retry(_loading_game_id, _load_generation)
	# Update size when resized
	elif what == NOTIFICATION_RESIZED:
		if _media_container and size.x > 0 and size.y > 0:
			_media_container.bounds = Rect2(Vector2.ZERO, size)
			if _effect_stack:
				_effect_stack.force_refresh()
	elif what == NOTIFICATION_PARENTED:
		# When the hero is reparented (e.g., desktop dual screen moves it into a
		# secondary Window), the EffectStack must be reattached to the new CanvasItem.
		if _effect_stack == null and _gray_texture:
			# _exit_tree() freed the stack; rebuild it for the new parent and
			# re-apply the texture that was showing.
			_setup_effect_stack()
			if _media_container and size.x > 0 and size.y > 0:
				_media_container.bounds = Rect2(Vector2.ZERO, size)
				_effect_stack.force_refresh()
			if _current_texture:
				_effect_stack.set_game_texture(_current_texture)
			_effect_stack.set_loading(_is_loading)
		elif _effect_stack:
			_effect_stack.set_parent_rid(get_canvas_item())
			_effect_stack.force_refresh()

func _exit_tree() -> void:
	if _effect_stack:
		_effect_stack.free_rids()
		_effect_stack = null
	_media_container = null

func _create_gray_texture():
	var img = Image.create(4, 4, false, Image.FORMAT_RGBA8)
	if img:
		img.fill(Color(0.5, 0.5, 0.5, 1.0))
		_gray_texture = ImageTexture.create_from_image(img)

func _get_cache_path(game: GameResource) -> String:
	if game.cover_path and ResourceLoader.exists(game.cover_path):
		return game.cover_path
	elif game.cover_url != "" and game.cover_url.begins_with("http"):
		# Use DataManager's path calculation to ensure consistent extension handling
		return DataManager.get_cached_image_path(game.cover_url)
	return ""

func set_game(game: GameResource, is_retry: bool = false):
	if game == _current_game:
		return
	if not is_retry:
		_retry_count = 0

	_current_game = game
	_load_generation += 1
	_retry_pending = false
	var generation := _load_generation

	if not game or not game.has_cover_art:
		clear()
		return

	var cache_path = _get_cache_path(game)
	if cache_path == "":
		clear()
		return

	DataManager.cover.note_cover_access(cache_path)

	# Check texture cache first
	var cached_tex = MemorySubManager.get_cached_texture(MemorySubManager.cover_cache_key(cache_path, MAX_HERO_TEXTURE_SIZE))
	if cached_tex:
		_set_texture(cached_tex)
		return

	# Show the 512px card variant instantly while the hero-res variant
	# decodes; _set_texture runs again when the 1024px version lands.
	var card_tex = MemorySubManager.get_cached_texture(MemorySubManager.cover_cache_key(cache_path, CardMediaLoader.MAX_COVER_TEXTURE_SIZE))
	if card_tex:
		_set_texture(card_tex)

	# Cancel any pending image load
	if _current_image_task_id > 0:
		MemorySubManager.cancel_image_task(_current_image_task_id)

	_loading_game_id = game.id if game else ""
	var loading_id := _loading_game_id

	# Only shimmer when nothing is on screen yet; otherwise keep showing the
	# previous cover until the new one is ready.
	if _current_texture == null or _current_texture == _gray_texture:
		_is_loading = true
		if _effect_stack:
			_effect_stack.set_loading(true)

	var load_callable = func() -> Image:
		return MemorySubManager.prepare_image_for_texture(
			CardMediaLoader._load_image_from_buffer(FSM.read_file_bytes(cache_path), MAX_HERO_TEXTURE_SIZE)
		)

	var callback_callable = func(result: MemorySubManager.ImageTaskResult):
		if generation != _load_generation:
			return
		_current_image_task_id = -1
		if not is_instance_valid(self):
			return
		if not _current_game or _current_game.id != loading_id:
			return
		if result.is_cancelled() or result.status == MemorySubManager.ImageTaskResult.Status.DROPPED:
			_schedule_retry(loading_id, generation)
			return

		if result.is_success():
			var tex = MemorySubManager.get_or_create_texture(MemorySubManager.cover_cache_key(cache_path, MAX_HERO_TEXTURE_SIZE), result.image)
			if tex:
				_retry_count = 0
				_set_texture(tex)
				return

		clear()

	_current_image_task_id = MemorySubManager.queue_image_task(load_callable, callback_callable, true, MemorySubManager.cover_cache_key(cache_path, MAX_HERO_TEXTURE_SIZE))

func _schedule_retry(loading_id: String, generation: int) -> void:
	if generation != _load_generation:
		return
	if _retry_count >= 3:
		_set_texture(_gray_texture)
		return
	if not is_inside_tree():
		_retry_pending = true
		return
	_retry_pending = false
	_retry_count += 1
	var tree := get_tree()
	if tree == null:
		_retry_pending = true
		return
	await tree.create_timer(0.25 * _retry_count).timeout
	if generation != _load_generation or not is_instance_valid(self) or not _current_game or _current_game.id != loading_id:
		return
	var game := _current_game
	_current_game = null
	set_game(game, true)

func _set_texture(tex: Texture2D):
	_is_loading = false
	_current_texture = tex
	if _effect_stack:
		_effect_stack.set_loading(false)
		_effect_stack.set_game_texture(tex)

func clear():
	_current_game = null
	_load_generation += 1
	_retry_pending = false
	_retry_count = 0
	if _current_image_task_id > 0 and SystemManager.memory:
		MemorySubManager.cancel_image_task(_current_image_task_id)
		_current_image_task_id = -1
	if _gray_texture:
		_set_texture(_gray_texture)

func get_current_game() -> GameResource:
	return _current_game

func refresh_from_settings():
	"""Reload configuration from settings - called when settings change."""
	if _effect_stack:
		# Store current texture and size before reloading
		var current_texture = null
		var current_size = Vector2.ZERO
		if _media_container:
			current_texture = _media_container.texture
			current_size = _media_container.size
		_load_effect_config()
		# Restore the texture and size after reloading
		if current_texture:
			_effect_stack.set_game_texture(current_texture)
		# Restore the size to maintain aspect ratio
		if current_size != Vector2.ZERO:
			_media_container.bounds = Rect2(Vector2.ZERO, current_size)
			_effect_stack.update_draw_rects()
