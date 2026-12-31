# linux_desktop_integration.gd
extends RefCounted
class_name LinuxDesktopIntegration

## Keeps an AppImage's user-local launcher entry and icon registered on the
## Linux host so Kyodai shows its real icon in launchers and on taskbars (KDE /
## Wayland taskbars resolve window icons from .desktop files, not AppImage
## internals, and /tmp/.mount_* paths vanish on exit).
##
## Idempotent and non-destructive to user customizations:
## - Icons are written outside the AppImage into XDG data dirs only when bytes
##   change (so normal startups never touch mtimes or icon caches).
## - Existing kyodai.desktop files are patched in [Desktop Entry] only for
##   managed keys (Exec/Icon/StartupWMClass/etc.), preserving user Categories,
##   custom Comments, and [Desktop Action ...] groups. Exec always tracks the
##   current persistent APPIMAGE path so it self-heals after updates or moves.

const DesktopUpdater := preload("res://utils/desktop_app_updater.gd")

const ICON_REL_PATH := "icons/hicolor/256x256/apps/kyodai.png"
const PIXMAP_REL_PATH := "pixmaps/kyodai.png"
const DESKTOP_REL_PATH := "applications/kyodai.desktop"
const DEFAULT_COMMENT_PREFIX := "Game launcher with RomM save sync"

const DEFAULT_DESKTOP_TEMPLATE := """[Desktop Entry]
Type=Application
Name=Kyodai
Comment=Game launcher with RomM save sync
Exec=__EXEC__
Icon=kyodai
Categories=Game;
Terminal=false
StartupNotify=true
StartupWMClass=kyodai
"""

## Ordered list of managed keys; missing ones are inserted in this order.
const MANAGED_KEY_ORDER := [
	"Type",
	"Name",
	"Exec",
	"Icon",
	"StartupWMClass",
	"Terminal",
	"StartupNotify",
]

const MANAGED_KEY_VALUES := {
	"Type": "Application",
	"Name": "Kyodai",
	"Icon": "kyodai",
	"StartupWMClass": "kyodai",
	"Terminal": "false",
	"StartupNotify": "true",
}

const VERSION_TAG_PATTERN := "\\(v[0-9][^\\)]*\\)"


## Resolves the XDG data home per freedesktop spec: non-empty absolute
## $XDG_DATA_HOME wins (relative values are ignored by spec), else ~/.local/share.
static func resolve_xdg_data_home(xdg_data_home_env: String, home_env: String) -> String:
	var xdg := xdg_data_home_env.strip_edges()
	if xdg != "" and xdg.begins_with("/"):
		return xdg.simplify_path()
	var home := home_env.strip_edges().replace("\\", "/").simplify_path()
	if home != "":
		return home.path_join(".local/share")
	return ""


## Freedesktop Exec value for a literal executable path: always double-quoted
## with spec backslash escapes and '%' escaped as '%%' (field code marker).
static func quote_exec_path(path: String) -> String:
	var s := path.replace("%", "%%")
	s = s.replace("\\", "\\\\")
	s = s.replace("\"", "\\\"")
	s = s.replace("`", "\\`")
	s = s.replace("$", "\\$")
	return "\"" + s + "\""


## Returns the persistent AppImage path when launcher sync should run, else "".
static func resolve_sync_target(is_linux: bool, is_editor: bool, is_dev: bool, is_headless: bool, appimage_env: String, executable_path: String) -> String:
	if not is_linux or is_editor or is_dev or is_headless:
		return ""
	return DesktopUpdater.resolve_linux_appimage_path(appimage_env, executable_path)


