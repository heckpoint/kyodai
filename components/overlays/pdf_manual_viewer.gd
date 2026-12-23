class_name PdfManualViewer
extends M3Overlay

## Non-persistent, single-page PDF manual viewer.
##
## PDFium is called only from MemorySubManager image workers. The static mutex
## is shared by every viewer because PDFium documents/pages are not assumed to
## be thread-safe. Worker closures own their document/page references, so a
## dismissed viewer cannot leave a worker with a freed PDF object.

const FSM = preload("res://managers/system_manager/filesystem_sub_manager.gd")

const MARGIN_DP := 16.0
const CLOSE_BOX_DP := 40.0
const CLOSE_INSET_DP := 16.0
const CONTROL_INSET_DP := 12.0
# A 40dp button row, its vertical pill padding, and a little breathing room.
const CONTROL_CLEARANCE_DP := 56.0
const LEFT_STICK_DEADZONE := 0.18
const LEFT_STICK_PAN_SPEED_DP := 1200.0
const RIGHT_STICK_ZOOM_RATE := 1.5
const ZOOM_RENDER_DEBOUNCE_MS := 200
const SCRIM_ALPHA := 0.88
const ZOOM_LEVELS := [1.0, 1.5, 2.0, 3.0]
const TEXTURE_CACHE_DESKTOP_BYTES := 96 * 1024 * 1024
const TEXTURE_CACHE_ANDROID_BYTES := 64 * 1024 * 1024
# RGBA8 plus a complete mip chain (1 + 1/4 + 1/16 + ... = ~4/3).
const TEXTURE_BYTES_PER_PIXEL := 4.0 * 4.0 / 3.0
# Fit scale keeps normal renders inside the viewport; these caps also bound
# pathological page sizes and the 3x zoom case before PDFium allocates pixels.
const MAX_RENDER_PIXELS := 16_777_216.0
const MAX_RENDER_DIMENSION := 8192.0

static var _pdf_mutex := Mutex.new()

var _scrim: ColorRect
var _margin: MarginContainer
var _page_frame: PanelContainer
var _floating_chrome: VBoxContainer
var _status_panel: PanelContainer
var _status_row: HBoxContainer
var _controls_panel: PanelContainer
var _controls_row: HBoxContainer
var _page_label: M3Label
var _status_label: M3Label
var _progress: M3Progress
var _scroll: ScrollContainer
var _page_center: CenterContainer
var _page_texture: TextureRect
var _close_button: M3IconButton
var _previous_button: M3IconButton
var _next_button: M3IconButton
var _zoom_out_button: M3IconButton
var _zoom_in_button: M3IconButton

var _entry: Dictionary = {}
var _download_url := ""
var _title := "Manual"
var _expected_size := 0
var _romm_id := 0
var _final_path := ""
var _partial_path := ""

var _document: PDFDocument = null
var _page_count := 0
var _page_index := 0
var _zoom_factor := 1.0
var _fit_page_size := Vector2.ZERO
# Also used to debounce full-resolution renders after viewport geometry changes.
var _zoom_render_pending := false
var _zoom_render_deadline_ms := 0
var _right_stick_axes: Dictionary = {}
# Insertion-ordered page index -> {texture, display_size, fit_size, bytes}.
# Only the current zoom generation is cached.
var _page_cache: Dictionary = {}
var _page_cache_bytes := 0

var _generation := 0
var _image_task_id := -1
var _dismissed := false
var _viewport: Viewport = null

var _download_item_id := ""
var _owns_download := false
var _owns_partial := false

var _middle_pan_active := false
var _controller_action_held: Dictionary = {}
var _left_stick_axes: Dictionary = {}
var _pan_remainder := Vector2.ZERO
var _touch_points: Dictionary = {}
var _pinch_active := false
var _pinch_start_distance := 0.0
var _pinch_start_zoom := 1.0


func _init() -> void:
	super._init()
	overlay_type = "pdf_manual_viewer"
	overlay_layer = 96
	persistent = false
	_restore_focus_on_dismiss = true
	_build()


