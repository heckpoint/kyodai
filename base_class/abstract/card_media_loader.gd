class_name CardMediaLoader
extends RefCounted

const FSM := preload("res://managers/system_manager/filesystem_sub_manager.gd")
const CoverTrace = preload("res://utils/cover_trace.gd")

## Loads and caches cover art for a GameCard.
##
## Owned by GameCard. Encapsulates image download, cache lookup, retry logic,
## and texture lifetime so GameCard doesn't mix cover-loading code with input,
## focus, and badge logic.

signal texture_loaded(texture: Texture2D)

var _card: GameCard = null
var _loading_game_id: String = ""
var _image_retry_count: int = 0
var _current_image_task_id: int = -1
var _drop_retry_count: int = 0
var _current_download_id: int = 0
var _load_generation: int = 0

const MAX_IMAGE_RETRIES: int = 3
# Backpressure (DROPPED) retries: bounded with a short delay so a viewport
# settled after a scroll storm self-heals once the queue drains, without
# hammering a full queue forever.
const MAX_DROP_RETRIES: int = 5
const DROP_RETRY_DELAY_SEC: float = 1.0
## Fallback decode size when the card's rendered pixel size isn't known yet
## (pre-layout). Covers decode at the card's ACTUAL pixel size (bucketed) so a
## 4K grid of 6 cards gets ~1K textures, not blurry 512px ones (Playnite's
## decode-to-card-size policy).
const MAX_COVER_TEXTURE_SIZE: int = 512
## Decode sizes are rounded up to this bucket so smooth zoom/resize doesn't
## mint a new cache key per pixel step.
const DECODE_SIZE_BUCKET: int = 128
const DECODE_SIZE_MIN: int = 256
const DECODE_SIZE_MAX: int = 2048
## Known-missing negative cache TTL (Argosy's MissingArtRegistry policy):
## a cover URL that failed is not retried for a day, so scrolling back and
## forth over games with dead art doesn't re-attempt the download every pass.
const FAILURE_RETRY_TTL_SEC: int = 86400
# Bound the static failure registry so permanently-failing URLs don't grow it forever.
const MAX_FAILED_DOWNLOADS: int = 512
const DEBUG_LOG: bool = false

## Negative cache for failed cover downloads (TTL + cap + reconnect
## invalidation). Shared by all cards; queryable by placeholder rendering.
static var _failed_registry := FailedDownloadRegistry.new(FAILURE_RETRY_TTL_SEC, MAX_FAILED_DOWNLOADS)
## While true (grid fast-scrolling or A-Z scrubbing), covers that aren't on
## disk render the placeholder instead of queueing downloads; the grid lifts
## the flag on settle and asks visible placeholder cards to retry.
static var downloads_suppressed: bool = false
static var _download_suppression_owners: Dictionary = {}
static var _suppression_listeners: Dictionary = {}

static func register_suppression_listener(owner_id: int, listener: Callable) -> void:
	_suppression_listeners[owner_id] = listener

static func unregister_suppression_listener(owner_id: int) -> void:
	_suppression_listeners.erase(owner_id)

## Owner-refcounted suppression: hiding or settling one grid must not clear
## another grid's fast-scroll suppression, nor leave the process stuck ON.
static func set_download_suppression(owner_id: int, suppressed: bool) -> void:
	var was_suppressed := downloads_suppressed
	if suppressed:
		_download_suppression_owners[owner_id] = true
	else:
		_download_suppression_owners.erase(owner_id)
	downloads_suppressed = not _download_suppression_owners.is_empty()
	if was_suppressed and not downloads_suppressed:
		# The last owner released: every grid may have placeholders deferred by
		# another grid's scroll, so notify all registered grids, not just this one.
		for listener in _suppression_listeners.values():
			if listener.is_valid():
				listener.call_deferred()

## Grid-assigned decode bucket (0 = fall back to the card's live size). The
## grid computes it from ITS card_size at layout time and assigns it before
## any load, so live card.size is never a decode basis and layout transitions
## (zoom, resize) can't mint duplicate (path, bucket) cache entries.
var _assigned_decode_bucket: int = 0

static func clear_failed_downloads() -> void:
	_failed_registry.clear()

static func get_cover_trace_state() -> Dictionary:
	return {
		"downloads_suppressed": downloads_suppressed,
		"failed_urls": _failed_registry.size(),
	}

## True while a cover URL's failure TTL is active. Placeholder rendering uses
## this to pick the per-game placeholder color immediately (no retry storm).
static func is_download_failed(cover_url: String) -> bool:
	return cover_url != "" and _failed_registry.is_failed(cover_url)

