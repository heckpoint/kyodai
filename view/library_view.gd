class_name LibraryView
extends View

const DEBUG_LOG: bool = false

## Unified library-grid asset. Library, collection/favorites/platform pins and
## the experimental Ports page all share this script/scene. `library_mode`
## controls the data provider and which toolbar chrome is active.
@export var library_mode: String = "library"
@export var uses_platform_indicator: bool = true
@export var uses_az_carousel: bool = true

# games_grid is declared in base View class; initialize here
# The platform indicator lives in the top control bar (toolbar-owned); resolved
# in _ready() via UIManager.toolbar.get_platform_indicator().
var platform_indicator: PlatformIndicator = null

var _total_games: int = 0
var _is_loading: bool = false

# One-shot guard: the manual is_database_ready() path and the database_ready
# signal can both fire for the same view.
var _database_ready_handled: bool = false

# Platform cycling state
var _platforms: Array[Dictionary] = []  # [{slug, name, count}, ...]
var _current_platform_index: int = -1  # -1 = All Games, 0+ = specific platform
var _current_platform_slug: String = ""  # Empty = All Games

# Search state
var _search_overlay: SearchOverlay = null
var _filter_sheet: LibraryFilterSheet = null
var _search_query: String = ""
var _is_search_active: bool = false
var _pre_search_platform_index: int = -1  # Remember platform before search

# Filter state (IGDB metadata chips; kind -> Array of selected values)
var _active_filters: Dictionary = {}

# A-Z letter navigation overlay (child of games_grid; does not affect layout)
var _az_carousel: AZLetterCarousel = null
# Big-letter viewport flash (grid-owned for lifecycle, top-level for rendering).
var _az_flash: AZLetterFlash = null
var _letter_first_index: Dictionary = {}  # letter -> first grid index
# Right-stick letter stepping: one step per flick (mirrors the zoom
# press-guard so the stick's ramp doesn't multi-step).
var _az_prev_engaged: bool = false
var _az_next_engaged: bool = false
# Jump intent: right after a letter jump, the active letter stays pinned to
# the letter we jumped to instead of being re-derived from the viewport
# (whose center resolves differently depending on focus-centering mode).
const AZ_JUMP_INTENT_MS: int = 300
var _az_jump_letter: String = ""
var _az_jump_until_ms: int = 0

func _exit_tree() -> void:
	_disconnect_filter_sheet_signals()
	_disconnect_platform_indicator_signals()
	# Disconnect from autoload signals so the view can be freed when the tree tears down.
	if DataManager:
		if DataManager.database_ready.is_connected(_on_database_ready):
			DataManager.database_ready.disconnect(_on_database_ready)
		if DataManager.game_updated.is_connected(_on_game_updated):
			DataManager.game_updated.disconnect(_on_game_updated)
		if DataManager.games_removed.is_connected(_on_games_removed):
			DataManager.games_removed.disconnect(_on_games_removed)
		if DataManager.sync_completed.is_connected(_on_sync_completed):
			DataManager.sync_completed.disconnect(_on_sync_completed)
	if is_instance_valid(SystemManager) and SystemManager.download and SystemManager.download.download_completed.is_connected(_on_download_completed):
		SystemManager.download.download_completed.disconnect(_on_download_completed)
	if is_instance_valid(LaunchManager) and LaunchManager.update and LaunchManager.update.update_session_finished.is_connected(_on_update_session_finished):
		LaunchManager.update.update_session_finished.disconnect(_on_update_session_finished)
	if UIManager.modal_item_selected.is_connected(_on_modal_item_selected):
		UIManager.modal_item_selected.disconnect(_on_modal_item_selected)
	# The search overlay is created as an orphan; free it explicitly.
	if _search_overlay and is_instance_valid(_search_overlay):
		if _search_overlay.get_parent() == null:
			_search_overlay.free()
		_search_overlay = null

func _enter_tree() -> void:
	_connect_signals()

func _connect_signals() -> void:
	if not DataManager:
		return
	if not DataManager.database_ready.is_connected(_on_database_ready):
		DataManager.database_ready.connect(_on_database_ready)
		if DataManager.is_database_ready():
			_on_database_ready()
	if not DataManager.database_failed.is_connected(_on_database_failed):
		DataManager.database_failed.connect(_on_database_failed)
	if not DataManager.game_updated.is_connected(_on_game_updated):
		DataManager.game_updated.connect(_on_game_updated)
	if not DataManager.games_removed.is_connected(_on_games_removed):
		DataManager.games_removed.connect(_on_games_removed)
	if not DataManager.sync_completed.is_connected(_on_sync_completed):
		DataManager.sync_completed.connect(_on_sync_completed)
	if SystemManager and SystemManager.download and not SystemManager.download.download_completed.is_connected(_on_download_completed):
		SystemManager.download.download_completed.connect(_on_download_completed)
	if LaunchManager and LaunchManager.update and not LaunchManager.update.update_session_finished.is_connected(_on_update_session_finished):
		LaunchManager.update.update_session_finished.connect(_on_update_session_finished)
	if UIManager and not UIManager.modal_item_selected.is_connected(_on_modal_item_selected):
		UIManager.modal_item_selected.connect(_on_modal_item_selected)