func _build() -> void:
	_scrim = ColorRect.new()
	_scrim.name = "Scrim"
	_scrim.set_anchors_preset(Control.PRESET_FULL_RECT)
	_scrim.color = Color(0, 0, 0, SCRIM_ALPHA)
	_scrim.mouse_filter = Control.MOUSE_FILTER_STOP
	add_child(_scrim)

	_margin = MarginContainer.new()
	_margin.name = "ViewerMargin"
	_margin.set_anchors_preset(Control.PRESET_FULL_RECT)
	_margin.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(_margin)

	_page_frame = PanelContainer.new()
	_page_frame.name = "PageFrame"
	_page_frame.clip_contents = true
	_page_frame.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_page_frame.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_margin.add_child(_page_frame)

	_scroll = ScrollContainer.new()
	_scroll.name = "PageScroll"
	_scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_AUTO
	_scroll.vertical_scroll_mode = ScrollContainer.SCROLL_MODE_AUTO
	_scroll.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	# Native touch dragging supplies one-finger pan and release momentum on
	# Android. Middle-mouse dragging is handled separately below.
	_scroll.scroll_deadzone = 0
	_scroll.resized.connect(_queue_refit)
	_scroll.gui_input.connect(_on_page_gui_input)
	_page_frame.add_child(_scroll)

	_page_center = CenterContainer.new()
	_page_center.name = "PageCenter"
	_page_center.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_page_center.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_page_center.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_scroll.add_child(_page_center)

	_page_texture = TextureRect.new()
	_page_texture.name = "Page"
	_page_texture.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	_page_texture.stretch_mode = TextureRect.STRETCH_SCALE
	_page_texture.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_page_center.add_child(_page_texture)

	# Status and navigation float above the page instead of consuming a footer.
	# A full-rect, mouse-transparent box keeps them centered and bottom-aligned
	# while allowing the small pills themselves to receive input normally.
	_floating_chrome = VBoxContainer.new()
	_floating_chrome.name = "FloatingChrome"
	_floating_chrome.set_anchors_preset(Control.PRESET_FULL_RECT)
	_floating_chrome.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_floating_chrome.alignment = BoxContainer.ALIGNMENT_END
	add_child(_floating_chrome)

	_status_panel = PanelContainer.new()
	_status_panel.name = "Status"
	_status_panel.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	_status_panel.visible = false
	_floating_chrome.add_child(_status_panel)

	_status_row = HBoxContainer.new()
	_status_row.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_status_panel.add_child(_status_row)

	_progress = M3Progress.new()
	_progress.mode = M3Progress.Mode.LINEAR
	_progress.progress_size = M3Progress.Size.SMALL
	_progress.visible = false
	_progress.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	_status_row.add_child(_progress)

	_status_label = M3Label.new()
	_status_label.label_style = M3Label.Style.BODY_MEDIUM
	_status_label.use_on_surface_variant = true
	_status_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_status_label.visible = false
	_status_label.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	_status_row.add_child(_status_label)

	_controls_panel = PanelContainer.new()
	_controls_panel.name = "ControlPill"
	_controls_panel.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	_floating_chrome.add_child(_controls_panel)

	_controls_row = HBoxContainer.new()
	_controls_row.alignment = BoxContainer.ALIGNMENT_CENTER
	_controls_panel.add_child(_controls_row)

	_previous_button = _make_icon_button("chevron-left", "Previous page")
	_previous_button.name = "PreviousPageButton"
	_previous_button.pressed.connect(_on_previous_pressed)
	_controls_row.add_child(_previous_button)

	_page_label = M3Label.new()
	_page_label.label_style = M3Label.Style.TITLE_MEDIUM
	_page_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_page_label.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	_controls_row.add_child(_page_label)

	_next_button = _make_icon_button("chevron-right", "Next page")
	_next_button.name = "NextPageButton"
	_next_button.pressed.connect(_on_next_pressed)
	_controls_row.add_child(_next_button)

	_zoom_out_button = _make_icon_button("magnify-minus-outline", "Zoom out")
	_zoom_out_button.name = "ZoomOutButton"
	_zoom_out_button.pressed.connect(_on_zoom_out_pressed)
	_controls_row.add_child(_zoom_out_button)

	_zoom_in_button = _make_icon_button("magnify-plus-outline", "Zoom in")
	_zoom_in_button.name = "ZoomInButton"
	_zoom_in_button.pressed.connect(_on_zoom_in_pressed)
	_controls_row.add_child(_zoom_in_button)

	# Keep close outside the page/layout containers and add it last so it stays
	# visible and clickable above every other overlay child.
	_close_button = _make_icon_button("close", "Close manual")
	_close_button.name = "CloseButton"
	_close_button.icon_button_variant = M3IconButton.IconVariant.TONAL
	_close_button.set_anchors_preset(Control.PRESET_TOP_RIGHT)
	_close_button.pressed.connect(dismiss)
	add_child(_close_button)


func _make_icon_button(icon: String, tooltip: String) -> M3IconButton:
	var button := M3IconButton.new()
	button.icon_name = icon
	button.icon_button_size = M3IconButton.IconSize.SMALL
	button.icon_button_variant = M3IconButton.IconVariant.STANDARD
	button.focus_mode = Control.FOCUS_ALL
	button.tooltip_text = tooltip
	button.m3_tooltip_text = tooltip
	button.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	return button


func _ready() -> void:
	super._ready()
	_apply_layout()
	_style_chrome()
	_track_viewport()
	_update_controls()
	_set_busy("Preparing manual...", true)


func _notification(what: int) -> void:
	if what == NOTIFICATION_ENTER_TREE:
		_track_viewport()
	elif what == NOTIFICATION_EXIT_TREE:
		_untrack_viewport()
	elif what == NOTIFICATION_WM_WINDOW_FOCUS_OUT:
		_stop_middle_pan()
		_controller_action_held.clear()
		_left_stick_axes.clear()
		_right_stick_axes.clear()
		_pan_remainder = Vector2.ZERO
		_reset_pinch()
		_touch_points.clear()


func _exit_tree() -> void:
	# Also covers an external queue_free during application teardown. dismiss()
	# normally performs this work first; all cleanup operations are idempotent.
	if not _dismissed:
		_dismissed = true
		_release_async_resources()


func _track_viewport() -> void:
	var viewport := M3Overlay.get_sizing_viewport(get_viewport())
	if viewport == _viewport:
		return
	_untrack_viewport()
	_viewport = viewport
	if _viewport and not _viewport.size_changed.is_connected(_queue_refit):
		_viewport.size_changed.connect(_queue_refit)


func _untrack_viewport() -> void:
	if _viewport and is_instance_valid(_viewport):
		if _viewport.size_changed.is_connected(_queue_refit):
			_viewport.size_changed.disconnect(_queue_refit)
	_viewport = null


func _apply_layout() -> void:
	var margin := M3Units.dp(MARGIN_DP)
	var chrome := M3Overlay.get_chrome_top_inset()
	if is_instance_valid(_margin):
		_margin.add_theme_constant_override("margin_left", int(margin))
		_margin.add_theme_constant_override("margin_top", int(margin + chrome))
		_margin.add_theme_constant_override("margin_right", int(margin))
		# Reserve only the compact pill's height, not a full footer. Zoomed pages
		# keep their usual pan range inside the remaining scroll viewport.
		_margin.add_theme_constant_override(
			"margin_bottom", int(margin + M3Units.dp(CONTROL_CLEARANCE_DP))
		)

	if is_instance_valid(_floating_chrome):
		_floating_chrome.offset_left = margin
		_floating_chrome.offset_top = chrome + margin
		_floating_chrome.offset_right = -margin
		_floating_chrome.offset_bottom = -M3Units.dp(CONTROL_INSET_DP)
		_floating_chrome.add_theme_constant_override("separation", int(M3Units.dp(6)))
	if is_instance_valid(_status_row):
		_status_row.add_theme_constant_override("separation", int(M3Units.dp(8)))
	if is_instance_valid(_controls_row):
		_controls_row.add_theme_constant_override("separation", int(M3Units.dp(4)))
	if is_instance_valid(_progress):
		_progress.custom_minimum_size.x = M3Units.dp(96)
	if is_instance_valid(_status_label):
		_status_label.custom_minimum_size.x = M3Units.dp(200)
	if is_instance_valid(_page_label):
		_page_label.custom_minimum_size.x = M3Units.dp(96)
	_update_close_geometry()