## Round a pixel dimension up to the decode-size bucket. Single source of
## truth so the grid's prefetch and the card's own load derive matching keys.
static func decode_bucket_for_size(px: float) -> int:
	if px <= 0.0:
		return MAX_COVER_TEXTURE_SIZE
	var bucket := int(ceil(px / DECODE_SIZE_BUCKET)) * DECODE_SIZE_BUCKET
	return clampi(bucket, DECODE_SIZE_MIN, DECODE_SIZE_MAX)

## Decode bucket for a GRID-COMPUTED card size at a display pixel density.
## The one decode-basis formula: bucket128(clamp(max_axis × dpr, 256, 2048)).
static func decode_bucket_for_card_size(card_size: Vector2, dpr: float) -> int:
	return decode_bucket_for_size(maxf(card_size.x, card_size.y) * maxf(dpr, 0.01))

## Physical pixel density of the current screen (1.0 headless / unknown).
static func current_dpr() -> float:
	if DisplayServer.get_name() == "headless":
		return 1.0
	var scale := DisplayServer.screen_get_scale(DisplayServer.window_get_current_screen())
	return scale if scale > 0.0 else 1.0

## Assign the grid-computed decode bucket. Called by the grid's layout pass
## (_configure_card_size_flags); takes effect on the next load.
func set_assigned_decode_bucket(bucket: int) -> void:
	_assigned_decode_bucket = bucket

## Warm the texture memory cache for a game with no card attached. Used by the
## grid's directional prefetch so cover art is decoded before rows scroll into
## view. Only reads files already on disk; never triggers downloads.
## `decode_size` should be the grid's current card-pixel bucket so the warmed
## entry matches what cards will look up (0 = fallback size).
## `prefetch_grid` + `virtual_index` enable the stale-decode drop: when the
## completion lands after the buffer window moved on, the texture upload is
## skipped (the worker decode is already paid; the main-thread upload is not).
static func preload_cover(game: GameResource, decode_size: int = 0, prefetch_grid: Node = null, virtual_index: int = -1) -> void:
	if not game or not SystemManager.memory:
		return
	var size := decode_size if decode_size > 0 else MAX_COVER_TEXTURE_SIZE
	var cache_path := ""
	if game.cover_path and FSM.file_exists(game.cover_path):
		cache_path = game.cover_path
	elif game.cover_url != "" and game.cover_url.begins_with("http"):
		var p: String = DataManager.get_cached_image_path(game.cover_url)
		if FSM.file_exists(p):
			cache_path = p
	if cache_path == "":
		return
	DataManager.cover.note_cover_access(cache_path)
	var cache_key := MemorySubManager.cover_cache_key(cache_path, size)
	if SystemManager.memory.get_cached_texture(cache_key):
		return
	var load_callable = func():
		return MemorySubManager.prepare_image_for_texture(_load_image_from_buffer(FSM.read_file_bytes(cache_path), size))
	var callback_callable = func(result: MemorySubManager.ImageTaskResult):
		if prefetch_grid and virtual_index >= 0:
			if not is_instance_valid(prefetch_grid) or not prefetch_grid.is_index_near_buffer(virtual_index):
				return  # stale prefetch: window moved on, drop before upload
		if result.is_success():
			SystemManager.memory.get_or_create_texture(cache_key, result.image)
	SystemManager.memory.queue_image_task(load_callable, callback_callable, false, cache_key)

func _init(card: GameCard) -> void:
	_card = card

func _trace(action: String, game: GameResource, fields: Dictionary = {}) -> void:
	if not CoverTrace.enabled:
		return
	var data := {
		"game": game.id if game else "none",
		"card": _card.get_instance_id() if is_instance_valid(_card) else 0,
	}
	data.merge(fields, true)
	CoverTrace.event("card", action, data)

## Decode size for THIS card: the grid-assigned bucket when set (preferred —
## grid-computed card size is stable across layout transitions), else its
## rendered pixel size bucketed, else the fixed pre-layout fallback.
func _decode_size() -> int:
	if _assigned_decode_bucket > 0:
		return _assigned_decode_bucket
	if is_instance_valid(_card) and _card.size.x > 0.0 and _card.size.y > 0.0:
		return decode_bucket_for_size(maxf(_card.size.x, _card.size.y) * current_dpr())
	return MAX_COVER_TEXTURE_SIZE

