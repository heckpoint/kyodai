extends Manager
class_name PortSubManager

## Manages native ports/recomps: curated catalog lookup, strict RomM ROM
## compatibility matching, pinned binary install, ROM provisioning and launch.
##
## Ports never enter the games table and never produce RomM save/prop writes.
## ROMs for a port are provisioned from the user's synced RomM library into
## <ports_root>/rom_cache/<port_id>/ (desktop) or shared storage (Android).

const FSM := preload("res://managers/system_manager/filesystem_sub_manager.gd")
const PS := preload("res://utils/ports/port_support.gd")
const EX := preload("res://utils/filesystem/emulator_extraction.gd")
const MANIFEST_PATH := "res://data/ports_manifest.json"
const OVERLAY_PATH := "res://data/port_overrides.json"
const SAVE_LAYOUTS_PATH := "res://data/port_save_layouts.json"

signal catalog_updated()

var launch_manager: Node

var _ports: Array[Dictionary] = []
var _builds_by_port_id: Dictionary = {}
var _catalog_games: Array[GameResource] = []
var _catalog_ready: bool = false
var _manifest_loaded: bool = false
var _load_started: bool = false
var _library_index: Dictionary = {}
var _states: Dictionary = {}
var _synthetic_ids_by_port: Dictionary = {}
var _filter_options_override: Dictionary = {}
var _download_waiters: Dictionary = {}
var _save_layouts_by_port: Dictionary = {}


func _ready() -> void:
	launch_manager = get_parent()
	_load_states()
	if DataManager:
		if not DataManager.database_ready.is_connected(_on_database_ready):
			DataManager.database_ready.connect(_on_database_ready)
		if not DataManager.sync_completed.is_connected(_on_sync_completed):
			DataManager.sync_completed.connect(_on_sync_completed)
	if SystemManager.download and not SystemManager.download.download_completed.is_connected(_on_download_completed):
		SystemManager.download.download_completed.connect(_on_download_completed)


func _exit_tree() -> void:
	if DataManager:
		if DataManager.database_ready.is_connected(_on_database_ready):
			DataManager.database_ready.disconnect(_on_database_ready)
		if DataManager.sync_completed.is_connected(_on_sync_completed):
			DataManager.sync_completed.disconnect(_on_sync_completed)
	if SystemManager.download and SystemManager.download.download_completed.is_connected(_on_download_completed):
		SystemManager.download.download_completed.disconnect(_on_download_completed)
	_download_waiters.clear()


func _on_database_ready() -> void:
	refresh_library_match()


func _on_sync_completed(_success: bool, _message: String) -> void:
	refresh_library_match()


func ensure_catalog_loaded() -> void:
	_ensure_catalog_loaded()


func is_catalog_ready() -> bool:
	return _catalog_ready


func get_catalog_games() -> Array[GameResource]:
	return _catalog_games


func get_installed_games() -> Array[GameResource]:
	var out: Array[GameResource] = []
	for game in _catalog_games:
		if not game.hidden_from_home and is_port_installed(game.port_id):
			out.append(game)
	return out


func get_game_by_romm_id(romm_id: int) -> GameResource:
	for game in _catalog_games:
		if game.romm_id == romm_id:
			return game
	return null


func handle_context_action(item_id: String, context: Dictionary) -> bool:
	var game := get_game_by_romm_id(int(context.get("romm_id", 0)))
	if game == null:
		return false
	match item_id:
		"details":
			UIManager.show_game_details(game.romm_id)
		"launch", "port_install":
			launch_manager.launch_game(game)
		"port_reinstall":
			await install_port(game, true)
		"port_repository":
			_open_port_repository(game)
		"port_choose_rom":
			_choose_rom_for_game(game)
		"port_choose_save_folder":
			_choose_save_folder_for_game(game)
		"port_open_folder":
			_open_port_folder(game)
		"port_remove_files":
			var on_confirm := func():
				uninstall_port(game.port_id)
			UIManager.show_confirm(
				"Remove Port Files",
				"Remove installed files for " + game.title + "? Your RomM ROM library and save files are kept.",
				on_confirm,
				Callable(),
				Callable(),
				{"cancel_text": "Cancel", "accept_text": "Remove"}
			)
		_:
			return false
	return true


func _choose_rom_for_game(game: GameResource) -> void:
	var filters := PackedStringArray(["*.z64", "*.n64", "*.v64", "*.iso", "*.cue", "*.bin", "*.gba", "*.gbc", "*.gb", "*.nes", "*.sfc", "*.smc", "*.nsp", "*.xci", "*.chd", "*.rvz", "*.zip", "*.7z"])
	UIManager.show_file_dialog("Select ROM for " + game.title, filters, "", func(path: String):
		if path.is_empty():
			return
		set_rom_override(game.port_id, path)
		SystemManager.notifications.show_notification("ROM override saved for " + game.title, SystemManager.notifications.Type.INFO)
	)


func _open_port_folder(game: GameResource) -> void:
	if not (SystemManager.platform.is_windows() or SystemManager.platform.is_linux()):
		return
	var dir := get_port_install_dir(game.port_id)
	if FSM.dir_exists(dir):
		OS.shell_open(dir)


func _repository_url(game: GameResource) -> String:
	var links: Dictionary = game.port_entry.get("links", {})
	var candidate := str(links.get("repo", "")).strip_edges()
	if candidate == "":
		var build: Dictionary = game.port_entry.get("selected_build", {})
		candidate = str(build.get("repo", "")).strip_edges()
	if candidate == "":
		candidate = str(links.get("source_repo_field", "")).strip_edges()
	if candidate != "" and not candidate.begins_with("http"):
		candidate = "https://github.com/" + candidate.trim_prefix("/")
	var normalized := candidate.to_lower()
	if normalized.begins_with("https://github.com/") or normalized.begins_with("https://gitlab.com/"):
		return candidate
	return ""


func _open_port_repository(game: GameResource) -> void:
	var url := _repository_url(game)
	if url != "":
		OS.shell_open(url)
	else:
		SystemManager.notifications.show_notification("No repository URL is available for " + game.title, SystemManager.notifications.Type.INFO)


func _choose_save_folder_for_game(game: GameResource) -> void:
	var initial := get_port_install_dir(game.port_id)
	UIManager.show_folder_dialog("Choose Save Folder for " + game.title, initial, func(path: String):
		if path.is_empty():
			return
		set_save_override(game.port_id, path)
		SystemManager.notifications.show_notification("Save folder saved for " + game.title + ". Saves will sync on the next launch.", SystemManager.notifications.Type.INFO)
	)


func get_port_install_dir(port_id: String) -> String:
	return get_ports_root().path_join(port_id)


func get_rom_cache_dir(port_id: String) -> String:
	return get_ports_root().path_join("rom_cache").path_join(port_id)


func get_ports_root() -> String:
	var setting = DataManager.get_setting("ports_root_folder")
	var configured := str(setting.value) if setting else ""
	if configured != "":
		return configured.rstrip("/")
	if SystemManager.platform.is_android():
		var games_root_setting = DataManager.get_setting("games_root_folder")
		var games_root := str(games_root_setting.value) if games_root_setting else "user://roms/"
		return games_root.rstrip("/") + "/ports"
	return "user://ports"


func is_port_installed(port_id: String) -> bool:
	var state := _state_for(port_id)
	if SystemManager.platform.is_android():
		var package := str(state.get("android_package", ""))
		if package == "" or not Engine.has_singleton("KyodaiBridge"):
			return false
		var plugin = Engine.get_singleton("KyodaiBridge")
		return plugin.call("isPackageInstalled", package) == true
	return not str(state.get("resolved_exe", "")).is_empty() and FSM.file_exists(str(state.get("resolved_exe", "")))


func get_platforms_with_games() -> Array[Dictionary]:
	var names_by_slug := {}
	for p in DataManager.get_platforms_with_games():
		names_by_slug[str(p.get("slug", ""))] = str(p.get("name", ""))
	var counts := {}
	for game in _catalog_games:
		var slug := str(game.port_entry.get("kyodai_platform", game.platform_slug))
		if slug == "":
			slug = "other"
		counts[slug] = int(counts.get(slug, 0)) + 1
	var out: Array[Dictionary] = []
	var slugs := counts.keys()
	slugs.sort()
	for slug in slugs:
		out.append({
			"slug": slug,
			"name": str(names_by_slug.get(slug, slug.capitalize())),
			"count": counts[slug],
		})
	return out


func get_filter_options_override() -> Dictionary:
	if not _filter_options_override.is_empty():
		return _filter_options_override.duplicate(true)
	var ids: Array[int] = []
	for game in _catalog_games:
		for rid in game.port_entry.get("matched_romm_ids", []):
			var id := int(rid)
			if id > 0 and not ids.has(id):
				ids.append(id)
	var options: Dictionary = DataManager.database.get_filter_options_for_romm_ids(ids)
	options["port_kind"] = ["recomp", "source_port", "port"]
	# All compatible tiers are shown by default; every tier remains filterable.
	options["setup_tier"] = ["auto_hash", "auto_verified", "auto_confirm", "guided"]
	if SystemManager.platform.is_android():
		options["setup_tier"].append("android_stage")
	_filter_options_override = options
	return options


func _load_save_layouts() -> void:
	_save_layouts_by_port.clear()
	if not FileAccess.file_exists(SAVE_LAYOUTS_PATH):
		return
	var data = JSON.parse_string(FileAccess.get_file_as_string(SAVE_LAYOUTS_PATH))
	if data is Dictionary and data.get("ports") is Dictionary:
		_save_layouts_by_port = data["ports"]


func _save_emulator_tag(port_id: String, os_name: String) -> String:
	# Keep operating-system save formats isolated by default. Paths are excluded
	# so upstream path migrations retain their position-indexed sync history.
	return "port-" + (port_id + ":" + os_name).sha256_text().substr(0, 16)


func get_save_profile(game: GameResource) -> Dictionary:
	if game == null or game.source != "port":
		return {}
	var matched: Array = game.port_entry.get("matched_romm_ids", [])
	if matched.is_empty():
		return {}
	var romm_id := int(matched[0])
	if romm_id <= 0:
		return {}
	var build: Dictionary = game.port_entry.get("selected_build", {})
	var os_name := str(build.get("os", ""))
	var arch := str(build.get("arch", "x86_64"))
	var tag := str(build.get("release_tag", ""))
	var selected: Dictionary = {}
	for layout in _save_layouts_by_port.get(game.port_id, {}).get("layouts", []):
		if str(layout.get("os", "")) == os_name and str(layout.get("arch", "x86_64")) == arch and str(layout.get("release_tag", "")) == tag:
			selected = layout
			break
	if selected.is_empty():
		var state := _state_for(game.port_id)
		var override_path := str(state.get("save_override_path", ""))
		if override_path != "":
			selected = {
				"emulator": _save_emulator_tag(game.port_id, os_name),
				"entries": [{"alternatives": [{"path": override_path, "root": "custom", "kind": "save", "os": [], "if": ""}]}],
				"profile_source": "user_save_folder",
			}
	if selected.is_empty():
		return {}
	return {
		"romm_id": romm_id,
		"emulator_id": str(selected.get("emulator", _save_emulator_tag(game.port_id, os_name))),
		"layout": selected,
		"build": build,
		"port_id": game.port_id,
		"platform_slug": game.platform_slug,
	}


func has_save_profile(game: GameResource) -> bool:
	return not get_save_profile(game).is_empty()


func set_save_override(port_id: String, path: String) -> void:
	var state := _state_for(port_id)
	state["save_override_path"] = path
	_states[port_id] = state
	_save_states()


func set_rom_override(port_id: String, path: String) -> void:
	var state := _state_for(port_id)
	state["rom_override_path"] = path
	_states[port_id] = state
	_save_states()


func uninstall_port(port_id: String) -> void:
	_backup_port_saves(port_id)
	var install_dir := get_port_install_dir(port_id)
	if FSM.dir_exists(install_dir):
		FSM.delete_dir_recursive(install_dir)
	var state := _state_for(port_id)
	state["resolved_exe"] = ""
	state["release_tag"] = ""
	_states[port_id] = state
	_save_states()
	catalog_updated.emit()