func _update_close_geometry() -> void:
	if not is_instance_valid(_close_button):
		return
	var box := M3Units.dp(CLOSE_BOX_DP)
	var inset := M3Units.dp(CLOSE_INSET_DP)
	# Clear the custom window-title strip just like the screenshot lightbox.
	var top := M3Overlay.get_chrome_top_inset() + inset
	_close_button.offset_left = -box - inset
	_close_button.offset_top = top
	_close_button.offset_right = -inset
	_close_button.offset_bottom = top + box


func _style_chrome() -> void:
	if not is_instance_valid(_page_frame):
		return
	var surface := Color(M3Theme.get_surface_container(), 0.90)
	var pill_style := M3Theme.make_flat(
		surface,
		M3Units.dpi(M3Theme.RADIUS_XLARGE),
		0,
		Color.TRANSPARENT,
		M3Units.dpi(8),
		M3Units.dpi(4)
	)
	_controls_panel.add_theme_stylebox_override("panel", pill_style)
	_status_panel.add_theme_stylebox_override("panel", pill_style.duplicate())
	_page_frame.add_theme_stylebox_override("panel", M3Theme.make_flat(
		Color(0.04, 0.04, 0.04, 0.72),
		M3Units.dpi(M3Theme.RADIUS_MEDIUM),
		0,
		Color.TRANSPARENT,
		0,
		0
	))
	M3Theme.style_scrollbar(_scroll.get_h_scroll_bar())
	M3Theme.style_scrollbar(_scroll.get_v_scroll_bar())


func show_overlay() -> void:
	super.show_overlay()
	_apply_layout()
	if is_instance_valid(_close_button):
		if UIManager and UIManager.has_method("suppress_next_focus_sound"):
			UIManager.suppress_next_focus_sound()
		_close_button.grab_focus.call_deferred()


func dismiss() -> void:
	if _dismissed:
		return
	_dismissed = true
	_release_async_resources()
	# M3Overlay restores the explicit summoner target and queue-frees this
	# non-persistent overlay.
	super.dismiss()


func _release_async_resources() -> void:
	_stop_middle_pan()
	_controller_action_held.clear()
	_left_stick_axes.clear()
	_right_stick_axes.clear()
	_pan_remainder = Vector2.ZERO
	_reset_pinch()
	_touch_points.clear()
	_zoom_render_pending = false
	_generation += 1
	_disconnect_download_signals()

	if _owns_download and _download_item_id != "":
		var owned_id := _download_item_id
		_download_item_id = ""
		_owns_download = false
		# cancel() emits download_completed synchronously. Signals are already
		# disconnected and the ID cleared, so that emission cannot reenter us.
		if SystemManager and SystemManager.download:
			SystemManager.download.cancel(owned_id)
	else:
		_download_item_id = ""
		_owns_download = false

	_discard_owned_partial()
	_cancel_image_task()
	_clear_page_cache()
	# A worker closure may still own its local document/page references. They
	# stay alive until that worker returns; no PDFium call is made on this thread.
	_document = null
	_page_count = 0


## Open an entry using ManualHelper's hashed cache identity. Invalid requests
## still present a small, dismissible overlay with a useful status message.
static func show_manual(entry: Dictionary, download_url: String, summoner: Control) -> PdfManualViewer:
	var viewer := PdfManualViewer.new()
	viewer._entry = entry.duplicate(true)
	viewer._download_url = download_url.strip_edges()
	viewer._expected_size = maxi(0, int(entry.get("file_size_bytes", 0)))
	viewer._romm_id = int(entry.get("romm_id", 0))
	viewer._title = str(entry.get("title", "Manual")).strip_edges()
	if viewer._title == "":
		viewer._title = "Manual"
	viewer._final_path = ManualHelper.cache_path(viewer._entry)
	viewer._partial_path = ManualHelper.partial_cache_path(viewer._entry)
	if is_instance_valid(summoner):
		viewer.set_focus_restore_target(summoner)
	viewer.show_overlay()
	viewer._begin()
	return viewer


func _begin() -> void:
	if not ManualHelper.is_pdf(_entry):
		_set_error("This manual is not a PDF and cannot be opened here.")
		return
	if _download_url == "":
		_set_error("The manual download URL is unavailable.")
		return
	if not _cache_paths_are_safe():
		_set_error("The manual cache path failed its safety check.")
		return

	if FSM.file_exists(_final_path):
		if _is_valid_pdf(_final_path):
			_open_document(_final_path)
			return
		# A bad signature or truncated cached file must not be reused forever.
		FSM.delete_file(_final_path)

	_queue_or_watch_download()


func _cache_paths_are_safe() -> bool:
	return not _final_path.is_empty() \
		and not _partial_path.is_empty() \
		and FSM.is_path_contained(_final_path, ManualHelper.CACHE_ROOT) \
		and FSM.is_path_contained(_partial_path, ManualHelper.CACHE_ROOT)


func _is_valid_pdf(path: String) -> bool:
	if not FSM.is_path_contained(path, ManualHelper.CACHE_ROOT):
		return false
	if not ManualHelper.has_pdf_signature(path):
		return false
	var actual_size := FSM.get_file_size(path)
	return actual_size > 0 and (_expected_size <= 0 or actual_size == _expected_size)