## Returns the memory-cache key this loader would use for `game`, or "" if no
## cover source exists. Used by the owning card to pin visible textures.
## Instance method (not static) so the key includes this card's decode-size
## bucket — a pin only protects the texture the loader actually writes.
## Intentionally does not hit the filesystem: pinning is best-effort and must
## be cheap enough to run every frame for all visible cards.
func get_cover_cache_key(game: GameResource) -> String:
	if not game:
		return ""
	var cache_path := ""
	if game.cover_path and game.cover_path != "":
		cache_path = game.cover_path
	elif game.cover_url != "" and game.cover_url.begins_with("http"):
		cache_path = DataManager.get_cached_image_path(game.cover_url)
	if cache_path == "":
		return ""
	return MemorySubManager.cover_cache_key(cache_path, _decode_size())

func load_cover(game: GameResource, high_priority: bool = false) -> void:
	_load_generation += 1
	if not game:
		_set_loading_texture()
		return

	# Drop-retry budget resets per game, not per call: drop retries re-enter
	# through load_cover and must not refill their own budget.
	if _loading_game_id != game.id:
		_drop_retry_count = 0
	_loading_game_id = game.id
	_image_retry_count = 0

	var cache_path = ""
	var cover_url = ""
	if game.cover_path and FSM.file_exists(game.cover_path):
		cache_path = game.cover_path
	elif game.cover_url != "" and game.cover_url.begins_with("http"):
		cover_url = game.cover_url
		cache_path = DataManager.get_cached_image_path(cover_url)
		if not FSM.file_exists(cache_path):
			# Fast scroll/scrub suppression: placeholder now, retry on settle.
			# No download, no failure TTL - the cover isn't being looked at
			# long enough to be worth network contention.
			if downloads_suppressed:
				_trace("skip_suppressed", game, {"cover": CoverTrace.trace_id(cover_url), "priority": high_priority})
				_set_loading_texture(false)
				return
			if DataManager.is_sync_in_progress():
				_trace("skip_sync", game, {"cover": CoverTrace.trace_id(cover_url), "priority": high_priority})
				if DEBUG_LOG: print("[CardMediaLoader] No cached cover, waiting for sync: %s" % cover_url)
				_set_loading_texture(true)
				return
			else:
				if _failed_registry.is_failed(cover_url):
					_trace("skip_failed_ttl", game, {"cover": CoverTrace.trace_id(cover_url), "failed_urls": _failed_registry.size()})
					if DEBUG_LOG: print("[CardMediaLoader] Skipping cover (failed recently, TTL active): %s" % cover_url)
					_set_loading_texture()
					return
				_trace("network_request", game, {"cover": CoverTrace.trace_id(cover_url), "priority": high_priority})
				_start_cover_download(cover_url, cache_path, high_priority)
				return

	if cache_path == "":
		if DEBUG_LOG: print("[CardMediaLoader] No cover path or URL for game id=%s" % game.id)
		_set_loading_texture()
		return

	# Memory cache hit: apply immediately without queueing a worker task.
	DataManager.cover.note_cover_access(cache_path)
	var cached_tex = SystemManager.memory.get_cached_texture(MemorySubManager.cover_cache_key(cache_path, _decode_size()))
	if cached_tex:
		_trace("memory_hit", game, {"cover": CoverTrace.trace_id(cache_path)})
		_emit_texture(cached_tex)
		return

	# No memory cache: show the loading texture immediately, then queue the
	# async file read so cards never render blank while waiting.
	_trace("disk_decode_request", game, {"cover": CoverTrace.trace_id(cache_path), "priority": high_priority})
	_set_loading_texture(true)
	_load_cached_cover(cache_path, high_priority)

func cancel() -> void:
	_load_generation += 1
	if _current_image_task_id > 0:
		_trace("cancel", _card.game if is_instance_valid(_card) else null, {
			"loading_game": _loading_game_id,
			"task": _current_image_task_id,
		})
	_loading_game_id = ""
	_image_retry_count = 0
	_drop_retry_count = 0
	_current_download_id += 1
	if _current_image_task_id > 0 and SystemManager.memory:
		SystemManager.memory.cancel_image_task(_current_image_task_id)
		_current_image_task_id = -1

func set_priority(high_priority: bool, current_game: GameResource = null) -> void:
	if _current_image_task_id > 0 and SystemManager.memory:
		SystemManager.memory.update_image_priority(_current_image_task_id, high_priority)
	elif high_priority:
		# No task in flight and no texture - retry load with high priority
		load_cover(current_game, true)

## Emits the placeholder texture. `animated` marks whether a fetch/decode is
## genuinely in flight (shimmer) or the card is settling for a static blank
## (no cover, failed download, retry cooldown).
func _set_loading_texture(animated: bool = false) -> void:
	if is_instance_valid(_card):
		_card._media_loading = animated
		emit_signal("texture_loaded", _card._loading_texture)