func _ready():
	if view_name == "":
		view_name = "Library"
	_setup_search_overlay()
	
	# Initialize grid reference (declared in base View class)
	games_grid = $MarginContainer/VBoxContainer/VirtualScrollGridContainer as VirtualScrollGridContainer
	
	# Setup VirtualScrollGridContainer
	if not games_grid:
		push_error("[LibraryView] games_grid is null! Cannot initialize.")
		return

	# Library and Ports share the A–Z carousel; Collections/Favorites/Platform
	# pins opt out via uses_az_carousel = false.
	games_grid.reserve_letter_carousel_space = uses_az_carousel
	
	var card_scene = load("res://components/cards/game_card.tscn") as PackedScene
	var initial_zoom: float = 0.25
	if UIManager and UIManager.card_settings_state:
		var zoom_state = UIManager.card_settings_state
		initial_zoom = zoom_state.card_zoom_ratio if zoom_state.layout_mode == 0 else zoom_state.card_zoom_list_ratio
	var phase_start_us := Time.get_ticks_usec()
	games_grid.setup(card_scene, 0, initial_zoom)
	print("[LibraryView] grid setup elapsed_us=", Time.get_ticks_usec() - phase_start_us)
	games_grid.items_requested.connect(_on_items_requested)
	games_grid.visible_range_changed.connect(_on_visible_range_changed)
	games_grid.item_created.connect(_on_card_created)

	# Setup vertical layout from settings
	phase_start_us = Time.get_ticks_usec()
	_update_grid_orientation()
	print("[LibraryView] _update_grid_orientation elapsed_us=", Time.get_ticks_usec() - phase_start_us)

	# The platform indicator is toolbar-owned (it sits in the top control bar);
	# resolve it before the platforms list load below paints it.
	if UIManager and UIManager.toolbar:
		platform_indicator = UIManager.toolbar.get_platform_indicator()

	# Load platforms list for indicator
	phase_start_us = Time.get_ticks_usec()
	_load_platforms_list()
	print("[LibraryView] _load_platforms_list elapsed_us=", Time.get_ticks_usec() - phase_start_us)

	# Connect platform indicator signals only for modes that own this chrome.
	if uses_platform_indicator and platform_indicator:
		_connect_platform_indicator_signals()

	# A-Z letter carousel overlaying the grid's right edge
	_setup_az_carousel()

	# Filter sheet is created lazily on first open so it doesn't hold resources
	# for the entire session.
	
	# Let the base View class own the focus signal connection.
	reconnect_viewport()

func _setup_search_overlay():
	"""Create and setup the search overlay. Idempotent so it survives reparenting."""
	if not uses_platform_indicator:
		return
	if _search_overlay and is_instance_valid(_search_overlay):
		return
	_search_overlay = SearchOverlay.new()
	_search_overlay.name = "SearchOverlay"
	_search_overlay.search_submitted.connect(_on_search_submitted)
	_search_overlay.search_cancelled.connect(_on_search_cancelled)

func _setup_az_carousel() -> void:
	"""Create the A-Z letter carousel as a child of the grid Control.

	The grid does not arrange its direct children (only _flow_container's),
	so the carousel overlays the grid's right edge without affecting layout."""
	if not uses_az_carousel:
		return
	_az_carousel = AZLetterCarousel.new()
	_az_carousel.name = "AZLetterCarousel"
	_az_carousel.visible = false  # Shown once the letter map loads.
	_az_carousel.set_horizontal(games_grid.is_letter_carousel_horizontal())
	_az_carousel.letter_selected.connect(_on_az_letter_selected)
	# Scrubbing teleports through many letters per second; suppress network
	# cover loads for the duration (cache-only) and fetch on finger-lift so
	# the download queue only serves the position the user settles on.
	_az_carousel.scrub_started.connect(func(): games_grid.set_scrub_cover_suppressed(true))
	_az_carousel.scrub_ended.connect(func(): games_grid.set_scrub_cover_suppressed(false))
	games_grid.add_child(_az_carousel)

	# Viewport-centered big-letter flash for carousel letter swaps. Added after the
	# carousel so it draws above it; mouse_filter IGNORE so it never eats input.
	_az_flash = AZLetterFlash.new()
	_az_flash.name = "AZLetterFlash"
	games_grid.add_child(_az_flash)

	if not games_grid.view_configuration_changed.is_connected(_sync_az_carousel_orientation):
		games_grid.view_configuration_changed.connect(_sync_az_carousel_orientation)
	_sync_az_carousel_orientation()

func _sync_az_carousel_orientation() -> void:
	if not _az_carousel or not is_instance_valid(_az_carousel) or not games_grid:
		return
	# Preserve the map, active letter, and visibility across live mode changes,
	# theme rebuilds, and dual-screen reparenting; only presentation changes.
	_az_carousel.set_horizontal(games_grid.is_letter_carousel_horizontal())

func _load_letter_index() -> void:
	"""Query first-character run lengths and derive the letter -> index map."""
	if not _az_carousel:
		return
	SystemManager.memory.queue_db_task(
		func():
			return _query_letter_runs(),
		func(runs):
			# null when the queue dropped the task (overflow).
			if runs == null or not is_instance_valid(_az_carousel):
				return
			_apply_letter_runs(runs)
	)

func _apply_letter_runs(runs: Array[Dictionary]) -> void:
	var first_index: Dictionary = {}
	var ordered_letters: Array[String] = []
	var ordered_indices: Array[int] = []
	var idx := 0
	for run in runs:
		var key := _letter_key_for_char(str(run.get("letter", "")))
		if not first_index.has(key):
			first_index[key] = idx
			ordered_letters.append(key)
			ordered_indices.append(idx)
		idx += int(run.get("count", 0))
	_letter_first_index = first_index
	_az_jump_letter = ""  # stale intent must not outlive the map it referenced
	_az_carousel.set_letter_map(first_index, ordered_letters, ordered_indices)
	_az_carousel.visible = idx > 0

