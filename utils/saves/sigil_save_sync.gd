extends RefCounted

## Generic save sync driven by emulator JSON `save_sync` blocks and sigil layouts.

const FSM = preload("res://managers/system_manager/filesystem_sub_manager.gd")
const CSM = preload("res://managers/system_manager/config_sub_manager.gd")
const SigilCLI = preload("res://utils/saves/sigil_cli_runner.gd")

static func is_sigil_driver(emulator_id: String) -> bool:
	return driver_config(emulator_id).get("driver", "") == "sigil"

static func driver_config(emulator_id: String) -> Dictionary:
	var emulator: Dictionary = LaunchManager.registry.get_emulator(emulator_id)
	return emulator.get("save_sync", {})

static func save_root(emulator_id: String, platform_slug: String = "") -> String:
	var config := driver_config(emulator_id)
	if config.is_empty():
		return ""
	var root_spec: Dictionary = config.get("root", {})
	var config_path := _config_file_path(emulator_id, platform_slug, config)
	var value := _config_value(root_spec, config_path, emulator_id, platform_slug)
	var resolved := _value_path(value, config_path, emulator_id, platform_slug)
	if resolved == "":
		return ""
	if bool(root_spec.get("parent", false)):
		return resolved.get_base_dir().rstrip("/")
	return resolved.rstrip("/")

static func snapshot_path(game, emulator_id: String) -> String:
	return "user://identity/units/sigil/%s-%s.zip" % [emulator_id, str(game.romm_id)]

static func artifact_base_name(game, emulator_id: String) -> String:
	var name := _artifact_name(game, emulator_id)
	return name.get_basename() if name.get_extension() != "" else name

static func _artifact_name(game, emulator_id: String) -> String:
	var config := driver_config(emulator_id)
	var pattern := str(config.get("artifact", "{save_id_upper}"))
	var save_id := str(game.get_active_save_id())
	if save_id == "":
		save_id = str(game.get_active_title_id())
	return pattern.replace("{save_id_upper}", save_id.to_upper()).replace("{save_id}", save_id).replace("{title_id}", str(game.get_active_title_id()))

static func discover(game, emulator_id: String) -> Array[Dictionary]:
	var result: Array[Dictionary] = []
	var destination := snapshot_path(game, emulator_id)
	var collected := collect(game, emulator_id, destination, false)
	if not bool(collected.get("success", false)) or not bool(collected.get("has_saves", false)):
		if not bool(collected.get("success", false)):
			push_warning("[SigilSaveSync] Local collect skipped: " + str(collected.get("error", "unknown error")))
		return result
	result.append({
		"file_name": str(collected.get("artifact", _artifact_name(game, emulator_id))),
		"file_path": destination,
		"modified_time": int(Time.get_unix_time_from_system()),
		"extension": ".zip",
	})
	return result

static func collect_for_upload(game, emulator_id: String, snapshot: String, upload_path: String) -> bool:
	var collected := collect(game, emulator_id, snapshot, true)
	if not bool(collected.get("success", false)) or not bool(collected.get("has_saves", false)):
		push_warning("[SigilSaveSync] Upload collect produced no save unit: " + str(collected.get("error", "no saves")))
		return false
	return FSM.copy_file(snapshot, upload_path)

static func restore_to_snapshot(game, emulator_id: String, unit_path: String, destination: String) -> bool:
	var config := driver_config(emulator_id)
	var layout := str(config.get("layout", emulator_id))
	var root := save_root(emulator_id, game.platform_slug)
	if not _usable_root(root):
		push_warning("[SigilSaveSync] Save root is not directly accessible to sigil: " + root)
		return false
	var rom_path := _rom_path(game)
	if rom_path == "":
		push_warning("[SigilSaveSync] No direct ROM path available for restore")
		return false
	var state_path := _state_path(game, emulator_id)
	var restored := SigilCLI.restore(rom_path, layout, root, unit_path, state_path, true, "", _extra_options(emulator_id, config))
	if not bool(restored.get("success", false)):
		push_warning("[SigilSaveSync] Restore failed: %s (%s)" % [str(restored.get("error", "")), str(restored.get("problem", ""))])
		return false
	var collected := collect(game, emulator_id, destination, true)
	if not bool(collected.get("success", false)) or not bool(collected.get("has_saves", false)):
		push_warning("[SigilSaveSync] Post-restore collect failed: " + str(collected.get("error", "no saves")))
		return false
	return true

static func collect(game, emulator_id: String, destination: String, update_state: bool) -> Dictionary:
	var config := driver_config(emulator_id)
	var layout := str(config.get("layout", emulator_id))
	var root := save_root(emulator_id, game.platform_slug)
	if not _usable_root(root):
		return {"success": false, "error": "Save root is not directly accessible to sigil: " + root}
	var rom_path := _rom_path(game)
	if rom_path == "":
		return {"success": false, "error": "No direct ROM path available for collect"}
	if not update_state:
		return _collect_without_state_write(layout, rom_path, root, destination, _extra_options(emulator_id, config))
	var result := SigilCLI.collect(rom_path, layout, root, _state_path(game, emulator_id), destination, _extra_options(emulator_id, config))
	if not bool(result.get("success", false)):
		return result
	var data: Dictionary = result.get("data", {})
	return {
		"success": true,
		"has_saves": data.get("unit") != null,
		"artifact": str(data.get("artifact", "")),
		"content_hash": str(data.get("content_hash", "")),
		"data": data,
	}

