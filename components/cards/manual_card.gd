class_name ManualCard
extends M3Card

## Full-art RomM manual card. The first page is loaded only when the Manuals
## tab asks for previews; the same cached PDF is reused by PdfManualViewer.

const FSM = preload("res://managers/system_manager/filesystem_sub_manager.gd")
const ManualHelper = preload("res://utils/manuals/manual_helper.gd")
const PREVIEW_MAX_DIMENSION := 512.0

var _entry: Dictionary = {}
var _expected_size := 0
var _final_path := ""
var _partial_path := ""
var _preview_cache_key := ""
var _state := "idle"
var _download_item_id := ""
var _image_task_id := -1
var _generation := 0

func setup(entry: Dictionary) -> void:
	_entry = entry.duplicate(true)
	_expected_size = maxi(0, int(_entry.get("file_size_bytes", 0)))
	_final_path = ManualHelper.cache_path(_entry)
	_partial_path = ManualHelper.partial_cache_path(_entry)
	_preview_cache_key = _final_path + "#preview512"
	card_variant = M3Card.Variant.FILLED
	enforce_min_height = false
	show_background = false
	text_content_visible = false
	card_rounding_ratio = 0.12
	custom_minimum_size = Vector2(M3Units.dp(180), M3Units.dp(240))
	media_aspect_ratio = 0.75
	show_text_margin = false
	focus_mode = Control.FOCUS_ALL
	tooltip_text = str(_entry.get("title", _entry.get("file_name", "Manual")))
	pressed.connect(_open_viewer)
	if not ManualHelper.is_pdf(_entry):
		_set_unsupported()
	else:
		set_placeholder(true)

func load_preview() -> void:
	if _state != "idle" or not ManualHelper.is_pdf(_entry):
		return
	_state = "loading"
	if _valid_pdf(_final_path):
		var cached := MemorySubManager.get_cached_texture(_preview_cache_key)
		if cached:
			media_texture = cached
			_state = "ready"
			set_placeholder(false)
			return
		_render_preview(_final_path)
		return
	# A previous card may have completed its transfer after being dismissed.
	if FSM.file_exists(_partial_path) and _finish_download():
		_render_preview(_final_path)
		return
	_queue_download()

func _queue_download() -> void:
	var url := _download_url()
	if url == "":
		_set_error("Unavailable")
		return
	if not _cache_paths_are_safe():
		_set_error("Invalid cache")
		return
	_connect_download()
	var item_id: String = SystemManager.download.queue_download(
		url,
		_partial_path,
		"manual_preview",
		str(_entry.get("title", "Manual")),
		false,
		"",
		null,
		{},
		int(_entry.get("romm_id", 0)),
		true,
		true,
		_expected_size,
		false,
		true
	)
	if item_id != "":
		_download_item_id = item_id
		return
	# Another card or the full viewer may already own this exact transfer.
	for item in SystemManager.download.get_queued() + SystemManager.download.get_active():
		if item.url == url and item.destination_path == _partial_path:
			_download_item_id = str(item.id)
			return
	if _valid_pdf(_final_path):
		_disconnect_download()
		_render_preview(_final_path)
	else:
		_disconnect_download()
		_set_error("Download failed")

func _on_download_completed(item_id: String, success: bool, _message: String) -> void:
	if item_id != _download_item_id:
		return
	_download_item_id = ""
	_disconnect_download()
	if success and _finish_download():
		_render_preview(_final_path)
	else:
		_set_error("Download failed")

func _finish_download() -> bool:
	var final_path := _final_path
	if _valid_pdf(final_path):
		return true
	var partial_path := _partial_path
	if not _cache_paths_are_safe() or not _valid_pdf(partial_path):
		return false
	if FSM.file_exists(final_path) and not FSM.delete_file(final_path):
		return false
	var promoted := FSM.move(partial_path, final_path) and _valid_pdf(final_path)
	if promoted:
		ManualHelper.prune_cache()
	return promoted

