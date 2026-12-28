extends Manager
class_name IdentitySubManager

## Provisions current app-data identity packages and tracks the package used by saves.

const FSM = preload("res://managers/system_manager/filesystem_sub_manager.gd")
const CSM = preload("res://managers/system_manager/config_sub_manager.gd")
const Policy = preload("res://utils/identity/identity_policy.gd")
const STAGING_ROOT := "user://temp/identity"
const PACKAGE_CACHE_ROOT := "user://identity/packages"

signal _identity_dialog_closed

var launch_manager: Node
var _records: Dictionary = {}
var _in_flight: Dictionary = {}
var _dialog_open: bool = false
var _cache_mutex := Mutex.new()

func _ready() -> void:
	launch_manager = get_parent()

func _identity_config(emulator_id: String) -> Dictionary:
	var emulator: Dictionary = launch_manager.registry.get_emulator(emulator_id)
	if emulator.is_empty():
		return {}
	var config: Dictionary = emulator.get("identity", {})
	return config

func _namespace_for(config: Dictionary) -> String:
	return str(config.get("namespace", "identity")).strip_edges()

func _key_for(config: Dictionary, platform_slug: String) -> String:
	return str(config.get("key", platform_slug)).strip_edges()

func _owner_component() -> String:
	var base_url: String = SystemManager.network.get_base_url().rstrip("/")
	var device_id: String = DataManager.get_romm_device_id()
	if device_id != "":
		return base_url + "|device:" + device_id
	var username := ""
	var user: Dictionary = SystemManager.network.current_user
	if user is Dictionary and str(user.get("username", "")) != "":
		username = str(user.get("username"))
	if username == "":
		var setting = DataManager.get_setting("romm_username")
		if setting:
			username = str(setting.value)
	return base_url + "|user:" + username

func _record_key(emulator_id: String, platform_slug: String, config: Dictionary) -> String:
	return "%s|%s|%s|%s" % [
		_owner_component(), emulator_id,
		_namespace_for(config), _key_for(config, platform_slug)]

func _get_record(record_key: String) -> Dictionary:
	if _records.has(record_key):
		return _records[record_key]
	var db = DataManager.database
	if db != null and db.is_database_ready():
		var stored: Dictionary = db.get_identity_record(record_key.sha256_text())
		if not stored.is_empty():
			_records[record_key] = stored
			return stored
	return {}

func _save_record(record_key: String, record: Dictionary) -> void:
	_records[record_key] = record.duplicate(true)
	var db = DataManager.database
	if db != null and db.is_database_ready():
		db.set_identity_record(record_key.sha256_text(), record)

func get_active_record(game, emulator_id: String) -> Dictionary:
	var config := _identity_config(emulator_id)
	if config.is_empty() or game.platform_slug == "":
		return {}
	return _get_record(_record_key(emulator_id, game.platform_slug, config))

func appdata_hash_for_upload(game, emulator_id: String, upload: Dictionary) -> String:
	var record := get_active_record(game, emulator_id)
	var active_hash := str(record.get("content_hash", ""))
	return Policy.upload_appdata_hash(active_hash, upload.get("remote"), bool(upload.get("skip_appdata_hash", false)))

func sync_for_game(game, emulator_id: String, callback: Callable) -> void:
	sync_for_platform(emulator_id, game.platform_slug, callback)

func sync_for_emulator(emulator_id: String, callback: Callable) -> void:
	var emulator: Dictionary = launch_manager.registry.get_emulator(emulator_id)
	var platforms: Array = emulator.get("meta", {}).get("platforms", [])
	if platforms.is_empty():
		callback.call({"status": "unsupported", "message": ""})
		return
	var state := {"remaining": platforms.size(), "failed": false, "message": ""}
	for platform_slug in platforms:
		sync_for_platform(emulator_id, str(platform_slug), func(result: Dictionary):
			if str(result.get("status", "")) == "error":
				state["failed"] = true
				state["message"] = str(result.get("message", "Identity package setup failed"))
			state["remaining"] -= 1
			if state["remaining"] == 0:
				callback.call({
					"status": "error" if state["failed"] else "ready",
					"message": str(state["message"]),
				})
		)

