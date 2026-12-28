class_name PortSaveSubManager
extends Manager

## Position-indexed save sync for native ports. Upstream save entries are
## packaged independently (port-00.zip, port-01.zip, ...), so path migrations
## restore by position rather than by a hardcoded filename. The real RomM romm_id
## and a layout-derived emulator tag are used; ports never enter games.

const FSM := preload("res://managers/system_manager/filesystem_sub_manager.gd")
const ContentHash := preload("res://utils/sync/content_hash.gd")
const Gavel := preload("res://utils/sync/gavel.gd")
const SLOT_DEFAULT := "default"
const MAX_SAVE_BYTES := 64 * 1024 * 1024
const ROM_OR_BINARY_EXTS := [
	"z64", "n64", "v64", "sfc", "smc", "iso", "rvz", "gcm", "cso", "nsp", "xci",
	"nes", "gba", "gbc", "gb", "3ds", "cci", "cxi", "chd", "exe", "dll", "so",
	"dylib", "appimage", "apk", "zip", "7z", "rar", "tar", "gz", "xz", "zst",
]

var data_manager: Node


func _ready() -> void:
	data_manager = get_parent()


func has_save_layout(game: GameResource) -> bool:
	return LaunchManager.ports.has_save_profile(game)


func get_save_sync_status_text(game: GameResource) -> String:
	var profile: Dictionary = LaunchManager.ports.get_save_profile(game)
	if profile.is_empty():
		return "Save layout unknown"
	var latest := ""
	for record in data_manager.get_save_sync_records(int(profile.romm_id), str(profile.emulator_id)):
		var timestamp := str(record.get("last_synced_at", ""))
		if timestamp > latest:
			latest = timestamp
	return "Last synced: " + latest if latest != "" else "Sync saves available"


func sync_port_saves(game: GameResource, callback: Callable = Callable()) -> void:
	var profile: Dictionary = LaunchManager.ports.get_save_profile(game)
	if profile.is_empty():
		if callback.is_valid():
			callback.call(false, "No verified save layout for this port")
		return
	var result: Dictionary = await _run_sync_once(game, profile, true)
	if callback.is_valid():
		callback.call(result.get("success", false), str(result.get("message", "")))


func auto_upload_port_saves(game: GameResource) -> void:
	if not bool(data_manager.get_setting("save_sync_auto").value):
		return
	var result: Dictionary = await _run_sync_once(game, profile_or_empty(game), true)
	if not bool(result.get("success", true)):
		push_warning("[PortSaveSubManager] " + str(result.get("message", "Save upload failed")))


func auto_download_port_saves(game: GameResource, on_complete: Callable = Callable()) -> void:
	if not bool(data_manager.get_setting("save_sync_auto").value):
		if on_complete.is_valid():
			on_complete.call()
		return
	var profile := profile_or_empty(game)
	if profile.is_empty():
		if on_complete.is_valid():
			on_complete.call()
		return
	var result: Dictionary = await _run_sync_once(game, profile, false)
	if on_complete.is_valid():
		on_complete.call()


func profile_or_empty(game: GameResource) -> Dictionary:
	return LaunchManager.ports.get_save_profile(game) if game else {}


func _device_id() -> String:
	var state := {"done": false, "id": "", "error": ""}
	data_manager.game_save._ensure_device_registered(func(success: bool, error: String):
		state["done"] = true
		state["id"] = data_manager.get_romm_device_id() if success else ""
		state["error"] = error
	)
	while not bool(state.get("done", false)):
		await get_tree().process_frame
	return str(state.get("id", ""))


func _fetch_saves_once(romm_id: int, device_id: String) -> Dictionary:
	var state := {"done": false, "saves": [], "error": "", "device_id": device_id}
	SystemManager.network.fetch_saves(romm_id, device_id, func(saves: Array, error: String):
		state["done"] = true
		state["saves"] = saves
		state["error"] = error
	)
	while not bool(state.get("done", false)):
		await get_tree().process_frame
	return state


func _fetch_saves_with_device_retry(romm_id: int) -> Dictionary:
	var device_id := await _device_id()
	if device_id == "":
		return {"done": true, "saves": [], "error": "Could not register this device with RomM", "device_id": ""}
	var first := await _fetch_saves_once(romm_id, device_id)
	if str(first.get("error", "")) == "" or not "404" in str(first.get("error", "")):
		return first
	# RomM 404s when the stored device no longer exists on the server. Register
	# once more and retry the fetch exactly once with the new ID.
	push_warning("[PortSaveSubManager] fetch_saves 404 - device id stale, re-registering and retrying")
	data_manager.clear_romm_device_id()
	var fresh_id := await _device_id()
	if fresh_id == "":
		return first
	return await _fetch_saves_once(romm_id, fresh_id)