func update_last_played(game: GameResource) -> void:
	var state := _state_for(game.port_id)
	state["last_played"] = Time.get_datetime_string_from_system(true)
	_states[game.port_id] = state
	game.last_played = state["last_played"]
	_save_states()
	catalog_updated.emit()


func record_play_seconds(game: GameResource, seconds: int) -> void:
	if seconds <= 0:
		return
	var state := _state_for(game.port_id)
	state["play_seconds"] = int(state.get("play_seconds", 0)) + seconds
	_states[game.port_id] = state
	game.play_seconds = int(state["play_seconds"])
	_save_states()


func set_unwrapped(game: GameResource) -> void:
	var state := _state_for(game.port_id)
	state["unwrapped"] = true
	_states[game.port_id] = state
	game.unwrapped = true
	_save_states()


# ============================================================================
# Catalog load & library matching
# ============================================================================

func _ensure_catalog_loaded() -> void:
	if _load_started:
		return
	_load_started = true
	call_deferred("_load_catalog_threaded")


func _load_catalog_threaded() -> void:
	MemorySubManager.queue_os_execute_task(
		func():
			if not FileAccess.file_exists(MANIFEST_PATH):
				return {"error": "Missing ports manifest at " + MANIFEST_PATH, "ports": []}
			var manifest_text := FileAccess.get_file_as_string(MANIFEST_PATH)
			if manifest_text == "":
				return {"error": "Ports manifest is empty", "ports": []}
			var data = JSON.parse_string(manifest_text)
			if not (data is Dictionary) or not (data.get("ports") is Array):
				return {"error": "Invalid ports manifest schema", "ports": []}
			return {"error": "", "ports": data.get("ports", [])},
		func(result):
			if result == null or str(result.get("error", "")) != "":
				push_error("[PortSubManager] " + str(result.get("error", "Catalog worker failed") if result != null else "Catalog worker failed"))
				_finish_catalog_load([])
				return
			_finish_catalog_load(result.get("ports", []))
	)


func _finish_catalog_load(raw_ports: Array) -> void:
	_ports.clear()
	for entry in raw_ports:
		if entry is Dictionary:
			# JSON null is not a string/int in GDScript. Normalize the two nullable
			# port-level identity fields once so matching never sees "<null>".
			if entry.get("igdb_id") == null:
				entry["igdb_id"] = 0
			if entry.get("kyodai_platform") == null:
				entry["kyodai_platform"] = ""
			_ports.append(entry)
	_apply_overlay()
	_load_save_layouts()
	_rebuild_synthetic_ids()
	_manifest_loaded = true
	refresh_library_match()


func _rebuild_synthetic_ids() -> void:
	_synthetic_ids_by_port.clear()
	var used := {}
	const BASE := -2000000000
	const SPACE := 100000000
	for port in _ports:
		var port_id := str(port.get("id", ""))
		if port_id == "":
			continue
		# Hash across the complete manifest (not only currently eligible cards),
		# so newly synced hashes cannot renumber any other port.
		var slot := int(port_id.sha256_text().substr(0, 7).hex_to_int()) % SPACE
		var candidate := BASE + slot
		while used.has(candidate):
			candidate += 1
			if candidate >= BASE + SPACE:
				candidate = BASE
		used[candidate] = port_id
		_synthetic_ids_by_port[port_id] = candidate


func _apply_overlay() -> void:
	if not FileAccess.file_exists(OVERLAY_PATH):
		return
	var overlay = JSON.parse_string(FileAccess.get_file_as_string(OVERLAY_PATH))
	if not (overlay is Dictionary):
		return
	var by_id := {}
	for port in _ports:
		by_id[port.get("id", "")] = port
	for override in overlay.get("overrides", []):
		if not (override is Dictionary):
			continue
		var target_ids: Array = override.get("replaces_or_extends_port_ids", [])
		var override_builds: Array = override.get("builds", [])
		for target_id in target_ids:
			if not by_id.has(target_id):
				continue
			var port: Dictionary = by_id[target_id]
			# Overlay builds replace same-(os, arch) generated builds; other OS
			# builds from the generated manifest stay available.
			var kept: Array = []
			for ob in override_builds:
				if not (ob is Dictionary):
					continue
				var key := str(ob.get("os", "")) + ":" + str(ob.get("arch", ""))
				kept.append(key)
			var merged: Array = []
			for b in port.get("builds", []):
				var key := str(b.get("os", "")) + ":" + str(b.get("arch", ""))
				if kept.has(key):
					continue
				merged.append(b)
			merged.append_array(override_builds)
			port["builds"] = merged
			port["overlay_applied"] = true
			# First-party overlay entries may extend metadata (rom inputs,
			# delivery, IGDB linkage) for guided ports with empty inputs.
			if not (override.get("igdb_id") == null) and int(override.get("igdb_id", 0)) > 0:
				port["igdb_id"] = int(override.get("igdb_id", 0))
			if override.has("kyodai_platform"):
				port["kyodai_platform"] = override.get("kyodai_platform", "")
			var tiers: Array = []
			for b in merged:
				tiers.append(str(b.get("setup_tier", "")))
			for tier in ["auto_hash", "auto_verified", "auto_confirm", "guided", "android_stage"]:
				if tier in tiers:
					port["best_tier"] = tier
					break


func refresh_library_match() -> void:
	if not _manifest_loaded or not DataManager or not DataManager.is_database_ready():
		return
	MemorySubManager.queue_db_task(
		func():
			return DataManager.database.get_library_port_index(),
		func(index):
			if index == null:
				return
			_library_index = index if index is Dictionary else {}
			_rebuild_catalog_games()
	)


func _rebuild_catalog_games() -> void:
	var games: Array[GameResource] = []
	var index := 0
	for port in _ports:
		var build: Dictionary = {}
		var visibility: Dictionary = {}
		for candidate in _build_candidates(port):
			var candidate_visibility := _visibility_for_build(port, candidate)
			if candidate_visibility.get("eligible", false):
				build = candidate
				visibility = candidate_visibility
				break
		if build.is_empty():
			continue
		var game := _make_game_resource(port, build, visibility, index)
		if game != null:
			games.append(game)
			index += 1
	games.sort_custom(func(a: GameResource, b: GameResource) -> bool:
		return a.title.nocasecmp_to(b.title) < 0)
	_catalog_games = games
	_catalog_ready = true
	_filter_options_override = {}
	catalog_updated.emit()


func select_build(port: Dictionary) -> Dictionary:
	"""Pick the best build for the current OS and CPU architecture."""
	if _builds_by_port_id.has(port.get("id", "")):
		return _builds_by_port_id[port.get("id", "")]
	var candidates := _build_candidates(port)
	var best: Dictionary = candidates[0] if not candidates.is_empty() else {}
	_builds_by_port_id[port.get("id", "")] = best
	return best


func _build_candidates(port: Dictionary) -> Array[Dictionary]:
	var out: Array[Dictionary] = []
	var os_name := _current_os_name()
	var arch := _current_arch()
	for b in port.get("builds", []):
		if str(b.get("os", "")) != os_name:
			continue
		if str(b.get("arch", "x86_64")) != arch:
			continue
		if os_name == "android" and (b.get("package") == null or str(b.get("package", "")) == ""):
			continue
		out.append(b)
	out.sort_custom(func(a: Dictionary, b: Dictionary) -> bool:
		return _tier_rank(str(a.get("setup_tier", ""))) > _tier_rank(str(b.get("setup_tier", "")))
	)
	return out


func _current_os_name() -> String:
	if SystemManager.platform.is_android():
		return "android"
	if SystemManager.platform.is_windows():
		return "windows"
	return "linux"


func _current_arch() -> String:
	var arch := Engine.get_architecture_name().to_lower()
	if arch.contains("arm64") or arch.contains("aarch64"):
		return "arm64"
	return "x86_64"


func _tier_rank(tier: String) -> int:
	match tier:
		"auto_hash": return 5
		"auto_verified": return 4
		"auto_confirm": return 3
		"guided": return 2
		"android_stage": return 1
	return 0


func _required_inputs(build: Dictionary) -> Array:
	var out: Array = []
	var declared_inputs: Array = build.get("inputs", build.get("match_inputs", []))
	for input in declared_inputs:
		if not (input is Dictionary):
			continue
		if bool(input.get("optional", false)):
			continue
		if str(input.get("role", "game")) in ["key", "dlc", "update", "other"]:
			continue
		out.append(input)
	return out


func _visibility_for_build(port: Dictionary, build: Dictionary) -> Dictionary:
	var required := _required_inputs(build)
	var auto_only := _auto_only_default()
	var tier := str(build.get("setup_tier", ""))
	var allow_tier := (not auto_only) or tier in ["auto_hash", "auto_verified", "auto_confirm"]
	if not allow_tier:
		return {"eligible": false}
	var matched_ids: Array[int] = []
	var raw_igdb_id = port.get("igdb_id", 0)
	var igdb_id := int(raw_igdb_id) if raw_igdb_id != null else 0
	var kyodai_platform := str(port.get("kyodai_platform", ""))
	var igdb_ids := _igdb_candidates(igdb_id, kyodai_platform, str(port.get("game_title", port.get("name", ""))))
	var hash_query_cache := {}
	var strict_possible := not required.is_empty()
	if required.is_empty():
		# No declared ROM requirements: a guided port can still be offered only
		# when the game itself exists in your RomM library (and you choose to
		# include guided/manual-setup ports), never as an auto-ROM match.
		return {
			"eligible": (not auto_only) and not igdb_ids.is_empty(),
			"matched_romm_ids": igdb_ids,
			"match_kind": "guided_igdb",
		}
	for input in required:
		var match: Dictionary = input.get("match", {})
		var has_strict := false
		var has_hash_requirement := false
		for key in ["sha1", "sha256", "crc32", "ids", "iso9660"]:
			var value = match.get(key)
			if (value is Array and not value.is_empty()) or (value is String and value != ""):
				has_strict = true
				if key in ["sha1", "sha256", "crc32"]:
					has_hash_requirement = true
		if not has_strict and match.get("n64_id", "") != null and str(match.get("n64_id", "")) != "":
			has_strict = true
		var input_ok := false
		if has_strict:
			var sha1s: Array = match.get("sha1", [])
			var sha256s: Array = match.get("sha256", [])
			var crc_entries: Array = match.get("crc32", [])
			var crc_values: Array = []
			for dump in crc_entries:
				if dump is Dictionary:
					crc_values.append(str(dump.get("value", "")))
			var cache_key := str(sha1s) + "|" + str(sha256s) + "|" + str(crc_values)
			var rows: Array = []
			if hash_query_cache.has(cache_key):
				rows = hash_query_cache[cache_key]
			else:
				rows = _indexed_hash_rows(sha1s, sha256s, crc_values)
				hash_query_cache[cache_key] = rows
			for row in rows:
				var candidate := _candidate_from_hash_row(row)
				if PS.matches_input(input, candidate):
					input_ok = true
					var rid := int(row.get("romm_id", 0))
					if rid > 0 and not matched_ids.has(rid):
						matched_ids.append(rid)
					break
			if not input_ok and not has_hash_requirement:
				for rid in igdb_ids:
					var rom: GameResource = DataManager.get_game_by_id(rid)
					if rom == null:
						continue
					var candidate := _rom_id_candidate(rom, port)
					if PS.matches_input(input, candidate):
						input_ok = true
						if not matched_ids.has(rid):
							matched_ids.append(rid)
						break
		else:
			# Extension-only input: prove game presence by IGDB+platform plus a
			# matching ROM filename extension (that's the entire declared contract).
			if not igdb_ids.is_empty():
				for rid in igdb_ids:
					var rom: GameResource = DataManager.get_game_by_id(rid)
					if rom == null:
						continue
					var fname := str(rom.file_name).to_lower()
					var exts: Array = input.get("extensions", [])
					if exts.is_empty():
						input_ok = true
						if not matched_ids.has(rid):
							matched_ids.append(rid)
						break
					for ext in exts:
						if fname.ends_with("." + str(ext).to_lower().lstrip(".")):
							input_ok = true
							if not matched_ids.has(rid):
								matched_ids.append(rid)
							break
					if input_ok:
						break
		if not input_ok:
			# A declared strict requirement we can't satisfy from your library:
			# for auto-confirm extension-only input we can fall back to IGDB+ext
			# only when there is no strict hash at all (handled above).
			return {"eligible": false}
	if matched_ids.is_empty() and not igdb_ids.is_empty():
		matched_ids = igdb_ids.duplicate()
	return {
		"eligible": strict_possible and not matched_ids.is_empty(),
		"matched_romm_ids": matched_ids,
		"match_kind": "hash_or_igdb",
	}


