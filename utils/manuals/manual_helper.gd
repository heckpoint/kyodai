class_name ManualHelper
extends RefCounted

## RomM manual metadata parsing and cache policy. Descriptors retain server-
## relative paths so changing the configured RomM origin does not invalidate
## them; NetworkSubManager applies origin/auth checks when a file is opened.

const CACHE_ROOT := "user://cache/manuals"
const MAX_CACHE_BYTES := 256 * 1024 * 1024

static func entries_from_rom(data: Dictionary) -> Array[Dictionary]:
	var entries: Array[Dictionary] = []
	var romm_id := int(data.get("id", 0))
	var updated_at := _present_string(data.get("updated_at", ""))
	var cache_bust := "?v=" + updated_at.uri_encode() if updated_at != "" else ""

	var primary_path := _present_string(data.get("path_manual", ""))
	if bool(data.get("has_manual", false)) and _safe_relative_path(primary_path):
		var file_name := primary_path.get_file()
		entries.append({
			"romm_id": romm_id,
			"manual_id": "primary",
			"file_name": file_name,
			"title": "Scraped manual",
			"download_path": "/assets/romm/resources/" + primary_path.trim_prefix("/") + cache_bust,
			"file_size_bytes": 0,
			"kind": _kind_for_filename(file_name),
			"updated_at": updated_at,
		})

	var files = data.get("files", [])
	if files is Array:
		for file in files:
			if not file is Dictionary:
				continue
			if str(file.get("category", "")) != "manual" or bool(file.get("missing_from_fs", false)):
				continue
			var file_id := int(file.get("id", 0))
			var file_name := _present_string(file.get("file_name", ""))
			if file_id <= 0 or not _safe_relative_path(file_name):
				continue
			var title := file_name.get_file().get_basename()
			var doc_meta = file.get("doc_meta", {})
			if doc_meta is Dictionary:
				var doc_title := _present_string(doc_meta.get("title", ""))
				if doc_title != "":
					title = doc_title
			if title == "":
				title = "Manual %d" % file_id
			entries.append({
				"romm_id": romm_id,
				"manual_id": "file-%d" % file_id,
					"file_name": file_name,
				"title": title,
				# RomM's file-content route uses the RomFile id, not the parent ROM id.
				"download_path": "/api/roms/%d/files/content/%s%s" % [file_id, file_name.uri_encode(), cache_bust],
				"file_size_bytes": int(file.get("file_size_bytes", file.get("file_size", 0))),
					"kind": _kind_for_filename(file_name),
				"updated_at": updated_at,
			})
	return entries

static func is_pdf(entry: Dictionary) -> bool:
	return str(entry.get("kind", "")).to_lower() == "pdf"

static func cache_path(entry: Dictionary) -> String:
	var identity := "%d|%s|%s|%s" % [
		int(entry.get("romm_id", 0)),
		str(entry.get("manual_id", "")),
		str(entry.get("updated_at", "")),
		str(entry.get("download_path", "")),
	]
	return CACHE_ROOT + "/" + identity.sha256_text() + ".pdf"

static func partial_cache_path(entry: Dictionary) -> String:
	return cache_path(entry) + ".kyodai_partial"

static func prune_cache() -> void:
	var dir := DirAccess.open(CACHE_ROOT)
	if dir == null:
		return
	var entries: Array[Dictionary] = []
	var total_bytes := 0
	for file_name in dir.get_files():
		var path := CACHE_ROOT + "/" + file_name
		var size := _file_size(path)
		total_bytes += size
		entries.append({"path": path, "size": size, "modified": FileAccess.get_modified_time(path)})
	if total_bytes <= MAX_CACHE_BYTES:
		return
	entries.sort_custom(func(a: Dictionary, b: Dictionary) -> bool:
		return int(a.modified) < int(b.modified)
	)
	for entry in entries:
		if total_bytes <= MAX_CACHE_BYTES:
			break
		if DirAccess.remove_absolute(entry.path) == OK:
			total_bytes -= int(entry.size)

static func _file_size(path: String) -> int:
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return 0
	var size := file.get_length()
	file.close()
	return size

static func has_pdf_signature(path: String) -> bool:
	if not FileAccess.file_exists(path):
		return false
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return false
	var signature := file.get_buffer(5)
	file.close()
	return signature == PackedByteArray([0x25, 0x50, 0x44, 0x46, 0x2d]) # %PDF-

static func _kind_for_filename(file_name: String) -> String:
	var extension := file_name.get_extension().to_lower()
	if extension == "" or extension == "pdf":
		return "pdf"
	if extension == "md":
		return "md"
	return extension

static func _present_string(value: Variant) -> String:
	if value == null:
		return ""
	var text := str(value).strip_edges()
	return "" if text in ["", "null", "<null>", "None"] else text

static func _safe_relative_path(path: String) -> bool:
	if path == "" or path.to_utf8_buffer().has(0):
		return false
	return not path.replace("\\", "/").split("/").has("..")
