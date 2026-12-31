class_name PortSupport
extends RefCounted

## Pure, autoload-free helpers shared by PortSubManager and the port test
## harness. Keeping these separate lets us validate dump matching, byte-order
## normalization and launch-argument construction without booting the whole app.

const N64_Z64_MAGIC := [0x80, 0x37, 0x12, 0x40]
const N64_V64_MAGIC := [0x37, 0x80, 0x40, 0x12]
const N64_N64_MAGIC := [0x40, 0x12, 0x37, 0x80]


static func setup_badge_label(tier: String) -> String:
	return "Guided" if tier == "guided" else ""


static func setup_tier_filter_label(tier: String) -> String:
	match tier:
		"auto_hash": return "Auto (hash)"
		"auto_verified": return "Auto (verified)"
		"auto_confirm": return "Auto (confirm)"
		"guided": return "Guided"
		"android_stage": return "Stage & pick"
	return tier.replace("_", " ").capitalize()


static func normalize_serial(value: String) -> String:
	var out := ""
	for ch in value.to_upper():
		if (ch >= "A" and ch <= "Z") or (ch >= "0" and ch <= "9"):
			out += ch
	return out


static func normalize_n64_bytes(data: PackedByteArray) -> PackedByteArray:
	"""Return a big-endian (.z64) copy of an N64 ROM regardless of whether the
	input was .z64 (native big-endian), .v64 (16-bit swapped), or .n64
	(little-endian words). Padding to a multiple of 4 bytes matches librecomp's
	own ROM loader, so XXH3_64 / SHA-1 checks agree with the original dump."""
	if data.size() < 4:
		return data
	var is_v64 := true
	var is_n64 := true
	var is_z64 := true
	for i in range(4):
		if data[i] != N64_V64_MAGIC[i]:
			is_v64 = false
		if data[i] != N64_N64_MAGIC[i]:
			is_n64 = false
		if data[i] != N64_Z64_MAGIC[i]:
			is_z64 = false
	var out := data.duplicate()
	if is_v64:
		for i in range(0, out.size() - 1, 2):
			var a := out[i]
			out[i] = out[i + 1]
			out[i + 1] = a
	elif is_n64:
		for i in range(0, out.size() - 3, 4):
			var a := out[i]
			var b := out[i + 1]
			var c := out[i + 2]
			var d := out[i + 3]
			out[i] = d
			out[i + 1] = c
			out[i + 2] = b
			out[i + 3] = a
	elif not is_z64:
		# Unknown/unsupported header: leave bytes untouched rather than
		# byte-swapping arbitrary data (safer for non-N64 input).
		return out
	return out


static func pad_to_multiple_of_4(data: PackedByteArray) -> PackedByteArray:
	var out := data.duplicate()
	while out.size() % 4 != 0:
		out.append(0)
	return out


static func sha1_of_bytes(data: PackedByteArray) -> String:
	var ctx := HashingContext.new()
	if ctx.start(HashingContext.HASH_SHA1) != OK:
		return ""
	ctx.update(data)
	return ctx.finish().hex_encode()


static func sha256_of_bytes(data: PackedByteArray) -> String:
	var ctx := HashingContext.new()
	if ctx.start(HashingContext.HASH_SHA256) != OK:
		return ""
	ctx.update(data)
	return ctx.finish().hex_encode()


static func sha1_of_file(path: String) -> String:
	return _hash_file(path, HashingContext.HASH_SHA1)


static func sha256_of_file(path: String) -> String:
	return _hash_file(path, HashingContext.HASH_SHA256)


static func _hash_file(path: String, algorithm: int) -> String:
	if not FileAccess.file_exists(path):
		return ""
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return ""
	var ctx := HashingContext.new()
	if ctx.start(algorithm) != OK:
		file.close()
		return ""
	while not file.eof_reached():
		ctx.update(file.get_buffer(1024 * 1024))
	file.close()
	return ctx.finish().hex_encode()


static func file_length(path: String) -> int:
	if not FileAccess.file_exists(path):
		return 0
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return 0
	var length := file.get_length()
	file.close()
	return length


static func crc32_of_bytes(data: PackedByteArray) -> String:
	var table := _crc32_table()
	var crc := 0xFFFFFFFF
	for byte in data:
		crc = (crc >> 8) ^ table[(crc ^ byte) & 0xFF]
	return "%08x" % (crc ^ 0xFFFFFFFF)


static func crc32_of_file(path: String) -> String:
	if not FileAccess.file_exists(path):
		return ""
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return ""
	var table := _crc32_table()
	var crc := 0xFFFFFFFF
	while not file.eof_reached():
		var chunk := file.get_buffer(1024 * 1024)
		for byte in chunk:
			crc = (crc >> 8) ^ table[(crc ^ byte) & 0xFF]
	file.close()
	return "%08x" % (crc ^ 0xFFFFFFFF)