func _auto_only_default() -> bool:
	# Build the complete eligible catalog so the filter sheet can opt into guided
	# ports. PortsView applies the Auto-ROM/Auto-confirm default at the UI layer.
	return false


func _indexed_hash_rows(sha1s: Array, sha256s: Array, crc32s: Array) -> Array:
	# The DB worker materializes these maps once per library generation. Reuse
	# them for the thousands of manifest inputs instead of running SQLite IN
	# queries repeatedly on the UI thread.
	var rows: Array = []
	var seen := {}
	for hash_value in sha1s:
		var hash := str(hash_value).to_lower()
		for romm_id in _library_index.get("sha1", {}).get(hash, []):
			var key := "sha1:" + hash + ":" + str(romm_id)
			if seen.has(key):
				continue
			seen[key] = true
			rows.append({"romm_id": int(romm_id), "sha1": hash})
	for hash_value in sha256s:
		var hash := str(hash_value).to_lower()
		for romm_id in _library_index.get("sha256", {}).get(hash, []):
			var key := "sha256:" + hash + ":" + str(romm_id)
			if seen.has(key):
				continue
			seen[key] = true
			rows.append({"romm_id": int(romm_id), "sha256": hash})
	for crc_value in crc32s:
		var crc := str(crc_value).to_lower()
		for entry in _library_index.get("crc", {}).get(crc, []):
			var romm_id := int(entry.get("romm_id", 0))
			var size := int(entry.get("size", 0))
			var key := "crc:" + crc + ":" + str(romm_id) + ":" + str(size)
			if seen.has(key):
				continue
			seen[key] = true
			rows.append({"romm_id": romm_id, "crc32": crc, "size": size})
	return rows


func _rom_id_candidate(rom: GameResource, port: Dictionary) -> Dictionary:
	var ids: Array = []
	var slug := str(port.get("kyodai_platform", ""))
	# A RomM title ID is useful only when the launch-time verifier understands
	# the same format. Other platforms must prove the ID from a local header.
	if slug in ["n64", "ngc", "wii", "psx", "ps2", "psp"] and rom.title_id != "":
		ids.append(rom.title_id)
	if rom.has_local_copy and rom.file_path != "" and FSM.file_exists(rom.file_path):
		for id in _read_header_ids(rom.file_path, port):
			if not ids.has(id):
				ids.append(id)
	return {"ids": ids, "file_name": rom.file_name}


func _candidate_from_hash_row(row: Dictionary) -> Dictionary:
	var sha1 := str(row.get("sha1_hash", row.get("sha1", ""))).to_lower()
	var sha256 := str(row.get("sha256_hash", row.get("sha256", ""))).to_lower()
	var crc := str(row.get("crc_hash", row.get("crc32", ""))).to_lower()
	var size := int(row.get("file_size", row.get("size", 0)))
	return {
		"sha1": sha1,
		"sha256": sha256,
		"crc32": crc,
		"size": size,
		"ids": [],
		"file_name": "",
	}


func _igdb_candidates(igdb_id: int, platform_slug: String, game_title: String = "") -> Array[int]:
	var out: Array[int] = []
	if igdb_id <= 0:
		# Some catalog-only ports do not expose numeric IGDB IDs. Exact title+platform
		# identity is a fallback for guided matching, never a substitute for a
		# declared hash/serial requirement.
		var title_key := game_title.to_lower().strip_edges()
		if title_key == "":
			return out
		if not _library_index.is_empty():
			var candidates: Array = _library_index.get("title_only", {}).get(title_key, []) if platform_slug == "" else _library_index.get("title_platform", {}).get(platform_slug, {}).get(title_key, [])
			for value in candidates:
				var id := int(value)
				if id > 0 and not out.has(id):
					out.append(id)
			return out
		return DataManager.database.get_romm_ids_for_title_platform(game_title, platform_slug)
	if not _library_index.is_empty():
		var candidates: Array = _library_index.get("igdb_only", {}).get(igdb_id, []) if platform_slug == "" else _library_index.get("igdb_platform", {}).get(igdb_id, {}).get(platform_slug, [])
		for value in candidates:
			var id := int(value)
			if id > 0 and not out.has(id):
				out.append(id)
		return out
	return DataManager.database.get_romm_ids_for_igdb_platform(igdb_id, platform_slug)


func _make_game_resource(port: Dictionary, build: Dictionary, visibility: Dictionary, idx: int) -> GameResource:
	var game := GameResource.new()
	game.id = str(port.get("id", ""))
	game.romm_id = int(_synthetic_ids_by_port.get(game.id, -2000000000 + idx))
	game.source = "port"
	game.port_id = str(port.get("id", ""))
	game.port_entry = port.duplicate(true)
	game.port_entry["matched_romm_ids"] = visibility.get("matched_romm_ids", [])
	game.port_entry["selected_build"] = build
	game.title = str(port.get("display_name", port.get("name", "Port")))
	var kind_label := _kind_label(str(port.get("kind", "port")))
	game.platform = _platform_label(port, kind_label)
	game.platform_slug = str(port.get("kyodai_platform", "arcade"))
	if game.platform_slug == "":
		game.platform_slug = "arcade"
	var artwork: Dictionary = port.get("artwork", {})
	var cover_value = artwork.get("cover")
	if cover_value == null:
		cover_value = artwork.get("icon", "")
	game.cover_url = "" if cover_value == null else str(cover_value)
	var description_value = port.get("description", "")
	game.description = "" if description_value == null else str(description_value)
	game.genres = []
	var about: Dictionary = port.get("about", {})
	if about.has("genres") and about.get("genres") is Array:
		for genre in about.get("genres", []):
			game.genres.append(str(genre))
	if about.has("rating"):
		game.rating = float(about.get("rating", 0.0)) / 100.0
	var released := str(about.get("released", ""))
	if released != "":
		game.release_date = int(Time.get_unix_time_from_datetime_string(released) * 1000.0)
	var asset: Dictionary = build.get("asset", {})
	game.file_name = str(asset.get("name", ""))
	var asset_size = asset.get("size", 0)
	game.file_size = int(asset_size) if asset_size != null else 0
	game.has_local_copy = is_port_installed(game.port_id)
	game.has_cover_art = true
	game.is_master_entry = true
	game.last_played = ""
	game.play_seconds = 0
	game.unwrapped = false
	game.hidden = false
	game.hidden_from_home = false
	game.is_favorite = false
	# Borrow RomM metadata for the matching library entry when present (cover,
	# description, screenshots, manuals) so details feel native everywhere.
	var matched: Array = visibility.get("matched_romm_ids", [])
	if not matched.is_empty():
		var rom: GameResource = DataManager.get_game_by_id(int(matched[0]))
		if rom != null:
			if rom.description != "":
				game.description = rom.description
			if rom.genres.size() > 0:
				game.genres = rom.genres.duplicate()
			if rom.rating > 0.0:
				game.rating = rom.rating
			if rom.release_date > 0:
				game.release_date = rom.release_date
			game.igdb_metadata = rom.igdb_metadata.duplicate(true)
			game.screenshot_urls = rom.screenshot_urls.duplicate()
			game.manual_entries = rom.manual_entries.duplicate(true)
			if rom.cover_url != "":
				game.cover_url = rom.cover_url
			if rom.cover_path != "":
				game.cover_path = rom.cover_path
	var state := _state_for(game.port_id)
	game.last_played = str(state.get("last_played", ""))
	game.play_seconds = int(state.get("play_seconds", 0))
	game.unwrapped = bool(state.get("unwrapped", false))
	return game


func _kind_label(kind: String) -> String:
	match kind:
		"recomp": return "Recomp"
		"source_port": return "Source Port"
	return "Port"


func _platform_label(port: Dictionary, kind_label: String) -> String:
	var slug := str(port.get("kyodai_platform", ""))
	var name := slug.capitalize() if slug != "" else "Port"
	for p in DataManager.get_platforms_with_games():
		if str(p.get("slug", "")) == slug:
			name = str(p.get("name", name))
			break
	return name + " • " + kind_label


# ============================================================================
# Install & provisioning
# ============================================================================

func _is_pinned_asset_url(url: String) -> bool:
	var normalized := url.to_lower()
	return normalized.begins_with("https://github.com/") or normalized.begins_with("https://gitlab.com/")


func install_port(game: GameResource, force: bool = false, resume_launch: bool = false) -> bool:
	var port_id := game.port_id
	var build: Dictionary = game.port_entry.get("selected_build", select_build(game.port_entry))
	if build.is_empty():
		return false
	if SystemManager.platform.is_android():
		return await _install_android_apk(game, build, force, resume_launch)
	return await _install_desktop_binary(game, build, force)


func _install_desktop_binary(game: GameResource, build: Dictionary, force: bool = false) -> bool:
	var port_id := game.port_id
	var install_dir := get_port_install_dir(port_id)
	var state := _state_for(port_id)
	var exe := _resolved_exe_for_install(install_dir, build)
	var current_tag := str(state.get("release_tag", ""))
	var wanted_tag := str(build.get("release_tag", ""))
	if not force and exe != "" and current_tag == wanted_tag and wanted_tag != "":
		state["resolved_exe"] = exe
		_states[port_id] = state
		_save_states()
		game.has_local_copy = true
		return true

	# Download (or reuse) the pinned release, verifying SHA-256 before extract.
	var asset: Dictionary = build.get("asset", {})
	var url := str(asset.get("url", ""))
	var expected_sha := str(asset.get("sha256", "")).to_lower()
	if url == "" or expected_sha == "" or not _is_pinned_asset_url(url):
		_notify("Port has no valid pinned download for this build: " + game.title, true)
		return false
	FSM.make_dir_recursive(install_dir)
	var archive_path := install_dir.path_join(str(asset.get("name", "port.zip")))
	var needs_download := true
	if FSM.file_exists(archive_path):
		var cached_sha: String = await _run_port_file_task(func(): return FSM.sha256_file(archive_path))
		needs_download = cached_sha.to_lower() != expected_sha
	if needs_download:
		var done := await _download_url(url, archive_path, game.title)
		if not done.get("ok", false):
			_notify("Download failed for " + game.title + ": " + str(done.get("error", "")), true)
			return false
	var downloaded_sha: String = await _run_port_file_task(func(): return FSM.sha256_file(archive_path))
	if downloaded_sha.to_lower() != expected_sha:
		FSM.delete_file(archive_path)
		_notify("SHA-256 mismatch for " + game.title + "; download discarded", true)
		return false

	# Backup saves before replacing an existing install (local-only save policy).
	if current_tag != "" and (force or current_tag != wanted_tag):
		_backup_port_saves(port_id)

	var ok := await _extract_release(archive_path, install_dir, build)
	if not ok:
		_notify("Extraction failed for " + game.title, true)
		return false

	# chmod + create files (e.g. portable.txt for librecomp runtimes). Await
	# chmod before the first launch; queueing it fire-and-forget raced execve().
	if SystemManager.platform.is_linux():
		var chmod_targets: Array = []
		for f in build.get("install", {}).get("chmod_files", []):
			var target := install_dir.path_join(str(f))
			if not FSM.file_exists(target):
				_notify("Installed port is missing executable: " + str(f), true)
				return false
			chmod_targets.append(FSM.resolve_native_path(target))
		if not await _chmod_targets(chmod_targets):
			_notify("Could not make the installed port executable", true)
			return false
	for f in build.get("install", {}).get("create_files", []):
		var marker := install_dir.path_join(str(f))
		if not FSM.file_exists(marker):
			FSM.write_file(marker, "")
	FSM.delete_file(archive_path)

	exe = _resolved_exe_for_install(install_dir, build)
	if exe == "":
		_notify("Installed port has no launchable executable for this OS: " + game.title, true)
		return false
	state["release_tag"] = wanted_tag
	state["resolved_exe"] = exe
	state["install_os"] = str(build.get("os", ""))
	state["install_arch"] = str(build.get("arch", ""))
	_states[port_id] = state
	_save_states()
	game.has_local_copy = true
	catalog_updated.emit()
	return true


