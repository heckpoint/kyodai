class_name PortsView
extends LibraryView

## Experimental native ports/recomps page. Reuses the unified LibraryView
## grid/card/details/manual UI but sources its items from PortSubManager's
## in-memory catalog (RomM-compatible ROMs only), so search, platform cycling,
## filter sheet and the A–Z carousel all work exactly like the Library.

var _port_search_cache: Dictionary = {}
var _catalog_dirty_while_hidden: bool = false


func _ready() -> void:
	library_mode = "ports"
	view_name = "Ports"
	uses_platform_indicator = true
	uses_az_carousel = true
	LaunchManager.ports.ensure_catalog_loaded()
	if not LaunchManager.port_catalog_updated.is_connected(_on_port_catalog_updated):
		LaunchManager.port_catalog_updated.connect(_on_port_catalog_updated)
	super._ready()


func _exit_tree() -> void:
	if LaunchManager and LaunchManager.port_catalog_updated.is_connected(_on_port_catalog_updated):
		LaunchManager.port_catalog_updated.disconnect(_on_port_catalog_updated)
	super._exit_tree()


func _on_port_catalog_updated() -> void:
	_port_search_cache.clear()
	# Never run platform-count queries and full grid/A-Z reloads on a background
	# Ports tab (e.g. while user is on Home during startup). Refresh once when
	# the user actually opens Ports.
	if not UIManager.is_current_view(view_name):
		_catalog_dirty_while_hidden = true
		return
	_refresh_port_data_now()


func _refresh_port_data_now() -> void:
	_catalog_dirty_while_hidden = false
	_load_platforms_list()
	_load_total_count(false)


func on_view_show() -> void:
	super.on_view_show()
	if _catalog_dirty_while_hidden:
		_refresh_port_data_now()


func _query_platforms() -> Array[Dictionary]:
	var names_by_slug := {}
	for platform in DataManager.get_platforms_with_games():
		names_by_slug[str(platform.get("slug", ""))] = str(platform.get("name", ""))
	var counts := {}
	for game in LaunchManager.ports.get_catalog_games():
		# Counts follow active setup/search/metadata filters (not the platform
		# selection itself). All compatible tiers are included by default.
		if not _matches_setup_tier(game) or not _matches_search(game) or not _matches_port_kind(game) or not _matches_metadata_filters(game):
			continue
		var slug := str(game.port_entry.get("kyodai_platform", game.platform_slug))
		if slug == "":
			slug = "other"
		counts[slug] = int(counts.get(slug, 0)) + 1
	var out: Array[Dictionary] = []
	var slugs := counts.keys()
	slugs.sort()
	for slug in slugs:
		out.append({"slug": slug, "name": str(names_by_slug.get(slug, slug.capitalize())), "count": counts[slug]})
	return out


func _get_filter_options_override() -> Dictionary:
	return LaunchManager.ports.get_filter_options_override()


func _on_filters_changed(filters: Dictionary) -> void:
	if not UIManager.is_current_view(view_name):
		return
	var previous_slug := _current_platform_slug
	super._on_filters_changed(filters)
	_load_platforms_list()
	if previous_slug != _current_platform_slug:
		_load_total_count_with_platform(false)


func try_clear_filters() -> bool:
	var previous_slug := _current_platform_slug
	var cleared := super.try_clear_filters()
	if cleared:
		_load_platforms_list()
		if previous_slug != _current_platform_slug:
			_load_total_count_with_platform(false)
	return cleared


func _query_count() -> int:
	return _filtered_games().size()


func _query_items(offset: int, limit: int) -> Array[GameResource]:
	var filtered := _filtered_games()
	var out: Array[GameResource] = []
	for i in range(offset, mini(offset + limit, filtered.size())):
		out.append(filtered[i])
	return out


func _query_letter_runs() -> Array[Dictionary]:
	var runs: Array[Dictionary] = []
	var filtered := _filtered_games()
	for game in filtered:
		var key := LibraryView._letter_key_for_char(str(game.title.substr(0, 1)))
		if runs.is_empty() or str(runs[-1].get("letter", "")) != key:
			runs.append({"letter": key, "count": 1})
		else:
			runs[-1]["count"] = int(runs[-1]["count"]) + 1
	return runs


