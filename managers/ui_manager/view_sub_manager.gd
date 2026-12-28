class_name ViewSubManager
extends Manager

var ui_manager: Node

var _tab_container: TabContainer
var _views: Dictionary[String, View] = {}
var _current_view: View

var _library_tab: Control = null
var _library_scene_path: String = "res://view/library_view.tscn"

var _collection_scene_path: String = "res://view/collection_view.tscn"
var _collection_tabs: Dictionary[int, Control] = {}
var _platform_tabs: Dictionary[String, Control] = {}

const FAVORITES_TAB_TITLE := "Favorites"
var _favorites_tab: Control = null
const PORTS_TAB_TITLE := "Ports"
var _ports_tab: Control = null

func _ready():
	ui_manager = get_parent()

enum RefreshType { STRUCTURE = 1, EFFECTS = 2 }

var _pending_refresh_mask: int = 0
var _skip_next_dialog_dismiss_flush: bool = false
var _effects_refresh_was_deferred: bool = false

func setup(tab_container: TabContainer) -> void:
	var setup_start_us := Time.get_ticks_usec()
	_tab_container = tab_container
	_tab_container.tab_changed.connect(_on_tab_changed)
	ui_manager.settings_dialog_dismissed.connect(_on_settings_dialog_dismissed)

	var phase_start_us := Time.get_ticks_usec()
	_setup_home_tab()
	print("[ViewSubManager] _setup_home_tab elapsed_us=", Time.get_ticks_usec() - phase_start_us)
	phase_start_us = Time.get_ticks_usec()
	_setup_library_tab()
	print("[ViewSubManager] _setup_library_tab elapsed_us=", Time.get_ticks_usec() - phase_start_us)
	phase_start_us = Time.get_ticks_usec()
	_setup_collection_tabs()
	print("[ViewSubManager] _setup_collection_tabs elapsed_us=", Time.get_ticks_usec() - phase_start_us)
	_sync_current_view_from_tab()
	print("[ViewSubManager] setup total elapsed_us=", Time.get_ticks_usec() - setup_start_us)

	# Background-load the Library scene so the first tab switch is instant
	ResourceLoader.load_threaded_request(_library_scene_path)
	# The collection scene is shared by Favorites and every collection tab;
	# warm it on the loader thread too so first-visit instantiation never
	# decodes it synchronously on the main thread.
	ResourceLoader.load_threaded_request(_collection_scene_path)

# Views are created lazily on first tab visit; the view transition holds its
# cover until is_view_ready_for_reveal() reports the grid has settled, so the
# lazy cost is hidden instead of pre-paid during the startup window.
var _view_shown_frame: Dictionary = {}

## True once the named view has been shown for a couple of frames and its grid
## has content on screen (or is known-empty). Drives the transition hold.
func is_view_ready_for_reveal(tab_name: String) -> bool:
	var view = _views.get(tab_name, null)
	if view == null or not is_instance_valid(view):
		return false
	var shown_frame: int = _view_shown_frame.get(tab_name, -1)
	if shown_frame < 0:
		return false
	var frames_since_shown: int = Engine.get_process_frames() - shown_frame
	if view.games_grid:
		if view.games_grid._active_cards.size() > 0:
			return frames_since_shown >= 2
		# Empty grids are fine to reveal once any async count had a few
		# frames to land; otherwise we'd hold the cover for no reason.
		return view.games_grid._total_items == 0 and frames_since_shown >= 10
	return frames_since_shown >= 2