func _queue_or_watch_download() -> void:
	if not SystemManager or not SystemManager.download:
		_set_error("The download service is unavailable.")
		return

	_connect_download_signals()
	_set_busy("Downloading manual...", true)
	var item_id: String = SystemManager.download.queue_download(
		_download_url,
		_partial_path,
		"manual",
		_title,
		false,
		"",
		null,
		{},
		_romm_id,
		true,
		true,  # suppress_notification
		_expected_size,
		false, # update_game_resource
		true   # suppress_sound
	)
	if item_id != "":
		_download_item_id = item_id
		_owns_download = true
		_owns_partial = true
		# Startup failures can settle before queue_download returns, before the
		# viewer has an ID to match in its completion callback.
		if SystemManager.download.get_status(item_id) in ["failed", "unknown"] and not FSM.file_exists(_partial_path):
			_download_item_id = ""
			_owns_download = false
			_discard_owned_partial()
			_disconnect_download_signals()
			_set_error("Couldn't start the manual download. Check the server and try again.")
		return

	# queue_download returns an empty ID for duplicates as well as failures.
	# Attach only to an exact URL+destination match; never cancel or delete a
	# download owned by another viewer/feature.
	if _is_valid_pdf(_final_path):
		_disconnect_download_signals()
		_open_document(_final_path)
		return
	var existing_id := _find_existing_download()
	if existing_id != "":
		_download_item_id = existing_id
		_owns_download = false
		_owns_partial = false
		_set_download_progress(SystemManager.download.get_progress(existing_id))
		_status_label.text = "Manual is already downloading..."
		_status_label.tooltip_text = _status_label.text
		return

	_disconnect_download_signals()
	_set_error("Couldn't start the manual download. Check free space or try again shortly.")


func _find_existing_download() -> String:
	if not SystemManager or not SystemManager.download:
		return ""
	for item in SystemManager.download.get_queued():
		if item.url == _download_url and item.destination_path == _partial_path:
			return str(item.id)
	for item in SystemManager.download.get_active():
		if item.url == _download_url and item.destination_path == _partial_path:
			return str(item.id)
	return ""


func _connect_download_signals() -> void:
	if not SystemManager or not SystemManager.download:
		return
	var manager = SystemManager.download
	if not manager.download_progress.is_connected(_on_download_progress):
		manager.download_progress.connect(_on_download_progress)
	if not manager.download_completed.is_connected(_on_download_completed):
		manager.download_completed.connect(_on_download_completed)


func _disconnect_download_signals() -> void:
	if not SystemManager or not SystemManager.download:
		return
	var manager = SystemManager.download
	if manager.download_progress.is_connected(_on_download_progress):
		manager.download_progress.disconnect(_on_download_progress)
	if manager.download_completed.is_connected(_on_download_completed):
		manager.download_completed.disconnect(_on_download_completed)


func _on_download_progress(item_id: String, progress: float) -> void:
	if _dismissed or item_id != _download_item_id:
		return
	_set_download_progress(progress)


func _set_download_progress(progress: float) -> void:
	if progress < 0.0:
		_set_busy("Downloading manual...", true)
		return
	var fraction := clampf(progress, 0.0, 1.0)
	_set_status_visible(true)
	_progress.visible = true
	_progress.indeterminate = false
	_progress.value = fraction * 100.0
	_status_label.text = "Downloading manual... %d%%" % int(floor(fraction * 100.0))
	_status_label.tooltip_text = _status_label.text


func _on_download_completed(item_id: String, success: bool, message: String) -> void:
	if _dismissed or item_id != _download_item_id:
		return
	_download_item_id = ""
	_owns_download = false
	_disconnect_download_signals()

	if not success:
		_discard_owned_partial()
		var reason := message.strip_edges()
		_set_error("Manual download failed" + (": " + reason if reason != "" else "."))
		return
	_finish_download()


func _finish_download() -> void:
	# Another watcher for the same download may have promoted it first.
	if _is_valid_pdf(_final_path):
		_discard_owned_partial()
		_open_document(_final_path)
		return

	if not _cache_paths_are_safe() or not FSM.file_exists(_partial_path):
		_set_error("The manual download completed, but its file is missing.")
		return
	if not ManualHelper.has_pdf_signature(_partial_path):
		_discard_owned_partial()
		_set_error("The downloaded manual is not a valid PDF.")
		return
	var actual_size := FSM.get_file_size(_partial_path)
	if actual_size <= 0 or (_expected_size > 0 and actual_size != _expected_size):
		_discard_owned_partial()
		if _expected_size > 0:
			_set_error("Manual size mismatch: got %d bytes; expected %d." % [actual_size, _expected_size])
		else:
			_set_error("The downloaded manual is empty.")
		return

	# Windows rename does not reliably replace an existing destination.
	if FSM.file_exists(_final_path) and not FSM.delete_file(_final_path):
		_set_error("Couldn't replace the invalid cached manual.")
		return
	if not FSM.move(_partial_path, _final_path):
		_set_error("The manual downloaded, but couldn't be moved into its cache.")
		return
	_owns_partial = false
	if not _is_valid_pdf(_final_path):
		_set_error("The cached manual failed validation.")
		return
	ManualHelper.prune_cache()
	_open_document(_final_path)


func _discard_owned_partial() -> void:
	if not _owns_partial:
		return
	_owns_partial = false
	# The downloader may use an additional partial and a resume sidecar for
	# large files. Remove those with our destination partial on cancellation.
	var paths := [
		_partial_path,
		_partial_path + ".kyodai_partial",
		_partial_path + ".kyodai_download",
	]
	for path in paths:
		if FSM.is_path_contained(path, ManualHelper.CACHE_ROOT) and FSM.file_exists(path):
			FSM.delete_file(path)