func sync_for_platform(emulator_id: String, platform_slug: String, callback: Callable) -> void:
	var config := _identity_config(emulator_id)
	if config.is_empty() or platform_slug == "":
		callback.call({"status": "unsupported", "message": ""})
		return
	var record_key := _record_key(emulator_id, platform_slug, config)
	if _in_flight.has(record_key):
		_in_flight[record_key].append(callback)
		return
	_in_flight[record_key] = [callback]
	_sync_current(platform_slug, emulator_id, config, record_key)

func _finish_in_flight(record_key: String, result: Dictionary) -> void:
	var callbacks: Array = _in_flight.get(record_key, [])
	_in_flight.erase(record_key)
	for callback in callbacks:
		if callback.is_valid():
			callback.call(result)

func _sync_current(platform_slug: String, emulator_id: String, config: Dictionary, record_key: String) -> void:
	var active := _get_record(record_key)
	if not active.is_empty() and not Policy.should_sync_current(active):
		_finish_in_flight(record_key, {"status": "ready", "message": ""})
		return
	if not SystemManager.network.is_configured():
		_finish_in_flight(record_key, {
			"status": "no_identity",
			"message": "",
		})
		return

	var if_none_match := ""
	if not active.is_empty() and str(active.get("source", "")) == "romm":
		if_none_match = str(active.get("last_synced_etag", ""))
	var ns_name := _namespace_for(config)
	var key := _key_for(config, platform_slug)
	SystemManager.network.fetch_appdata_value(ns_name, key, if_none_match, func(result: Dictionary):
		var status_code := int(result.get("status", 0))
		if status_code == 304 and _active_install_present(active):
			_update_etag(active, record_key, str(result.get("etag", "")))
			_finish_in_flight(record_key, {"status": "ready", "message": ""})
			return
		if status_code == 304:
			SystemManager.network.fetch_appdata_value(ns_name, key, "", func(retry: Dictionary):
				_handle_current_response(retry, platform_slug, emulator_id, config, record_key)
			)
			return
		if status_code == 404:
			_finish_in_flight(record_key, {
				"status": "ready" if not active.is_empty() else "no_identity",
				"message": "",
			})
			return
		_handle_current_response(result, platform_slug, emulator_id, config, record_key)
	)

func _active_install_present(record: Dictionary) -> bool:
	if record.is_empty():
		return false
	return FSM.file_exists(str(record.get("local_path", ""))) and FSM.dir_exists(str(record.get("destination", "")))

func _update_etag(record: Dictionary, record_key: String, etag: String) -> void:
	if etag == "":
		return
	var updated := record.duplicate(true)
	updated["last_synced_etag"] = etag
	_save_record(record_key, updated)

func _handle_current_response(result: Dictionary, platform_slug: String, emulator_id: String, config: Dictionary, record_key: String) -> void:
	var status_code := int(result.get("status", 0))
	var error := str(result.get("error", ""))
	var active := _get_record(record_key)
	if status_code != 200:
		# Offline transport errors preserve existing behavior; confirmed package
		# payloads and other API errors never silently substitute an identity.
		_finish_in_flight(record_key, {
			"status": "ready" if not active.is_empty() else ("no_identity" if status_code == 0 else "error"),
			"message": error,
		})
		return
	if error != "":
		_finish_in_flight(record_key, {"status": "error", "message": error})
		return

	var data: PackedByteArray = result.get("body", PackedByteArray())
	var content_hash := Policy.md5_bytes(data)
	if not Policy.is_valid_hash(content_hash) or content_hash != str(result.get("content_hash", content_hash)):
		_finish_in_flight(record_key, {"status": "error", "message": "Invalid app-data package MD5"})
		return
	var etag := str(result.get("etag", ""))
	if active.get("content_hash", "") == content_hash and _active_install_present(active):
		_update_etag(active, record_key, etag)
		_finish_in_flight(record_key, {"status": "ready", "message": ""})
		return

	_install_package(platform_slug, emulator_id, config, data, content_hash, etag, "romm", func(install_result: Dictionary):
		_finish_in_flight(record_key, install_result)
	)

