extends Node

var ContentHash
var SigilSaveSync

class FakeRegistry extends RefCounted:
	var configs := {}
	var _platforms_data := {}
	func get_emulator(emulator_id: String) -> Dictionary:
		return configs.get(emulator_id, {})
	func get_emulator_architecture(emulator_id: String) -> String:
		if emulator_id == "x1box":
			return "xemu"
		return emulator_id

class FakeIdentity extends RefCounted:
	var hash_value := "a".repeat(32)
	func appdata_hash_for_upload(_game, _emulator_id: String, _upload: Dictionary) -> String:
		return hash_value
	func prepare_for_save_download(_game, _emulator_id: String, _remote: Dictionary, callback: Callable) -> void:
		callback.call({"ready": true, "message": ""})

class FakeNetwork extends RefCounted:
	var next_id := 10
	var server_units := {}
	var last_upload := {}
	var fsm

	func upload_save(_rom_id: int, file_path: String, _emulator: String, _slot: String, _device_id: String, _overwrite: bool, callback: Callable, appdata_hash: String = "") -> void:
		next_id += 1
		var stored := "user://identity/strategy-server/%d.zip" % next_id
		fsm.make_dir_recursive(stored.get_base_dir())
		fsm.copy_file(file_path, stored)
		var content_hash := ContentHash.compute_content_hash(stored)
		server_units[next_id] = {"path": stored, "hash": content_hash}
		last_upload = {"name": file_path.get_file(), "appdata_hash": appdata_hash, "content_hash": content_hash, "id": next_id}
		callback.call({"id": next_id, "content_hash": content_hash}, "")

	func download_save(save_id: int, _device_id: String, destination_path: String, callback: Callable) -> void:
		if not server_units.has(save_id):
			callback.call(false, 404, "missing")
			return
		fsm.make_dir_recursive(destination_path.get_base_dir())
		fsm.copy_file(server_units[save_id]["path"], destination_path)
		callback.call(true, 200, "")

	func confirm_save_downloaded(_save_id: int, _device_id: String, callback: Callable) -> void:
		callback.call({"ok": true}, "")

var _checks := 0
var _failures := 0
var fsm

func _ready() -> void:
	call_deferred("_run")

func _expect(condition: bool, label: String) -> void:
	_checks += 1
	if not condition:
		_failures += 1
		printerr("[game-save-strategy] FAIL: " + label)

func _run() -> void:
	fsm = load("res://managers/system_manager/filesystem_sub_manager.gd")
	ContentHash = load("res://utils/sync/content_hash.gd")
	SigilSaveSync = load("res://utils/saves/sigil_save_sync.gd")

	var xdg := OS.get_environment("XDG_DATA_HOME") + "/strategy-xbased"
	DirAccess.make_dir_recursive_absolute(xdg + "/hdd/Partition1/UDATA/4d530064")
	_write(xdg + "/hdd/Partition1/UDATA/4d530064/save.dat", "ORIGINAL-SAVE")
	var registry := FakeRegistry.new()
	for id in ["xemu", "x1box", "xbased"]:
		registry.configs[id] = JSON.parse_string(FileAccess.get_file_as_string("res://data/emulators/" + id + ".json"))
	var launch_manager = get_tree().root.get_node("LaunchManager")
	launch_manager.registry = registry
	# Point the ini's hdd key at the fresh strategy folder.
	var real_root: String = SigilSaveSync.save_root("xbased", "xbox")
	var real_dir: String = real_root.get_base_dir()
	DirAccess.make_dir_recursive_absolute(real_dir)
	_write(real_dir + "/xbased.ini", "hdd = " + xdg + "/hdd\n")

	launch_manager.identity = FakeIdentity.new()

	var network := FakeNetwork.new()
	network.fsm = fsm
	get_tree().root.get_node("SystemManager").network = network

	var game := GameResource.new()
	game.platform_slug = "xbox"
	game.romm_id = 777
	game.file_path = OS.get_environment("XBOX_ROM_PATH")
	game.save_id = "4D530064"
	game.title_id = "4D530064"

	var script = load("res://managers/data_manager/game_save_sub_manager.gd")
	var saves = script.new()
	get_tree().root.add_child(saves)

	var discovered: Array = saves._discover_emulator_saves("xbased", xdg + "/hdd", game)
	_expect(discovered.size() == 1, "strategy discovers one canonical xbased unit")
	if discovered.is_empty():
		get_tree().quit(1)
		return
	_expect(str(discovered[0].get("file_name")) == "4D530064.zip", "strategy local file_name matches sigil artifact")
	_expect(saves.uses_folder_saves("xbased", "xbox"), "xbased uses unit folder flow")
	for layout_id in ["xemu", "x1box", "xbased"]:
		_expect(saves.uses_folder_saves(layout_id, "xbox"), layout_id + " uses sigil unit flow")
		_expect(saves._get_strategy(layout_id, "zip").is_valid(), layout_id + " resolves generic sigil zip strategy")

	var uploaded: Dictionary = await _call_with_bool(func(callback):
		saves._execute_save_upload(game, "xbased", {"local": discovered[0], "remote": null}, "device-test", "2026-12-28 00:00:00", true, callback)
	)
	_expect(uploaded.get("success", false), "xbased upload succeeds")
	_expect(network.last_upload.get("appdata_hash") == "a".repeat(32), "xbased upload passes appdata_hash to transport")
	_expect(str(network.last_upload.get("name")) == "4D530064.zip", "xbased upload file_name matches unit artifact")

	_write(xdg + "/hdd/Partition1/UDATA/4d530064/save.dat", "WRONG-LOCAL")
	var remote := {
		"id": network.last_upload["id"],
		"file_name": network.last_upload["name"],
		"content_hash": network.last_upload["content_hash"],
		"appdata_hash": network.last_upload["appdata_hash"],
	}
	var downloaded: Dictionary = await _call_with_bool(func(callback):
		saves._execute_save_download(game, "xbased", remote, discovered[0], "device-test", "2026-12-28 00:00:00", callback)
	)
	_expect(downloaded.get("success", false), "xbased download and restore succeeds")
	_expect(FileAccess.get_file_as_string(xdg + "/hdd/Partition1/UDATA/4d530064/save.dat") == "ORIGINAL-SAVE", "sigil restore wrote expected save content to HDD")

	print("[game-save-strategy] %d/%d checks passed, %d failed" % [_checks - _failures, _checks, _failures])
	get_tree().quit(1 if _failures > 0 else 0)

func _call_with_bool(start: Callable) -> Dictionary:
	var state := {"done": false, "success": false}
	start.call(func(success: bool):
		state["success"] = success
		state["done"] = true
	)
	for _i in range(600):
		if state["done"]:
			break
		await get_tree().process_frame
	return state

func _write(path: String, content: String) -> void:
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	var file := FileAccess.open(path, FileAccess.WRITE)
	file.store_string(content)
	file.close()