func _open_document(path: String) -> void:
	if _dismissed or not _cache_paths_are_safe():
		return
	if not SystemManager or not SystemManager.memory:
		_set_error("The background renderer is unavailable.")
		return

	_cancel_image_task()
	_generation += 1
	var generation := _generation
	_clear_page_cache()
	_document = null
	_page_count = 0
	_page_index = 0
	_update_controls()
	_set_busy("Opening PDF...", true)

	# Native PDFium needs an OS path rather than a user:// URI.
	var native_path := ProjectSettings.globalize_path(path)
	var load_task := func() -> Dictionary:
		PdfManualViewer._pdf_mutex.lock()
		var document := PDFDocument.new()
		var load_error: Error = document.load_from_file(native_path)
		var page_count := document.get_page_count() if load_error == OK else 0
		PdfManualViewer._pdf_mutex.unlock()
		if load_error != OK or page_count <= 0:
			return {"error": int(load_error), "page_count": page_count, "document": null}
		# The returned reference is owned by the payload until the main-thread
		# callback adopts it, even if this viewer is dismissed meanwhile.
		return {"error": OK, "page_count": page_count, "document": document}

	_image_task_id = MemorySubManager.queue_image_task(
		load_task,
		_on_document_task_completed.bind(generation),
		true
	)


func _on_document_task_completed(result: MemorySubManager.ImageTaskResult, generation: int) -> void:
	if _dismissed or generation != _generation:
		return
	_image_task_id = -1
	if not result.is_success():
		_set_error("Couldn't open the PDF because the rendering queue is busy.")
		return
	var payload = result.payload
	if not payload is Dictionary:
		_set_error("The PDF reader returned an invalid result.")
		return
	var page_count := int(payload.get("page_count", 0))
	var load_error := int(payload.get("error", ERR_CANT_OPEN))
	var loaded_document = payload.get("document", null)
	if load_error != OK:
		_set_error("Couldn't open the PDF (%s)." % error_string(load_error))
		return
	if loaded_document == null or page_count <= 0:
		_set_error("The PDF has no readable pages.")
		return

	_document = loaded_document
	_page_count = page_count
	_page_index = 0
	_request_render(true)


func _request_render(scroll_to_start: bool) -> void:
	if _dismissed or _document == null or _page_count <= 0:
		return

	# A page/button request supersedes a debounced zoom or resize. Its cached
	# textures belong to the old geometry and must not satisfy this request.
	var discard_stale_cache := _zoom_render_pending
	_zoom_render_pending = false
	_cancel_image_task()
	_generation += 1
	var generation := _generation
	if discard_stale_cache:
		_clear_page_cache()
	_update_controls()

	if _page_cache.has(_page_index):
		var cached: Dictionary = _page_cache[_page_index]
		# Refresh insertion order: front is least recently used.
		_page_cache.erase(_page_index)
		_page_cache[_page_index] = cached
		_fit_page_size = cached.fit_size
		_display_texture(cached.texture, scroll_to_start, cached.display_size)
		_set_ready_status()
		return

	# Do not show the previous page under the new page number while decoding.
	_page_texture.texture = null
	_set_busy("Rendering page %d of %d..." % [_page_index + 1, _page_count])

	var document: PDFDocument = _document
	var page_index := _page_index
	var available := _page_render_extent()
	var zoom := _zoom_factor
	var render_task := func() -> Dictionary:
		# Capturing document keeps it alive after the viewer releases its own
		# reference. page is likewise held locally until rendering completes.
		PdfManualViewer._pdf_mutex.lock()
		var page: PDFPage = document.get_page(page_index)
		if page == null:
			PdfManualViewer._pdf_mutex.unlock()
			return {"error": "Page could not be opened."}
		var page_size: Vector2 = page.get_page_size()
		if page_size.x <= 0.0 or page_size.y <= 0.0 \
				or not is_finite(page_size.x) or not is_finite(page_size.y):
			PdfManualViewer._pdf_mutex.unlock()
			return {"error": "Page has invalid dimensions."}

		var fit_scale := minf(available.x / page_size.x, available.y / page_size.y)
		var requested_scale := fit_scale * zoom
		var render_scale := maxf(0.001, requested_scale)
		var pixel_cap := sqrt(PdfManualViewer.MAX_RENDER_PIXELS / (page_size.x * page_size.y))
		var width_cap := PdfManualViewer.MAX_RENDER_DIMENSION / page_size.x
		var height_cap := PdfManualViewer.MAX_RENDER_DIMENSION / page_size.y
		# Cap texture resolution last so the lower bound can never defeat it.
		# Layout still uses requested_scale, preserving every zoom level even if
		# an unusually large display requires a lower-resolution source image.
		render_scale = minf(render_scale, minf(pixel_cap, minf(width_cap, height_cap)))
		var display_size := Vector2(
			maxf(1.0, ceil(page_size.x * requested_scale)),
			maxf(1.0, ceil(page_size.y * requested_scale))
		)
		var image: Image = page.render_to_image(render_scale)
		PdfManualViewer._pdf_mutex.unlock()
		if image == null or image.is_empty():
			return {"error": "PDFium returned an empty page image."}
		# Conversion and mip generation stay on the worker; only the GPU upload
		# is performed by the MemorySubManager callback on the main thread.
		return {
			"image": MemorySubManager.prepare_image_for_texture(image),
			"display_size": display_size,
			"fit_size": page_size * fit_scale,
		}

	_image_task_id = MemorySubManager.queue_image_task(
		render_task,
		_on_render_task_completed.bind(generation, page_index, scroll_to_start),
		true
	)


func _on_render_task_completed(
	result: MemorySubManager.ImageTaskResult,
	generation: int,
	page_index: int,
	scroll_to_start: bool
) -> void:
	if _dismissed or generation != _generation or page_index != _page_index:
		return
	_image_task_id = -1
	# A newer zoom/resize is waiting for the debounce; do not upload or cache
	# the obsolete texture while its replacement is pending.
	if _zoom_render_pending:
		return
	if not result.is_success():
		_set_error("Page rendering was interrupted. Turn the page or zoom to retry.")
		return
	var payload = result.payload
	if not payload is Dictionary:
		_set_error("The page renderer returned an invalid result.")
		return
	var image = payload.get("image", null) as Image
	if image == null:
		_set_error(str(payload.get("error", "The page could not be rendered.")))
		return

	# ImageTexture creation/upload is deliberately main-thread-only.
	var texture := MemorySubManager.create_texture_from_image(image)
	if texture == null:
		_set_error("There wasn't enough graphics memory to display this page.")
		return
	var display_size: Vector2 = payload.get("display_size", texture.get_size())
	_fit_page_size = payload.get("fit_size", display_size)
	_cache_texture(page_index, texture, display_size)
	_display_texture(texture, scroll_to_start, display_size)
	_set_ready_status()