func _install_package(platform_slug: String, emulator_id: String, config: Dictionary, data: PackedByteArray, content_hash: String, etag: String, source: String, callback: Callable) -> void:
	var actual_hash := Policy.md5_bytes(data)
	if not Policy.is_valid_hash(content_hash) or actual_hash != content_hash:
		callback.call({"status": "error", "message": "Package hash verification failed"})
		return
	var destination := _resolve_destination(emulator_id, platform_slug, config)
	if destination == "":
		callback.call({"status": "error", "message": "No identity destination configured for " + emulator_id})
		return

	FSM.make_dir_recursive(PACKAGE_CACHE_ROOT)
	var cache_path := PACKAGE_CACHE_ROOT + "/" + content_hash + ".zip"
	_cache_mutex.lock()
	if not FSM.file_exists(cache_path) or FSM.md5_file(cache_path) != content_hash:
		var written := FSM.write_file_bytes(cache_path, data)
		if not written:
			_cache_mutex.unlock()
			callback.call({"status": "error", "message": "Could not cache identity package"})
			return
	_cache_mutex.unlock()

	var staging_dir := STAGING_ROOT + "/" + content_hash.substr(0, 12) + "-" + str(Time.get_ticks_msec()) + "-" + str(randi() % 100000)
	FSM.make_dir_recursive(staging_dir)
	var extract_success := _extract_zip_package(cache_path, staging_dir)
	_finish_package_install(
		extract_success, "" if extract_success else "Identity archive extraction failed",
		staging_dir, destination, platform_slug, emulator_id, config,
		content_hash, etag, source, cache_path, callback
	)

func _extract_zip_package(zip_path: String, staging_dir: String) -> bool:
	var reader := ZIPReader.new()
	if reader.open(zip_path) != OK:
		return false
	for entry in reader.get_files():
		var relative := str(entry).replace("\\", "/")
		var segments := relative.split("/", false)
		if relative.begins_with("/") or relative.contains(":") or segments.has(".."):
			reader.close()
			return false
		relative = relative.trim_prefix("./")
		if relative == "":
			continue
		var out_path := FSM.join_paths(staging_dir, relative)
		if not FSM.is_path_contained(out_path, staging_dir):
			reader.close()
			return false
		if relative.ends_with("/"):
			FSM.make_dir_recursive(out_path)
			continue
		if not FSM.make_dir_recursive(out_path.get_base_dir()):
			reader.close()
			return false
		var bytes := reader.read_file(entry)
		if not FSM.write_file_bytes(out_path, bytes):
			reader.close()
			return false
	reader.close()
	return true

func _finish_package_install(extract_success: bool, error_message: String, staging_dir: String, destination: String, platform_slug: String, emulator_id: String, config: Dictionary, content_hash: String, etag: String, source: String, cache_path: String, callback: Callable) -> void:
	if not extract_success:
		_cleanup_staging(staging_dir)
		callback.call({"status": "error", "message": error_message if error_message != "" else "Identity archive extraction failed"})
		return

	var anchors: Array = config.get("anchors", [])
	var options := {
		"max_depth": 3,
		"strip_single_root": bool(config.get("package_strip_single_root", false)),
	}
	if not anchors.is_empty():
		options["expected_any"] = anchors
	var scan_complete := false
	var snapshot: Array = []
	if not anchors.is_empty() or bool(options["strip_single_root"]):
		var normalized := FSM.normalize_extraction_layout(staging_dir, options)
		var status := str(normalized.get("status", ""))
		if status not in ["already_canonical", "normalized"]:
			_cleanup_staging(staging_dir)
			callback.call({"status": "error", "message": "Identity archive layout did not match expected anchors: " + str(normalized.get("error", status))})
			return
		scan_complete = bool(normalized.get("scan_complete", false))
		snapshot = normalized.get("entries", [])

	var commit := FSM.merge_extraction_payload(staging_dir, destination, scan_complete, snapshot)
	if str(commit.get("status", "")) != "committed":
		if not bool(commit.get("preserve_source", false)):
			_cleanup_staging(staging_dir)
		callback.call({"status": "error", "message": str(commit.get("error", "Identity package commit failed"))})
		return

	_cleanup_staging(staging_dir)
	if bool(config.get("apply_force_pull_config", false)):
		launch_manager.firmware.apply_force_pull_config(platform_slug, emulator_id)

	var record := {
		"namespace": _namespace_for(config),
		"key": _key_for(config, platform_slug),
		"content_hash": content_hash,
		"emulator_id": emulator_id,
		"platform_slug": platform_slug,
		"local_path": cache_path,
		"destination": destination,
		"last_synced_etag": etag if etag != "" else "\"" + content_hash + "\"",
		"source": source,
		"installed_at": int(Time.get_unix_time_from_system()),
	}
	_save_record(_record_key(emulator_id, platform_slug, config), record)
	callback.call({"status": "ready", "message": "", "content_hash": content_hash, "record": record})

