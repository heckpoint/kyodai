extends SceneTree

var SigilSaveSync
var ContentHash

var _checks = 0
var _failures = 0

class TestRegistry extends RefCounted:
	var configs = {}
	func get_emulator(emulator_id: String) -> Dictionary:
		return configs.get(emulator_id, {})

func _init() -> void:
	call_deferred("_run")

func _expect(condition: bool, label: String) -> void:
	_checks += 1
	if not condition:
		_failures += 1
		printerr("[xbox-sync-tests] FAIL: " + label)

class FakeGame extends RefCounted:
	var platform_slug = "xbox"
	var romm_id = 4242
	var file_path = ""
	var save_id = "4D530064"
	var title_id = "4D530064"
	func get_active_save_id() -> String: return save_id
	func get_active_title_id() -> String: return title_id

func _game() -> FakeGame:
	var game = FakeGame.new()
	game.platform_slug = "xbox"
	game.romm_id = 4242
	game.file_path = OS.get_environment("XBOX_ROM_PATH")
	game.save_id = "4D530064"
	game.title_id = "4D530064"
	return game

func _run() -> void:
	SigilSaveSync = load("res://utils/saves/sigil_save_sync.gd")
	ContentHash = load("res://utils/sync/content_hash.gd")
	var launch_manager = root.get_node("LaunchManager")
	var registry = TestRegistry.new()
	for id in ["xemu", "x1box", "xbased"]:
		registry.configs[id] = JSON.parse_string(FileAccess.get_file_as_string("res://data/emulators/" + id + ".json"))
	launch_manager.registry = registry

	var game = _game()
	_test_xbased(game)
	_test_drive_layout(game, "xemu")
	OS.set_environment("PLATFORM_NAME_OVERRIDE", "android")
	_test_drive_layout(game, "x1box")
	OS.set_environment("PLATFORM_NAME_OVERRIDE", "")

	print("[xbox-sync-tests] %d/%d checks passed, %d failed" % [_checks - _failures, _checks, _failures])
	quit(1 if _failures > 0 else 0)

func _test_xbased(game) -> void:
	var root = SigilSaveSync.save_root("xbased", "xbox")
	_expect(root.ends_with("xbased/hdd"), "xbased HDD root comes from xbased.ini")
	var found = SigilSaveSync.discover(game, "xbased")
	_expect(found.size() == 1, "xbased collect discovers one unit")
	if found.is_empty():
		return
	_expect(str(found[0].get("file_name")) == "4D530064.zip", "xbased artifact uses save_id casing")
	_expect(ContentHash.compute_content_hash(str(found[0].get("file_path"))) != "", "xbased unit hashes locally")

	var unit_path = str(found[0]["file_path"])
	var second_root = root + "-second"
	DirAccess.make_dir_recursive_absolute(second_root)
	var ini_path = root.get_base_dir() + "/xbased.ini"
	var file = FileAccess.open(ini_path, FileAccess.WRITE)
	file.store_string("hdd = " + second_root + "\n")
	file.close()

	var snapshot = SigilSaveSync.snapshot_path(game, "xbased")
	_expect(SigilSaveSync.restore_to_snapshot(game, "xbased", unit_path, snapshot), "xbased restore writes HDD and rebuilds snapshot")
	_expect(FileAccess.get_file_as_string(second_root + "/Partition1/UDATA/4d530064/save.dat") == "XBASED-SAVE", "restored xbased save content matches")

func _test_drive_layout(game, emulator_id: String) -> void:
	var layout: String = str(SigilSaveSync.driver_config(emulator_id).get("layout", ""))
	_expect(layout != "", emulator_id + " layout maps to sigil")
	var root = SigilSaveSync.save_root(emulator_id, "xbox")
	_expect(root != "", emulator_id + " root resolves from xemu.toml")
	var found = SigilSaveSync.discover(game, emulator_id)
	_expect(found.size() == 1, emulator_id + " collect discovers save unit on drive image")
	if found.is_empty():
		return
	var collected_hash = ContentHash.compute_content_hash(str(found[0]["file_path"]))
	_expect(collected_hash != "", emulator_id + " collected unit hashes locally")
	var unit_path = str(found[0]["file_path"])
	var snapshot = SigilSaveSync.snapshot_path(game, emulator_id)
	_expect(SigilSaveSync.restore_to_snapshot(game, emulator_id, unit_path, snapshot), emulator_id + " restore into drive image and recollect succeeds")
	_expect(ContentHash.compute_content_hash(snapshot) == collected_hash, emulator_id + " round-trip unit content hash matches")
