extends SceneTree

const Policy = preload("res://utils/identity/identity_policy.gd")
const Layout = preload("res://utils/filesystem/extraction_layout.gd")

var _checks := 0
var _failures := 0

func _init() -> void:
	call_deferred("_run")

func _expect(condition: bool, label: String) -> void:
	_checks += 1
	if not condition:
		_failures += 1
		printerr("[identity-tests] FAIL: " + label)

func _run() -> void:
	_test_policy()
	_test_layouts()
	await _test_http_transport()
	print("[identity-tests] %d/%d checks passed, %d failed" % [_checks - _failures, _checks, _failures])
	quit(1 if _failures > 0 else 0)

func _test_policy() -> void:
	var hash := Policy.md5_bytes("ONE".to_utf8_buffer())
	_expect(hash == Policy.md5_bytes("ONE".to_utf8_buffer()), "md5_bytes is deterministic")
	_expect(Policy.is_valid_hash(hash), "md5 digest is a valid appdata hash")
	_expect(Policy.normalize_etag(" W/\"" + hash.to_upper() + "\" ") == hash, "weak quoted ETag normalizes to lowercase hash")
	_expect(Policy.normalize_etag("\"not-a-hash\"") == "", "invalid ETag rejected")
	_expect(Policy.upload_appdata_hash(hash, null) == hash, "new local save under active package stamps hash")
	_expect(Policy.upload_appdata_hash(hash, {"appdata_hash": null}) == "", "legacy null appdata_hash stays omitted")
	_expect(Policy.upload_appdata_hash(hash, {"appdata_hash": "0".repeat(32)}) == hash, "known identity writes stamp active hash")
	_expect(Policy.upload_appdata_hash(hash, null, true) == "", "explicit skip omits hash")
	_expect(not Policy.should_sync_current({"source": "pinned"}), "pinned identity is not replaced by current sync")
	_expect(Policy.should_sync_current({"source": "romm"}), "current identity may sync")

func _test_layouts() -> void:
	var azahar: Dictionary = JSON.parse_string(FileAccess.get_file_as_string("res://data/emulators/azahar.json"))
	var xemu: Dictionary = JSON.parse_string(FileAccess.get_file_as_string("res://data/emulators/xemu.json"))
	var x1box: Dictionary = JSON.parse_string(FileAccess.get_file_as_string("res://data/emulators/x1box.json"))
	_expect(azahar.has("identity") and xemu.has("identity") and x1box.has("identity"), "supported emulators declare identity destinations")
	var anchors: Array = azahar.get("identity", {}).get("anchors", [])
	var full_plan := Layout.plan(["nand/private/movable.sed", "sysdata/otp.bin", "sdmc/Nintendo 3DS/title"], {"expected_any": anchors})
	_expect(full_plan.get("status") == "already_canonical", "full 3DS app-data layout remains at user root")
	var wrapped_plan := Layout.plan(["identity/nand/private/movable.sed", "identity/sysdata/otp.bin"], {"expected_any": anchors})
	_expect(wrapped_plan.get("status") == "hoist" and wrapped_plan.get("payload_root") == "identity", "wrapped 3DS package hoists wrapper")
	var xemu_plan := Layout.plan(["wrapper/eeprom.bin"], {"expected_any": xemu.get("identity", {}).get("anchors", [])})
	_expect(xemu_plan.get("status") == "hoist" and xemu_plan.get("payload_root") == "wrapper", "eeprom wrapper hoists for xemu")
	_expect(JSON.parse_string(FileAccess.get_file_as_string("res://data/emulators/xbased.json")).has("identity"), "xbased identity destination is configured")

func _test_http_transport() -> void:
	var port := int(OS.get_environment("IDENTITY_TEST_PORT"))
	_expect(port > 0, "test server port supplied")
	var NetworkScript = load("res://managers/system_manager/network_sub_manager.gd")
	var network = NetworkScript.new()
	root.add_child(network)
	network._base_url = "http://127.0.0.1:%d" % port
	network._is_configured = true
	network._is_online = true
	network._token = "test-token"
	var expected_hash: String = OS.get_environment("IDENTITY_EXPECTED_HASH")

	var current: Dictionary = await _fetch_result(func(callback): network.fetch_appdata_value("identity", "3ds", "", callback))
	_expect(current.get("status") == 200 and current.get("error") == "", "current app-data GET returns 200")
	_expect(current.get("content_hash") == expected_hash, "current app-data content hash is package MD5")

	var cached: Dictionary = await _fetch_result(func(callback): network.fetch_appdata_value("identity", "3ds", "\"%s\"" % expected_hash, callback))
	_expect(cached.get("status") == 304, "current app-data conditional GET returns 304")

	var pinned: Dictionary = await _fetch_result(func(callback): network.fetch_pinned_appdata(expected_hash, "", callback))
	_expect(pinned.get("status") == 200 and pinned.get("content_hash") == expected_hash, "pinned package downloads by hash")

	var missing: Dictionary = await _fetch_result(func(callback): network.fetch_pinned_appdata("0".repeat(32), "", callback))
	_expect(missing.get("status") == 404, "missing pin returns 404 without throwing")

	var temp_file := "user://identity-upload-test.sav"
	var file := FileAccess.open(temp_file, FileAccess.WRITE)
	file.store_buffer("SAVE".to_utf8_buffer())
	file.close()
	var tagged: Dictionary = await _upload(network, temp_file, expected_hash)
	var tagged_url := str(tagged.get("data", {}).get("query", ""))
	_expect(tagged.get("error") == "" and ("appdata_hash=" + expected_hash) in tagged_url, "save upload includes appdata_hash query parameter")

	var untagged: Dictionary = await _upload(network, temp_file, "")
	var untagged_url := str(untagged.get("data", {}).get("query", ""))
	_expect(untagged.get("error") == "" and not ("appdata_hash=" in untagged_url), "empty appdata_hash is omitted")
	if FileAccess.file_exists(temp_file):
		DirAccess.remove_absolute(temp_file)

func _fetch_result(start: Callable) -> Dictionary:
	var state := {"done": false, "result": {}}
	start.call(func(result: Dictionary):
		state["result"] = result
		state["done"] = true
	)
	var frames := 0
	while not state["done"] and frames < 300:
		frames += 1
		await process_frame
	return state["result"]

func _upload(network, path: String, hash: String) -> Dictionary:
	var state := {"done": false, "data": {}, "error": "timeout"}
	network.upload_save(1, path, "azahar", "", "device-test", true, func(data: Dictionary, error: String):
		state["data"] = data
		state["error"] = error
		state["done"] = true
	, hash)
	var frames := 0
	while not state["done"] and frames < 300:
		frames += 1
		await process_frame
	return state