static func _letter_key_for_char(ch: String) -> String:
	if ch.is_empty():
		return "#"
	var up := ch.to_upper()
	if up >= "A" and up <= "Z":
		return up
	return "#"

func _on_az_letter_selected(letter: String, _from_drag: bool) -> void:
	var idx: int = _letter_first_index.get(letter, -1)
	if idx < 0:
		return
	_jump_to_letter(letter, idx)

## Jump the grid to a letter's section.
## Uses scroll_to_index_and_focus — the grid's blessed jump path: it defocuses
## the grid first so the currently focused card isn't recycled mid-jump and
## doesn't hand focus to a temporary card, which would trigger a competing
## follow-focus scroll that drags the grid back (the "jump does nothing"
## symptom). Also pins the jump's letter as the active-letter intent so
## stepping doesn't derive its basis from a partially-settled viewport.
func _jump_to_letter(letter: String, idx: int) -> void:
	if not games_grid:
		return
	_az_jump_letter = letter
	_az_jump_until_ms = Time.get_ticks_msec() + AZ_JUMP_INTENT_MS
	if _az_carousel:
		_az_carousel.set_active_letter(letter)
	_flash_az_letter(letter)
	games_grid.scroll_to_index_and_focus(idx, false)

## Show the viewport-centered big-letter flash for a carousel letter swap.
## Skipped while hidden so map reloads and background scrolls never flash.
func _flash_az_letter(letter: String) -> void:
	if letter.is_empty():
		return
	if not visible or not is_inside_tree():
		return
	if not _az_flash or not is_instance_valid(_az_flash):
		return
	if not _az_carousel or not is_instance_valid(_az_carousel) or not _az_carousel.visible:
		return
	_az_flash.flash(letter)

func _on_filter_button_clicked() -> void:
	"""Handle filter button click — open the library filter side sheet."""
	_disconnect_filter_sheet_signals()
	_filter_sheet = LibraryFilterSheet.show_sheet(_active_filters, _get_filter_options_override())
	if not _filter_sheet.filters_changed.is_connected(_on_filters_changed):
		_filter_sheet.filters_changed.connect(_on_filters_changed)


func _disconnect_filter_sheet_signals() -> void:
	if _filter_sheet and is_instance_valid(_filter_sheet):
		if _filter_sheet.filters_changed.is_connected(_on_filters_changed):
			_filter_sheet.filters_changed.disconnect(_on_filters_changed)
		if _filter_sheet.visible:
			_filter_sheet.dismiss()
	_filter_sheet = null

## External entry point (e.g. a studio chip in the details sheet): replace all
## active filters with a single company include and reload the grid.
func apply_company_filter(company: String) -> void:
	apply_external_filter("company", company, "STUDIO", company)

## Replace all active search/filter state with a single external filter value
## (details sheet chips: company, genre, release_week) and reload the grid.
func apply_external_filter(kind: String, value: String, center_text: String, label: String) -> void:
	if value == "":
		return
	if DEBUG_LOG: print("[LibraryView] apply_external_filter: kind=", kind, " value=", value, " platform_slug=", _current_platform_slug)
	try_clear_search()
	_active_filters = {kind: {"include": [value], "exclude": []}}
	# Details sheets are reachable for games on any platform (search, home,
	# collections, related cards), so composing with the cycler could exclude
	# the very game the chip was clicked from. Reset to All Games.
	_current_platform_index = -1
	_current_platform_slug = ""
	if platform_indicator:
		platform_indicator.set_filter_active(true)
		platform_indicator.show_filter_mode(center_text, label)
	# Scrolls to top and focuses the first card once the count lands.
	_load_total_count_with_platform(false)

## External entry point (platform chip in the details sheet): clear all
## search/filter state and jump the platform cycler to the given slug.
func apply_platform_selection(slug: String, platform_name: String = "") -> void:
	if slug == "":
		return
	if _platforms.is_empty():
		_load_platforms_list()
	var index := -1
	for i in range(_platforms.size()):
		if _platforms[i].get("slug", "") == slug:
			index = i
			break
	if index == -1:
		SystemManager.notifications.show_notification("Platform not in library: " + (platform_name if platform_name != "" else slug), SystemManager.notifications.Type.WARNING)
		return
	if DEBUG_LOG: print("[LibraryView] apply_platform_selection: slug=", slug, " index=", index)
	try_clear_search()
	if not _active_filters.is_empty():
		_active_filters = {}
		LibraryFilterSheet.sync_selection({})
	if platform_indicator:
		platform_indicator.set_filter_active(false)
		platform_indicator.update_display(_platforms, index)
	_current_platform_index = index
	_current_platform_slug = slug
	_load_total_count_with_platform(false)

## Clear active filters (back-button path, mirrors try_clear_search).
## Returns true if filters were cleared.
func try_clear_filters() -> bool:
	if _active_filters.is_empty():
		return false
	_active_filters = {}
	if platform_indicator:
		platform_indicator.set_filter_active(false)
		platform_indicator.update_display(_platforms, _current_platform_index)
	# Keep the persistent filter sheet's selection in sync so reopening it
	# doesn't resurrect stale chips.
	LibraryFilterSheet.sync_selection({})
	# Mirrors _clear_search: scroll to top, focus the first card on reload.
	_load_total_count_with_platform(false)
	return true