func _resolved_exe_for_install(install_dir: String, build: Dictionary) -> String:
	return PS.resolve_executable_candidates(build.get("executable_candidates", []), install_dir)


func _run_port_file_task(task: Callable) -> Variant:
	var done := {"finished": false, "result": null}
	MemorySubManager.queue_extraction_task(task, func(result):
		done["result"] = result
		done["finished"] = true
	)
	while not bool(done.get("finished", false)):
		await get_tree().process_frame
	return done.get("result")


func _extract_archive_worker(archive_path: String, destination: String) -> bool:
	var done := {"finished": false, "ok": false}
	MemorySubManager.queue_extraction_task(
		func():
			return FSM.extract_archive(archive_path, destination),
		func(success):
			done["ok"] = success == true
			done["finished"] = true
	)
	while not bool(done.get("finished", false)):
		await get_tree().process_frame
	return bool(done.get("ok", false))


func _inner_tar_name(file_name: String) -> String:
	var lower := file_name.to_lower()
	for suffix in [".tar.gz", ".tgz", ".tar.xz", ".tar.bz2", ".tar.zst"]:
		if lower.ends_with(suffix):
			return file_name.substr(0, file_name.length() - suffix.length()) + ".tar"
	return ""


func _extract_inner_tar_if_present(archive_path: String, stage: String, install_dir: String) -> String:
	# 7-Zip expands compressed tarballs in two steps: first gzip/xz/zst to .tar,
	# then the tar payload. Return the stage containing real payload files.
	var expected_tar := _inner_tar_name(archive_path.get_file())
	if expected_tar == "":
		return stage
	var inner_tar := PS.find_file_recursive(stage, expected_tar)
	if inner_tar == "":
		# 7-Zip uses the gzip header's original filename, which need not match the
		# release asset name (OpenSmash-linux-x64.tar.gz -> linux-x64.tar).
		var candidates := _tar_files_recursive(stage)
		if candidates.size() == 1:
			inner_tar = candidates[0]
		elif candidates.is_empty() and _directory_has_entries(stage):
			# Newer extractors may unpack both gzip and tar in one invocation.
			# The payload is already present, so there is no second pass to run.
			return stage
	if inner_tar == "":
		push_error("[PortSubManager] Expected compressed-tar intermediate was not found: " + expected_tar)
		return ""
	var payload_stage := install_dir.path_join(".kyodai-payload-" + str(int(Time.get_ticks_msec())))
	FSM.make_dir_recursive(payload_stage)
	if not await _extract_archive_worker(inner_tar, payload_stage):
		FSM.delete_dir_recursive(stage)
		FSM.delete_dir_recursive(payload_stage)
		return ""
	FSM.delete_dir_recursive(stage)
	return payload_stage


func _tar_files_recursive(root: String) -> Array[String]:
	var out: Array[String] = []
	var dir := DirAccess.open(root)
	if dir == null:
		return out
	dir.list_dir_begin()
	var file_name := dir.get_next()
	while file_name != "":
		if file_name not in [".", "..", "__MACOSX"]:
			var full := root.path_join(file_name)
			if dir.current_is_dir():
				out.append_array(_tar_files_recursive(full))
			elif file_name.to_lower().ends_with(".tar"):
				out.append(full)
		file_name = dir.get_next()
	dir.list_dir_end()
	return out


func _directory_has_entries(root: String) -> bool:
	var dir := DirAccess.open(root)
	if dir == null:
		return false
	dir.list_dir_begin()
	var found := false
	var file_name := dir.get_next()
	while file_name != "":
		if file_name not in [".", "..", "__MACOSX"]:
			found = true
			break
		file_name = dir.get_next()
	dir.list_dir_end()
	return found


func _extract_release(archive_path: String, install_dir: String, build: Dictionary) -> bool:
	var install: Dictionary = build.get("install", {})
	var format := str(install.get("format", "archive"))
	if format == "appimage":
		return await _extract_appimage(archive_path, install_dir)
	if format == "zip_nested_archive":
		return await _extract_nested_archive(archive_path, install_dir, build)
	var stage := install_dir.path_join(".kyodai-extract-" + str(int(Time.get_ticks_msec())))
	FSM.make_dir_recursive(stage)
	if not await _extract_archive_worker(archive_path, stage):
		FSM.delete_dir_recursive(stage)
		return false
	var payload_stage := await _extract_inner_tar_if_present(archive_path, stage, install_dir)
	if payload_stage == "":
		FSM.delete_dir_recursive(stage)
		return false
	stage = payload_stage
	var raw_anchor = install.get("payload_anchor", "")
	var anchor := "" if raw_anchor == null else str(raw_anchor)
	var cfg := {
		"strip_top_directory": bool(install.get("strip_top_directory", false)),
		"payload_anchor": anchor,
		"extract_to": ".",
	}
	if anchor != "":
		cfg["validate"] = {"action_type": "file_exists", "file": anchor}
	var norm := FSM.normalize_extraction_layout(stage, EX.layout_options(cfg))
	var status := str(norm.get("status", ""))
	if status not in ["normalized", "already_canonical"]:
		if anchor != "":
			push_error("[PortSubManager] Extraction layout failed for %s (anchor=%s, status=%s, error=%s)" % [archive_path.get_file(), anchor, status, str(norm.get("error", ""))])
			FSM.delete_dir_recursive(stage)
			return false
		# No anchor: flat archives with multiple root files are fine as-is.
		norm = {"status": "already_canonical", "scan_complete": false, "entries": []}
	if not _validate_staged_anchor(stage, anchor):
		FSM.delete_dir_recursive(stage)
		return false
	var commit := FSM.merge_extraction_payload(stage, install_dir, bool(norm.get("scan_complete", false)), norm.get("entries", []))
	if str(commit.get("status", "")) != "committed":
		push_error("[PortSubManager] Extraction commit failed for %s: %s" % [archive_path.get_file(), str(commit.get("error", ""))])
		FSM.delete_dir_recursive(stage)
		return false
	FSM.delete_dir_recursive(stage)
	return true


func _extract_nested_archive(archive_path: String, install_dir: String, build: Dictionary) -> bool:
	var install: Dictionary = build.get("install", {})
	var inner_name := str(install.get("inner_archive", ""))
	if inner_name == "":
		return false
	# Outer zip: hoist only to the directory containing the inner archive so the
	# inner extraction can run against a clean root, then strip the inner tar's
	# own top directory using its verified executable as payload anchor.
	var outer_stage := install_dir.path_join(".kyodai-outer-" + str(int(Time.get_ticks_msec())))
	FSM.make_dir_recursive(outer_stage)
	var outer_cfg := {
		"strip_top_directory": true,
		"payload_anchor": inner_name,
		"extract_to": ".",
		"validate": {"action_type": "file_exists", "file": inner_name},
	}
	if not await _extract_archive_worker(archive_path, outer_stage):
		FSM.delete_dir_recursive(outer_stage)
		return false
	var outer_norm := FSM.normalize_extraction_layout(outer_stage, EX.layout_options(outer_cfg))
	if str(outer_norm.get("status", "")) not in ["normalized", "already_canonical"]:
		FSM.delete_dir_recursive(outer_stage)
		return false
	if not _validate_staged_anchor(outer_stage, inner_name):
		FSM.delete_dir_recursive(outer_stage)
		return false
	var outer_commit := FSM.merge_extraction_payload(outer_stage, install_dir, bool(outer_norm.get("scan_complete", false)), outer_norm.get("entries", []))
	if str(outer_commit.get("status", "")) != "committed":
		FSM.delete_dir_recursive(outer_stage)
		return false
	FSM.delete_dir_recursive(outer_stage)
	var inner_path := PS.find_file_recursive(install_dir, inner_name.get_file().to_lower())
	if inner_path == "":
		inner_path = install_dir.path_join(inner_name)
	if not FSM.file_exists(inner_path):
		_notify("Nested archive not found after outer extraction: " + inner_name, true)
		return false
	var raw_anchor = install.get("payload_anchor", "")
	var anchor := "" if raw_anchor == null else str(raw_anchor)
	var inner_stage := install_dir.path_join(".kyodai-inner-" + str(int(Time.get_ticks_msec())))
	FSM.make_dir_recursive(inner_stage)
	var inner_cfg := {
		"strip_top_directory": true,
		"payload_anchor": anchor,
		"extract_to": ".",
	}
	if anchor != "":
		inner_cfg["validate"] = {"action_type": "file_exists", "file": anchor}
	# 7z on Linux unpacks a .tar.gz to a .tar first; unpack the inner tar again
	# when that intermediate file exists so we always end up with real payloads.
	if not await _extract_archive_worker(inner_path, inner_stage):
		FSM.delete_dir_recursive(inner_stage)
		return false
	var tar_file := PS.find_file_recursive(inner_stage, inner_name.get_file().get_basename())
	if tar_file != "":
		if not await _extract_archive_worker(tar_file, inner_stage):
			FSM.delete_dir_recursive(inner_stage)
			return false
		FSM.delete_file(tar_file)
	var inner_norm := FSM.normalize_extraction_layout(inner_stage, EX.layout_options(inner_cfg))
	if str(inner_norm.get("status", "")) not in ["normalized", "already_canonical"]:
		FSM.delete_dir_recursive(inner_stage)
		return false
	if not _validate_staged_anchor(inner_stage, anchor):
		FSM.delete_dir_recursive(inner_stage)
		return false
	var inner_commit := FSM.merge_extraction_payload(inner_stage, install_dir, bool(inner_norm.get("scan_complete", false)), inner_norm.get("entries", []))
	if str(inner_commit.get("status", "")) != "committed":
		FSM.delete_dir_recursive(inner_stage)
		return false
	FSM.delete_dir_recursive(inner_stage)
	FSM.delete_file(inner_path)
	return true


func _extract_appimage(archive_path: String, install_dir: String) -> bool:
	var abs_appimage := FSM.resolve_path(archive_path, {"format": FSM.PathFormat.ABSOLUTE})
	var abs_dir := FSM.resolve_path(install_dir, {"format": FSM.PathFormat.ABSOLUTE})
	var squashfs := install_dir.path_join("squashfs-root")
	if FSM.dir_exists(squashfs):
		FSM.delete_dir_recursive(squashfs)
	if not await _chmod_targets([abs_appimage]):
		return false
	var cmd := "cd %s && %s --appimage-extract" % [_shq(abs_dir), _shq(abs_appimage)]
	var done := {"finished": false, "exit_code": -1, "output": []}
	MemorySubManager.queue_os_execute("sh", ["-c", cmd], func(result):
		done["finished"] = true
		done["exit_code"] = int(result.get("exit_code", -1))
		done["output"] = result.get("output", [])
	)
	while not done.finished:
		await get_tree().process_frame
	if int(done.exit_code) != 0:
		_notify("AppImage extraction failed: " + str(done.output), true)
		return false
	FSM.delete_file(archive_path)
	return true