func _cancel_image_task() -> void:
	var task_id := _image_task_id
	_image_task_id = -1
	if task_id > 0:
		MemorySubManager.cancel_image_task(task_id)


func _cache_texture(page_index: int, texture: Texture2D, display_size: Vector2) -> void:
	var texture_bytes := int(ceil(
		float(texture.get_width()) * float(texture.get_height()) * TEXTURE_BYTES_PER_PIXEL
	))
	if _page_cache.has(page_index):
		var previous: Dictionary = _page_cache[page_index]
		_page_cache_bytes -= int(previous.get("bytes", 0))
		_page_cache.erase(page_index)

	var cache_budget := TEXTURE_CACHE_DESKTOP_BYTES
	if SystemManager and SystemManager.platform and SystemManager.platform.is_android():
		cache_budget = TEXTURE_CACHE_ANDROID_BYTES
	# Make room before insertion. The visible page is pinned even if one texture
	# alone exceeds the budget; every older page can be evicted in LRU order.
	while _page_cache_bytes + texture_bytes > cache_budget:
		var erased := false
		for cached_page in _page_cache.keys():
			if cached_page != _page_index:
				var evicted: Dictionary = _page_cache[cached_page]
				_page_cache_bytes -= int(evicted.get("bytes", 0))
				_page_cache.erase(cached_page)
				erased = true
				break
		if not erased:
			break

	_page_cache[page_index] = {
		"texture": texture,
		"display_size": display_size,
		"fit_size": _fit_page_size,
		"bytes": texture_bytes,
	}
	_page_cache_bytes += texture_bytes


func _clear_page_cache() -> void:
	_page_cache.clear()
	_page_cache_bytes = 0
	if is_instance_valid(_page_texture):
		_page_texture.texture = null


func _display_texture(texture: Texture2D, scroll_to_start: bool, display_size: Vector2) -> void:
	_page_texture.custom_minimum_size = display_size
	_page_center.custom_minimum_size = display_size
	_page_texture.texture = texture
	if scroll_to_start:
		_scroll_to_start.call_deferred()
	else:
		_center_scroll.call_deferred()


func _page_render_extent() -> Vector2:
	if is_instance_valid(_scroll) and _scroll.size.x > 2.0 and _scroll.size.y > 2.0:
		return _scroll.size
	var viewport := M3Overlay.get_sizing_viewport(get_viewport())
	if viewport == null:
		return Vector2(1024, 640)
	var margin := M3Units.dp(MARGIN_DP) * 2.0
	var reserved_chrome := M3Units.dp(CONTROL_CLEARANCE_DP) + M3Overlay.get_chrome_top_inset()
	var extent: Vector2 = viewport.get_visible_rect().size - Vector2(margin, margin + reserved_chrome)
	return Vector2(maxf(extent.x, 1.0), maxf(extent.y, 1.0))


func _scroll_to_start() -> void:
	if _dismissed or not is_instance_valid(_scroll):
		return
	_scroll.scroll_horizontal = 0
	_scroll.scroll_vertical = 0


func _center_scroll() -> void:
	if _dismissed or not is_instance_valid(_scroll):
		return
	var horizontal := _scroll.get_h_scroll_bar()
	var vertical := _scroll.get_v_scroll_bar()
	horizontal.value = maxf(0.0, (horizontal.max_value - horizontal.page) * 0.5)
	vertical.value = maxf(0.0, (vertical.max_value - vertical.page) * 0.5)


func _go_to_page(page_index: int) -> void:
	if _document == null or _page_count <= 0:
		return
	_stop_middle_pan()
	_pan_remainder = Vector2.ZERO
	var target := clampi(page_index, 0, _page_count - 1)
	if target == _page_index:
		return
	_page_index = target
	_request_render(true)


func _change_zoom(direction: int) -> void:
	if _document == null:
		return
	_stop_middle_pan()
	_pan_remainder = Vector2.ZERO
	# Buttons keep discrete stops. Continuous pinch/stick movement selects the
	# next stop beyond the current factor in the requested direction.
	var target := 0.0
	if direction > 0:
		target = ZOOM_LEVELS.back()
		for level in ZOOM_LEVELS:
			if level > _zoom_factor + 0.001:
				target = level
				break
	else:
		target = ZOOM_LEVELS.front()
		for i in range(ZOOM_LEVELS.size() - 1, -1, -1):
			if ZOOM_LEVELS[i] < _zoom_factor - 0.001:
				target = ZOOM_LEVELS[i]
				break
	_set_zoom_factor(target)


func _on_previous_pressed() -> void:
	_go_to_page(_page_index - 1)


func _on_next_pressed() -> void:
	_go_to_page(_page_index + 1)


func _on_zoom_out_pressed() -> void:
	_change_zoom(-1)


func _on_zoom_in_pressed() -> void:
	_change_zoom(1)


func _update_controls() -> void:
	if not is_instance_valid(_previous_button):
		return
	var has_document := not _dismissed and _document != null and _page_count > 0
	_previous_button.disabled = not has_document or _page_index <= 0
	_next_button.disabled = not has_document or _page_index >= _page_count - 1
	_zoom_out_button.disabled = not has_document or _zoom_factor <= ZOOM_LEVELS.front()
	_zoom_in_button.disabled = not has_document or _zoom_factor >= ZOOM_LEVELS.back()
	_page_label.text = "Page %d / %d" % [_page_index + 1, _page_count] if has_document else "Page -- / --"


func _set_status_visible(status_visible: bool) -> void:
	if is_instance_valid(_status_panel):
		_status_panel.visible = status_visible
	if is_instance_valid(_status_label):
		_status_label.visible = status_visible