func _on_filters_changed(filters: Dictionary) -> void:
	"""Handle live filter chip changes from the filter sheet."""
	if not UIManager.is_current_view(view_name):
		return
	_active_filters = filters
	if platform_indicator:
		platform_indicator.set_filter_active(not filters.is_empty())
		# Sheet edits replace the filter set; the STUDIO label only reflects
		# chip-applied company filters, so restore the platform labels.
		platform_indicator.update_display(_platforms, _current_platform_index)
	_load_total_count()

func _on_search_button_clicked() -> void:
	"""Handle search button click — clear active search or show overlay."""
	if _is_search_active:
		_clear_search()
		if games_grid:
			games_grid.grab_focus()
		call_deferred("_focus_first_card")
	else:
		_show_search_overlay()

func _show_search_overlay():
	"""Show the search overlay."""
	# Remember current platform before search
	_pre_search_platform_index = _current_platform_index
	
	# Load last search from settings
	var last_search = ""
	if DataManager:
		var last_search_setting = DataManager.get_setting("library_last_search")
		if last_search_setting:
			last_search = last_search_setting.value
	_search_overlay.set_last_search(last_search)
	
	_search_overlay.show_overlay()

func _on_search_submitted(query: String):
	"""Handle search submission."""
	_search_query = query
	_is_search_active = true
	
	# Save last search to settings
	if DataManager:
		var last_search_setting = DataManager.get_setting("library_last_search")
		if last_search_setting:
			DataManager.set_setting(query, last_search_setting)
			DataManager.save_settings()
	
	_search_overlay.dismiss()
	
	# Explicitly grab focus on the games grid to ensure keyboard closes and focus is set
	if games_grid:
		games_grid.grab_focus()
	
	# Update platform indicator to show SEARCH
	if platform_indicator:
		platform_indicator.show_search_mode(query)
		platform_indicator.set_search_active(true)
	
	# Reload grid with search results
	_load_total_count_with_search()

func _on_search_cancelled():
	"""Handle search cancellation."""
	_search_overlay.dismiss()
	_search_query = ""
	# Explicitly grab focus on the games grid
	if games_grid:
		games_grid.grab_focus()
	# Return focus to the first card in the grid
	call_deferred("_focus_first_card")

func try_clear_search() -> bool:
	"""Clear active search if one is active. Returns true if search was cleared."""
	if _is_search_active:
		_clear_search()
		return true
	return false

func _clear_search():
	"""Clear active search and return to normal platform view."""
	if _is_search_active:
		_is_search_active = false
		_search_query = ""
		
		# Restore previous platform filter
		if _pre_search_platform_index != -1:
			_current_platform_index = _pre_search_platform_index
			if _current_platform_index >= 0 and _current_platform_index < _platforms.size():
				_current_platform_slug = _platforms[_current_platform_index].slug
			else:
				_current_platform_slug = ""
				_current_platform_index = -1
		
		# Update platform indicator
		if platform_indicator:
			platform_indicator.update_display(_platforms, _current_platform_index)
			platform_indicator.set_search_active(false)
		
		# Reload grid
		_load_total_count_with_platform(false)

func _load_total_count_with_search(on_complete: Callable = Callable()):
	"""Load total count for search results."""
	_is_loading = true

	SystemManager.memory.queue_db_task(
		func():
			var count = _query_count()
			return count,
		func(count):
			# null when the queue dropped the task (overflow).
			if count == null or not is_instance_valid(games_grid):
				_is_loading = false
				if on_complete.is_valid():
					on_complete.call()
				return
			_total_games = count
			var available_size = UIManager.compute_grid_available_size(games_grid, self) if UIManager else Vector2.ZERO
			games_grid.set_total_count_with_available_size(count, available_size, false)

			# Reset scroll to top
			games_grid.scroll_to_index(0, false)

			# Refresh A-Z letter navigation for the new result set
			_load_letter_index()

			# Focus first card
			call_deferred("_focus_first_card")

			_is_loading = false
			if on_complete.is_valid():
				on_complete.call()
	)

func _load_platforms_list() -> void:
	"""Load platforms and initialize platform indicator."""
	_platforms = _query_platforms()
	if _current_platform_slug != "":
		var resolved_index := -1
		for i in range(_platforms.size()):
			if str(_platforms[i].get("slug", "")) == _current_platform_slug:
				resolved_index = i
				break
		_current_platform_index = resolved_index
		if resolved_index < 0:
			_current_platform_slug = ""
	
	# Initialize platform indicator with "All" selected
	if uses_platform_indicator and platform_indicator:
		platform_indicator.update_display(_platforms, _current_platform_index)

func _input(event: InputEvent) -> void:
	"""Handle platform cycling input using custom actions."""
	# Clear the letter-step engaged flags first: releases must be seen even
	# when a guard below (other view, search overlay) returns early, otherwise
	# the flags stick and all subsequent flicks are ignored.
	if event.is_action_released("az_letter_prev") and _az_prev_engaged:
		_az_prev_engaged = false
		accept_event()
		return
	if event.is_action_released("az_letter_next") and _az_next_engaged:
		_az_next_engaged = false
		accept_event()
		return

	# Only handle input when this view is active
	if not UIManager.is_current_view(view_name):
		return
	
	# Don't handle input if search overlay is active
	if _search_overlay and _search_overlay.is_active():
		return
	
	# Handle activate search
	if event.is_action_pressed("activate_search"):
		_show_search_overlay()
		accept_event()
		return
	
	# Handle platform cycling - clears search if active
	if event.is_action_pressed("cycle_platform_next"):
		_clear_search()
		_cycle_platform(1)
		accept_event()
	elif event.is_action_pressed("cycle_platform_prev"):
		_clear_search()
		_cycle_platform(-1)
		accept_event()
	elif event.is_action_pressed("random_game"):
		_focus_random_card()
		accept_event()
		return

	# Letter stepping with right stick up/down (one step per flick).
	# A visible overlay (e.g. the settings dialog) owns the right stick while
	# open — set_input_as_handled() doesn't stop other _input() handlers, so
	# yield here to keep the carousel from stepping behind settings.
	if event.is_action_pressed("az_letter_prev") or event.is_action_pressed("az_letter_next"):
		if get_viewport().is_input_handled():
			return
		if M3Overlay._get_topmost_overlay() != null:
			return
	if event.is_action_pressed("az_letter_prev"):
		if not _az_prev_engaged:
			_az_prev_engaged = true
			_step_az_letter(-1)
		accept_event()
	elif event.is_action_pressed("az_letter_next"):
		if not _az_next_engaged:
			_az_next_engaged = true
			_step_az_letter(1)
		accept_event()

