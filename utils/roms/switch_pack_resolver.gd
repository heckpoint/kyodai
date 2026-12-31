class_name SwitchPackResolver
extends RefCounted

## Pure helpers for RomM Switch folder ROMs ("file packs").
##
## Verified live layout (RomM API with_files=true):
##   rom.full_path = "roms/switch/Animal Crossing - New Horizons"
##   files[] base:   file_name="Animal Crossing New Horizons.nsp",
##                   file_path="roms/switch/Animal Crossing - New Horizons",
##                   is_top_level=true, category="game"
##   files[] update: file_path=".../Animal Crossing - New Horizons/update",
##                   is_top_level=false, category="update"
##   files[] dlc:    file_path=".../Animal Crossing - New Horizons/dlc",
##                   is_top_level=false, category="dlc"
## Note: RomM's has_multiple_files is FALSE for these folder packs (it counts
## top-level entries). Detect folder packs via fs_extension == "" / rom_files.
## Uses only native DirAccess/FileAccess (no FSM/autoload preloads) so there are
## zero script-preload cycles and every function is worker-thread safe.

const CONTAINER_EXTS := ["nsp", "xci", "nsz", "xcz", "nup"]
const NON_PAYLOAD_CATEGORIES := ["manual", "walkthrough", "soundtrack", "screenshot", "cheat"]


static func _file_exists(path: String) -> bool:
	if path == "":
		return false
	if path.begins_with("user://") or path.begins_with("res://"):
		return FileAccess.file_exists(path)
	return FileAccess.file_exists(path)


static func _dir_exists(path: String) -> bool:
	if path == "":
		return false
	return DirAccess.dir_exists_absolute(path)


static func _file_size(path: String) -> int:
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null:
		return -1
	var n := f.get_length()
	f.close()
	return n


static func is_container_ext(ext: String) -> bool:
	return ext.trim_prefix(".").to_lower() in CONTAINER_EXTS


static func is_folder_data(data: Dictionary) -> bool:
	# A Switch entry is a server folder ROM when fs_extension is empty (not a
	# loose .nsp/.xci file). Loose .nsp/.xci entries keep legacy flat handling.
	var fs_ext := str(data.get("fs_extension", "")).trim_prefix(".").to_lower()
	if fs_ext in CONTAINER_EXTS:
		return false
	var files = data.get("files", [])
	return files is Array and files.size() > 0


static func is_folder_game(game) -> bool:
	if game == null or game.platform_slug != "switch":
		return false
	if game.has_local_copy and game.file_path != "":
		# A local loose container file (e.g. an existing .nsp whose local copy was
		# carried over from an older removed loose-ROM row onto a folder-pack row)
		# must keep being treated and launched as a loose file, not a pack folder.
		if _file_exists(game.file_path):
			return false
		if _dir_exists(game.file_path):
			return true
	if not game.rom_files.is_empty() and not is_container_ext(str(game.file_name).get_extension()):
		return true
	return false


static func _safe_segment(seg: String) -> bool:
	if seg == "" or seg == "." or seg == "..":
		return false
	if seg.contains("/") or seg.contains("\\") or seg.contains(char(0)):
		return false
	return true


static func _safe_rel_dir(rel_dir: String) -> String:
	if rel_dir == "":
		return ""
	var clean := rel_dir.strip_edges().trim_prefix("/").trim_suffix("/").replace("\\", "/")
	if clean == "":
		return ""
	for part in clean.split("/", false):
		if not _safe_segment(part):
			return ""
	return clean


static func role_class_for(rel_dir: String, category: String, is_top_level: bool, file_name: String) -> String:
	var ext := file_name.get_extension().to_lower()
	var top_seg := ""
	if rel_dir != "":
		top_seg = rel_dir.split("/")[0].to_lower()
	var cat := category.to_lower().strip_edges()
	if cat in NON_PAYLOAD_CATEGORIES:
		return "other"
	if top_seg == "dlc" or cat == "dlc":
		return "dlc" if is_container_ext(ext) else "other"
	if top_seg == "update" or cat in ["update", "patch"]:
		return "update" if is_container_ext(ext) else "other"
	if ext == "keys":
		return "keys"
	# Base/game container: must be a container file and not under update/dlc.
	if is_container_ext(ext) and cat in ["", "game"] and top_seg in ["", "base"]:
		return "base"
	# Top-level container file from a pack even if RomM category defaulted oddly:
	if is_container_ext(ext) and is_top_level and top_seg == "":
		return "base"
	return "other"


## Normalizes RomM data["files"] into compact persisted descriptors stored on
## GameResource.rom_files and the games.rom_files JSON column.
static func build_rom_files_index(data: Dictionary) -> Array:
	var out: Array = []
	var rom_full_path := str(data.get("full_path", "")).rstrip("/")
	var raw_files = data.get("files", [])
	if not (raw_files is Array):
		return out
	for f in raw_files:
		if not (f is Dictionary):
			continue
		if bool(f.get("missing_from_fs", false)):
			continue
		var file_name := str(f.get("file_name", ""))
		if not _safe_segment(file_name):
			continue
		var category := str(f.get("category", "game"))
		if category == "" or category == "<null>" or category == "None":
			category = "game"
		var is_top := bool(f.get("is_top_level", false))
		var file_path := str(f.get("file_path", "")).rstrip("/")
		var rel_dir := ""
		if rom_full_path != "" and file_path == rom_full_path:
			rel_dir = ""
		elif rom_full_path != "" and file_path.begins_with(rom_full_path + "/"):
			rel_dir = _safe_rel_dir(file_path.substr(rom_full_path.length() + 1))
		elif is_top:
			rel_dir = ""
		elif category.to_lower() in ["update", "patch"]:
			rel_dir = "update"
		elif category.to_lower() == "dlc":
			rel_dir = "dlc"
		var rel_path := (rel_dir + "/" if rel_dir != "" else "") + file_name
		var rc := role_class_for(rel_dir, category, is_top, file_name)
		out.append({
			"id": int(f.get("id", 0)),
			"file_name": file_name,
			"rel_dir": rel_dir,
			"rel_path": rel_path,
			"category": category,
			"role_class": rc,
			"is_top_level": is_top,
			"size": int(f.get("file_size_bytes", 0)),
		})
	return out