func _set_busy(message: String, indeterminate: bool = true) -> void:
	_set_status_visible(true)
	_progress.visible = true
	_progress.indeterminate = indeterminate
	if indeterminate:
		_progress.value = 0.0
	_status_label.text = message
	_status_label.tooltip_text = message


func _set_error(message: String) -> void:
	_set_status_visible(true)
	if is_instance_valid(_progress):
		_progress.visible = false
		_progress.indeterminate = false
	if is_instance_valid(_status_label):
		_status_label.text = message
		_status_label.tooltip_text = message
	_update_controls()


func _set_ready_status() -> void:
	_progress.visible = false
	_progress.indeterminate = false
	_set_status_visible(false)
	_status_label.text = ""
	_status_label.tooltip_text = ""


func _on_page_gui_input(event: InputEvent) -> void:
	if event is InputEventMouseButton and event.button_index == MOUSE_BUTTON_MIDDLE and event.pressed:
		if visible and participates_in_dismiss_stack and overlay_layer >= _max_layer:
			_middle_pan_active = true
			Input.set_default_cursor_shape(Input.CURSOR_DRAG)
			get_viewport().set_input_as_handled()

func _stop_middle_pan() -> void:
	if not _middle_pan_active:
		return
	_middle_pan_active = false
	Input.set_default_cursor_shape(Input.CURSOR_ARROW)

func _process(delta: float) -> void:
	if not visible or not participates_in_dismiss_stack or overlay_layer < _max_layer or _document == null:
		_right_stick_axes.clear()
		_pan_remainder = Vector2.ZERO
		return
	# Neutral events erase their device entry, so an idle viewer does no analog
	# polling work. The same pending flag also drives debounced resize renders.
	if not _zoom_render_pending and _left_stick_axes.is_empty() and _right_stick_axes.is_empty():
		_pan_remainder = Vector2.ZERO
		return
	_update_right_stick_zoom(delta)
	if _zoom_render_pending and Time.get_ticks_msec() >= _zoom_render_deadline_ms:
		_request_render(false)
	if not visible or not participates_in_dismiss_stack or overlay_layer < _max_layer or _document == null or _zoom_factor <= 1.0:
		_pan_remainder = Vector2.ZERO
		return
	var stick := Vector2.ZERO
	for axes in _left_stick_axes.values():
		if axes.length() > stick.length():
			stick = axes
	var magnitude := minf(stick.length(), 1.0)
	if magnitude <= LEFT_STICK_DEADZONE:
		_pan_remainder = Vector2.ZERO
		return
	var direction := stick / stick.length()
	var strength := clampf((magnitude - LEFT_STICK_DEADZONE) / (1.0 - LEFT_STICK_DEADZONE), 0.0, 1.0)
	_pan_remainder += direction * strength * M3Units.dp(LEFT_STICK_PAN_SPEED_DP) * delta
	# Preserve sub-pixel motion between frames so small stick movements remain
	# smooth even though Godot's scroll properties are integer-valued.
	var step := _pan_remainder.round()
	if step != Vector2.ZERO:
		_scroll.scroll_horizontal += int(step.x)
		_scroll.scroll_vertical += int(step.y)
		_pan_remainder -= step
	_pan_remainder = _pan_remainder.limit_length(64.0)

func _update_right_stick_zoom(delta: float) -> void:
	var axis := 0.0
	for value in _right_stick_axes.values():
		if absf(value) > absf(axis):
			axis = value
	var magnitude := absf(axis)
	if magnitude <= LEFT_STICK_DEADZONE:
		return
	var strength := clampf((magnitude - LEFT_STICK_DEADZONE) / (1.0 - LEFT_STICK_DEADZONE), 0.0, 1.0)
	var direction := signf(axis)
	_set_zoom_factor(_zoom_factor * exp(direction * strength * RIGHT_STICK_ZOOM_RATE * delta))

func _set_zoom_factor(value: float) -> void:
	var target := clampf(value, ZOOM_LEVELS.front(), ZOOM_LEVELS.back())
	if absf(target - _zoom_factor) < 0.001:
		return
	_zoom_factor = target
	# Geometry changes are immediate and do not allocate or re-render a PDF page.
	if _fit_page_size.x > 0.0 and _fit_page_size.y > 0.0 and _page_texture.texture != null:
		var display_size := _fit_page_size * _zoom_factor
		_page_texture.custom_minimum_size = display_size
		_page_center.custom_minimum_size = display_size
	_update_controls()
	# Full-resolution work happens only after the gesture pauses.
	_zoom_render_pending = true
	_zoom_render_deadline_ms = Time.get_ticks_msec() + ZOOM_RENDER_DEBOUNCE_MS
	if _image_task_id > 0:
		_cancel_image_task()

func _controller_action_once(event: InputEvent, action: StringName) -> bool:
	# The grid's analog navigation repeats are a different UI's state machine;
	# never treat them as additional manual page/zoom requests.
	if event.has_meta("kyodai_synthetic"):
		return false
	if event.is_action_pressed(action):
		if _controller_action_held.get(action, false):
			return false
		_controller_action_held[action] = true
		return true
	if event.is_action_released(action):
		_controller_action_held.erase(action)
	if event is InputEventJoypadMotion and absf(event.axis_value) <= 0.01:
		_controller_action_held.erase(action)
	return false

func _reset_pinch() -> void:
	_pinch_active = false
	_pinch_start_distance = 0.0
	_pinch_start_zoom = 1.0

func _touch_distance() -> float:
	if _touch_points.size() < 2:
		return 0.0
	var points := _touch_points.values()
	return (points[0] as Vector2).distance_to(points[1] as Vector2)

func _update_pinch() -> void:
	if _touch_points.size() < 2:
		_reset_pinch()
		return
	var distance := _touch_distance()
	if distance <= 1.0:
		return
	if not _pinch_active:
		_pinch_active = true
		_pinch_start_distance = distance
		_pinch_start_zoom = _zoom_factor
		return
	# Pinch is proportional rather than thresholded. Geometry updates stay
	# continuous while full-resolution rendering is debounced.
	_set_zoom_factor(_pinch_start_zoom * distance / _pinch_start_distance)