func _setup_home_tab():
	var setup_start_us := Time.get_ticks_usec()

	var home_idx = _get_tab_index("Home")
	if home_idx == -1:
		push_warning("[ViewManager]: Home tab not found")
		return

	var home_tab = _tab_container.get_tab_control(home_idx)

	# Clear existing content
	for child in home_tab.get_children():
		child.queue_free()

	# Add HomeView (load scene to get UI nodes)
	var phase_start_us := Time.get_ticks_usec()
	var home_scene: PackedScene = null
	const HOME_SCENE_PATH := "res://view/home_view.tscn"
	# Main kicks a threaded load of this scene before the window-settle await;
	# consume it here (load_threaded_get blocks briefly if still in flight).
	if ResourceLoader.load_threaded_get_status(HOME_SCENE_PATH) != ResourceLoader.ThreadLoadStatus.THREAD_LOAD_INVALID_RESOURCE:
		home_scene = ResourceLoader.load_threaded_get(HOME_SCENE_PATH)
	if home_scene == null:
		home_scene = load(HOME_SCENE_PATH)
	var home_view = home_scene.instantiate()
	print("[ViewSubManager] Home scene load/instantiate elapsed_us=", Time.get_ticks_usec() - phase_start_us)
	phase_start_us = Time.get_ticks_usec()
	home_view.view_name = "Home"
	home_tab.add_child(home_view)
	print("[ViewSubManager] Home add_child/_ready elapsed_us=", Time.get_ticks_usec() - phase_start_us)
	_views["Home"] = home_view

	# Connect hero image signal
	if home_view.has_signal("hero_game_changed"):
		home_view.hero_game_changed.connect(ui_manager._on_hero_game_changed)

	print("[ViewSubManager] _setup_home_tab total elapsed_us=", Time.get_ticks_usec() - setup_start_us)

func _setup_library_tab():
	var library_idx = _get_tab_index("Library")
	if library_idx == -1:
		push_warning("[ViewManager]: Library tab not found")
		return

	var library_tab = _tab_container.get_tab_control(library_idx)

	# Clear existing content
	for child in library_tab.get_children():
		child.queue_free()

	# Defer LibraryView instantiation until the user first selects the Library tab.
	# This avoids paying the setup/data cost on startup when Home is shown first.
	_library_tab = library_tab

func _ensure_library_setup() -> bool:
	if _views.has("Library"):
		return true
	if _library_tab == null:
		return false

	var library_scene: PackedScene = null
	# setup() kicks a background threaded load of the Library scene after the
	# Home tab is up; consume it here, or load synchronously as fallback.
	var phase_start_us := Time.get_ticks_usec()
	if ResourceLoader.load_threaded_get_status(_library_scene_path) != ResourceLoader.ThreadLoadStatus.THREAD_LOAD_INVALID_RESOURCE:
		library_scene = ResourceLoader.load_threaded_get(_library_scene_path)
	if library_scene == null:
		library_scene = load(_library_scene_path)
	print("[ViewSubManager] Library scene get/load elapsed_us=", Time.get_ticks_usec() - phase_start_us)
	phase_start_us = Time.get_ticks_usec()
	var library_view = library_scene.instantiate()
	print("[ViewSubManager] Library scene instantiate elapsed_us=", Time.get_ticks_usec() - phase_start_us)
	phase_start_us = Time.get_ticks_usec()
	library_view.view_name = "Library"
	_library_tab.add_child(library_view)
	print("[ViewSubManager] Library add_child/_ready elapsed_us=", Time.get_ticks_usec() - phase_start_us)
	_views["Library"] = library_view

	# Connect hero image signal
	if library_view.has_signal("hero_game_changed"):
		library_view.hero_game_changed.connect(ui_manager._on_hero_game_changed)

	return true

func _setup_collection_tabs() -> void:
	if not DataManager:
		return
	var setting = DataManager.get_setting("nav_pinned_shortcuts")
	if not setting or not (setting.value is Array):
		return
	
	for item in setting.value:
		if not (item is Dictionary):
			continue
		var item_type: String = item.get("type", "")
		if item_type == "favorites":
			_add_favorites_tab()
			continue
		if item_type == "ports":
			_add_ports_tab()
			continue
		if item_type == "platform":
			var platform_slug: String = item.get("data", {}).get("platform_slug", "")
			if not platform_slug.is_empty():
				_add_platform_tab(platform_slug)
			continue
		if item_type != "collection":
			continue
		var collection_id = item.get("data", {}).get("collection_id", 0)
		if collection_id == 0:
			continue
		var collection_name = item.get("data", {}).get("collection_name", "")
		_add_collection_tab(collection_id, collection_name)