func _filtered_games() -> Array[GameResource]:
	var out: Array[GameResource] = []
	for game in LaunchManager.ports.get_catalog_games():
		if not _matches_setup_tier(game):
			continue
		if not _matches_platform_filter(game):
			continue
		if not _matches_search(game):
			continue
		if not _matches_port_kind(game):
			continue
		if not _matches_metadata_filters(game):
			continue
		out.append(game)
	return out


func _matches_setup_tier(game: GameResource) -> bool:
	# Every eligible tier is visible by default. Explicit includes/excludes keep
	# normal chip semantics; strict ROM/OS matching already happened upstream.
	var spec: Dictionary = _active_filters.get("setup_tier", {})
	var includes: Array = spec.get("include", [])
	var excludes: Array = spec.get("exclude", [])
	var allowed: Array = ["auto_hash", "auto_verified", "auto_confirm", "guided"]
	if SystemManager.platform.is_android():
		allowed.append("android_stage")
	if not includes.is_empty():
		allowed = includes.duplicate()
	var tier := str(game.port_entry.get("selected_build", {}).get("setup_tier", "guided"))
	return tier in allowed and tier not in excludes


func _matches_platform_filter(game: GameResource) -> bool:
	if _current_platform_slug == "":
		return true
	return str(game.port_entry.get("kyodai_platform", game.platform_slug)) == _current_platform_slug


func _port_aliases(game: GameResource) -> Array:
	if _port_search_cache.has(game.port_id):
		return _port_search_cache[game.port_id]
	var aliases: Array[String] = []
	var seen := {}
	var add_alias := func(value: Variant) -> void:
		var text := str(value).to_lower().strip_edges()
		if text != "" and not seen.has(text):
			seen[text] = true
			aliases.append(text)
	add_alias.call(game.title)
	for key in ["name", "display_name", "game_title", "id"]:
		add_alias.call(game.port_entry.get(key, ""))
	var group: Dictionary = game.port_entry.get("group", {}) if game.port_entry.get("group") is Dictionary else {}
	add_alias.call(group.get("slug_title", ""))
	var links: Dictionary = game.port_entry.get("links", {}) if game.port_entry.get("links") is Dictionary else {}
	for key in ["repo", "source_repo_field"]:
		add_alias.call(links.get(key, ""))
	for romm_id in game.port_entry.get("matched_romm_ids", []):
		var rom := DataManager.get_game_by_id(int(romm_id))
		if rom:
			add_alias.call(rom.title)
	_port_search_cache[game.port_id] = aliases
	return aliases


func _matches_search(game: GameResource) -> bool:
	if not _is_search_active or _search_query.strip_edges() == "":
		return true
	var query := _search_query.to_lower()
	# Keep the common paths cheap: project display name and upstream game title.
	if game.title.to_lower().contains(query):
		return true
	if str(game.port_entry.get("game_title", "")).to_lower().contains(query):
		return true
	# Codenames (Scarborough, Witch Time, B3-Express, etc.) also resolve through
	# the real matched RomM title so searching the actual game always works.
	for alias in _port_aliases(game):
		if str(alias).contains(query):
			return true
	return false


func _matches_port_kind(game: GameResource) -> bool:
	var spec: Dictionary = _active_filters.get("port_kind", {})
	var includes: Array = spec.get("include", [])
	var excludes: Array = spec.get("exclude", [])
	var kind := str(game.port_entry.get("kind", "port"))
	if not includes.is_empty() and kind not in includes:
		return false
	if kind in excludes:
		return false
	return true


func _matches_metadata_filters(game: GameResource) -> bool:
	# port_kind/setup_tier are handled above; every other kind is evaluated by
	# the exact same SQL clause Library uses against matched RomM ROM rows.
	var standard := _active_filters.duplicate(true)
	standard.erase("port_kind")
	standard.erase("setup_tier")
	if standard.is_empty():
		return true
	var matched: Array = game.port_entry.get("matched_romm_ids", [])
	if matched.is_empty():
		return false
	var allowed: Array[int] = DataManager.database.get_romm_ids_matching_filters(matched, standard)
	return not allowed.is_empty()


func _on_modal_item_selected(item_id: String, context: Dictionary) -> void:
	if not UIManager.is_current_view(view_name):
		return
	await LaunchManager.ports.handle_context_action(item_id, context)