func _emit_texture(texture: Texture2D) -> void:
	if not is_instance_valid(_card):
		return
	emit_signal("texture_loaded", texture)

func _load_cached_cover(cache_path: String, high_priority: bool = false) -> void:
	_load_generation += 1
	var generation := _load_generation
	var target_game_id = _loading_game_id

	if not SystemManager.memory:
		_set_loading_texture()
		return

	var cached: Texture2D = SystemManager.memory.get_cached_texture(MemorySubManager.cover_cache_key(cache_path, _decode_size()))
	if cached:
		_emit_texture(cached)
		return

	if _current_image_task_id > 0:
		SystemManager.memory.cancel_image_task(_current_image_task_id)

	var decode_size := _decode_size()
	var target_download_id := _current_download_id
	var load_callable = func():
		return MemorySubManager.prepare_image_for_texture(_load_image_from_buffer(FSM.read_file_bytes(cache_path), decode_size))

	var callback_callable = func(result: MemorySubManager.ImageTaskResult):
		# Generations distinguish retries even when queue submission returned -1.
		if generation != _load_generation:
			return
		_current_image_task_id = -1
		_trace("decode_callback", _card.game if is_instance_valid(_card) else null, {
			"target_game": target_game_id,
			"cover": CoverTrace.trace_id(cache_path),
			"ok": result.is_success(),
			"status": result.status,
			"card_valid": is_instance_valid(_card),
			"game_matches": is_instance_valid(_card) and _card.game != null and _card.game.id == target_game_id,
		})
		if not is_instance_valid(_card):
			return
		if not _card.game or _card.game.id != target_game_id:
			return
		if result.is_cancelled() or result.status == MemorySubManager.ImageTaskResult.Status.DROPPED:
			# Another dedup owner may have cancelled this still-current waiter;
			# queue drops are likewise transient. Both use bounded recovery.
			_schedule_drop_retry(_card.game.cover_url, cache_path, high_priority, target_game_id, target_download_id, generation)
			return

		if result.is_success():
			_drop_retry_count = 0
			var texture = SystemManager.memory.get_or_create_texture(MemorySubManager.cover_cache_key(cache_path, decode_size), result.image)
			if texture:
				_emit_texture(texture)
		elif result.status == MemorySubManager.ImageTaskResult.Status.DECODE_FAILED:
			_image_retry_count += 1
			_trace("decode_retry", _card.game, {"cover": CoverTrace.trace_id(cache_path), "retry": _image_retry_count})
			if _image_retry_count < MAX_IMAGE_RETRIES:
				await _card.get_tree().create_timer(0.1 * _image_retry_count).timeout
				if generation == _load_generation and is_instance_valid(_card) and _card.game and _card.game.id == target_game_id:
					_load_cached_cover(cache_path, high_priority)
			else:
				_trace("decode_retry_exhausted", _card.game, {"cover": CoverTrace.trace_id(cache_path), "retries": _image_retry_count})
				_card._media_loading = false
				push_error("[CardMediaLoader] Cache file undecodable after %d retries: %s" % [MAX_IMAGE_RETRIES, cache_path])

	_current_image_task_id = SystemManager.memory.queue_image_task(load_callable, callback_callable, high_priority, MemorySubManager.cover_cache_key(cache_path, decode_size))
	_trace("decode_task_assigned", _card.game if is_instance_valid(_card) else null, {
		"target_game": target_game_id,
		"cover": CoverTrace.trace_id(cache_path),
		"task": _current_image_task_id,
		"priority": high_priority,
	})