func _add_collection_tab(collection_id: int, _collection_name: String = "") -> void:
	if collection_id == 0:
		return
	if _collection_tabs.has(collection_id):
		return
	
	var tab_title = _collection_tab_title(collection_id)
	var tab = Control.new()
	tab.name = tab_title
	tab.visible = false
	_tab_container.add_child(tab)
	_collection_tabs[collection_id] = tab

func _load_collection_scene() -> PackedScene:
	# Consume the threaded load kicked in setup(); load synchronously as fallback.
	var scene: PackedScene = null
	if ResourceLoader.load_threaded_get_status(_collection_scene_path) != ResourceLoader.ThreadLoadStatus.THREAD_LOAD_INVALID_RESOURCE:
		scene = ResourceLoader.load_threaded_get(_collection_scene_path)
	if scene == null:
		scene = load(_collection_scene_path)
	return scene

func _ensure_collection_setup(collection_id: int) -> bool:
	var tab_title = _collection_tab_title(collection_id)
	if _views.has(tab_title):
		return true
	if not _collection_tabs.has(collection_id):
		return false
	
	var tab = _collection_tabs[collection_id]
	var collection = DataManager.get_collection(collection_id)
	var collection_name = collection.get("name", "") if collection else ""

	var scene := _load_collection_scene()
	var collection_view = scene.instantiate()
	collection_view.collection_id = collection_id
	collection_view.collection_name = collection_name
	collection_view.view_name = tab_title
	tab.add_child(collection_view)
	_views[tab_title] = collection_view
	
	if collection_view.has_signal("hero_game_changed"):
		collection_view.hero_game_changed.connect(ui_manager._on_hero_game_changed)
	
	return true

func _remove_collection_tab(collection_id: int) -> void:
	var tab_title = _collection_tab_title(collection_id)
	_view_shown_frame.erase(tab_title)
	
	if _current_view and _current_view.view_name == tab_title:
		switch_to_tab("Home")
	
	if _views.has(tab_title):
		var view = _views[tab_title]
		_views.erase(tab_title)
		if view and is_instance_valid(view):
			view.queue_free()
	
	if _collection_tabs.has(collection_id):
		var tab = _collection_tabs[collection_id]
		_collection_tabs.erase(collection_id)
		if tab and is_instance_valid(tab) and tab.get_parent() == _tab_container:
			_tab_container.remove_child(tab)
			tab.queue_free()

func _add_platform_tab(platform_slug: String) -> void:
	if platform_slug.is_empty():
		return
	if _platform_tabs.has(platform_slug):
		return

	var tab = Control.new()
	tab.name = _platform_tab_title(platform_slug)
	tab.visible = false
	_tab_container.add_child(tab)
	_platform_tabs[platform_slug] = tab

func _ensure_platform_setup(platform_slug: String) -> bool:
	var tab_title = _platform_tab_title(platform_slug)
	if _views.has(tab_title):
		return true
	if not _platform_tabs.has(platform_slug):
		return false

	var tab = _platform_tabs[platform_slug]
	var platform_name := platform_slug.capitalize()
	for p in DataManager.get_platforms_with_games():
		if p.get("slug", "") == platform_slug:
			platform_name = p.get("name", platform_name)
			break

	var scene := _load_collection_scene()
	var platform_view = scene.instantiate()
	platform_view.platform_slug = platform_slug
	platform_view.collection_name = platform_name
	platform_view.view_name = tab_title
	tab.add_child(platform_view)
	_views[tab_title] = platform_view

	if platform_view.has_signal("hero_game_changed"):
		platform_view.hero_game_changed.connect(ui_manager._on_hero_game_changed)

	return true

func _remove_platform_tab(platform_slug: String) -> void:
	var tab_title = _platform_tab_title(platform_slug)
	_view_shown_frame.erase(tab_title)

	if _current_view and _current_view.view_name == tab_title:
		switch_to_tab("Home")

	if _views.has(tab_title):
		var view = _views[tab_title]
		_views.erase(tab_title)
		if view and is_instance_valid(view):
			view.queue_free()

	if _platform_tabs.has(platform_slug):
		var tab = _platform_tabs[platform_slug]
		_platform_tabs.erase(platform_slug)
		if tab and is_instance_valid(tab) and tab.get_parent() == _tab_container:
			_tab_container.remove_child(tab)
			tab.queue_free()