## Step to the previous/next letter that has games (right stick up/down).
## Stops at the first/last letter (no wrap); jumps and pulses the carousel.
func _step_az_letter(direction: int) -> void:
	if not _az_carousel or not _az_carousel.visible or not games_grid:
		return
	var order := _az_carousel.get_ordered_letters()
	if order.is_empty():
		return
	var letter_count := order.size()
	var pos := order.find(_az_carousel.get_active_letter())
	var new_pos: int
	if pos == -1:
		# No active letter yet: enter at the nearest end.
		new_pos = 0 if direction > 0 else letter_count - 1
	else:
		new_pos = clampi(pos + direction, 0, letter_count - 1)
		if new_pos == pos:
			return  # Already at the first/last letter.
	var letter: String = order[new_pos]
	var idx: int = _letter_first_index.get(letter, -1)
	if idx < 0:
		return
	_jump_to_letter(letter, idx)
	_az_carousel.pulse_letter(letter)
	if SystemManager.audio:
		SystemManager.audio.play_sfx("click_04")

func _focus_random_card() -> void:
	"""Focus a random game card in the grid."""
	if _total_games == 0:
		return
	
	# Generate random index within current filtered set
	var random_index = randi() % _total_games
	
	# Jump directly to the random index and focus once the window is rebuilt.
	games_grid.scroll_to_index_and_focus(random_index, false)

func _focus_first_card() -> void:
	"""Focus the first game card in the grid."""
	if not visible:  # Don't try to focus if view is hidden
		return
	if not UIManager.is_current_view(view_name):  # Don't focus if not current view
		return
	var first_card = games_grid.get_card_at_index(0)
	if first_card and first_card is GameCard:
		first_card.grab_focus()

func _cycle_platform(direction: int) -> void:
	"""Cycle to next/previous platform filter."""
	if _is_loading:
		return
	
	# Play platform switch sound effect
	if SystemManager.audio:
		SystemManager.audio.play_sfx("snap")
	
	# Ensure platforms are loaded
	if _platforms.is_empty():
		_load_platforms_list()
	
	if _platforms.is_empty():
		return
	
	# Calculate new index
	var new_index = _current_platform_index + direction
	
	# Wrap around logic: -1 = All Games, 0+ = specific platforms
	if new_index < -1:
		new_index = _platforms.size() - 1
	elif new_index >= _platforms.size():
		new_index = -1
	
	_current_platform_index = new_index
	
	# Update platform indicator UI
	if platform_indicator:
		platform_indicator.update_display(_platforms, _current_platform_index)
	
	_current_platform_slug = "" if _current_platform_index == -1 else _platforms[_current_platform_index].slug
	
	# Reload the grid with new filter
	_load_total_count_with_platform(false)

func _load_total_count_with_platform(preserve_cache: bool = false) -> void:
	"""Get total game count for current platform filter."""
	_is_loading = true
	
	SystemManager.memory.queue_db_task(
		func():
			var count = _query_count()
			return count,
		func(count):
			# null when the queue dropped the task (overflow).
			if count == null or not is_instance_valid(games_grid):
				_is_loading = false
				return
			_total_games = count
			var available_size = UIManager.compute_grid_available_size(games_grid, self) if UIManager else Vector2.ZERO
			games_grid.set_total_count_with_available_size(count, available_size, preserve_cache)

			# Reset scroll to top when switching platforms
			games_grid.scroll_to_index(0, false)
			
			# Refresh A-Z letter navigation for the new platform/filter set
			_load_letter_index()
			
			# Focus the first card after platform switch
			# Use call_deferred to ensure cards are created and ready
			call_deferred("_focus_first_card")
			
			_is_loading = false
	)

func _on_platform_selected(platform_index: int) -> void:
	"""Handle platform selection from indicator click."""
	if _is_loading:
		return
	
	# Play platform switch sound effect
	if SystemManager.audio:
		SystemManager.audio.play_sfx("snap")
	
	# Ensure platforms are loaded
	if _platforms.is_empty():
		_load_platforms_list()
	
	if _platforms.is_empty():
		return
	
	# Set to the selected platform directly
	_current_platform_index = platform_index
	
	# Update platform indicator UI
	if platform_indicator:
		platform_indicator.update_display(_platforms, _current_platform_index)
	
	_current_platform_slug = "" if _current_platform_index == -1 else _platforms[_current_platform_index].slug
	
	# Reload the grid with new filter
	_load_total_count_with_platform(false)

func _on_cycle_prev_clicked() -> void:
	"""Handle click on previous arrow in platform indicator."""
	_cycle_platform(-1)

func _on_cycle_next_clicked() -> void:
	"""Handle click on next arrow in platform indicator."""
	_cycle_platform(1)