func _render_preview(path: String) -> void:
	_cancel_image_task()
	_generation += 1
	var generation := _generation
	var native_path := ProjectSettings.globalize_path(path)
	_image_task_id = MemorySubManager.queue_image_task(func() -> Dictionary:
		PdfManualViewer._pdf_mutex.lock()
		var document := PDFDocument.new()
		var error: Error = document.load_from_file(native_path)
		if error != OK or document.get_page_count() <= 0:
			document = null
			PdfManualViewer._pdf_mutex.unlock()
			return {"error": true}
		var page := document.get_page(0)
		var page_size: Vector2 = page.get_page_size() if page != null else Vector2.ZERO
		if page_size.x <= 0.0 or page_size.y <= 0.0:
			page = null
			document = null
			PdfManualViewer._pdf_mutex.unlock()
			return {"error": true}
		var scale := PREVIEW_MAX_DIMENSION / maxf(page_size.x, page_size.y)
		var image := page.render_to_image(scale)
		# Close native page/document handles inside the shared PDFium lock.
		page = null
		document = null
		PdfManualViewer._pdf_mutex.unlock()
		if image == null or image.is_empty():
			return {"error": true}
		return {"image": MemorySubManager.prepare_image_for_texture(image)}
	, _on_preview_rendered.bind(generation), false, _preview_cache_key)

func _on_preview_rendered(result: MemorySubManager.ImageTaskResult, generation: int) -> void:
	if generation != _generation or _state != "loading":
		return
	_image_task_id = -1
	if result.is_success() and result.payload is Dictionary and result.payload.get("image", null) is Image:
		media_texture = MemorySubManager.get_or_create_texture(_preview_cache_key, result.payload.image)
	if media_texture:
		_state = "ready"
		set_placeholder(false)
	else:
		_set_error("Preview failed")

func _open_viewer() -> void:
	if not ManualHelper.is_pdf(_entry):
		return
	var url := _download_url()
	if url == "":
		_set_error("Unavailable")
		return
	PdfManualViewer.show_manual(_entry, url, self)

func _download_url() -> String:
	return SystemManager.network.build_media_url(str(_entry.get("download_path", "")))

func _valid_pdf(path: String) -> bool:
	if not FSM.is_path_contained(path, ManualHelper.CACHE_ROOT) or not ManualHelper.has_pdf_signature(path):
		return false
	var size := FSM.get_file_size(path)
	return size > 0 and (_expected_size <= 0 or size == _expected_size)

func _cache_paths_are_safe() -> bool:
	return FSM.is_path_contained(_final_path, ManualHelper.CACHE_ROOT) \
		and FSM.is_path_contained(_partial_path, ManualHelper.CACHE_ROOT)

func _set_unsupported() -> void:
	_state = "unsupported"
	text_content_visible = true
	show_text_margin = true
	headline = str(_entry.get("kind", "file")).to_upper()
	supporting_text = "Not supported"
	clickable = false
	disabled = true
	focus_mode = Control.FOCUS_NONE

func _set_error(message: String) -> void:
	_state = "error"
	set_placeholder(false)
	text_content_visible = true
	show_text_margin = true
	headline = "PDF"
	supporting_text = message
	tooltip_text = message

func _connect_download() -> void:
	if not SystemManager.download.download_completed.is_connected(_on_download_completed):
		SystemManager.download.download_completed.connect(_on_download_completed)

func _disconnect_download() -> void:
	if SystemManager and SystemManager.download and SystemManager.download.download_completed.is_connected(_on_download_completed):
		SystemManager.download.download_completed.disconnect(_on_download_completed)

func _cancel_image_task() -> void:
	var task_id := _image_task_id
	_image_task_id = -1
	if task_id > 0:
		MemorySubManager.cancel_image_task(task_id)

func _exit_tree() -> void:
	_generation += 1
	_disconnect_download()
	_cancel_image_task()
	super._exit_tree()