func _validate_staged_anchor(stage: String, anchor: String) -> bool:
	if anchor == "":
		return true
	if not anchor.contains("*") and not anchor.contains("?"):
		return FSM.file_exists(stage.path_join(anchor))
	var parent := anchor.get_base_dir()
	var directory := stage if parent == "." else stage.path_join(parent)
	var pattern := anchor.get_file()
	for entry in FSM.list_dir(directory):
		if entry.match(pattern) and FSM.file_exists(directory.path_join(entry)):
			return true
	return false


func _chmod_targets(targets: Array) -> bool:
	if targets.is_empty():
		return true
	var state := {"pending": targets.size(), "ok": true}
	for target in targets:
		MemorySubManager.queue_os_execute("chmod", ["+x", str(target)], func(result: Dictionary):
			if int(result.get("exit_code", -1)) != 0:
				state["ok"] = false
			state["pending"] = int(state.get("pending", 0)) - 1
		)
	while int(state.get("pending", 0)) > 0:
		await get_tree().process_frame
	return bool(state.get("ok", false))


func _shq(value: String) -> String:
	return "'" + value.replace("'", "'\\''") + "'"


func _install_android_apk(game: GameResource, build: Dictionary, force: bool = false, resume_launch: bool = false) -> bool:
	var raw_package = build.get("package", "")
	var package := "" if raw_package == null else str(raw_package)
	if package == "":
		return false
	if not Engine.has_singleton("KyodaiBridge"):
		_notify("KyodaiBridge is not available on this device", true)
		return false
	var plugin = Engine.get_singleton("KyodaiBridge")
	var asset: Dictionary = build.get("asset", {})
	var install_dir := get_port_install_dir(game.port_id)
	var apk_path := install_dir.path_join(str(asset.get("name", "port.apk")))
	if not force and plugin.call("isPackageInstalled", package) == true:
		_record_android_install(game.port_id, package)
		game.has_local_copy = true
		if FSM.file_exists(apk_path):
			FSM.delete_file(apk_path)
		return true
	var url := str(asset.get("url", ""))
	var expected_sha := str(asset.get("sha256", "")).to_lower()
	if url == "" or expected_sha == "" or not _is_pinned_asset_url(url):
		return false
	FSM.make_dir_recursive(install_dir)
	var needs_download := true
	if FSM.file_exists(apk_path):
		var cached_sha: String = await _run_port_file_task(func(): return FSM.sha256_file(apk_path))
		needs_download = cached_sha.to_lower() != expected_sha
	if needs_download:
		var done := await _download_url(url, apk_path, game.title)
		if not done.get("ok", false):
			_notify("APK download failed for " + game.title + ": " + str(done.get("error", "")), true)
			return false
	var apk_sha: String = await _run_port_file_task(func(): return FSM.sha256_file(apk_path))
	if apk_sha.to_lower() != expected_sha:
		FSM.delete_file(apk_path)
		_notify("APK SHA-256 mismatch for " + game.title, true)
		return false
	var on_granted := func():
		if resume_launch:
			launch_manager.launch_game(game)
		else:
			install_port(game, force, false)
	if not SystemManager.platform.ensure_install_permission("port APK install", on_granted):
		_notify("The port install will resume when Android's install permission is granted", false)
		return false
	var install_started: bool = plugin.call("installApk", FSM.resolve_native_path(apk_path))
	if not install_started:
		_notify("APK install failed for " + game.title, true)
		return false
	if not SystemManager.platform.apk_install_uses_root():
		# The boolean only means the system installer opened. Keep the verified
		# APK and stop before provisioning/launch; the next Play detects completion.
		SystemManager.platform.notify_install_started()
		_notify("Complete " + game.title + " in Android's installer, then choose Play again", false)
		return false
	if plugin.call("isPackageInstalled", package) != true:
		_notify("Android reported that the port APK was not installed", true)
		return false
	_record_android_install(game.port_id, package)
	game.has_local_copy = true
	FSM.delete_file(apk_path)
	catalog_updated.emit()
	return true


func _record_android_install(port_id: String, package: String) -> void:
	var state := _state_for(port_id)
	state["android_package"] = package
	_states[port_id] = state
	_save_states()


func provision_rom(game: GameResource, build: Dictionary) -> Dictionary:
	var out := {"ok": false, "input_paths": {}, "romm_ids": {}, "error": "", "needs_manual": false}
	if SystemManager.platform.is_android():
		# Android APKs usually ask for the ROM through SAF themselves. We stage
		# the verified ROM to shared storage and let the user pick it once.
		return await _provision_android_rom(game, build)
	var required := _required_inputs(build)
	if required.is_empty():
		out.ok = true
		return out
	for input in required:
		var iid := str(input.get("id", "game"))
		var override_path := str(_state_for(game.port_id).get("rom_override_path", ""))
		if override_path != "" and FSM.file_exists(override_path):
			var override_check: Dictionary = await _run_port_file_task(func(): return _verify_local_rom(FSM.resolve_native_path(override_path), input, game.port_entry))
			if not override_check.get("ok", false):
				out.error = "ROM override file is not compatible: " + str(override_check.get("error", ""))
				return out
			out.input_paths[iid] = FSM.resolve_native_path(override_path)
			out.romm_ids[iid] = 0
			continue
		var rom_info := _find_rom_candidate(input, game.port_entry)
		if rom_info.is_empty():
			out.error = "No compatible ROM in your RomM library for " + str(input.get("label", game.title))
			return out
		var fetched := await _fetch_and_verify_rom(rom_info, input, game.port_entry)
		if not fetched.get("ok", false):
			out.error = str(fetched.get("error", "ROM verification failed"))
			return out
		out.input_paths[iid] = fetched.get("path", "")
		out.romm_ids[iid] = int(rom_info.get("romm_id", 0))
	# Apply copy deliveries once every required input is provisioned.
	for iid in out.input_paths.keys():
		out.input_paths[iid] = FSM.resolve_native_path(str(out.input_paths[iid]))
	for delivery in build.get("rom_delivery", []):
		if str(delivery.get("via", "")) != "copy":
			continue
		var iid := str(delivery.get("input_id", ""))
		var src := str(out.input_paths.get(iid, ""))
		if src == "":
			continue
		var staged := _stage_copy_delivery(delivery, src, game.port_id, build)
		if staged != "":
			out.input_paths[iid] = staged
	# game_path config writes happen after copy delivery so paths are absolute.
	_apply_config_game_paths(build, out.input_paths)
	out.ok = true
	return out


func _provision_android_rom(game: GameResource, build: Dictionary) -> Dictionary:
	var out := {"ok": false, "input_paths": {}, "romm_ids": {}, "error": "", "needs_manual": false}
	var inputs: Array = build.get("match_inputs", build.get("inputs", []))
	var candidates: Array = []
	for input in inputs:
		if not (input is Dictionary) or bool(input.get("optional", false)):
			continue
		if str(input.get("role", "game")) in ["key", "dlc", "update", "other"]:
			continue
		candidates.append(input)
	if candidates.is_empty():
		out.ok = true
		return out
	for input in candidates:
		var iid := str(input.get("id", "game"))
		var rom_info := _find_rom_candidate(input, game.port_entry)
		if rom_info.is_empty():
			out.error = "No compatible ROM on your RomM server for " + game.title
			return out
		var fetched := await _fetch_and_verify_rom(rom_info, input, game.port_entry)
		if not fetched.get("ok", false):
			out.error = str(fetched.get("error", "ROM verification failed"))
			return out
		out.input_paths[iid] = fetched.get("path", "")
		out.romm_ids[iid] = int(rom_info.get("romm_id", 0))
	out.ok = true
	return out


func _matched_rom_info(rom: GameResource, source_name: String, match_kind: String) -> Dictionary:
	if source_name == "":
		source_name = rom.file_name
	var local_path := ""
	if rom.has_local_copy and source_name == rom.file_name:
		local_path = rom.file_path
	else:
		var root_setting = DataManager.get_setting("games_root_folder")
		var root := str(root_setting.value) if root_setting else ""
		if root != "":
			var candidate := FSM.join_paths(root, rom.platform_slug, source_name)
			if FSM.file_exists(candidate):
				local_path = candidate
	return {
		"romm_id": rom.romm_id,
		"file_name": source_name,
		"file_size": int(rom.file_size),
		"local_path": local_path,
		"match_kind": match_kind,
	}


func _find_rom_candidate(input: Dictionary, port: Dictionary) -> Dictionary:
	var match: Dictionary = input.get("match", {})
	var sha1s: Array = match.get("sha1", [])
	var sha256s: Array = match.get("sha256", [])
	var crc_entries: Array = match.get("crc32", [])
	var crc_values: Array = []
	for dump in crc_entries:
		if dump is Dictionary:
			crc_values.append(str(dump.get("value", "")))
	if not sha1s.is_empty() or not sha256s.is_empty() or not crc_values.is_empty():
		var rows: Array = DataManager.database.get_romm_rows_for_hashes(sha1s, crc_values, sha256s)
		for row in rows:
			var candidate := _candidate_from_hash_row(row)
			if PS.matches_input(input, candidate):
				var rid := int(row.get("romm_id", 0))
				var rom: GameResource = DataManager.get_game_by_id(rid)
				if rom != null:
					var source_name := str(row.get("source_name", rom.file_name))
					return _matched_rom_info(rom, source_name, "hash")
	var raw_igdb_id = port.get("igdb_id", 0)
	var igdb_id := int(raw_igdb_id) if raw_igdb_id != null else 0
	var slug := str(port.get("kyodai_platform", ""))
	if not _has_hash_requirement(input):
		for rid in _igdb_candidates(igdb_id, slug, str(port.get("game_title", port.get("name", "")))):
			var rom: GameResource = DataManager.get_game_by_id(rid)
			if rom == null:
				continue
			if PS.matches_input(input, _rom_id_candidate(rom, port)):
				return {"romm_id": rid, "file_name": rom.file_name, "file_size": int(rom.file_size), "local_path": rom.file_path if rom.has_local_copy else "", "match_kind": "header_id"}
	# Only extension-only inputs may fall back to IGDB+platform identity. Never
	# substitute a merely similar ROM after a declared hash/ID requirement failed.
	if _has_strict_requirement(input):
		return {}
	for rid in _igdb_candidates(igdb_id, slug, str(port.get("game_title", port.get("name", "")))):
		var rom: GameResource = DataManager.get_game_by_id(rid)
		if rom == null:
			continue
		var fname := str(rom.file_name).to_lower()
		var exts: Array = input.get("extensions", [])
		if exts.is_empty():
			return {"romm_id": rid, "file_name": rom.file_name, "file_size": int(rom.file_size), "local_path": rom.file_path if rom.has_local_copy else "", "match_kind": "igdb_extension"}
		for ext in exts:
			if fname.ends_with("." + str(ext).to_lower().lstrip(".")):
				return {"romm_id": rid, "file_name": rom.file_name, "file_size": int(rom.file_size), "local_path": rom.file_path if rom.has_local_copy else "", "match_kind": "igdb_extension"}
	return {}