func _cleanup_staging(staging_dir: String) -> void:
	if not staging_dir.begins_with(STAGING_ROOT + "/") or not FSM.dir_exists(staging_dir):
		return
	if FSM.extraction_tree_has_symlinks(staging_dir):
		return
	FSM.delete_dir_recursive(staging_dir)

func _resolve_destination(emulator_id: String, platform_slug: String, config: Dictionary) -> String:
	var destination := str(config.get("destination", "firmware"))
	if destination == "firmware":
		return launch_manager.firmware.get_firmware_directory(emulator_id, platform_slug).rstrip("/")
	if destination == "config_key":
		return _resolve_config_key_directory(emulator_id, platform_slug, config).rstrip("/")
	if destination == "data_dir":
		return _resolve_data_directory(emulator_id, platform_slug, config).rstrip("/")
	return FSM.resolve_emulator_path(destination, emulator_id, platform_slug).rstrip("/")

func _resolve_data_directory(emulator_id: String, platform_slug: String, config: Dictionary) -> String:
	var os_name := SystemManager.platform.get_platform_name().to_lower()
	var candidates: Array = config.get("data_dir_candidates", {}).get(os_name, [])
	var first_path := ""
	var marker := str(config.get("data_dir_marker", ""))
	for candidate in candidates:
		var resolved := FSM.resolve_emulator_path(str(candidate), emulator_id, platform_slug).rstrip("/")
		if first_path == "":
			first_path = resolved
		if marker != "" and FSM.file_exists(resolved + "/" + marker):
			return resolved
	return first_path

func _resolve_config_key_directory(emulator_id: String, platform_slug: String, config: Dictionary) -> String:
	var emulator: Dictionary = launch_manager.registry.get_emulator(emulator_id)
	var resolution: Dictionary = emulator.get("resolution", {})
	var os_name: String = SystemManager.platform.get_platform_name().to_lower()
	var section := str(config.get("destination_section", ""))
	var key := str(config.get("destination_key", ""))
	var format := CSM.Format.TOML
	var candidates: Array = resolution.get("config_candidates", {}).get(os_name, [])
	for candidate in candidates:
		var config_path := FSM.resolve_emulator_path(str(candidate), emulator_id, platform_slug)
		if not FSM.file_exists(config_path):
			continue
		format = CSM.detect_format(config_path)
		var parsed := CSM.read_config(config_path, format)
		if parsed.get("status", CSM.Status.MISSING) != CSM.Status.OK:
			continue
		var value := str(parsed.get("sections", {}).get(section, {}).get(key, "")).strip_edges()
		if value != "":
			return _value_parent_path(value, config_path.get_base_dir())

	var fallback := str(config.get("destination_fallback", ""))
	if fallback != "":
		return _value_parent_path(FSM.resolve_emulator_path(fallback, emulator_id, platform_slug), "")
	return ""

func _value_parent_path(value: String, base_dir: String) -> String:
	var cleaned := value.replace("\\", "/")
	if not cleaned.is_absolute_path() and base_dir != "":
		cleaned = base_dir + "/" + cleaned
	return cleaned.simplify_path().get_base_dir().rstrip("/")

