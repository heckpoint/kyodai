extends RefCounted

## Runs bundled sigil's collect/restore JSON commands synchronously.

const FSM = preload("res://managers/system_manager/filesystem_sub_manager.gd")
const SigilRunner = preload("res://utils/identity/sigil_runner.gd")

static func native_path(path: String) -> String:
	if path.begins_with("user://") or path.begins_with("res://"):
		return ProjectSettings.globalize_path(path)
	return path

static func is_native_path(path: String) -> bool:
	return path != "" and not path.contains("://")

static func collect(game_rom_path: String, core: String, root: String, state_path: String, unit_out: String, extra_options: Array = []) -> Dictionary:
	var args: Array = ["collect"]
	args.append_array(_game_args(game_rom_path, core, root))
	_add_extra_options(args, extra_options)
	_add_state_args(args, state_path, unit_out != "")
	if unit_out != "":
		FSM.make_dir_recursive(unit_out.get_base_dir())
		args.append("--unit-out=" + native_path(unit_out))
	return _run(args)

static func restore(game_rom_path: String, core: String, root: String, unit_path: String, state_path: String, overwrite_local: bool, unit_name: String = "", extra_options: Array = []) -> Dictionary:
	var args: Array = ["restore"]
	args.append_array(_game_args(game_rom_path, core, root))
	_add_extra_options(args, extra_options)
	_add_state_args(args, state_path, true)
	args.append("--unit=" + native_path(unit_path))
	if unit_name != "":
		args.append("--unit-name=" + unit_name)
	if overwrite_local:
		args.append("--overwrite-local")
	return _run(args)

static func _game_args(game_rom_path: String, core: String, root: String) -> Array:
	var args := ["--rom=" + native_path(game_rom_path), "--core=" + core, "--root=" + native_path(root)]
	return args

static func _add_extra_options(args: Array, extra_options: Array) -> void:
	for option in extra_options:
		var text := str(option)
		args.append(text if text.begins_with("--option=") else "--option=" + text)

static func _add_state_args(args: Array, state_path: String, write_out: bool) -> void:
	if state_path == "":
		return
	FSM.make_dir_recursive(state_path.get_base_dir())
	if FSM.file_exists(state_path):
		args.append("--state=" + native_path(state_path))
	if write_out:
		args.append("--state-out=" + native_path(state_path))

static func _run(args: Array) -> Dictionary:
	var sigil_path: String = SigilRunner._get_sigil_path()
	if sigil_path == "":
		return {"success": false, "error": "Sigil binary unavailable"}
	var abs_sigil := native_path(sigil_path)
	var output: Array = []
	var exit_code := OS.execute(abs_sigil, args, output, true)
	var text := "\n".join(output)
	var parsed = JSON.parse_string(text)
	if exit_code == 0 and parsed is Dictionary:
		return {"success": true, "data": parsed}
	if parsed is Dictionary and parsed.has("error"):
		var err: Dictionary = parsed["error"]
		return {
			"success": false,
			"exit_code": exit_code,
			"code": int(err.get("code", -1)),
			"name": str(err.get("name", "error")),
			"error": str(err.get("message", "sigil command failed")),
			"problem": str(err.get("problem", "")),
		}
	return {"success": false, "exit_code": exit_code, "error": "Sigil failed (%d): %s" % [exit_code, text.strip_edges()]}