func _fetch_and_verify_rom(rom_info: Dictionary, input: Dictionary, port: Dictionary) -> Dictionary:
	var port_id := str(port.get("id", ""))
	var file_name := str(rom_info.get("file_name", ""))
	var cache_dir := get_rom_cache_dir(port_id)
	FSM.make_dir_recursive(cache_dir)
	var local_path := cache_dir.path_join(file_name)
	var archive_ext := file_name.to_lower().get_extension()
	var is_archive := archive_ext in ["zip", "7z", "rar"]
	var existing_local := str(rom_info.get("local_path", ""))
	if not FSM.file_exists(local_path) and existing_local != "" and FSM.file_exists(existing_local):
		PS.link_or_copy(existing_local, local_path)
	if not FSM.file_exists(local_path):
		var done := await _download_romm_rom(int(rom_info.get("romm_id", 0)), file_name, local_path)
		if not done.get("ok", false):
			return {"ok": false, "error": str(done.get("error", "ROM download failed"))}
	var as_given := false
	var accepts_archive := false
	for ext in input.get("extensions", []):
		if str(ext).to_lower() in ["zip", "7z", "rar"]:
			accepts_archive = true
			break
	for delivery in port.get("selected_build", {}).get("rom_delivery", []):
		if str(delivery.get("input_id", "")) == str(input.get("id", "")):
			as_given = bool(delivery.get("as_given", false))
			break
	var container_verified := false
	if is_archive and _has_hash_requirement(input):
		var container_check: Dictionary = await _run_port_file_task(func(): return _verify_local_rom(local_path, input, port, false))
		container_verified = bool(container_check.get("ok", false))
		if container_verified and (as_given or accepts_archive):
			return {"ok": true, "path": local_path}
	if is_archive:
		var verify_dir := cache_dir.path_join("_verify_" + str(int(Time.get_ticks_msec())))
		FSM.make_dir_recursive(verify_dir)
		if not await _extract_archive_worker(local_path, verify_dir):
			FSM.delete_dir_recursive(verify_dir)
			return {"ok": false, "error": "Could not extract ROM archive for verification: " + file_name}
		var found: String = await _run_port_file_task(func(): return _find_matching_rom_in_tree(verify_dir, input, port))
		if as_given or accepts_archive:
			# Port reads archives directly; accept the original after proving either
			# the container itself or one of its inner dumps is compatible.
			FSM.delete_dir_recursive(verify_dir)
			if found != "" or container_verified or not _has_strict_requirement(input):
				return {"ok": true, "path": local_path}
			return {"ok": false, "error": "Archive does not contain the required dump for " + str(input.get("label", "this port"))}
		if found == "" and container_verified and not input.get("extensions", []).is_empty():
			# The exact container is verified, so its contents are known too. Select
			# the declared inner file type even when RomM hashed the container.
			var extension_input := input.duplicate(true)
			extension_input["match"] = {}
			found = await _run_port_file_task(func(): return _find_matching_rom_in_tree(verify_dir, extension_input, port))
		if found == "":
			FSM.delete_dir_recursive(verify_dir)
			return {"ok": false, "error": "Archive does not contain the required dump for " + str(input.get("label", "this port"))}
		# `found` lives below verify_dir. Stage it before removing the temporary
		# extraction tree; deleting first made every archived ROM fail provisioning.
		var result := {"ok": false, "error": "Could not stage extracted ROM from archive"}
		if str(port.get("kyodai_platform", "")) == "n64":
			var staged := cache_dir.path_join(found.get_file().get_basename() + ".z64")
			var sha: String = await _run_port_file_task(func(): return PS.stage_n64_normalized_copy(found, staged))
			if sha != "":
				result = {"ok": true, "path": staged}
			else:
				result["error"] = "Could not normalize extracted N64 ROM to .z64"
		else:
			var staged := cache_dir.path_join(found.get_file())
			if PS.link_or_copy(found, staged):
				result = {"ok": true, "path": staged}
		FSM.delete_dir_recursive(verify_dir)
		return result
	# Loose ROM: normalize N64 to big-endian .z64, then verify SHA-1/CRC/ID.
	if str(port.get("kyodai_platform", "")) == "n64":
		# Keep the normalized artifact in a separate directory. For an already
		# lowercase .z64, cache_dir/<basename>.z64 was identical to the source,
		# which the non-mutating normalizer correctly refuses to overwrite.
		var staged := cache_dir.path_join("normalized").path_join(file_name.get_basename() + ".z64")
		var sha: String = await _run_port_file_task(func(): return PS.stage_n64_normalized_copy(local_path, staged))
		if sha == "":
			return {"ok": false, "error": "Could not normalize N64 ROM to .z64: " + file_name}
		local_path = staged
	var verified: Dictionary = await _run_port_file_task(func(): return _verify_local_rom(local_path, input, port))
	if not verified.get("ok", false):
		return {"ok": false, "error": str(verified.get("error", "ROM verification failed"))}
	return {"ok": true, "path": local_path}


func _has_hash_requirement(input: Dictionary) -> bool:
	var match: Dictionary = input.get("match", {})
	for key in ["sha1", "sha256", "crc32"]:
		var value = match.get(key)
		if (value is Array and not value.is_empty()) or (value is String and value != ""):
			return true
	return false


func _has_strict_requirement(input: Dictionary) -> bool:
	if _has_hash_requirement(input):
		return true
	var match: Dictionary = input.get("match", {})
	for key in ["ids", "iso9660"]:
		var value = match.get(key)
		if (value is Array and not value.is_empty()) or (value is String and value != ""):
			return true
	var n64_id = match.get("n64_id", "")
	return n64_id != null and str(n64_id) != ""


func _verify_local_rom(path: String, input: Dictionary, port: Dictionary, normalize_n64: bool = true) -> Dictionary:
	var match: Dictionary = input.get("match", {})
	var sha1s: Array = match.get("sha1", [])
	if not sha1s.is_empty():
		var expected := sha1s.map(func(h): return str(h).to_lower())
		var actual := PS.sha1_of_normalized_n64_file(path) if normalize_n64 and str(port.get("kyodai_platform", "")) == "n64" else PS.sha1_of_file(path)
		if actual.to_lower() in expected:
			return {"ok": true}
		return {"ok": false, "error": "ROM SHA-1 does not match the required dump (got " + actual + ")"}
	var sha256s: Array = match.get("sha256", [])
	if not sha256s.is_empty():
		var expected := sha256s.map(func(h): return str(h).to_lower())
		var actual := PS.sha256_of_file(path)
		if actual.to_lower() in expected:
			return {"ok": true}
		return {"ok": false, "error": "ROM SHA-256 does not match the required dump"}
	var crc_entries: Array = match.get("crc32", [])
	if not crc_entries.is_empty():
		var crc := PS.crc32_of_file(path)
		var size := PS.file_length(path)
		for dump in crc_entries:
			if not (dump is Dictionary):
				continue
			if str(dump.get("value", "")).to_lower() != crc:
				continue
			var expected_size := int(dump.get("size", 0))
			if expected_size == 0 or expected_size == size:
				return {"ok": true}
		return {"ok": false, "error": "ROM CRC32/size does not match the required dump"}
	var ids: Array = match.get("ids", [])
	var raw_n64_id = match.get("n64_id", "")
	var n64_id := "" if raw_n64_id == null else str(raw_n64_id)
	if not ids.is_empty() or n64_id != "":
		var required := ids.duplicate()
		if n64_id != "":
			required.append(n64_id)
		var found_ids := _read_header_ids(path, port)
		if found_ids.is_empty():
			return {"ok": false, "error": "Could not verify cartridge/disc IDs for " + str(input.get("label", "this port"))}
		if not PS.matches_ids(required, found_ids):
			return {"ok": false, "error": "ROM is a different game than this port expects (id check failed)"}
	var raw_iso = match.get("iso9660", "")
	var iso := "" if raw_iso == null else str(raw_iso)
	if iso != "":
		var found_ids := _read_header_ids(path, port)
		if not PS.matches_iso9660(iso, found_ids):
			return {"ok": false, "error": "ROM disc serial does not match this port's required dump"}
	if not _has_strict_requirement(input):
		var file_name := path.to_lower()
		var extensions: Array = input.get("extensions", [])
		if not extensions.is_empty():
			var extension_ok := false
			for ext in extensions:
				if file_name.ends_with("." + str(ext).to_lower().lstrip(".")):
					extension_ok = true
					break
			if not extension_ok:
				return {"ok": false, "error": "Selected file does not have a supported extension: " + str(extensions)}
	return {"ok": true}


func _read_header_ids(path: String, port: Dictionary) -> Array:
	var ids: Array = []
	var slug := str(port.get("kyodai_platform", ""))
	match slug:
		"n64":
			var code := PS.read_n64_game_code(path)
			if code != "":
				ids.append(code)
		"ngc", "wii":
			var f := FileAccess.open(path, FileAccess.READ)
			if f:
				var data := f.get_buffer(6)
				f.close()
				var id := ""
				for b in data:
					if b == 0:
						continue
					id += String.chr(b)
				if id.length() >= 4:
					ids.append(id.to_upper())
		"psx", "ps2", "psp", "xbox", "xbox360", "saturn", "dc":
			ids.append_array(_scan_serial_strings(path))
	return ids


func _scan_serial_strings(path: String) -> Array:
	var out: Array = []
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null:
		return out
	var data := f.get_buffer(2 * 1024 * 1024)
	f.close()
	var text := data.get_string_from_utf8()
	for prefix in ["SLUS", "SLES", "SCUS", "SCES", "SLPM", "SCPM", "BLUS", "BLES", "BCUS", "BCES"]:
		var idx := text.find(prefix)
		if idx < 0:
			continue
		var serial := ""
		for i in range(idx, mini(idx + 16, text.length())):
			var ch := text[i]
			if (ch >= "A" and ch <= "Z") or (ch >= "a" and ch <= "z") or (ch >= "0" and ch <= "9") or ch in ["_", ".", "-"]:
				serial += ch
			else:
				break
		if serial.length() >= 8 and not out.has(serial):
			out.append(serial)
	return out


func _find_matching_rom_in_tree(dir_path: String, input: Dictionary, port: Dictionary) -> String:
	var dir := DirAccess.open(dir_path)
	if dir == null:
		return ""
	dir.list_dir_begin()
	var file_name := dir.get_next()
	while file_name != "":
		if file_name == "." or file_name == ".." or file_name == "__MACOSX":
			file_name = dir.get_next()
			continue
		var full := dir_path.path_join(file_name)
		if dir.current_is_dir():
			var found := _find_matching_rom_in_tree(full, input, port)
			if found != "":
				dir.list_dir_end()
				return found
		else:
			var match: Dictionary = input.get("match", {})
			var candidate := {
				"size": PS.file_length(full),
				"ids": [],
				"file_name": file_name.to_lower(),
			}
			var sha1s: Array = match.get("sha1", [])
			var sha256s: Array = match.get("sha256", [])
			var crc_dumps: Array = match.get("crc32", [])
			if not sha1s.is_empty():
				candidate["sha1"] = PS.sha1_of_normalized_n64_file(full) if str(port.get("kyodai_platform", "")) == "n64" else PS.sha1_of_file(full)
			elif not sha256s.is_empty():
				candidate["sha256"] = PS.sha256_of_file(full)
			elif not crc_dumps.is_empty():
				candidate["crc32"] = PS.crc32_of_file(full)
			else:
				candidate["ids"] = _read_header_ids(full, port)
			if PS.matches_input(input, candidate):
				dir.list_dir_end()
				return full
		file_name = dir.get_next()
	dir.list_dir_end()
	return ""


func _stage_copy_delivery(delivery: Dictionary, src_path: String, port_id: String, build: Dictionary) -> String:
	var base := str(delivery.get("base", "port_dir"))
	var base_dir := get_port_install_dir(port_id)
	match base:
		"port_data": base_dir = base_dir.path_join("port_data")
		"port_config": base_dir = base_dir.path_join("port_config")
		"port_localdata": base_dir = base_dir.path_join("port_localdata")
		"port_dir": pass
	var rel := str(delivery.get("path", ""))
	if rel == "" or rel.begins_with("/") or rel.contains(".."):
		return ""
	var target := base_dir.path_join(rel)
	FSM.make_dir_recursive(target.get_base_dir())
	var exe_dir := _resolved_exe_for_install(get_port_install_dir(port_id), build).get_base_dir()
	if exe_dir != "" and exe_dir != target.get_base_dir():
		var mirror := exe_dir.path_join(rel)
		FSM.make_dir_recursive(mirror.get_base_dir())
		PS.link_or_copy(src_path, mirror)
	if PS.link_or_copy(src_path, target):
		return target
	return ""