func prepare_for_save_download(game, emulator_id: String, remote: Dictionary, callback: Callable) -> void:
	var save_hash := str(remote.get("appdata_hash", ""))
	if not Policy.is_valid_hash(save_hash):
		callback.call({"ready": true, "message": ""})
		return
	var config := _identity_config(emulator_id)
	if config.is_empty():
		callback.call({"ready": true, "message": ""})
		return

	var active := get_active_record(game, emulator_id)
	if str(active.get("content_hash", "")) == save_hash and FSM.dir_exists(str(active.get("destination", ""))):
		callback.call({"ready": true, "message": ""})
		return

	if not SystemManager.network.is_configured():
		callback.call({"ready": false, "message": "Required identity package is not available offline"})
		return

	var ns_name := _namespace_for(config)
	var key := _key_for(config, game.platform_slug)
	SystemManager.network.fetch_pinned_appdata(save_hash, "", func(result: Dictionary):
		var status_code := int(result.get("status", 0))
		if status_code == 200 and result.get("error", "") == "":
			var data: PackedByteArray = result.get("body", PackedByteArray())
			_install_package(game.platform_slug, emulator_id, config, data, save_hash, str(result.get("etag", "")), "pinned", func(install_result: Dictionary):
				if install_result.get("status", "") == "ready":
					callback.call({"ready": true, "message": ""})
				else:
					callback.call({"ready": false, "message": str(install_result.get("message", "Pinned identity install failed"))})
			)
			return
		if status_code != 404:
			callback.call({"ready": false, "message": "Could not retrieve the save's pinned identity package"})
			return

		_handle_missing_pin(game, save_hash, ns_name, key, emulator_id, config, callback)
	)

func _handle_missing_pin(game, save_hash: String, ns_name: String, key: String, emulator_id: String, config: Dictionary, callback: Callable) -> void:
	var choice := await _show_identity_fallback_dialog(game, save_hash)
	if choice != "current":
		callback.call({"ready": false, "message": "Save restore cancelled by user"})
		return
	SystemManager.network.fetch_appdata_value(ns_name, key, "", func(current_result: Dictionary):
		_restore_current_after_confirmation(current_result, game.platform_slug, emulator_id, config, callback)
	)

func _restore_current_after_confirmation(result: Dictionary, platform_slug: String, emulator_id: String, config: Dictionary, callback: Callable) -> void:
	if int(result.get("status", 0)) != 200 or result.get("error", "") != "":
		callback.call({"ready": false, "message": "Could not download the current identity package"})
		return
	var data: PackedByteArray = result.get("body", PackedByteArray())
	var content_hash := Policy.md5_bytes(data)
	_install_package(platform_slug, emulator_id, config, data, content_hash, str(result.get("etag", "")), "romm", func(install_result: Dictionary):
		callback.call({"ready": install_result.get("status", "") == "ready", "message": str(install_result.get("message", ""))})
	)

func _show_identity_fallback_dialog(game, save_hash: String) -> String:
	if HeadlessLaunchRunner.is_active():
		return "cancel"
	while _dialog_open:
		await _identity_dialog_closed
	_dialog_open = true
	var result := {"choice": "cancel", "current_btn": null, "cancel_btn": null}
	var dialog = UIManager.show_custom_dialog(func(identity_dialog: M3Dialog):
		identity_dialog.title_text = "Identity package unavailable"
		identity_dialog.body_text = "This save was made with identity package %s, but RomM has no pinned copy of it.\n\nUse the current identity package for this platform? Saves uploaded after this restore will record the current package." % save_hash.substr(0, 10)
		identity_dialog.dismissible = false
		identity_dialog.disable_default_action = true
		var content := VBoxContainer.new()
		var current_btn := M3Button.new()
		current_btn.text = "Use current identity package"
		current_btn.alignment = HORIZONTAL_ALIGNMENT_LEFT
		current_btn.pressed.connect(func():
			result["choice"] = "current"
			identity_dialog.dismiss()
		)
		content.add_child(current_btn)
		var cancel_btn := M3Button.new()
		cancel_btn.text = "Cancel save restore"
		cancel_btn.button_variant = M3Button.Variant.TEXT
		cancel_btn.alignment = HORIZONTAL_ALIGNMENT_LEFT
		cancel_btn.pressed.connect(func():
			result["choice"] = "cancel"
			identity_dialog.dismiss()
		)
		content.add_child(cancel_btn)
		result["current_btn"] = current_btn
		result["cancel_btn"] = cancel_btn
		identity_dialog.content_slot.add_child(content)
	, Callable(), {"overlay_layer": OverlayLayers.LAUNCH_CRITICAL})

	await get_tree().process_frame
	var current_btn: M3Button = result["current_btn"]
	var cancel_btn: M3Button = result["cancel_btn"]
	if is_instance_valid(current_btn) and is_instance_valid(cancel_btn):
		current_btn.grab_focus()
	await dialog.dismissed
	_dialog_open = false
	_identity_dialog_closed.emit()
	return str(result["choice"])