static var _crc32_table_cache: Array[int] = []
static func _crc32_table() -> Array[int]:
	if not _crc32_table_cache.is_empty():
		return _crc32_table_cache
	for i in range(256):
		var c := i
		for _j in range(8):
			c = (c >> 1) ^ (0xEDB88320 if (c & 1) else 0)
		_crc32_table_cache.append(c)
	return _crc32_table_cache


static func sha1_of_normalized_n64_file(path: String) -> String:
	var data := FileAccess.get_file_as_bytes(path)
	if data.is_empty():
		return ""
	var normalized := pad_to_multiple_of_4(normalize_n64_bytes(data))
	return sha1_of_bytes(normalized)


static func stage_n64_normalized_copy(src_path: String, dst_path: String) -> String:
	"""Write a big-endian .z64 copy of an N64 ROM to dst_path. Returns the
	SHA-1 of the normalized staged copy (empty string on failure). Never writes
	over src_path (ROM library files are read-only for our purposes)."""
	if src_path == dst_path or not FileAccess.file_exists(src_path):
		return ""
	var data := FileAccess.get_file_as_bytes(src_path)
	if data.is_empty():
		return ""
	var normalized := pad_to_multiple_of_4(normalize_n64_bytes(data))
	var parent_dir := dst_path.get_base_dir()
	if not DirAccess.dir_exists_absolute(parent_dir):
		if DirAccess.make_dir_recursive_absolute(parent_dir) != OK:
			return ""
	var file := FileAccess.open(dst_path, FileAccess.WRITE)
	if file == null:
		return ""
	file.store_buffer(normalized)
	file.close()
	return sha1_of_bytes(normalized)


static func read_n64_game_code(path: String) -> String:
	if not FileAccess.file_exists(path):
		return ""
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return ""
	var header := file.get_buffer(0x40)
	file.close()
	if header.size() < 0x40:
		return ""
	# The cartridge code is stored at 0x3C in big-endian header order. Normalize
	# the header first so ID-only matching also works for archived .v64/.n64 dumps.
	header = normalize_n64_bytes(header)
	var code := ""
	for i in range(0x3C, 0x40):
		var b := header[i]
		if b == 0:
			continue
		code += String.chr(b)
	return code.to_upper()


static func matches_ids(required: Array, candidates: Array) -> bool:
	var norm_candidates: Array = []
	for c in candidates:
		var norm := normalize_serial(str(c))
		if norm != "":
			norm_candidates.append(norm)
	if norm_candidates.is_empty():
		return false
	for r in required:
		var req := normalize_serial(str(r))
		if req == "":
			continue
		for cand in norm_candidates:
			if cand.begins_with(req):
				return true
	return false


static func matches_iso9660(required: String, candidates: Array) -> bool:
	var req := normalize_serial(required)
	if req == "":
		return false
	for cand in candidates:
		if normalize_serial(str(cand)) == req:
			return true
	return false


static func matches_input(input: Dictionary, candidate: Dictionary) -> bool:
	"""Strict dump match for a required port input. candidate carries actual
	file facts: sha1, crc32, size, ids (cartridge/disc codes), file_name.
	This is the exact same priority order used by visibility and provisioning,
	so the Ports page can never offer a dump the provisioner would reject."""
	var match: Dictionary = input.get("match", {})
	var sha1s: Array = match.get("sha1", [])
	var candidate_sha1 := str(candidate.get("sha1", "")).to_lower()
	if not sha1s.is_empty() and candidate_sha1 != "":
		return candidate_sha1 in sha1s
	var sha256s: Array = match.get("sha256", [])
	var candidate_sha256 := str(candidate.get("sha256", "")).to_lower()
	if not sha256s.is_empty() and candidate_sha256 != "":
		return candidate_sha256 in sha256s
	var crc_dumps: Array = match.get("crc32", [])
	if not crc_dumps.is_empty() and str(candidate.get("crc32", "")) != "":
		var crc := str(candidate.get("crc32", "")).to_lower()
		var size := int(candidate.get("size", 0))
		for dump in crc_dumps:
			if not (dump is Dictionary):
				continue
			if str(dump.get("value", "")).to_lower() != crc:
				continue
			var expected_size := int(dump.get("size", 0))
			if expected_size == 0 or expected_size == size:
				return true
		return false
	if not sha1s.is_empty() or not sha256s.is_empty() or not crc_dumps.is_empty():
		# A strict hash contract was declared, but this candidate supplied no
		# usable hash fact. Extension/ID fallback is only for weaker input tiers.
		return false
	var ids: Array = match.get("ids", [])
	var raw_n64_id = match.get("n64_id", "")
	var n64_id := "" if raw_n64_id == null else str(raw_n64_id)
	if not ids.is_empty() or n64_id != "":
		var req_ids := ids.duplicate()
		if n64_id != "":
			req_ids.append(n64_id)
		return matches_ids(req_ids, candidate.get("ids", []))
	var raw_iso = match.get("iso9660", "")
	var iso := "" if raw_iso == null else str(raw_iso)
	if iso != "":
		return matches_iso9660(iso, candidate.get("ids", []))
	# Extension-only inputs: no declared hash/ID requirement exists, so an
	# extension match against the game's own file name is the whole contract.
	var exts: Array = input.get("extensions", [])
	if exts.is_empty():
		return true
	var fname := str(candidate.get("file_name", "")).to_lower()
	for ext in exts:
		if fname.ends_with("." + str(ext).to_lower().lstrip(".")):
			return true
	return false