func _resolve_port_path(value: Variant, port_id: String) -> String:
	if value == null:
		return ""
	var install_dir := get_port_install_dir(port_id)
	var out := str(value)
	var replacements := {
		"{port_dir}": install_dir,
		"{install}": install_dir,
		"{port_data}": install_dir.path_join("port_data"),
		"{data}": install_dir.path_join("port_data"),
		"{port_config}": install_dir.path_join("port_config"),
		"{config}": install_dir.path_join("port_config"),
		"{appdata}": install_dir.path_join("port_config"),
		"{port_localdata}": install_dir.path_join("port_localdata"),
		"{local}": install_dir.path_join("port_localdata"),
		# Never redirect a port into the user's real home/documents folders.
		"{home}": install_dir.path_join("port_localdata").path_join("home"),
		"{documents}": install_dir.path_join("port_localdata").path_join("documents"),
	}
	for key in replacements:
		out = out.replace(key, str(replacements[key]))
	return out


func _apply_config_game_paths(build: Dictionary, input_paths: Dictionary) -> void:
	var port_id := str(build.get("_port_id", ""))
	for delivery in build.get("rom_delivery", []):
		if str(delivery.get("via", "")) != "config":
			continue
		var input_id := str(delivery.get("input_id", ""))
		var rom_path := str(input_paths.get(input_id, ""))
		if rom_path == "":
			continue
		var config_id := str(delivery.get("config_id", ""))
		var matched := false
		for cfg in build.get("pre_launch_config", []):
			if not (cfg is Dictionary) or (config_id != "" and str(cfg.get("id", "")) != config_id):
				continue
			var raw_key = delivery.get("game_path", cfg.get("game_path", ""))
			var key_path := "" if raw_key == null else str(raw_key)
			if key_path == "":
				continue
			var effective: Dictionary = cfg.duplicate(true)
			effective["_port_id"] = port_id
			if delivery.get("files") is Array:
				effective["files"] = delivery.get("files", [])
			var target := _first_config_file(effective)
			if target != "":
				_write_config_value(target, str(delivery.get("format", cfg.get("format", "ini"))), key_path, rom_path)
				matched = true
		# Self-contained deliveries may carry their own config plan without a
		# matching pre_launch_config entry.
		if not matched and delivery.get("files") is Array:
			var raw_key = delivery.get("game_path", "")
			var key_path := "" if raw_key == null else str(raw_key)
			var effective: Dictionary = delivery.duplicate(true)
			effective["_port_id"] = port_id
			var target := _first_config_file(effective)
			if target != "" and key_path != "":
				_write_config_value(target, str(delivery.get("format", "ini")), key_path, rom_path)


func _write_config_value(path: String, format: String, key_path: String, value: Variant) -> void:
	if path == "" or key_path == "":
		return
	FSM.make_dir_recursive(path.get_base_dir())
	if format == "json":
		var text := FSM.read_file(path)
		var data = JSON.parse_string(text) if text.strip_edges() != "" else {}
		if not (data is Dictionary):
			data = {}
		var parts := key_path.split(".")
		var node: Dictionary = data
		for i in range(parts.size() - 1):
			var part := str(parts[i])
			if not (node.get(part) is Dictionary):
				node[part] = {}
			node = node[part]
		node[parts[parts.size() - 1]] = value
		FSM.write_file(path, JSON.stringify(data, "\t"))
		return
	var section := ""
	var key := key_path
	if key_path.contains("."):
		section = key_path.get_slice(".", 0)
		key = ".".join(key_path.split(".").slice(1))
	var lines := FSM.read_file(path).split("\n")
	var out: Array = []
	var in_section := section == ""
	var wrote := false
	for line in lines:
		var trimmed := line.strip_edges()
		if trimmed.begins_with("[") and trimmed.ends_with("]"):
			in_section = section == "" or trimmed == "[" + section + "]"
		if in_section and not trimmed.begins_with("#") and trimmed.get_slice("=", 0).strip_edges() == key:
			out.append(key + " = " + _toml_format(value) if format == "toml" else key + "=" + str(value))
			wrote = true
		else:
			out.append(line)
	if not wrote:
		if section != "" and not out.has("[" + section + "]"):
			out.append("[" + section + "]")
		out.append(key + " = " + _toml_format(value) if format == "toml" else key + "=" + str(value))
	FSM.write_file(path, "\n".join(out))


func _toml_format(value: Variant) -> String:
	match typeof(value):
		TYPE_BOOL:
			return "true" if value else "false"
		TYPE_INT, TYPE_FLOAT:
			return str(value)
		TYPE_STRING:
			return _toml_quote(value)
		_:
			return JSON.stringify(value)


func _toml_quote(value: String) -> String:
	return "\"" + value.replace("\\", "\\\\").replace("\"", "\\\"") + "\""


func _apply_prelaunch_config(build: Dictionary) -> void:
	for cfg in build.get("pre_launch_config", []):
		if not (cfg is Dictionary):
			continue
		cfg["_port_id"] = build.get("_port_id", "")
		var target := _first_config_file(cfg)
		if target == "":
			continue
		var existed := FSM.file_exists(target)
		for mode in ["new", "ensure", "always"]:
			var values = cfg.get(mode, {})
			if not (values is Dictionary):
				continue
			for config_key in values:
				if mode == "new" and existed:
					continue
				if mode == "ensure" and _config_value_present(target, str(cfg.get("format", "ini")), str(config_key)):
					continue
				_write_config_value(target, str(cfg.get("format", "ini")), str(config_key), values[config_key])


func _config_value_present(path: String, format: String, key_path: String) -> bool:
	var text := FSM.read_file(path)
	if text == "":
		return false
	if format == "json":
		var data = JSON.parse_string(text)
		if not (data is Dictionary):
			return false
		var node: Dictionary = data
		var parts := key_path.split(".")
		for i in range(parts.size()):
			var part := str(parts[i])
			if not node.has(part):
				return false
			if i == parts.size() - 1:
				return node[part] != null and str(node[part]) != ""
			if not (node[part] is Dictionary):
				return false
			node = node[part]
		return false
	var section := ""
	var key := key_path
	if key_path.contains("."):
		section = key_path.get_slice(".", 0)
		key = ".".join(key_path.split(".").slice(1))
	var in_section := section == ""
	for line in text.split("\n"):
		var trimmed := line.strip_edges()
		if trimmed.begins_with("[") and trimmed.ends_with("]"):
			in_section = section == "" or trimmed == "[" + section + "]"
		if in_section and trimmed.get_slice("=", 0).strip_edges() == key and trimmed.contains("="):
			var value := trimmed.get_slice("=", 1).strip_edges().trim_prefix("\"").trim_suffix("\"")
			return value != ""
	return false


func _first_config_file(cfg: Dictionary) -> String:
	var files: Array = cfg.get("files", [])
	var fallback := ""
	for f in files:
		if not (f is Dictionary):
			continue
		var raw_condition = f.get("if", "")
		var condition := _resolve_port_path(raw_condition, str(cfg.get("_port_id", "")))
		if condition != "" and not FSM.file_exists(condition) and not FSM.dir_exists(condition):
			continue
		var path := _resolve_port_path(f.get("path", ""), str(cfg.get("_port_id", "")))
		if path == "":
			continue
		if FSM.file_exists(path):
			return path
		if fallback == "":
			fallback = path
	return fallback


func _missing_required_prepare_inputs(build: Dictionary, prep: Dictionary, input_paths: Dictionary) -> Array[String]:
	var missing: Array[String] = []
	var raw_args: Array = prep.get("args", [])
	for input in build.get("inputs", []):
		if not (input is Dictionary) or bool(input.get("optional", false)):
			continue
		var iid := str(input.get("id", "game"))
		if input_paths.has(iid):
			continue
		var marker := "{input:" + iid + "}"
		for arg in raw_args:
			if str(arg).contains(marker):
				missing.append(iid)
				break
	return missing


func _resolve_prepare_executable(build: Dictionary, prep: Dictionary, install_dir: String) -> String:
	var programs: Array = prep.get("programs", [])
	var exe := PS.resolve_executable_candidates(programs, install_dir)
	if exe != "":
		return exe
	# AppImage installation extracts the payload and deletes the original
	# .AppImage. If the upstream prepare profile names that original file, run
	# the same native payload through the extracted executable instead.
	if str(build.get("install", {}).get("format", "")) != "appimage":
		return ""
	for program in programs:
		if str(program).to_lower().ends_with(".appimage"):
			return _resolved_exe_for_install(install_dir, build)
	return ""


func _run_prepare(build: Dictionary, input_paths: Dictionary) -> bool:
	var prep_value = build.get("prepare", {})
	if not (prep_value is Dictionary) or prep_value.is_empty():
		return true
	var prep: Dictionary = prep_value
	var missing_required := _missing_required_prepare_inputs(build, prep, input_paths)
	if not missing_required.is_empty():
		if str(build.get("setup_tier", "")) == "guided":
			# Guided setup hosts (for example MK8-online) validate updates, keys,
			# BIOS, and other inputs in their native launcher UI. Do not run a
			# partial headless prepare with those required arguments removed.
			return true
		_notify("Cannot run automatic port setup; missing required inputs: " + ", ".join(missing_required), true)
		return false
	var port_id := str(build.get("_port_id", ""))
	var install_dir := get_port_install_dir(port_id)
	var native_install_dir := FSM.resolve_native_path(install_dir)
	var markers: Array = prep.get("done", [])
	var state := _state_for(port_id)
	var release_tag := str(build.get("release_tag", ""))
	var prepared_for_release := bool(build.get("requires_prepare", false)) and release_tag != "" and str(state.get("prepared_release_tag", "")) == release_tag
	var missing := markers.is_empty() and not prepared_for_release
	for marker in markers:
		var path := _resolve_port_path(marker, port_id)
		if not FSM.file_exists(path):
			missing = true
			break
	if not missing and (not bool(build.get("requires_prepare", false)) or str(state.get("prepared_release_tag", "")) == release_tag):
		return true

	var exe := FSM.resolve_native_path(_resolve_prepare_executable(build, prep, install_dir))
	if exe == "":
		_notify("Prepare program not found in port folder", true)
		return false
	var args: Array = []
	for raw in prep.get("args", []):
		var arg := _resolve_port_path(raw, port_id)
		var game_fallback := str(input_paths.get("game", install_dir.path_join("port_data").path_join("game")))
		arg = arg.replace("{game}", game_fallback)
		for iid in input_paths:
			arg = arg.replace("{input:" + str(iid) + "}", str(input_paths[iid]))
		# Prepare programs are native processes, not Godot paths.
		arg = arg.replace(install_dir, native_install_dir)
		args.append(arg)
	args = PS.strip_unresolved_optional_args(args, input_paths.keys())

	var env := {
		"RECOMPLAUNCHER": "1",
		"RECOMPLAUNCHER_DATA": native_install_dir.path_join("port_data"),
		"RECOMPLAUNCHER_MODE": "bigpicture",
	}
	var manifest_env = prep.get("env", {})
	if manifest_env is Dictionary:
		var name_regex := RegEx.new()
		name_regex.compile("^[A-Za-z_][A-Za-z0-9_]*$")
		for key in manifest_env:
			var name := str(key)
			if name in ["PATH", "HOME", "LD_PRELOAD", "LD_LIBRARY_PATH", "PYTHONPATH"] or name.begins_with("RECOMPLAUNCHER_"):
				continue
			if name_regex.search(name) == null:
				continue
			var value := _resolve_port_path(manifest_env[key], port_id)
			for iid in input_paths:
				value = value.replace("{input:" + str(iid) + "}", str(input_paths[iid]))
			env[name] = value.replace(install_dir, native_install_dir)

	var command := exe
	var command_args := args
	if SystemManager.platform.is_windows():
		var ps := "Set-Location -LiteralPath " + _psq(exe.get_base_dir()) + "; "
		for key in env:
			ps += "$env:" + str(key) + "=" + _psq(str(env[key])) + "; "
		ps += "& " + _psq(exe)
		for arg in args:
			ps += " " + _psq(str(arg))
		ps += "; exit $LASTEXITCODE"
		command = "powershell"
		command_args = ["-NoProfile", "-Command", ps]
	else:
		var shell := "cd " + _shq(exe.get_base_dir()) + " && exec env"
		for key in env:
			shell += " " + str(key) + "=" + _shq(str(env[key]))
		shell += " " + _shq(exe)
		for arg in args:
			shell += " " + _shq(str(arg))
		command = "sh"
		command_args = ["-c", shell]

	var label := str(prep.get("label", "Preparing port files"))
	if label != "":
		_notify(label, false)
	var done := {"finished": false, "exit_code": -1, "output": []}
	MemorySubManager.queue_os_execute(command, command_args, func(result):
		done["finished"] = true
		done["exit_code"] = int(result.get("exit_code", -1))
		done["output"] = result.get("output", [])
	)
	while not done.finished:
		await get_tree().process_frame
	if int(done.exit_code) != 0:
		_notify("Port setup step failed (exit " + str(done.exit_code) + "): " + str(done.output), true)
		return false
	for marker in markers:
		var path := _resolve_port_path(marker, port_id)
		if not FSM.file_exists(path):
			_notify("Port setup step did not finish (missing " + path.get_file() + ")", true)
			return false
	state["prepared_release_tag"] = release_tag
	_states[port_id] = state
	_save_states()
	return true