func _start_cover_download(cover_url: String, cache_path: String, high_priority: bool = false) -> void:
	_load_generation += 1
	var generation := _load_generation
	var target_game_id = _loading_game_id

	_set_loading_texture(true)

	var download_id = _current_download_id + 1
	_current_download_id = download_id

	DataManager.cover.download_cover(cover_url, func(result: int):
		if not is_instance_valid(_card):
			_trace("download_callback_ignored", null, {"target_game": target_game_id, "reason": "card_freed", "download": download_id})
			return
		if generation != _load_generation or download_id != _current_download_id:
			_trace("download_callback_ignored", _card.game, {"target_game": target_game_id, "reason": "stale_download", "download": download_id, "current_download": _current_download_id})
			return
		if not _card.game or _card.game.id != target_game_id:
			_trace("download_callback_ignored", _card.game, {"target_game": target_game_id, "reason": "game_changed", "download": download_id})
			return
		_trace("download_callback", _card.game, {"cover": CoverTrace.trace_id(cover_url), "result": result, "download": download_id})
		if result == DownloadSubManager.ImageResult.OK:
			_failed_registry.forget(cover_url)
			if FSM.file_exists(cache_path):
				# Fetch bytes once, then decode only the intended card variant.
				_load_cached_cover(cache_path, high_priority)
			else:
				_trace("download_missing_after_write", _card.game, {"cover": CoverTrace.trace_id(cover_url), "result": result})
				_schedule_drop_retry(cover_url, cache_path, high_priority, target_game_id, download_id, generation)
		elif result == DownloadSubManager.ImageResult.DROPPED:
			# Backpressure (queue full / a teleport pruned the queued request),
			# not a content failure: no failure TTL - that's what used to leave
			# covers blank for FAILURE_RETRY_TTL_SEC after a scroll storm.
			# Bounded short-delay retry so a settled viewport self-heals.
			_trace("download_dropped", _card.game, {"cover": CoverTrace.trace_id(cover_url), "drop_retry": _drop_retry_count})
			_schedule_drop_retry(cover_url, cache_path, high_priority, target_game_id, download_id, generation)
		elif result == DownloadSubManager.ImageResult.CANCELLED:
			_set_loading_texture(false)
			return
		else:
			_failed_registry.mark_failed(cover_url)
			_trace("download_failed", _card.game, {"cover": CoverTrace.trace_id(cover_url), "result": result, "failed_urls": _failed_registry.size()})
			_set_loading_texture()
	, high_priority)

## DROPPED (backpressure) recovery: retry through the download path after a
## short delay, bounded so a persistently full queue can't loop forever.
## Guards discard the retry if the card was recycled or reassigned meanwhile.
func _schedule_drop_retry(cover_url: String, cache_path: String, high_priority: bool, target_game_id: String, download_id: int, generation: int) -> void:
	if generation != _load_generation:
		return
	if not is_instance_valid(_card) or not _card.is_inside_tree():
		return
	if _drop_retry_count >= MAX_DROP_RETRIES:
		_trace("drop_retry_exhausted", _card.game, {"target_game": target_game_id, "cover": CoverTrace.trace_id(cover_url), "retries": _drop_retry_count})
		_set_loading_texture()
		return
	_drop_retry_count += 1
	var tree := _card.get_tree()
	if tree == null:
		return
	_trace("drop_retry_wait", _card.game, {"target_game": target_game_id, "cover": CoverTrace.trace_id(cover_url), "retry": _drop_retry_count, "delay_sec": DROP_RETRY_DELAY_SEC})
	await tree.create_timer(DROP_RETRY_DELAY_SEC).timeout
	if not is_instance_valid(_card):
		return
	if generation != _load_generation or download_id != _current_download_id or _loading_game_id != target_game_id:
		return
	if not _card.game or _card.game.id != target_game_id:
		return
	if downloads_suppressed:
		_trace("drop_retry_suppressed", _card.game, {"target_game": target_game_id, "cover": CoverTrace.trace_id(cover_url), "retry": _drop_retry_count})
		_set_loading_texture(false)
		return
	if FSM.file_exists(cache_path):
		load_cover(_card.game, high_priority)
		return
	_trace("drop_retry_start", _card.game, {"target_game": target_game_id, "cover": CoverTrace.trace_id(cover_url), "retry": _drop_retry_count})
	_start_cover_download(cover_url, cache_path, high_priority)

static func _load_image_from_buffer(buffer: PackedByteArray, max_size: int = MAX_COVER_TEXTURE_SIZE) -> Image:
	if buffer.size() < 16:
		return null

	var image = Image.new()
	var err = FAILED
	var format = FSM.detect_image_format(buffer)

	match format:
		FSM.ImageFormat.JPEG:
			err = image.load_jpg_from_buffer(buffer)
		FSM.ImageFormat.PNG:
			err = image.load_png_from_buffer(buffer)
		FSM.ImageFormat.WEBP:
			err = image.load_webp_from_buffer(buffer)
		_:
			# Unknown magic bytes: not a supported image.
			if DEBUG_LOG: print("[CardMediaLoader] Unknown magic bytes (%d bytes, first16=%s)" % [buffer.size(), buffer.slice(0, 16).hex_encode()])
			return null

	if err != OK or image.is_empty():
		if DEBUG_LOG: print("[CardMediaLoader] Decode error: format=%d err=%d (%d bytes)" % [format, err, buffer.size()])
		return null

	var max_dim = max(image.get_width(), image.get_height())
	if max_dim > max_size:
		var resize_scale = float(max_size) / max_dim
		var new_width = max(1, int(image.get_width() * resize_scale))
		var new_height = max(1, int(image.get_height() * resize_scale))
		image.resize(new_width, new_height, Image.INTERPOLATE_LANCZOS)
	return image
