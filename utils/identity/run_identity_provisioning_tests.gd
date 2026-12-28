extends SceneTree

const Policy = preload("res://utils/identity/identity_policy.gd")

class MockNetwork extends RefCounted:
	var current_data := PackedByteArray()
	var current_hash := ""
	var pins := {}
	var if_none_match_seen := ""
	var fetch_count := 0

	func get_base_url() -> String: return "http://mock"
	func is_configured() -> bool: return true

	func fetch_appdata_value(_ns: String, key: String, if_none_match: String, callback: Callable) -> void:
		fetch_count += 1
		if_none_match_seen = if_none_match
		if key == "empty":
			callback.call({"status": 404, "body": PackedByteArray(), "etag": "", "content_hash": "", "error": ""})
			return
		if if_none_match == "\"" + current_hash + "\"":
			callback.call({"status": 304, "body": PackedByteArray(), "etag": "\"" + current_hash + "\"", "content_hash": "", "error": ""})
			return
		callback.call({"status": 200, "body": current_data, "etag": "\"" + current_hash + "\"", "content_hash": current_hash, "error": ""})

	func fetch_pinned_appdata(hash: String, _if_none_match: String, callback: Callable) -> void:
		fetch_count += 1
		if pins.has(hash):
			callback.call({"status": 200, "body": pins[hash], "etag": "\"" + hash + "\"", "content_hash": hash, "error": ""})
		else:
			callback.call({"status": 404, "body": PackedByteArray(), "etag": "", "content_hash": "", "error": ""})

class MockRegistry extends RefCounted:
	var configs := {}
	func get_emulator(emulator_id: String) -> Dictionary:
		return configs.get(emulator_id, {})

class MockFirmware extends RefCounted:
	var destination := ""
	var applied_count := 0
	func get_firmware_directory(_emulator_id: String, _platform_slug: String = "", _core_id: String = "") -> String:
		return destination
	func clear_firmware_cache_for_platform(_platform_slug: String) -> void:
		pass
	func apply_force_pull_config(_platform_slug: String, _emulator_id: String) -> void:
		applied_count += 1

class MockLaunch extends Node:
	var registry
	var firmware

var _checks := 0
var _failures := 0
var _mock_network: MockNetwork

func _init() -> void:
	call_deferred("_run")

func _expect(condition: bool, label: String) -> void:
	_checks += 1
	if not condition:
		_failures += 1
		printerr("[identity-provisioning] FAIL: " + label)

func _make_zip(name: String, entries: Dictionary) -> PackedByteArray:
	var path := "user://" + name + ".zip"
	if FileAccess.file_exists(path):
		DirAccess.remove_absolute(path)
	var writer := ZIPPacker.new()
	writer.open(path, ZIPPacker.APPEND_CREATE)
	for entry in entries:
		writer.start_file(entry)
		writer.write_file(entries[entry])
	writer.close()
	var data := FileAccess.get_file_as_bytes(path)
	DirAccess.remove_absolute(path)
	return data

class FakeGame extends RefCounted:
	var platform_slug := "3ds"
	var romm_id := 1
	var file_path := ""
	var save_id := ""
	var title_id := ""
	func get_active_save_id() -> String: return save_id
	func get_active_title_id() -> String: return title_id

func _game() -> FakeGame:
	return FakeGame.new()