func _psq(value: String) -> String:
	return "'" + value.replace("'", "''") + "'"


func _backup_port_saves(port_id: String) -> void:
	var install_dir := get_port_install_dir(port_id)
	var backup_root := "user://backups/ports/" + port_id + "/" + str(int(Time.get_unix_time_from_system()))
	var save_exts := [".srm", ".sra", ".eep", ".fla", ".sav", ".save", ".json", ".ini", ".toml", ".cfg"]
	var files := _collect_files_with_ext(install_dir, save_exts, 6)
	for f in files:
		var rel: String = f.trim_prefix(install_dir).trim_prefix("/")
		var dst := backup_root.path_join(rel)
		FSM.make_dir_recursive(dst.get_base_dir())
		FSM.copy_file(f, dst)


func _collect_files_with_ext(root: String, exts: Array, max_depth: int) -> Array:
	var out: Array = []
	var dir := DirAccess.open(root)
	if dir == null:
		return out
	dir.list_dir_begin()
	var name := dir.get_next()
	while name != "":
		if name == "." or name == ".." or name == "__MACOSX":
			name = dir.get_next()
			continue
		var full := root.path_join(name)
		if dir.current_is_dir() and max_depth > 0:
			out.append_array(_collect_files_with_ext(full, exts, max_depth - 1))
		elif not dir.current_is_dir():
			var ext := "." + name.to_lower().get_extension()
			if ext in exts:
				out.append(full)
		name = dir.get_next()
	dir.list_dir_end()
	return out


func _on_download_completed(item_id: String, success: bool, message: String) -> void:
	if not _download_waiters.has(item_id):
		return
	var done: Dictionary = _download_waiters[item_id]
	done["finished"] = true
	done["ok"] = success
	done["error"] = message
	_download_waiters.erase(item_id)


func _download_url(url: String, destination: String, display_name: String) -> Dictionary:
	var item_id: String = SystemManager.download.queue_download(url, destination, "port_binary", display_name, false, "", null, {}, 0, true, false, 0, false)
	if item_id == "":
		if FSM.file_exists(destination):
			return {"ok": true}
		return {"ok": false, "error": "Could not queue download (duplicate or rejected URL)"}
	var done := {"finished": false, "ok": false, "error": ""}
	_download_waiters[item_id] = done
	while not done.finished:
		await get_tree().process_frame
	return done


func _download_romm_rom(romm_id: int, file_name: String, destination: String) -> Dictionary:
	if romm_id <= 0:
		return {"ok": false, "error": "Invalid RomM ROM id"}
	var url: String = SystemManager.network.get_romm_download_url(romm_id, file_name)
	return await _download_url(url, destination, "Port ROM: " + file_name.get_file())


# ============================================================================
# Launch orchestration
# ============================================================================

func _confirm_auto_rom(game: GameResource) -> bool:
	var result := {"done": false, "accepted": false}
	var on_accept := func():
		result["accepted"] = true
		result["done"] = true
	var on_finish := func():
		result["done"] = true
	UIManager.show_confirm(
		"Confirm ROM for " + game.title,
		"Kyodai found a ROM for this game and platform with the required file type, but this port does not declare a checksum for it. Use that ROM for automatic setup? You can choose a different ROM later from the port's context menu.",
		on_accept,
		on_finish,
		on_finish,
		{"cancel_text": "Cancel", "accept_text": "Use ROM & Play"}
	)
	while not bool(result.get("done", false)):
		await get_tree().process_frame
	return bool(result.get("accepted", false))


func launch_game(game: GameResource, focus_index: int = -1) -> bool:
	if game == null:
		return false
	var build: Dictionary = game.port_entry.get("selected_build", select_build(game.port_entry))
	if build.is_empty():
		_notify("No build of " + game.title + " for this OS/architecture", true)
		return false
	if str(build.get("setup_tier", "")) == "auto_confirm":
		var release_tag := str(build.get("release_tag", ""))
		if str(_state_for(game.port_id).get("auto_confirm_release", "")) != release_tag:
			if not await _confirm_auto_rom(game):
				return false
			var state := _state_for(game.port_id)
			state["auto_confirm_release"] = release_tag
			_states[game.port_id] = state
			_save_states()
	build["_port_id"] = game.port_id
	var installed := await install_port(game, false, true)
	if not installed:
		return false
	_apply_prelaunch_config(build)
	var provision := await provision_rom(game, build)
	if not provision.get("ok", false):
		_notify(provision.get("error", "Could not provision ROM for " + game.title), true)
		return false
	var prep_ok := await _run_prepare(build, provision.get("input_paths", {}))
	if not prep_ok:
		return false
	_apply_prelaunch_config(build)
	await DataManager.auto_download_port_saves(game)
	if not await launch_manager.prepare_port_launch(game, focus_index):
		return false
	if SystemManager.platform.is_android():
		return await _launch_android_port(game, build, provision)
	return await _launch_desktop_port(game, build, provision)


func _launch_desktop_port(game: GameResource, build: Dictionary, provision: Dictionary) -> bool:
	var install_dir := get_port_install_dir(game.port_id)
	var native_install_dir := FSM.resolve_native_path(install_dir)
	var exe := FSM.resolve_native_path(_resolved_exe_for_install(install_dir, build))
	if exe == "":
		_notify("Could not find executable for " + game.title, true)
		return false
	var provision_native := provision.duplicate(true)
	provision_native["input_paths"] = {}
	for iid in provision.get("input_paths", {}):
		provision_native.input_paths[iid] = FSM.resolve_native_path(str(provision.input_paths[iid]))
	var raw_args: Array = PS.build_launch_args(build, provision_native, native_install_dir, exe)
	if raw_args.is_empty():
		_notify("Could not build launch arguments for " + game.title, true)
		return false
	var args: Array[String] = []
	for arg in raw_args:
		args.append(str(arg))
	var intent := LaunchIntent.new()
	intent.game = game
	intent.emulator_id = "port_" + game.port_id
	intent.emulator_name = game.title
	var port_platform := str(game.port_entry.get("kyodai_platform", ""))
	intent.platform_slug = game.platform_slug if port_platform == "" else port_platform
	intent.launch_args = args
	var wd := str(build.get("working_directory", "{exe_dir}"))
	wd = wd.replace("{exe_dir}", exe.get_base_dir())
	wd = wd.replace("{port_dir}", native_install_dir)
	wd = wd.replace("{port_data}", native_install_dir.path_join("port_data"))
	wd = wd.replace("{port_config}", native_install_dir.path_join("port_config"))
	wd = wd.replace("{port_localdata}", native_install_dir.path_join("port_localdata"))
	intent.working_directory = FSM.resolve_native_path(wd)
	var env: Dictionary = build.get("environment", {}).duplicate()
	for key in env:
		if str(key) in ["PATH", "HOME", "LD_PRELOAD", "LD_LIBRARY_PATH", "PYTHONPATH"] or str(key).begins_with("RECOMPLAUNCHER_DATA"):
			continue
		var val := str(env[key])
		val = val.replace("{install}", native_install_dir)
		val = val.replace("{data}", native_install_dir.path_join("port_data"))
		val = val.replace("{port_dir}", native_install_dir)
		val = val.replace("{port_data}", native_install_dir.path_join("port_data"))
		val = val.replace("{port_config}", native_install_dir.path_join("port_config"))
		val = val.replace("{config}", native_install_dir.path_join("port_config"))
		val = val.replace("{port_localdata}", native_install_dir.path_join("port_localdata"))
		val = val.replace("{local}", native_install_dir.path_join("port_localdata"))
		val = val.replace("{exe}", exe)
		for iid in provision_native.get("input_paths", {}):
			val = val.replace("{input:" + str(iid) + "}", str(provision_native.input_paths[iid]))
		intent.environment[str(key)] = val
	for delivery in build.get("rom_delivery", []):
		if str(delivery.get("via", "")) != "env":
			continue
		var input_id := str(delivery.get("input_id", ""))
		var variable_name := str(delivery.get("name", ""))
		if variable_name != "" and provision_native.input_paths.has(input_id):
			intent.environment[variable_name] = str(provision_native.input_paths[input_id])
	intent.environment["RECOMPLAUNCHER"] = "1"
	intent.environment["RECOMPLAUNCHER_DATA"] = FSM.resolve_native_path(install_dir.path_join("port_data"))
	intent.environment["RECOMPLAUNCHER_MODE"] = "bigpicture"
	# rom_path is used for LaunchIntent validity + process-exit heuristics.
	var rom_path := ""
	for p in provision.get("input_paths", {}).values():
		rom_path = FSM.resolve_native_path(str(p))
		break
	if rom_path == "":
		rom_path = FSM.resolve_native_path(get_rom_cache_dir(game.port_id)) if FSM.dir_exists(get_rom_cache_dir(game.port_id)) else FSM.resolve_native_path(install_dir)
	intent.rom_path = rom_path
	var pid: int = await launch_manager.process._create_desktop_process(intent)
	if pid <= 0:
		_notify("Failed to launch " + game.title, true)
		if launch_manager.launch_failed_hook.is_valid():
			launch_manager.launch_failed_hook.call()
		return false
	launch_manager.process.enter_background_state(pid, game, intent)
	launch_manager._update_last_played(game)
	return true


func _launch_android_port(game: GameResource, build: Dictionary, provision: Dictionary) -> bool:
	var raw_package = build.get("package", "")
	var package := "" if raw_package == null else str(raw_package)
	if package == "":
		_notify("No Android package name recorded for this port", true)
		return false
	if not Engine.has_singleton("KyodaiBridge"):
		_notify("KyodaiBridge is not available on this device", true)
		return false
	var plugin = Engine.get_singleton("KyodaiBridge")
	if not provision.get("input_paths", {}).is_empty() and not bool(_state_for(game.port_id).get("rom_handoff_prompted", false)):
		_notify("ROM downloaded and verified — select it in the port's file picker", false)
		var state := _state_for(game.port_id)
		state["rom_handoff_prompted"] = true
		_states[game.port_id] = state
		_save_states()
	var launched: bool = plugin.call("launchAppByPackageName", package)
	if not launched:
		_notify("Could not open " + game.title + " (is the APK installed?)", true)
		if launch_manager.launch_failed_hook.is_valid():
			launch_manager.launch_failed_hook.call()
		return false
	launch_manager.process.enter_background_state_android(game, package)
	launch_manager._update_last_played(game)
	return true


func _state_for(port_id: String) -> Dictionary:
	return _states.get(port_id, {}).duplicate(true)


func _load_states() -> void:
	var setting = DataManager.get_setting("port_states")
	_states = setting.value.duplicate(true) if setting and setting.value is Dictionary else {}


func _save_states() -> void:
	var setting = DataManager.get_setting("port_states")
	if not setting:
		return
	DataManager.set_setting(_states.duplicate(true), setting)
	DataManager.save_settings()


func _notify(message: String, is_error: bool = false) -> void:
	SystemManager.notifications.show_notification(message, SystemManager.notifications.Type.ERROR if is_error else SystemManager.notifications.Type.INFO)
