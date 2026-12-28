extends RefCounted

## Pure rules for app-data identity hashes, ETags, and save provenance.

static func is_valid_hash(value: String) -> bool:
	if value.length() != 32:
		return false
	var allowed := "0123456789abcdef"
	for i in range(value.length()):
		if allowed.find(value[i]) == -1:
			return false
	return true

static func normalize_etag(value: String) -> String:
	var candidate := value.strip_edges()
	if candidate.begins_with("W/"):
		candidate = candidate.substr(2).strip_edges()
	candidate = candidate.trim_prefix("\"").trim_suffix("\"")
	candidate = candidate.to_lower()
	return candidate if is_valid_hash(candidate) else ""

static func md5_bytes(data: PackedByteArray) -> String:
	var ctx := HashingContext.new()
	if ctx.start(HashingContext.HASH_MD5) != OK:
		return ""
	ctx.update(data)
	return ctx.finish().hex_encode()

## Empty result means omit appdata_hash so RomM preserves its previous value.
static func upload_appdata_hash(active_hash: String, remote: Variant, skip: bool = false) -> String:
	if skip or not is_valid_hash(active_hash):
		return ""
	if remote is Dictionary and remote.get("appdata_hash", null) == null:
		# Legacy remote saves with unknown provenance remain unknown.
		return ""
	return active_hash

static func should_sync_current(active_record: Dictionary) -> bool:
	# A package restored from a save's pinned revision must not be replaced by
	# current app data on the next launch before that save is used.
	return str(active_record.get("source", "")) != "pinned"