func _add_favorites_tab() -> void:
	if _favorites_tab and is_instance_valid(_favorites_tab):
		return
	var tab = Control.new()
	tab.name = FAVORITES_TAB_TITLE
	tab.visible = false
	_tab_container.add_child(tab)
	_favorites_tab = tab

func _ensure_favorites_setup() -> bool:
	if _views.has(FAVORITES_TAB_TITLE):
		return true
	if not _favorites_tab or not is_instance_valid(_favorites_tab):
		return false

	var phase_start_us := Time.get_ticks_usec()
	var scene := _load_collection_scene()
	print("[ViewSubManager] Favorites scene get/load elapsed_us=", Time.get_ticks_usec() - phase_start_us)
	phase_start_us = Time.get_ticks_usec()
	var favorites_view = scene.instantiate()
	print("[ViewSubManager] Favorites scene instantiate elapsed_us=", Time.get_ticks_usec() - phase_start_us)
	phase_start_us = Time.get_ticks_usec()
	favorites_view.favorites_mode = true
	favorites_view.collection_name = "Favorites"
	favorites_view.view_name = FAVORITES_TAB_TITLE
	_favorites_tab.add_child(favorites_view)
	print("[ViewSubManager] Favorites add_child/_ready elapsed_us=", Time.get_ticks_usec() - phase_start_us)
	_views[FAVORITES_TAB_TITLE] = favorites_view

	if favorites_view.has_signal("hero_game_changed"):
		favorites_view.hero_game_changed.connect(ui_manager._on_hero_game_changed)

	return true

func _remove_favorites_tab() -> void:
	if _current_view and _current_view.view_name == FAVORITES_TAB_TITLE:
		switch_to_tab("Home")

	if _views.has(FAVORITES_TAB_TITLE):
		var view = _views[FAVORITES_TAB_TITLE]
		_views.erase(FAVORITES_TAB_TITLE)
		if view and is_instance_valid(view):
			view.queue_free()

	if _favorites_tab and is_instance_valid(_favorites_tab):
		if _favorites_tab.get_parent() == _tab_container:
			_tab_container.remove_child(_favorites_tab)
		_favorites_tab.queue_free()
	_favorites_tab = null

func _add_ports_tab() -> void:
	if _ports_tab and is_instance_valid(_ports_tab):
		return
	var tab = Control.new()
	tab.name = PORTS_TAB_TITLE
	tab.visible = false
	_tab_container.add_child(tab)
	_ports_tab = tab


func _ensure_ports_setup() -> bool:
	if _views.has(PORTS_TAB_TITLE):
		return true
	if not _ports_tab or not is_instance_valid(_ports_tab):
		return false

	var library_scene = load(_library_scene_path)
	var ports_view = library_scene.instantiate()
	ports_view.set_script(preload("res://view/ports_view.gd"))
	ports_view.view_name = PORTS_TAB_TITLE
	ports_view.library_mode = "ports"
	_ports_tab.add_child(ports_view)
	_views[PORTS_TAB_TITLE] = ports_view

	if ports_view.has_signal("hero_game_changed"):
		ports_view.hero_game_changed.connect(ui_manager._on_hero_game_changed)

	return true


func _remove_ports_tab() -> void:
	if _current_view and _current_view.view_name == PORTS_TAB_TITLE:
		switch_to_tab("Home")

	if _views.has(PORTS_TAB_TITLE):
		var view = _views[PORTS_TAB_TITLE]
		_views.erase(PORTS_TAB_TITLE)
		if view and is_instance_valid(view):
			view.queue_free()

	if _ports_tab and is_instance_valid(_ports_tab):
		if _ports_tab.get_parent() == _tab_container:
			_tab_container.remove_child(_ports_tab)
		_ports_tab.queue_free()
		_ports_tab = null


func _collection_tab_title(collection_id: int) -> String:
	return "Collection_%d" % collection_id

func _is_collection_tab_title(tab_title: String) -> bool:
	return tab_title.begins_with("Collection_")