static func substitute_placeholders(text: String, replacements: Dictionary) -> String:
	var out := text
	for key in replacements:
		out = out.replace(str(key), str(replacements[key]))
	return out


static func strip_unresolved_optional_args(args: Array, supplied_input_ids: Array, required_input_ids: Array = []) -> Array:
	"""Drop {input:<id>} tokens and their adjacent bare flag argument when the
	input is not supplied (optional DLC/update/key slots left unset), matching
	the upstream unresolved-input rule. Inline tokens ("--flag={input:x}") drop
	ONLY themselves — never popping an earlier flag — and IDs listed in
	required_input_ids are never stripped."""
	var optional_tokens := {}
	for i in range(args.size()):
		var a := str(args[i])
		var search_from := 0
		while true:
			var start := a.find("{input:", search_from)
			if start < 0:
				break
			var end := a.find("}", start)
			if end < 0:
				break
			var iid := a.substr(start + 7, end - start - 7)
			search_from = end + 1
			if supplied_input_ids.has(iid) or required_input_ids.has(iid):
				continue
			optional_tokens[i] = true
			break
	var out: Array = []
	for i in range(args.size()):
		if optional_tokens.has(i):
			var a := str(args[i])
			var eq_pos := a.find("=")
			var tok_pos := a.find("{input:")
			var is_inline_value := eq_pos >= 0 and eq_pos < tok_pos
			# Bare value following a bare flag ("--dlc", "{input:dlc}") also drops
			# that flag — only when it wasn't itself an unstripped placeholder.
			if not is_inline_value and i > 0 and not out.is_empty() and not optional_tokens.has(i - 1):
				var prev_raw := str(args[i - 1])
				if prev_raw.begins_with("-") and not prev_raw.contains("=") and str(out[out.size() - 1]) == prev_raw:
					out.pop_back()
			continue
		out.append(args[i])
	return out


static func build_launch_args(build: Dictionary, provisioned: Dictionary, install_dir: String, exe_path: String) -> Array:
	"""Resolve build.args and rom_delivery into the final process argv, with
	{exe}, {exe_dir}, {port_dir}/{port_data}/{port_config}/{port_localdata} and
	{input:<id>} placeholders replaced. Returns [] on unrecoverable issues."""
	var replacements := {
		"{exe}": exe_path,
		"{exe_dir}": exe_path.get_base_dir(),
		"{port_dir}": install_dir,
		"{port_data}": install_dir.path_join("port_data"),
		"{port_config}": install_dir.path_join("port_config"),
		"{config}": install_dir.path_join("port_config"),
		"{appdata}": install_dir.path_join("port_config"),
		"{port_localdata}": install_dir.path_join("port_localdata"),
		"{local}": install_dir.path_join("port_localdata"),
		"{home}": install_dir.path_join("port_localdata").path_join("home"),
		"{documents}": install_dir.path_join("port_localdata").path_join("documents"),
		"{game}": str(provisioned.get("input_paths", {}).get("game", install_dir.path_join("port_data").path_join("game"))),
	}
	var supplied_ids: Array = provisioned.get("input_paths", {}).keys()
	var resolved_args: Array = []
	for raw_arg in build.get("args", []):
		var arg := str(raw_arg)
		for iid in supplied_ids:
			arg = arg.replace("{input:" + str(iid) + "}", str(provisioned.input_paths[iid]))
		resolved_args.append(substitute_placeholders(arg, replacements))
	# Deliveries by CLI flag / positional argument come after the base template.
	var flag_args: Array = []
	var positional_args: Array = []
	for delivery in build.get("rom_delivery", []):
		var via := str(delivery.get("via", ""))
		var iid := str(delivery.get("input_id", ""))
		if iid == "" or not provisioned.input_paths.has(iid):
			continue
		var rom_path := str(provisioned.input_paths[iid])
		match via:
			"flag":
				var flag := str(delivery.get("flag", ""))
				if flag.ends_with("="):
					flag_args.append(flag + rom_path)
				else:
					flag_args.append(flag)
					flag_args.append(rom_path)
			"positional":
				positional_args.append(rom_path)
	var required_ids: Array = []
	for input in build.get("inputs", build.get("match_inputs", [])):
		if input is Dictionary and not bool(input.get("optional", false)):
			var iid := str(input.get("id", ""))
			if iid != "" and not required_ids.has(iid):
				required_ids.append(iid)
	var final_args: Array = [exe_path]
	final_args.append_array(build.get("inner_appimage_args", []))
	final_args.append_array(positional_args)
	final_args.append_array(strip_unresolved_optional_args(resolved_args, supplied_ids, required_ids))
	final_args.append_array(flag_args)
	return final_args