func _handle_touch_input(event: InputEvent) -> bool:
	if event is InputEventScreenTouch:
		if event.pressed:
			if _scroll.get_global_rect().has_point(event.position):
				_touch_points[event.index] = event.position
		else:
			_touch_points.erase(event.index)
			if _touch_points.size() < 2:
				_reset_pinch()
			else:
				_pinch_start_distance = _touch_distance()
			# Let a remaining single finger resume native ScrollContainer panning.
			return false
		_update_pinch()
		return _pinch_active
	if event is InputEventScreenDrag:
		if _touch_points.has(event.index):
			_touch_points[event.index] = event.position
		_update_pinch()
		return _pinch_active
	return false

func _input(event: InputEvent) -> void:
	# Consume shared shoulder/stick actions before the library or global UI
	# scaling can see them. ui_cancel remains the base overlay's responsibility.
	if visible and participates_in_dismiss_stack and overlay_layer >= _max_layer:
		if event is InputEventScreenTouch or event is InputEventScreenDrag:
			if _handle_touch_input(event):
				get_viewport().set_input_as_handled()
				return
		if event is InputEventJoypadMotion and event.axis in [JOY_AXIS_LEFT_X, JOY_AXIS_LEFT_Y]:
			var axes: Vector2 = _left_stick_axes.get(event.device, Vector2.ZERO)
			axes.x = event.axis_value if event.axis == JOY_AXIS_LEFT_X else axes.x
			axes.y = event.axis_value if event.axis == JOY_AXIS_LEFT_Y else axes.y
			if axes.length() <= LEFT_STICK_DEADZONE:
				_left_stick_axes.erase(event.device)
			else:
				_left_stick_axes[event.device] = axes
		# Continue a middle-button drag even when the pointer leaves the page;
		# native ScreenTouch/ScreenDrag panning remains owned by ScrollContainer.
		if event is InputEventMouseMotion and _middle_pan_active:
			_scroll.scroll_horizontal = int(round(_scroll.scroll_horizontal - event.relative.x))
			_scroll.scroll_vertical = int(round(_scroll.scroll_vertical - event.relative.y))
			get_viewport().set_input_as_handled()
			return
		if event is InputEventMouseButton and event.button_index == MOUSE_BUTTON_MIDDLE and not event.pressed and _middle_pan_active:
			_stop_middle_pan()
			get_viewport().set_input_as_handled()
			return
		if event is InputEventMouseButton and event.pressed:
			if event.button_index == MOUSE_BUTTON_WHEEL_UP:
				_go_to_page(_page_index - 1)
				get_viewport().set_input_as_handled()
				return
			if event.button_index == MOUSE_BUTTON_WHEEL_DOWN:
				_go_to_page(_page_index + 1)
				get_viewport().set_input_as_handled()
				return
		# D-pad/keyboard turns pages; left-stick analog motion is reserved for
		# continuous panning in _process. Every discrete action fires once per press.
		if event is not InputEventJoypadMotion and event.is_action("ui_right"):
			if _controller_action_once(event, &"ui_right"):
				_go_to_page(_page_index + 1)
			get_viewport().set_input_as_handled()
			return
		elif event is not InputEventJoypadMotion and event.is_action("ui_left"):
			if _controller_action_once(event, &"ui_left"):
				_go_to_page(_page_index - 1)
			get_viewport().set_input_as_handled()
			return
		if event.is_action("cycle_platform_next"):
			if _controller_action_once(event, &"cycle_platform_next"):
				_go_to_page(_page_index + 1)
			get_viewport().set_input_as_handled()
			return
		elif event.is_action("cycle_platform_prev"):
			if _controller_action_once(event, &"cycle_platform_prev"):
				_go_to_page(_page_index - 1)
			get_viewport().set_input_as_handled()
			return
		elif event.is_action("zoom_in") or event.is_action("zoom_out") or (event is InputEventJoypadMotion and event.axis == JOY_AXIS_RIGHT_X):
			# Right-stick X is a continuous zoom axis, not a repeated button.
			if event is InputEventJoypadMotion:
				if absf(event.axis_value) <= LEFT_STICK_DEADZONE:
					_right_stick_axes.erase(event.device)
				else:
					_right_stick_axes[event.device] = event.axis_value
			get_viewport().set_input_as_handled()
			return
		elif event is InputEventMagnifyGesture:
			# Some Android builds emit both raw touch and magnify events. Only use
			# the fallback gesture path when our explicit pinch is not active.
			if not _pinch_active:
				_handle_magnify(event)
			get_viewport().set_input_as_handled()
			return
	super._input(event)


func _handle_magnify(event: InputEventMagnifyGesture) -> void:
	_set_zoom_factor(_zoom_factor * maxf(event.factor, 0.01))


func _queue_refit() -> void:
	if _dismissed or not is_inside_tree():
		return
	# Margins and chrome respond immediately; only the expensive PDF render is
	# debounced. Repeated viewport/scroll signals keep moving one deadline.
	_apply_layout()
	if _document == null:
		return
	_zoom_render_pending = true
	_zoom_render_deadline_ms = Time.get_ticks_msec() + ZOOM_RENDER_DEBOUNCE_MS
	if _image_task_id > 0:
		_cancel_image_task()


## Settled-geometry hook used by OverlaySubManager after debounced resizes/DS
## swaps, and by M3Overlay when the window-chrome inset changes.
func on_viewport_settled() -> void:
	_queue_refit()


func refresh_scale() -> void:
	_style_chrome()
	if is_instance_valid(_progress):
		_progress.refresh_scale()
	for button in [_close_button, _previous_button, _next_button, _zoom_out_button, _zoom_in_button]:
		if is_instance_valid(button):
			button.refresh_scale()
	for label in [_page_label, _status_label]:
		if is_instance_valid(label):
			label.refresh_theme()
	_queue_refit()