static func _entry_role(entry: Dictionary) -> String:
	return str(entry.get("role_class", ""))


static func _entry_rel(entry: Dictionary) -> String:
	var rp := str(entry.get("rel_path", ""))
	if rp != "":
		# Re-validate each segment defensively (never allow traversal).
		for part in rp.replace("\\", "/").split("/", false):
			if not _safe_segment(part):
				return ""
		return rp.replace("\\", "/").trim_prefix("/")
	var rd := _safe_rel_dir(str(entry.get("rel_dir", "")))
	var fn := str(entry.get("file_name", ""))
	if not _safe_segment(fn):
		return ""
	return (rd + "/" if rd != "" else "") + fn


static func _sort_entries(entries: Array) -> Array:
	# Prefer .nsp then .xci then compressed containers, then deterministic path.
	var rank := {"nsp": 0, "xci": 1, "nsz": 2, "xcz": 3, "nup": 4}
	var copy: Array = entries.duplicate()
	copy.sort_custom(func(a: Dictionary, b: Dictionary) -> bool:
		var ea := str(a.get("file_name", "")).get_extension().to_lower()
		var eb := str(b.get("file_name", "")).get_extension().to_lower()
		var ra: int = int(rank.get(ea, 9))
		var rb: int = int(rank.get(eb, 9))
		if ra != rb:
			return ra < rb
		return str(a.get("rel_path", "")) < str(b.get("rel_path", ""))
	)
	return copy


## Entries downloaded & verified as pack payload (game/update/dlc containers +
## optional .keys files), excluding manual/media categories.
static func payload_files(rom_files: Array) -> Array:
	var out: Array = []
	for e in rom_files:
		if not (e is Dictionary):
			continue
		var cat := str(e.get("category", "")).to_lower()
		if cat in NON_PAYLOAD_CATEGORIES:
			continue
		var rc := _entry_role(e)
		if rc in ["base", "update", "dlc", "keys"]:
			out.append(e)
	return out


static func entries_by_role(rom_files: Array, role: String) -> Array:
	var out: Array = []
	for e in rom_files:
		if e is Dictionary and _entry_role(e) == role:
			out.append(e)
	if role == "dlc":
		var dlc_copy: Array = out.duplicate()
		dlc_copy.sort_custom(func(a: Dictionary, b: Dictionary) -> bool:
			return str(a.get("file_name", "")).nocasecmp_to(str(b.get("file_name", ""))) < 0
		)
		return dlc_copy
	if role == "keys":
		return out
	return _sort_entries(out) if role in ["base", "update"] else out


static func local_path_for_entry(pack_dir: String, entry: Dictionary) -> String:
	if pack_dir == "":
		return ""
	var rel := _entry_rel(entry)
	if rel == "":
		return ""
	return pack_dir.rstrip("/") + "/" + rel


## Resolves the base game container (.nsp/.xci etc.) inside a local pack folder.
## Never returns a file from update/ or dlc/ subfolders. Pure worker-safe IO.
static func resolve_base_container(pack_dir: String, rom_files: Array) -> String:
	if pack_dir == "" or not _dir_exists(pack_dir):
		return ""
	for entry in entries_by_role(rom_files, "base"):
		var p := local_path_for_entry(pack_dir, entry)
		if p != "" and _file_exists(p):
			return p
	# Fallback filesystem scan (root of pack, then base/ subfolder only):
	var candidates: Array[String] = []
	for sub in ["", "base"]:
		var dir_path := pack_dir.rstrip("/") if str(sub) == "" else pack_dir.rstrip("/") + "/base"
		var d := DirAccess.open(dir_path)
		if d == null:
			continue
		d.list_dir_begin()
		var fn := d.get_next()
		while fn != "":
			if fn != "." and fn != ".." and not d.current_is_dir() and is_container_ext(fn.get_extension()):
				candidates.append(dir_path + "/" + fn)
			fn = d.get_next()
	if candidates.is_empty():
		return ""
	var dicts: Array = []
	for c in candidates:
		dicts.append({"file_name": c.get_file(), "rel_path": c})
	return str(_sort_entries(dicts)[0].get("rel_path", ""))


## True when base resolves and all payload entries exist locally with expected
## sizes (used by filesystem scan completeness on the DB worker).
static func pack_is_complete_local(pack_dir: String, rom_files: Array) -> bool:
	if pack_dir == "" or not _dir_exists(pack_dir):
		return false
	if resolve_base_container(pack_dir, rom_files) == "":
		return false
	for entry in payload_files(rom_files):
		var p := local_path_for_entry(pack_dir, entry)
		if p == "" or not _file_exists(p):
			return false
		var expected := int(entry.get("size", 0))
		if expected > 0 and int(_file_size(p)) != expected:
			return false
	return true


## Extracts 16-hex Switch title/content IDs from a filename or text string.
static func bracket_ids(text: String) -> Array[String]:
	var out: Array[String] = []
	var re := RegEx.new()
	re.compile("([0-9A-Fa-f]{16})")
	for m in re.search_all(text):
		var id: String = str(m.get_string(1)).to_upper()
		if not out.has(id):
			out.append(id)
	return out