func _load_total_count(preserve_cache: bool = false, on_complete: Callable = Callable()):
	"""Get total game count for virtual scrolling setup."""
	if _is_search_active:
		_load_total_count_with_search(on_complete)
		return

	_is_loading = true

	# Query total count asynchronously
	SystemManager.memory.queue_db_task(
		func():
			var count = _query_count()
			return count,
		func(count):
			# null when the queue dropped the task (overflow).
			if count == null or not is_instance_valid(games_grid):
				_is_loading = false
				if on_complete.is_valid():
					on_complete.call()
				return
			_total_games = count
			var available_size = UIManager.compute_grid_available_size(games_grid, self) if UIManager else Vector2.ZERO
			games_grid.set_total_count_with_available_size(count, available_size, preserve_cache)
			_is_loading = false
			# Refresh A-Z letter navigation for the new result set
			_load_letter_index()
			if on_complete.is_valid():
				on_complete.call()
	)

func _on_items_requested(offset: int, limit: int, is_preload: bool = false):
	"""Handle database query requests from VirtualScrollGridContainer."""
	var request_start_us := Time.get_ticks_usec()
	if _is_search_active:
		SystemManager.memory.queue_db_task(
			func():
				if not is_instance_valid(games_grid) or not games_grid.is_load_pending(offset):
					var stale: Array[GameResource] = []
					return stale
				var db_start_us := Time.get_ticks_usec()
				var games = _query_items(offset, limit)
				if DEBUG_LOG: print("[LibraryView] DB task (search): offset=", offset, " limit=", limit, " db_elapsed_us=", Time.get_ticks_usec() - db_start_us, " total_request_us=", Time.get_ticks_usec() - request_start_us)
				return games,
			func(games):
				if not is_instance_valid(games_grid):
					return
				# null when the queue dropped the task (overflow): still notify
				# the grid with an empty result so the pending ledger entry is
				# erased — otherwise indices stay "pending" forever, unretried.
				if games == null:
					var dropped: Array[GameResource] = []
					games_grid.on_items_loaded(dropped, offset, is_preload)
					return
				var callback_start_us := Time.get_ticks_usec()
				games_grid.on_items_loaded(games, offset, is_preload)
				if DEBUG_LOG: print("[LibraryView] on_items_loaded callback (search): offset=", offset, " count=", games.size(), " elapsed_us=", Time.get_ticks_usec() - callback_start_us, " total_request_us=", Time.get_ticks_usec() - request_start_us)
		)
	else:
		SystemManager.memory.queue_db_task(
			func():
				if not is_instance_valid(games_grid) or not games_grid.is_load_pending(offset):
					var stale: Array[GameResource] = []
					return stale
				var db_start_us := Time.get_ticks_usec()
				var games = _query_items(offset, limit)
				if DEBUG_LOG: print("[LibraryView] DB task: offset=", offset, " limit=", limit, " platform=", _current_platform_slug, " db_elapsed_us=", Time.get_ticks_usec() - db_start_us, " total_request_us=", Time.get_ticks_usec() - request_start_us)
				return games,
			func(games):
				if not is_instance_valid(games_grid):
					return
				# null when the queue dropped the task (overflow): still notify
				# the grid with an empty result so the pending ledger entry is
				# erased — otherwise indices stay "pending" forever, unretried.
				if games == null:
					var dropped: Array[GameResource] = []
					games_grid.on_items_loaded(dropped, offset, is_preload)
					return
				var callback_start_us := Time.get_ticks_usec()
				games_grid.on_items_loaded(games, offset, is_preload)
				if DEBUG_LOG: print("[LibraryView] on_items_loaded callback: offset=", offset, " count=", games.size(), " elapsed_us=", Time.get_ticks_usec() - callback_start_us, " total_request_us=", Time.get_ticks_usec() - request_start_us)
		)

func _on_visible_range_changed(start_index: int, _end_index: int, total_count: int):
	# Highlight the current letter in the A-Z carousel. Right after one of our
	# jumps, keep the highlight on the letter we jumped to (deterministic);
	# once the intent expires, derive from the top of the viewport so manual
	# scrolling keeps the strip in sync.
	if _az_carousel and _az_carousel.visible and total_count > 0:
		if _az_jump_letter != "" and Time.get_ticks_msec() <= _az_jump_until_ms:
			_az_carousel.set_active_letter(_az_jump_letter)
		else:
			_az_jump_letter = ""
			var before := _az_carousel.get_active_letter()
			_az_carousel.set_active_from_index(start_index)
			var after := _az_carousel.get_active_letter()
			if after != "" and after != before:
				_flash_az_letter(after)

func rebuild_grid(refresh_effects: bool = false, preserve_data: bool = true) -> void:
	"""Rebuild the grid to reflect card size/orientation changes.
	
	refresh_effects: when true, fully refresh card effect configurations.
	preserve_data: when true (default), keep the existing data cache and active
	cards; only recalculate layout/geometry. Set false only when the underlying
	data model changed (filter, search, game add/remove)."""
	
	_update_grid_orientation()
	
	if refresh_effects:
		# Effect configuration changed: reload data if we're also clearing the cache,
		# then refresh dimensions and effects.
		if preserve_data:
			_refresh_grid_dimensions()
			games_grid.refresh_all_card_effects()
		else:
			# Use callback version to ensure dimensions refresh BEFORE rebuilding
			# effects, so cards are rebuilt against final bounds.
			_load_total_count(false, func():
				# Refresh dimensions first to establish final card bounds.
				_refresh_grid_dimensions()
				# Then refresh existing cards.
				games_grid.refresh_all_card_effects()
			)
	else:
		# Force grid to recalculate layout, preserve cache for performance
		_refresh_grid_dimensions()
		if preserve_data:
			# Data is unchanged; just make sure visible cards have their data.
			games_grid._request_missing_data()
		else:
			if _is_search_active:
				_load_total_count_with_search()
			else:
				_load_total_count(false)