func _run_file_task(task: Callable) -> Variant:
	var done := {"finished": false, "result": null}
	MemorySubManager.queue_extraction_task(task, func(result):
		done["result"] = result
		done["finished"] = true
	)
	while not bool(done.get("finished", false)):
		await get_tree().process_frame
	return done.get("result")


func _run_sync_once(game: GameResource, profile: Dictionary, allow_upload: bool) -> Dictionary:
	if profile.is_empty():
		return {"success": false, "message": "No verified save layout for this port"}
	if not SystemManager.network.is_romm_connected():
		return {"success": false, "message": "Not connected to RomM"}
	var remote_state: Dictionary = await _fetch_saves_with_device_retry(int(profile.romm_id))
	if str(remote_state.get("error", "")) != "":
		return {"success": false, "message": "Failed to fetch remote saves: " + str(remote_state.get("error", ""))}
	var device_id := str(remote_state.get("device_id", ""))
	if device_id == "":
		return {"success": false, "message": "Could not register this device with RomM"}
	var remote_saves: Array = remote_state.get("saves", [])
	var components: Array = await _run_file_task(func(): return _collect_components(profile))
	var records: Array[Dictionary] = data_manager.get_save_sync_records(int(profile.romm_id), str(profile.emulator_id))
	var record_by_name := {}
	for record in records:
		record_by_name[str(record.get("file_name", ""))] = record
	var failures := 0
	var operations := 0
	for index in range(components.size()):
		var component: Dictionary = components[index]
		var file_name := str(component.get("file_name", ""))
		var remote := _remote_for_file(remote_saves, str(profile.emulator_id), file_name)
		var db_rec: Dictionary = record_by_name.get(file_name, {})
		var local_file = component.get("local_file") if component.get("exists", false) else null
		var local_hash := str(component.get("_hash_info", {}).get("hash", ""))
		var verdict: Dictionary = Gavel.compute_sync_action(local_file, remote, _gavel_files_state(db_rec), device_id, local_hash)
		var action := str(verdict.get("action", "skip"))
		if action == "upload" and not allow_upload:
			continue
		match action:
			"upload":
				operations += 1
				if not await _upload_component(component, remote, profile, db_rec, false, device_id):
					failures += 1
			"download":
				operations += 1
				if not await _download_component(index, remote, profile, device_id):
					failures += 1
			"conflict":
				var choice: String = await data_manager.game_save._show_conflict_dialog(game, int(component.get("modified_time", 0)), _remote_time(remote))
				match choice:
					"local":
						operations += 1
						if not allow_upload:
							continue
						if not await _upload_component(component, remote, profile, db_rec, true, device_id):
							failures += 1
					"server":
						operations += 1
						if not await _download_component(index, remote, profile, device_id):
							failures += 1
					_:
						_cleanup_components(components)
						return {"success": false, "message": "Save sync cancelled by user"}
			"skip":
				if bool(verdict.get("adopt_baseline", false)) and not remote.is_empty():
					_record_boundary(component, remote, profile, db_rec)
	_cleanup_components(components)
	if operations == 0:
		return {"success": true, "message": "Saves are already in sync"}
	return {"success": failures == 0, "message": "Save sync completed" if failures == 0 else "%d save operation(s) failed" % failures}


func _cleanup_components(components: Array) -> void:
	for component in components:
		var path := str(component.get("file_path", ""))
		if path.begins_with("user://temp/port_saves/") and FSM.file_exists(path):
			FSM.delete_file(path)


func _gavel_files_state(record: Dictionary) -> Dictionary:
	var state := {}
	if record.is_empty():
		return state
	if str(record.get("local_hash", "")) != "":
		state["last_sync_hash"] = str(record.local_hash)
	if str(record.get("server_hash", "")) != "":
		state["last_sync_server_hash"] = str(record.server_hash)
	if int(record.get("local_size", 0)) > 0:
		state["last_sync_local_size"] = int(record.local_size)
	return state


func _remote_for_file(remote_saves: Array, emulator_id: String, file_name: String) -> Array:
	var matches: Array = []
	for save in remote_saves:
		var slot = save.get("slot", "")
		if slot == null:
			slot = ""
		if str(save.get("emulator", "")) == emulator_id and str(save.get("file_name", "")) == file_name and (slot == "" or slot == SLOT_DEFAULT):
			matches.append(save)
	return matches


func _remote_time(remote: Array) -> int:
	if remote.is_empty():
		return 0
	return data_manager.parse_iso_timestamp(str(remote[0].get("updated_at", "")))