## Patches [Desktop Entry] only, preserving all other sections, comments, and
## unmanaged keys. Duplicated managed keys are collapsed to one. Idempotent.
static func build_desktop_entry_text(existing_text: String, appimage_path: String, version: String = "") -> String:
	var normalized := existing_text.replace("\r\n", "\n")
	var lines := normalized.split("\n")

	# Find [Desktop Entry] section; fall back to template if absent.
	var start_idx := -1
	for i in lines.size():
		if lines[i].strip_edges() == "[Desktop Entry]":
			start_idx = i
			break
	if start_idx == -1:
		var template_text := DEFAULT_DESKTOP_TEMPLATE.replace("__EXEC__", quote_exec_path(appimage_path))
		lines = template_text.split("\n")
		start_idx = 0

	var end_idx := lines.size()
	for j in range(start_idx + 1, lines.size()):
		var s := lines[j].strip_edges()
		if s.begins_with("[") and s.ends_with("]"):
			end_idx = j
			break

	var expected_values := MANAGED_KEY_VALUES.duplicate()
	expected_values["Exec"] = quote_exec_path(appimage_path)

	var emitted := {}
	var processed_interior: Array[String] = []
	var regex := RegEx.new()
	regex.compile(VERSION_TAG_PATTERN)

	for i in range(start_idx + 1, end_idx):
		var raw := lines[i]
		var trimmed := raw.strip_edges()
		if trimmed == "" or trimmed.begins_with("#") or not raw.contains("="):
			processed_interior.append(raw)
			continue

		var eq := raw.find("=")
		var key := raw.substr(0, eq).strip_edges()
		var val := raw.substr(eq + 1)
		if expected_values.has(key):
			if emitted.has(key):
				# Collapse duplicate managed keys to avoid conflicting Exec/Icon lines.
				continue
			emitted[key] = true
			processed_interior.append(key + "=" + str(expected_values[key]))
		elif key == "Comment" and val.begins_with(DEFAULT_COMMENT_PREFIX) and version.strip_edges() != "":
			# Refresh version tags like "(v0.9.0-alpha)" on default-style comments
			# so the launcher tooltip doesn't stay stuck on an old version forever.
			if regex.search(val) != null:
				processed_interior.append("Comment=" + regex.sub(val, "(v" + version.strip_edges() + ")", false))
			else:
				processed_interior.append(raw)
		else:
			processed_interior.append(raw)

	var missing_lines: Array[String] = []
	for key in MANAGED_KEY_ORDER:
		if not emitted.has(key):
			missing_lines.append(key + "=" + str(expected_values[key]))

	# Trim trailing blank lines of interior so inserted keys sit cleanly, then
	# restore a blank separator only if one originally preceded the next section.
	while not processed_interior.is_empty() and processed_interior[-1].strip_edges() == "":
		processed_interior.pop_back()

	var section: Array[String] = [lines[start_idx].strip_edges()]
	section.append_array(missing_lines)
	section.append_array(processed_interior)

	var out_lines: Array[String] = []
	for i in range(0, start_idx):
		out_lines.append(lines[i])
	out_lines.append_array(section)
	for i in range(end_idx, lines.size()):
		out_lines.append(lines[i])

	var result := "\n".join(out_lines)
	if not result.ends_with("\n"):
		result += "\n"
	return result


## Atomic write-only-if-changed (sibling temp file + rename). Returns
## {"ok": bool, "changed": bool}.
static func write_file_bytes_if_changed(abs_path: String, data: PackedByteArray) -> Dictionary:
	if abs_path.is_empty():
		return {"ok": false, "changed": false}
	if FileAccess.file_exists(abs_path):
		var existing := FileAccess.open(abs_path, FileAccess.READ)
		if existing != null:
			var old_bytes := existing.get_buffer(existing.get_length())
			existing.close()
			if old_bytes == data:
				return {"ok": true, "changed": false}

	var parent_dir := abs_path.get_base_dir()
	if DirAccess.make_dir_recursive_absolute(parent_dir) != OK and not DirAccess.dir_exists_absolute(parent_dir):
		return {"ok": false, "changed": false}

	var tmp_path := abs_path + ".tmp-" + str(OS.get_process_id())
	var file := FileAccess.open(tmp_path, FileAccess.WRITE)
	if file == null:
		return {"ok": false, "changed": false}
	file.store_buffer(data)
	file.close()
	if DirAccess.rename_absolute(tmp_path, abs_path) != OK:
		DirAccess.remove_absolute(tmp_path)
		return {"ok": false, "changed": false}
	return {"ok": true, "changed": true}