func _get_collection_id_from_tab_title(tab_title: String) -> int:
	if not _is_collection_tab_title(tab_title):
		return 0
	var suffix = tab_title.substr("Collection_".length())
	return suffix.to_int()

func _platform_tab_title(platform_slug: String) -> String:
	return "Platform_%s" % platform_slug

func _is_platform_tab_title(tab_title: String) -> bool:
	return tab_title.begins_with("Platform_")

func _get_platform_slug_from_tab_title(tab_title: String) -> String:
	if not _is_platform_tab_title(tab_title):
		return ""
	return tab_title.substr("Platform_".length())

func _sync_current_view_from_tab() -> void:
	var current_tab_idx = _tab_container.current_tab
	var current_tab_title = _tab_container.get_tab_title(current_tab_idx)
	if current_tab_title == "Library":
		_ensure_library_setup()
	if current_tab_title == FAVORITES_TAB_TITLE:
		_ensure_favorites_setup()
	if _is_collection_tab_title(current_tab_title):
		_ensure_collection_setup(_get_collection_id_from_tab_title(current_tab_title))
	if _is_platform_tab_title(current_tab_title):
		_ensure_platform_setup(_get_platform_slug_from_tab_title(current_tab_title))
	if _views.has(current_tab_title):
		_current_view = _views[current_tab_title]
		_view_shown_frame[current_tab_title] = Engine.get_process_frames()
		_current_view.on_view_show()
		ui_manager.navigation._sync_nav_selection(current_tab_title)

func _on_tab_changed(tab_idx: int):
	var tab_title = _tab_container.get_tab_title(tab_idx)

	# Sync nav selection to the new tab
	ui_manager.navigation._sync_nav_selection(tab_title)

	# Hide current view
	if _current_view:
		_current_view.on_view_hide()

	# Show new view (create Library or collection tabs lazily on first visit)
	if tab_title == "Library":
		_ensure_library_setup()
	if tab_title == FAVORITES_TAB_TITLE:
		_ensure_favorites_setup()
	if tab_title == PORTS_TAB_TITLE:
		_ensure_ports_setup()
	if _is_collection_tab_title(tab_title):
		_ensure_collection_setup(_get_collection_id_from_tab_title(tab_title))
	if _is_platform_tab_title(tab_title):
		_ensure_platform_setup(_get_platform_slug_from_tab_title(tab_title))
	if _views.has(tab_title):
		_current_view = _views[tab_title]
		_view_shown_frame[tab_title] = Engine.get_process_frames()
		_current_view.on_view_show()

	ui_manager.tab_changed.emit(tab_title)
	# A new view may have a focused grid; refresh focus lock state next frame.
	ui_manager.queue_refresh_focus_lock_state()

func _get_tab_index(tab_title: String) -> int:
	for i in range(_tab_container.get_tab_count()):
		if _tab_container.get_tab_title(i) == tab_title:
			return i
	return -1

func update_structure() -> void:
	"""Apply orientation/mode changes to both views without full rebuilds.
	Deferred while the settings dialog is open."""
	if ui_manager.overlay.is_settings_dialog_open():
		_pending_refresh_mask |= RefreshType.STRUCTURE
		return
	_apply_structure_refresh()

func refresh_effects() -> void:
	"""Refresh card effects on both views. Deferred while settings dialog is open."""
	if ui_manager.overlay.is_settings_dialog_open():
		_pending_refresh_mask |= RefreshType.EFFECTS
		_effects_refresh_was_deferred = true
		return
	_apply_effects_refresh()

func _apply_structure_refresh() -> void:
	for view_name in _views.keys():
		_views[view_name]._update_grid_orientation()

func _apply_effects_refresh() -> void:
	for view_name in _views.keys():
		var view = _views[view_name]
		if view.games_grid:
			view.games_grid.refresh_all_card_effects()

func _on_settings_dialog_dismissed() -> void:
	if _skip_next_dialog_dismiss_flush:
		_skip_next_dialog_dismiss_flush = false
		return
	_apply_pending_refresh()
	_effects_refresh_was_deferred = false