func _record_boundary(component: Dictionary, remote: Array, profile: Dictionary, db_rec: Dictionary, upload_response: Dictionary = {}) -> void:
	var local_hash := str(component.get("_hash_info", {}).get("hash", ""))
	var local_size := int(component.get("_hash_info", {}).get("size", 0))
	var remote_id := int(upload_response.get("id", remote[0].get("id", 0) if not remote.is_empty() else 0))
	var remote_hash := str(upload_response.get("content_hash", remote[0].get("content_hash", local_hash) if not remote.is_empty() else local_hash))
	var timestamp := Time.get_datetime_string_from_system(true, true)
	data_manager.update_save_sync_record(
		int(profile.romm_id), str(profile.emulator_id), str(component.file_name),
		str(component.file_path), timestamp, remote_id, SLOT_DEFAULT, local_hash, remote_hash, local_size
	)


func _upload_component(component: Dictionary, remote: Array, profile: Dictionary, db_rec: Dictionary, force: bool, device_id: String) -> bool:
	if not bool(component.get("exists", false)):
		return true
	var response := {"done": false, "data": {}, "error": ""}
	SystemManager.network.upload_save(
		int(profile.romm_id), str(component.file_path), str(profile.emulator_id), SLOT_DEFAULT,
		device_id, force,
		func(data: Dictionary, error: String):
			response["done"] = true
			response["data"] = data
			response["error"] = error
	)
	while not bool(response.get("done", false)):
		await get_tree().process_frame
	if str(response.get("error", "")) == "":
		_record_boundary(component, remote, profile, db_rec, response.data)
		return true
	if "409" not in str(response.get("error", "")):
		push_error("[PortSaveSubManager] Upload failed for " + str(component.file_path) + ": " + str(response.get("error", "unknown error")))
		return false
	# A stale-snapshot rejection goes through the same 409 ladder as emulator saves.
	var conflict_ladder := Gavel.resolve_upload_conflict(
		str(component.get("_hash_info", {}).get("hash", "")),
		str(db_rec.get("local_hash", "")),
		str(remote[0].get("content_hash", "") if not remote.is_empty() else ""),
		str(db_rec.get("server_hash", ""))
	)
	if conflict_ladder == "download":
		return await _download_component(int(component.index), remote, profile, device_id)
	if force:
		return false
	var game: GameResource = data_manager.get_game_by_id(int(profile.romm_id))
	if game == null:
		return false
	var choice: String = await data_manager.game_save._show_conflict_dialog(game, int(component.get("modified_time", 0)), _remote_time(remote))
	match choice:
		"local":
			return await _upload_component(component, remote, profile, db_rec, true, device_id)
		"server":
			return await _download_component(int(component.index), remote, profile, device_id)
	return false


func _download_component(index: int, remote: Array, profile: Dictionary, device_id: String) -> bool:
	if remote.is_empty():
		return false
	var save_id := int(remote[0].get("id", 0))
	var destination := "user://temp/port_saves/download_" + str(Time.get_ticks_msec()) + "_" + str(randi() % 1000) + ".zip"
	FSM.make_dir_recursive(destination.get_base_dir())
	var response := {"done": false, "success": false, "error": ""}
	SystemManager.network.download_save(save_id, device_id, destination, func(success: bool, _status: int, error: String):
		response["done"] = true
		response["success"] = success
		response["error"] = error
	)
	while not bool(response.get("done", false)):
		await get_tree().process_frame
	if not bool(response.get("success", false)):
		FSM.delete_file(destination)
		return false
	var expected_hash := str(remote[0].get("content_hash", ""))
	if expected_hash != "":
		var actual_hash := ContentHash.compute_content_hash(destination)
		if actual_hash.to_lower() != expected_hash.to_lower():
			push_error("[PortSaveSubManager] Downloaded save hash mismatch: expected " + expected_hash + " got " + actual_hash)
			FSM.delete_file(destination)
			return false
	var restore_ok: bool = await _run_file_task(func(): return _restore_archive(destination, index, profile))
	FSM.delete_file(destination)
	if not restore_ok:
		return false
	# Recompute local parity after restore so the next gavel decision starts from
	# the bytes that are really on disk, not just the remote archive.
	var restored_component: Dictionary = await _run_file_task(func(): return _collect_component(profile.layout.entries[index], index, profile))
	if not restored_component.is_empty():
		_record_boundary(restored_component, remote, profile, {})
	return true