static func _collect_without_state_write(layout: String, rom_path: String, root: String, destination: String, options: Array) -> Dictionary:
	var sigil_path: String = SigilCLI.SigilRunner._get_sigil_path()
	if sigil_path == "":
		return {"success": false, "error": "Sigil binary unavailable"}
	FSM.make_dir_recursive(destination.get_base_dir())
	var args := ["collect", "--rom=" + SigilCLI.native_path(rom_path), "--core=" + layout, "--root=" + SigilCLI.native_path(root)]
	for option in options:
		args.append("--option=" + str(option))
	args.append("--unit-out=" + SigilCLI.native_path(destination))
	var output: Array = []
	var code := OS.execute(SigilCLI.native_path(sigil_path), args, output, true)
	var parsed = JSON.parse_string("\n".join(output))
	if code == 0 and parsed is Dictionary:
		return {"success": true, "has_saves": parsed.get("unit") != null, "artifact": str(parsed.get("artifact", "")), "data": parsed}
	return {"success": false, "error": "Sigil collect failed (%d): %s" % [code, "\n".join(output)]}

static func _extra_options(emulator_id: String, config: Dictionary) -> Array:
	var options: Dictionary = config.get("options", {})
	var result: Array = []
	for option_name in options:
		var key_name := str(options[option_name])
		var config_path := _config_file_path(emulator_id, "", config)
		var value := _config_value({"key": key_name, "section": config.get("option_section", "sys.files")}, config_path, emulator_id, "")
		var resolved := _value_path(value, config_path, emulator_id, "")
		if resolved != "":
			result.append(str(option_name) + "=" + SigilCLI.native_path(resolved))
	return result

static func _config_file_path(emulator_id: String, platform_slug: String, config: Dictionary) -> String:
	var emulator: Dictionary = LaunchManager.registry.get_emulator(emulator_id)
	var os_name := SystemManager.platform.get_platform_name().to_lower()
	var candidates: Array = config.get("config_candidates", {}).get(os_name, [])
	if candidates.is_empty():
		candidates = emulator.get("resolution", {}).get("config_candidates", {}).get(os_name, [])
	if candidates.is_empty():
		return ""
	var first_path := ""
	for candidate in candidates:
		var resolved := FSM.resolve_emulator_path(str(candidate), emulator_id, platform_slug)
		if first_path == "":
			first_path = resolved
		if FSM.file_exists(resolved):
			return resolved
	return first_path

static func _config_value(spec: Dictionary, config_path: String, emulator_id: String, platform_slug: String) -> String:
	var section := str(spec.get("section", "sys.files"))
	var key := str(spec.get("key", ""))
	var value := ""
	if config_path != "" and FSM.file_exists(config_path):
		var parsed := CSM.read_config(config_path, CSM.detect_format(config_path))
		if parsed.get("status", CSM.Status.MISSING) == CSM.Status.OK:
			value = str(parsed.get("sections", {}).get(section, {}).get(key, "")).strip_edges()
	if value == "" and str(spec.get("default", "")) != "":
		value = str(spec.get("default"))
	if value == "" and key != "":
		# Config-first fallback to the registry's enforced value when the file/key is absent.
		var emulator: Dictionary = LaunchManager.registry.get_emulator(emulator_id)
		var os_name := SystemManager.platform.get_platform_name().to_lower()
		var enforced: Dictionary = emulator.get("resolution", {}).get("enforce", {}).get(os_name, {})
		value = str(enforced.get("sections", {}).get(section, {}).get(key, ""))
	return value

static func _value_path(value: String, config_path: String, emulator_id: String, platform_slug: String) -> String:
	var cleaned := value.strip_edges().trim_prefix("\"").trim_suffix("\"").trim_prefix("'").trim_suffix("'")
	if cleaned == "":
		return ""
	if cleaned.contains("{") or cleaned.begins_with("user://"):
		return FSM.resolve_emulator_path(cleaned, emulator_id, platform_slug)
	cleaned = cleaned.replace("\\", "/")
	if cleaned.is_absolute_path():
		return cleaned.simplify_path()
	return (config_path.get_base_dir() + "/" + cleaned).simplify_path()

static func _rom_path(game) -> String:
	var path := str(game.file_path)
	if path == "":
		return ""
	var native := SigilCLI.native_path(path)
	if not SigilCLI.is_native_path(native) or not FSM.file_exists(path):
		return ""
	return path

static func _state_path(game, emulator_id: String) -> String:
	return "user://identity/states/sigil/%s-%s.state" % [emulator_id, str(game.romm_id)]

static func _usable_root(root: String) -> bool:
	if root == "" or root.contains("content://"):
		return false
	if not FSM.dir_exists(root) and not FSM.make_dir_recursive(root):
		return false
	return DirAccess.open(SigilCLI.native_path(root)) != null