func _run() -> void:
	var p1 := _make_zip("identity-p1", {
		"nand/private/movable.sed": "KEY-ONE".to_utf8_buffer(),
		"sysdata/otp.bin": "OTP-ONE".to_utf8_buffer(),
	})
	var p2 := _make_zip("identity-p2", {
		"nand/private/movable.sed": "KEY-TWO".to_utf8_buffer(),
		"sysdata/otp.bin": "OTP-TWO".to_utf8_buffer(),
	})
	var h1 := Policy.md5_bytes(p1)
	var h2 := Policy.md5_bytes(p2)

	_mock_network = MockNetwork.new()
	root.get_node("SystemManager").network = _mock_network
	_mock_network.current_data = p1
	_mock_network.current_hash = h1
	_mock_network.pins[h1] = p1

	var registry := MockRegistry.new()
	registry.configs["azahar"] = JSON.parse_string(FileAccess.get_file_as_string("res://data/emulators/azahar.json"))
	var firmware := MockFirmware.new()
	firmware.destination = "user://identity-provisioning-destination"
	FSMCleanup.reset(firmware.destination)
	FSMWrite.text(firmware.destination + "/live-only.txt", "keep me")

	var host := MockLaunch.new()
	host.registry = registry
	host.firmware = firmware
	root.add_child(host)
	var identity_script = load("res://managers/launch_manager/identity_sub_manager.gd")
	var identity = identity_script.new()
	host.add_child(identity)

	var r1: Dictionary = await _sync(identity, _game(), "azahar")
	_expect(r1.get("status") == "ready", "initial current package sync succeeds")
	_expect(FSMRead.text(firmware.destination + "/nand/private/movable.sed") == "KEY-ONE", "initial package key material placed")
	_expect(FSMRead.text(firmware.destination + "/live-only.txt") == "keep me", "unrelated live file preserved")
	_expect(firmware.applied_count >= 1, "azahar force-pull config applied after identity install")
	_expect(not FileAccess.file_exists(firmware.destination + "/.kyodai-identity"), "identity install does not mark firmware ready")
	_expect(identity.get_active_record(_game(), "azahar").get("content_hash") == h1, "active hash tracks P1")
	_expect(identity.appdata_hash_for_upload(_game(), "azahar", {"remote": null}) == h1, "new save under P1 stamps H1")
	_expect(identity.appdata_hash_for_upload(_game(), "azahar", {"remote": {"appdata_hash": null}}) == "", "legacy null remote save is not stamped")

	_mock_network.current_data = p2
	_mock_network.current_hash = h2
	var r2: Dictionary = await _sync(identity, _game(), "azahar")
	_expect(r2.get("status") == "ready" and _mock_network.if_none_match_seen == "\"" + h1 + "\"", "current update uses conditional ETag")
	_expect(identity.get_active_record(_game(), "azahar").get("content_hash") == h2, "active hash updated to P2")
	_expect(FSMRead.text(firmware.destination + "/nand/private/movable.sed") == "KEY-TWO", "current P2 key material placed")

	var pin_result: Dictionary = await _prepare(identity, _game(), "azahar", {"appdata_hash": h1})
	_expect(pin_result.get("ready", false), "pinned P1 restores when save needs H1")
	_expect(identity.get_active_record(_game(), "azahar").get("source") == "pinned", "restored package records pinned source")
	_expect(FSMRead.text(firmware.destination + "/nand/private/movable.sed") == "KEY-ONE", "pinned P1 key material active after restore")

	var fetches_before := _mock_network.fetch_count
	var r3: Dictionary = await _sync(identity, _game(), "azahar")
	_expect(r3.get("status") == "ready" and _mock_network.fetch_count == fetches_before, "next launch does not overwrite pinned identity with current package")
	_expect(identity.get_active_record(_game(), "azahar").get("content_hash") == h1, "active hash remains pinned H1")

	_mock_network.pins.erase(h1)
	var missing_hash := Policy.md5_bytes("unavailable package".to_utf8_buffer())
	var blocked: Dictionary = await _prepare(identity, _game(), "azahar", {"appdata_hash": missing_hash})
	_expect(not blocked.get("ready", true), "missing pin without user confirmation blocks headless restore")
	_expect(FSMRead.text(firmware.destination + "/nand/private/movable.sed") == "KEY-ONE", "blocked restore does not silently substitute current identity")

	FSMCleanup.reset(firmware.destination)
	print("[identity-provisioning] %d/%d checks passed, %d failed" % [_checks - _failures, _checks, _failures])
	quit(1 if _failures > 0 else 0)

func _sync(identity, game, emulator_id: String) -> Dictionary:
	var state := {"done": false, "result": {}}
	identity.sync_for_game(game, emulator_id, func(result: Dictionary):
		state["result"] = result
		state["done"] = true
	)
	for _i in range(300):
		if state["done"]:
			break
		await process_frame
	return state["result"]

func _prepare(identity, game, emulator_id: String, remote: Dictionary) -> Dictionary:
	var state := {"done": false, "result": {}}
	identity.prepare_for_save_download(game, emulator_id, remote, func(result: Dictionary):
		state["result"] = result
		state["done"] = true
	)
	for _i in range(300):
		if state["done"]:
			break
		await process_frame
	return state["result"]

class FSMWrite:
	static func text(path: String, text: String) -> void:
		DirAccess.make_dir_recursive_absolute(path.get_base_dir())
		var file := FileAccess.open(path, FileAccess.WRITE)
		file.store_string(text)
		file.close()

class FSMRead:
	static func text(path: String) -> String:
		return FileAccess.get_file_as_string(path)

class FSMCleanup:
	static func reset(path: String) -> void:
		_delete(path)

	static func _delete(path: String) -> void:
		if not DirAccess.dir_exists_absolute(path):
			return
		var dir := DirAccess.open(path)
		if dir == null:
			return
		for file_name in dir.get_files():
			DirAccess.remove_absolute(path.path_join(file_name))
		for sub_name in dir.get_directories():
			_delete(path.path_join(sub_name))
		DirAccess.remove_absolute(path)