func _on_database_ready():
	# One-shot: the manual is_database_ready() path and the signal can both
	# fire when the signal is emitted after this view connects.
	if _database_ready_handled:
		return
	_database_ready_handled = true
	_load_total_count()

func _on_database_failed(_error: String):
	_is_loading = false

func _on_download_completed(item_id: String, success: bool, _message: String):
	# During an update-all session, emulator downloads complete in bursts and
	# each one would reload the grid - the session's update_session_finished
	# signal triggers one reload at the end instead.
	if LaunchManager and LaunchManager.update and LaunchManager.update.is_session_active():
		return
	# Downloads don't change library membership or counts, so update the
	# game's card in place: a full _load_total_count() tears down the buffer,
	# resets scroll to top, and races focus restoration.
	if not success or not DataManager or not DataManager.is_database_ready():
		return
	var item = SystemManager.download.get_item(item_id)
	# Null items are the already-on-disk synthetic completion fallback.
	if item and item.type != "game":
		return
	if item and item.game_resource:
		games_grid.update_cached_game(item.game_resource)
		_on_game_updated(item.game_resource)
	else:
		_load_total_count()  # Unknown item: legacy full reload

func _on_update_session_finished(_succeeded: Array, _failed: Array):
	if DataManager and DataManager.is_database_ready():
		_load_total_count()

func _on_games_removed(_platform_slug: String):
	_load_platforms_list()
	_load_total_count()

func _on_sync_completed(success: bool, _message: String):
	_seen_library_generation = DataManager.library_generation
	if success:
		# Reload platforms list to pick up any new platforms
		_load_platforms_list()
		
		# Reset to "All Games" view since platform order may have changed
		_current_platform_index = -1
		_current_platform_slug = ""
		
		# Final consistency check - reload total count from database
		# Clear cache (false) to prevent duplicate detection errors after sync
		# Use call_deferred to let sync completion finish before heavy grid refresh
		call_deferred("_deferred_reload_after_sync")

func _deferred_reload_after_sync():
	_load_total_count(false)

func on_view_show():
	super.on_view_show()
	_connect_platform_indicator_signals()
	_az_prev_engaged = false
	_az_next_engaged = false
	# Catch up if sync_completed fired while this view was disconnected.
	_catch_up_missed_sync()
	# Ensure search overlay is hidden when returning to this view
	if _search_overlay and _search_overlay.is_active():
		_search_overlay.dismiss()
	# Ensure the grid catches up if it initialized while hidden (e.g. Library tab).
	if games_grid:
		if games_grid._active_cards.size() == 0 and games_grid._total_items > 0 and games_grid.size.x > 0 and games_grid.size.y > 0:
			games_grid._initial_load()
		games_grid._request_missing_data()

func on_view_hide():
	_disconnect_filter_sheet_signals()
	_disconnect_platform_indicator_signals()
	view_hidden.emit()
	# A release during another view/search can't clear these here (the
	# is_current_view guard returns early), so reset on the way out.
	_az_prev_engaged = false
	_az_next_engaged = false
	if _az_flash and is_instance_valid(_az_flash):
		_az_flash.hide_flash()