static func resolve_executable_candidates(candidates: Array, install_dir: String, max_depth: int = 3) -> String:
	"""Pick the first candidate that exists under install_dir (exact relative
	path first, then glob match). Returns absolute path or "" if none exists."""
	for candidate in candidates:
		var rel := str(candidate).replace("\\", "/").trim_prefix("./")
		if rel == "" or rel.begins_with("/") or rel.contains(".."):
			continue
		var exact := install_dir.path_join(rel)
		if FileAccess.file_exists(exact):
			return exact
	for candidate in candidates:
		var pattern := str(candidate)
		if not pattern.contains("*") and not pattern.contains("?"):
			continue
		var found := _find_file_recursive(install_dir, pattern, 0, max_depth)
		if found != "":
			return found
	return ""


static func _find_file_recursive(dir_path: String, pattern: String, depth: int, max_depth: int) -> String:
	if depth > max_depth:
		return ""
	var dir := DirAccess.open(dir_path)
	if dir == null:
		return ""
	dir.list_dir_begin()
	var file_name := dir.get_next()
	var found := ""
	while file_name != "" and found == "":
		if file_name != "." and file_name != ".." and file_name != "__MACOSX":
			var full := dir_path.path_join(file_name)
			if dir.current_is_dir():
				found = _find_file_recursive(full, pattern, depth + 1, max_depth)
			else:
				var base_pattern := pattern.get_file()
				if file_name.match(base_pattern) or full.match(pattern) or full.match("*/" + pattern):
					found = full
		file_name = dir.get_next()
	dir.list_dir_end()
	return found


static func find_file_recursive(root: String, file_name: String, max_depth: int = 4) -> String:
	if root == "":
		return ""
	return _find_named_file_recursive(root, file_name.to_lower(), 0, max_depth)


static func _find_named_file_recursive(dir_path: String, target_name: String, depth: int, max_depth: int) -> String:
	if depth > max_depth:
		return ""
	var dir := DirAccess.open(dir_path)
	if dir == null:
		return ""
	dir.list_dir_begin()
	var file_name := dir.get_next()
	var found := ""
	while file_name != "" and found == "":
		if file_name != "." and file_name != ".." and file_name != "__MACOSX":
			var full := dir_path.path_join(file_name)
			if dir.current_is_dir():
				found = _find_named_file_recursive(full, target_name, depth + 1, max_depth)
			elif file_name.to_lower() == target_name:
				found = full
		file_name = dir.get_next()
	dir.list_dir_end()
	return found


static func copy_file_bytes(src_path: String, dst_path: String) -> bool:
	var data := FileAccess.get_file_as_bytes(src_path)
	if data.is_empty() and file_length(src_path) != 0:
		return false
	var dir_path := dst_path.get_base_dir()
	if not DirAccess.dir_exists_absolute(dir_path):
		var err := DirAccess.make_dir_recursive_absolute(dir_path)
		if err != OK:
			return false
	var out := FileAccess.open(dst_path, FileAccess.WRITE)
	if out == null:
		return false
	out.store_buffer(data)
	out.close()
	return true


static func link_or_copy(src_path: String, dst_path: String) -> bool:
	"""Hardlink when possible (same volume, Linux), otherwise byte-copy."""
	if src_path == dst_path:
		return true
	# Never let a stale staged ROM shadow the newly verified source: ln -f
	# replaces hardlinks atomically on Linux, and WRITE truncates on copy fallback.
	if OS.get_name() == "Linux":
		var code := OS.execute("ln", ["-f", src_path, dst_path], [], false)
		if code == 0:
			return true
	return copy_file_bytes(src_path, dst_path)