func _restore_archive(zip_path: String, index: int, profile: Dictionary) -> bool:
	var entry: Dictionary = profile.layout.entries[index]
	var candidate := _select_location(entry, profile)
	if candidate.is_empty():
		return false
	var kind := _entry_kind(candidate)
	var target := _resolve_candidate_path(candidate, profile)
	if target == "":
		return false
	var backup_source := target.get_base_dir() if kind == "glob" else target
	_backup_target(backup_source, profile, index)
	var restore_root := target.get_base_dir() if kind == "glob" else target
	var reader := ZIPReader.new()
	if reader.open(zip_path) != OK:
		return false
	var names: Array[String] = []
	for entry_name in reader.get_files():
		if not entry_name.ends_with("/"):
			names.append(entry_name)
	if names.is_empty():
		reader.close()
		return false
	var stage := "user://temp/port_saves/stage_" + str(Time.get_ticks_msec())
	FSM.make_dir_recursive(stage)
	var success := true
	if kind == "file":
		var bytes := reader.read_file(names[0])
		var temp_target := target + ".kyodai-download"
		FSM.write_file_bytes(temp_target, bytes)
		if FSM.file_exists(target):
			FSM.delete_file(target)
		success = DirAccess.rename_absolute(temp_target, target) == OK
	else:
		if not FSM.extract_archive(zip_path, stage):
			success = false
		else:
			var merged := FSM.merge_extraction_payload(stage, restore_root, false, [])
			success = str(merged.get("status", "")) == "committed"
	reader.close()
	FSM.delete_dir_recursive(stage)
	return success


func _backup_target(target: String, profile: Dictionary, index: int) -> void:
	var backup_root := "user://backups/ports/" + str(profile.port_id) + "/" + str(int(Time.get_unix_time_from_system())) + "/entry-" + str(index)
	if FSM.file_exists(target):
		FSM.make_dir_recursive(backup_root.get_base_dir())
		FSM.copy_file(target, backup_root)
	elif FSM.dir_exists(target):
		FSM.copy_dir(target, backup_root)


func _select_location(entry: Dictionary, profile: Dictionary) -> Dictionary:
	var candidates: Array = []
	var current_os := str(profile.build.get("os", ""))
	for candidate in entry.get("alternatives", []):
		if not (candidate is Dictionary):
			continue
		var os_list: Array = candidate.get("os", [])
		if not os_list.is_empty() and current_os not in os_list:
			continue
		if str(candidate.get("kind", "save")) == "settings":
			continue
		candidates.append(candidate)
	if candidates.is_empty():
		return {}
	for candidate in candidates:
		var condition := str(candidate.get("if", ""))
		if condition != "" and _condition_path(condition, profile) != "":
			return candidate
	return candidates[candidates.size() - 1]


func _condition_path(raw_condition: String, profile: Dictionary) -> String:
	var candidate := {"path": raw_condition, "root": null, "kind": "save", "os": [], "if": ""}
	var path := _resolve_candidate_path(candidate, profile)
	if path != "" and (FSM.file_exists(path) or FSM.dir_exists(path)):
		return path
	return ""


func _entry_kind(candidate: Dictionary) -> String:
	var path := str(candidate.get("path", ""))
	if path.get_file().contains("*"):
		return "glob"
	if path.get_file().get_extension() != "":
		return "file"
	return "dir"


func _resolve_candidate_path(candidate: Dictionary, profile: Dictionary) -> String:
	var raw_path := str(candidate.get("path", ""))
	var root: Variant = candidate.get("root")
	var base := str(root) if root != null else ""
	if base == "":
		base = _infer_base(raw_path)
	var relative := raw_path
	for prefix in ["{install}", "{data}", "{config}", "{local}", "{appdata}", "{home}", "{documents}", "{storage}"]:
		if raw_path.begins_with(prefix):
			base = _base_from_placeholder(prefix)
			relative = raw_path.substr(prefix.length()).trim_prefix("/")
			break
	if base == "custom":
		# A user-selected override may be absolute, but it must still be a real
		# directory/file and must not contain traversal components.
		if raw_path.contains("..") or raw_path.contains("\u0000"):
			return ""
		return raw_path
	if relative.contains("..") or relative.contains("\u0000") or relative.begins_with("/") or relative.contains(":"):
		return ""
	var root_dir := _base_dir(base, profile)
	if root_dir == "":
		return ""
	return root_dir if relative == "" else root_dir.path_join(relative)


func _infer_base(path: String) -> String:
	for prefix in ["{install}", "{data}", "{config}", "{local}", "{appdata}", "{home}", "{documents}", "{storage}"]:
		if path.begins_with(prefix):
			return _base_from_placeholder(prefix)
	return "app"