func _on_modal_item_selected(item_id: String, context: Dictionary):
	# Only handle modal actions if this view is currently active
	if not UIManager.is_current_view(view_name):
		return
	
	var romm_id = context.get("romm_id", 0)
	
	match item_id:
		"details":
			UIManager.show_game_details(romm_id)
		"add_to_collection":
			UIManager.show_add_to_collection_picker(romm_id)
		"launch":
			var game = DataManager.get_game_by_id(romm_id)
			if game:
				LaunchManager.launch_game(game)
		"resume":
			await LaunchManager.resume_retained_game(romm_id)
		"close_session":
			await LaunchManager.close_retained_game(romm_id)
		"discard_session":
			await LaunchManager.discard_lost_android_session()
		"card_designer":
			var card_designer_game = DataManager.get_game_by_id(romm_id)
			if card_designer_game:
				UIManager.set_card_designer_preview_game(card_designer_game.romm_id)
			UIManager.show_settings_dialog_with_category("card_designer")
		"add_to_steam":
			var game = DataManager.get_game_by_id(romm_id)
			if game:
				SteamVDFWriter.add_game(game)
		"open_save_location":
			var game = DataManager.get_game_by_id(romm_id)
			if game:
				DataManager.game_save.open_save_location(game)
		"open_pack_folder":
			var game = DataManager.get_game_by_id(romm_id)
			if game and game.file_path != "":
				var p: String = str(game.file_path)
				if p.begins_with("user://") or p.begins_with("res://"):
					p = ProjectSettings.globalize_path(p)
				if DirAccess.dir_exists_absolute(p):
					OS.shell_open(p)
		"delete":
			var game = DataManager.get_game_by_id(romm_id)
			if LaunchManager.sessions.get_live_for_game(romm_id):
				SystemManager.notifications.show_notification("Close the current game session before deleting it", SystemManager.notifications.Type.ERROR)
				return
			if game and not context.get("delete_confirmed", false):
				UIManager.show_confirm("Delete Game", "Delete " + game.title + " and its downloaded game files? Save data is not deleted.",
					func():
						var confirmed := context.duplicate()
						confirmed["delete_confirmed"] = true
						_on_modal_item_selected("delete", confirmed)
				, Callable(), Callable(), {"cancel_text": "Cancel", "accept_text": "Delete"})
				return
			if game:
				SystemManager.notifications.show_notification("Deleting " + game.title + "...", SystemManager.notifications.Type.INFO)

				if games_grid:
					games_grid.mouse_filter = Control.MOUSE_FILTER_IGNORE

				var _refresh_after_delete = func():
					_load_total_count_with_platform(false)
					if games_grid:
						games_grid.mouse_filter = Control.MOUSE_FILTER_PASS
					if SystemManager.audio:
						SystemManager.audio.play_sfx("error")

				DataManager.delete_game_download(game, func(success: bool):
					if success:
						SystemManager.notifications.show_notification(game.title + " deleted", SystemManager.notifications.Type.SUCCESS)
						_refresh_after_delete.call()
					else:
						if LaunchManager.sessions.get_live_for_game(romm_id):
							if games_grid:
								games_grid.mouse_filter = Control.MOUSE_FILTER_PASS
							return
						var on_confirm = func():
							M3Dialog.dismiss_current()
							var on_force_delete = func(force_success: bool):
								if force_success:
									SystemManager.notifications.show_notification(game.title + " removed from library", SystemManager.notifications.Type.SUCCESS)
									_refresh_after_delete.call()
								else:
									SystemManager.notifications.show_notification("Failed to remove " + game.title, SystemManager.notifications.Type.ERROR)
									if games_grid:
										games_grid.mouse_filter = Control.MOUSE_FILTER_PASS
							DataManager.delete_game_download(game, on_force_delete, true)

						var on_cancel = func():
							if games_grid:
								games_grid.mouse_filter = Control.MOUSE_FILTER_PASS
							if SystemManager.audio:
								SystemManager.audio.play_sfx("error")

						UIManager.show_confirm("File Not Found", "Game files for " + game.title + " were not found on disk. Remove from library anyway?", on_confirm, on_cancel, Callable(), {"cancel_text": "Cancel", "accept_text": "Remove"})
				)


# ============================================================================
# Data-provider seam (Library, Collections, and Ports)
# ============================================================================
# These are deliberately tiny: the unified LibraryView owns grid lifecycle,
# search, filters, A–Z navigation and modal actions, while each view mode only
# supplies platform/count/item/letter-run data in the same shape.

func _query_platforms() -> Array[Dictionary]:
	return DataManager.get_platforms_with_games()


func _query_count() -> int:
	if _is_search_active:
		return DataManager.get_search_results_count(_search_query, _active_filters)
	return DataManager.get_total_games_count(_current_platform_slug, _active_filters)


func _query_items(offset: int, limit: int) -> Array[GameResource]:
	if _is_search_active:
		return DataManager.search_games_paginated(_search_query, offset, limit, _active_filters)
	return DataManager.get_games_paginated(offset, limit, "title", true, _current_platform_slug, _active_filters)


func _query_letter_runs() -> Array[Dictionary]:
	var search_query := _search_query if _is_search_active else ""
	return DataManager.get_title_letter_runs(_current_platform_slug, _active_filters, search_query)


func _get_filter_options_override() -> Dictionary:
	# Default (Library and Collections): filter sheet reads DataManager's global
	# filter options. Ports overrides this with values from the matching ROMs.
	return {}


func _connect_platform_indicator_signals() -> void:
	if not uses_platform_indicator or platform_indicator == null:
		return
	if not platform_indicator.platform_selected.is_connected(_on_platform_selected):
		platform_indicator.platform_selected.connect(_on_platform_selected)
	if not platform_indicator.cycle_prev_clicked.is_connected(_on_cycle_prev_clicked):
		platform_indicator.cycle_prev_clicked.connect(_on_cycle_prev_clicked)
	if not platform_indicator.cycle_next_clicked.is_connected(_on_cycle_next_clicked):
		platform_indicator.cycle_next_clicked.connect(_on_cycle_next_clicked)
	if not platform_indicator.search_clicked.is_connected(_on_search_button_clicked):
		platform_indicator.search_clicked.connect(_on_search_button_clicked)
	if not platform_indicator.filter_clicked.is_connected(_on_filter_button_clicked):
		platform_indicator.filter_clicked.connect(_on_filter_button_clicked)
	platform_indicator.update_display(_platforms, _current_platform_index)
	platform_indicator.set_filter_active(not _active_filters.is_empty())
	if _is_search_active:
		platform_indicator.show_search_mode(_search_query)
		platform_indicator.set_search_active(true)


func _disconnect_platform_indicator_signals() -> void:
	if platform_indicator == null:
		return
	if platform_indicator.platform_selected.is_connected(_on_platform_selected):
		platform_indicator.platform_selected.disconnect(_on_platform_selected)
	if platform_indicator.cycle_prev_clicked.is_connected(_on_cycle_prev_clicked):
		platform_indicator.cycle_prev_clicked.disconnect(_on_cycle_prev_clicked)
	if platform_indicator.cycle_next_clicked.is_connected(_on_cycle_next_clicked):
		platform_indicator.cycle_next_clicked.disconnect(_on_cycle_next_clicked)
	if platform_indicator.search_clicked.is_connected(_on_search_button_clicked):
		platform_indicator.search_clicked.disconnect(_on_search_button_clicked)
	if platform_indicator.filter_clicked.is_connected(_on_filter_button_clicked):
		platform_indicator.filter_clicked.disconnect(_on_filter_button_clicked)