func skip_next_dialog_dismiss_flush() -> void:
	"""Signal that the next settings-dialog dismissal should not flush
	pending rebuilds. Used when opening a confirmation popup that replaces
	the settings dialog; the rebuild is deferred until the popup closes."""
	_skip_next_dialog_dismiss_flush = true

func flush_pending_rebuilds_if_no_dialog() -> void:
	"""Flush pending structure/effects rebuilds only if no dialog is open.
	This lets confirmation popups replace the settings dialog without
	triggering an immediate rebuild; the rebuild is deferred until the
	confirmation dialog itself closes."""
	if M3Overlay.is_showing("dialog"):
		return
	_apply_pending_refresh()
	var current_view = get_current_view()
	if current_view and current_view.needs_rebuild:
		current_view.check_and_rebuild_if_needed()
	# Only force a full off-screen effect refresh if actual effect work was
	# deferred while the dialog was open. Otherwise opening/closing settings
	# with no changes rebuilds every card for no reason.
	if _effects_refresh_was_deferred and current_view and current_view.games_grid:
		current_view.games_grid.refresh_all_card_effects()
	_effects_refresh_was_deferred = false

func _apply_pending_refresh() -> void:
	if _pending_refresh_mask & RefreshType.STRUCTURE:
		_apply_structure_refresh()
	if _pending_refresh_mask & RefreshType.EFFECTS:
		_apply_effects_refresh()
	_pending_refresh_mask = 0
	_effects_refresh_was_deferred = false

func _rebuild_views(reason: String, use_true: bool = false) -> void:
	"""Rebuild visible views immediately, mark hidden views for rebuild.
	Defer ALL rebuilds while any dialog overlay is open to avoid stutter
	and to prevent confirmation popups from triggering premature rebuilds."""
	var any_dialog_open = M3Overlay.is_showing("dialog")

	if _views.has("Home"):
		var home_view = _views["Home"]
		if is_current_view("Home") and not any_dialog_open:
			home_view.rebuild_grid(use_true)
		else:
			home_view.mark_for_rebuild(reason, use_true)
	for view_name in _views.keys():
		var view = _views[view_name]
		if not (view is LibraryView):
			continue
		if is_current_view(view_name) and not any_dialog_open:
			view.rebuild_grid(use_true)
		else:
			view.mark_for_rebuild(reason, use_true)
	# If Library has never been instantiated, it will be built fresh when first shown.

func mark_view_for_rebuild(view_name: String, reason: String) -> void:
	if _views.has(view_name):
		_views[view_name].mark_for_rebuild(reason)

func get_current_view() -> View:
	return _current_view

func is_current_view(view_name: String) -> bool:
	"""Check if a view by name is the currently active view."""
	if _current_view == null:
		return false
	return _current_view.view_name == view_name

func rebuild_game_grid() -> void:
	"""Rebuild the library view to reflect card size changes (only if set up)."""
	if _views.has("Library"):
		var library_view = _views["Library"]
		if library_view.has_method("rebuild_grid"):
			library_view.rebuild_grid()

func get_view(view_name: String) -> View:
	# Library is lazily instantiated on first tab select; external callers
	# (e.g. details sheet filter chips) need it to exist before the switch,
	# so build it on demand here.
	if view_name == "Library" and not _views.has("Library"):
		_ensure_library_setup()
	if _views.has(view_name):
		return _views[view_name]
	return null

func get_all_views() -> Array[View]:
	return _views.values()

## Every instantiated grid across all views (Home, Library, Favorites, and
## any collection tabs that have been lazily created).
func get_all_grids() -> Array[VirtualScrollGridContainer]:
	var grids: Array[VirtualScrollGridContainer] = []
	for view in _views.values():
		# Standard structure: MarginContainer/VBoxContainer/VirtualScrollGridContainer
		if view.has_node("MarginContainer/VBoxContainer/VirtualScrollGridContainer"):
			grids.append(view.get_node("MarginContainer/VBoxContainer/VirtualScrollGridContainer") as VirtualScrollGridContainer)
	return grids

func switch_to_tab(tab_name: String):
	var idx = _get_tab_index(tab_name)
	if idx != -1:
		_tab_container.current_tab = idx