## Renders kyodai_icon.svg via Godot's imported texture (lossless in PCK) so no
## runtime rsvg-convert / external PNG file is needed. Returns PNG bytes.
static func render_icon_png(icon_res_path: String = "res://kyodai_icon.svg", size: int = 256) -> PackedByteArray:
	var tex := load(icon_res_path) as Texture2D
	if tex == null:
		return PackedByteArray()
	var img := tex.get_image()
	if img == null or img.is_empty():
		return PackedByteArray()
	if img.is_compressed() and img.decompress() != OK:
		return PackedByteArray()
	if img.get_width() != size or img.get_height() != size:
		img.resize(size, size, Image.INTERPOLATE_LANCZOS)
	return img.save_png_to_buffer()


## Pure filesystem sync into an explicit XDG data home (unit-testable).
static func sync_to_dirs(data_home: String, appimage_path: String, png_bytes: PackedByteArray, version: String = "") -> Dictionary:
	if data_home.is_empty() or appimage_path.is_empty() or png_bytes.is_empty():
		return {"ok": false, "icon_changed": false, "desktop_changed": false}
	var base := data_home.simplify_path()

	var icon_main := write_file_bytes_if_changed(base.path_join(ICON_REL_PATH), png_bytes)
	var icon_pixmap := write_file_bytes_if_changed(base.path_join(PIXMAP_REL_PATH), png_bytes)

	var desktop_path := base.path_join(DESKTOP_REL_PATH)
	var existing_text := FileAccess.get_file_as_string(desktop_path) if FileAccess.file_exists(desktop_path) else ""
	var new_text := build_desktop_entry_text(existing_text, appimage_path, version)
	var desktop_res := write_file_bytes_if_changed(desktop_path, new_text.to_utf8_buffer())

	return {
		"ok": bool(icon_main["ok"]) and bool(icon_pixmap["ok"]) and bool(desktop_res["ok"]),
		"icon_changed": bool(icon_main["changed"]) or bool(icon_pixmap["changed"]),
		"desktop_changed": bool(desktop_res["changed"]),
	}


## Runtime entry point — safe to call at startup on any platform (self-gates).
static func sync_now() -> void:
	if OS.get_name() != "Linux":
		return
	# Headless game-companion launches (Steam save-sync shortcuts) must never
	# touch desktop files or trigger menu re-indexing mid-game.
	if OS.has_feature("editor") or OS.has_feature("dev") or OS.has_feature("headless"):
		return
	if DisplayServer.get_name() == "headless":
		return

	var appimage_path := resolve_sync_target(true, false, false, false, OS.get_environment("APPIMAGE"), OS.get_executable_path())
	if appimage_path == "":
		return
	var data_home := resolve_xdg_data_home(OS.get_environment("XDG_DATA_HOME"), OS.get_environment("HOME"))
	if data_home == "":
		return

	var png_bytes := render_icon_png("res://kyodai_icon.svg", 256)
	if png_bytes.is_empty():
		# Fallback: read the icon packaged by linuxdeploy inside AppDir if needed.
		var appdir := OS.get_environment("APPDIR")
		for candidate in [appdir + "/usr/share/icons/hicolor/256x256/apps/kyodai.png", appdir + "/kyodai.png"]:
			if appdir != "" and FileAccess.file_exists(candidate):
				png_bytes = FileAccess.get_file_as_bytes(candidate)
				if not png_bytes.is_empty():
					break
	if png_bytes.is_empty():
		push_warning("[LinuxDesktopIntegration] Could not render Kyodai icon; skipping icon registration")
		return

	var version := str(ProjectSettings.get_setting("application/config/version", "")).strip_edges()
	var result := sync_to_dirs(data_home, appimage_path, png_bytes, version)
	if not result["ok"]:
		push_warning("[LinuxDesktopIntegration] Could not update launcher entry or icons under " + data_home)
	elif result["icon_changed"] or result["desktop_changed"]:
		print("[LinuxDesktopIntegration] Synced AppImage launcher and icon (icon_changed=%s, desktop_changed=%s)" % [result["icon_changed"], result["desktop_changed"]])