func _base_from_placeholder(prefix: String) -> String:
	match prefix:
		"{install}": return "app"
		"{data}": return "data"
		"{config}", "{appdata}": return "config"
		"{local}": return "localData"
		"{home}": return "home"
		"{documents}": return "documents"
		"{storage}": return "storage"
	return "app"


func _base_dir(base: String, profile: Dictionary) -> String:
	var install_dir: String = LaunchManager.ports.get_port_install_dir(str(profile.port_id))
	match base:
		"app": return install_dir
		"data": return install_dir.path_join("port_data")
		"config": return install_dir.path_join("port_config")
		"localData": return install_dir.path_join("port_localdata")
		"home": return install_dir.path_join("port_localdata").path_join("home")
		"documents": return install_dir.path_join("port_localdata").path_join("documents")
		"storage":
			if SystemManager.platform.is_android():
				return LaunchManager.ports.get_ports_root().path_join("shared")
			return install_dir.path_join("port_data")
	return ""


func _collect_components(profile: Dictionary) -> Array:
	var out: Array = []
	var entries: Array = profile.layout.get("entries", [])
	for index in range(entries.size()):
		out.append(_collect_component(entries[index], index, profile))
	return out


func _collect_component(entry: Dictionary, index: int, profile: Dictionary) -> Dictionary:
	var file_name := "port-%02d.zip" % index
	var candidate := _select_location(entry, profile)
	if candidate.is_empty():
		return {"exists": false, "index": index, "file_name": file_name}
	var kind := _entry_kind(candidate)
	var source := _resolve_candidate_path(candidate, profile)
	if source == "":
		return {"exists": false, "index": index, "file_name": file_name}
	var payload_root := "user://temp/port_saves/payload_" + str(profile.romm_id) + "_" + str(index) + "_" + str(Time.get_ticks_usec())
	FSM.make_dir_recursive(payload_root)
	var files := _gather_component_files(source, kind, payload_root)
	if files.is_empty():
		FSM.delete_dir_recursive(payload_root)
		return {"exists": false, "index": index, "file_name": file_name}
	var zip_path := "user://temp/port_saves/" + str(profile.romm_id) + "/" + file_name
	if not FSM.zip_directory(payload_root, zip_path, -1, ""):
		FSM.delete_dir_recursive(payload_root)
		return {"exists": false, "index": index, "file_name": file_name}
	FSM.delete_dir_recursive(payload_root)
	var logical_size := 0
	var modified := 0
	for file in files:
		logical_size += int(file.get("size", 0))
		modified = maxi(modified, int(file.get("modified", 0)))
	return {
		"exists": true,
		"index": index,
		"file_name": file_name,
		"file_path": zip_path,
		"modified_time": modified,
		"_hash_info": {"hash": ContentHash.compute_content_hash(zip_path), "size": logical_size},
		"local_file": {"filename": file_name, "size": logical_size, "mtime": modified},
	}


func _gather_component_files(source: String, kind: String, payload_root: String) -> Array:
	var out: Array = []
	if kind == "file":
		if FSM.file_exists(source):
			var relative := source.get_file()
			var staged := payload_root.path_join(relative)
			if FSM.copy_file(source, staged) and not _excluded_file(source):
				out.append({"path": staged, "size": int(FSM.get_file_size(source)), "modified": FSM.get_modified_time(source)})
		return out
	var root := source.get_base_dir() if kind == "glob" else source
	var pattern := source.get_file() if kind == "glob" else ""
	_gather_dir_files(root, root, pattern, payload_root, out)
	return out


func _gather_dir_files(root: String, current: String, pattern: String, payload_root: String, out: Array) -> void:
	for item in FSM._list_dir_entries(current):
		var name := str(item.get("name", ""))
		if name in [".", "..", "__MACOSX", ".git", "cache"]:
			continue
		var path := current.path_join(name)
		if bool(item.get("is_dir", false)):
			_gather_dir_files(root, path, pattern, payload_root, out)
			continue
		if pattern != "" and not name.match(pattern):
			continue
		if _excluded_file(path):
			continue
		var relative := path.trim_prefix(root).trim_prefix("/")
		if relative == "" or relative.contains(".."):
			continue
		var staged := payload_root.path_join(relative)
		FSM.make_dir_recursive(staged.get_base_dir())
		if FSM.copy_file(path, staged):
			out.append({"path": staged, "size": int(FSM.get_file_size(path)), "modified": FSM.get_modified_time(path)})


func _excluded_file(path: String) -> bool:
	var extension := path.to_lower().get_extension()
	if extension in ROM_OR_BINARY_EXTS:
		return true
	var size := FSM.get_file_size(path)
	return size < 0 or size > MAX_SAVE_BYTES
