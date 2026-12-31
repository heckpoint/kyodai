## Headless tests for DesktopAppUpdater helpers and the generated PowerShell swapper.
## Always run through utils/update/run_app_update_tests.sh, which builds an
## isolated project with XDG_DATA_HOME/XDG_CONFIG_HOME/HOME pointed at a temp dir.
## Live .ps1 tests execute whenever pwsh is available (preinstalled on ubuntu-latest).
extends SceneTree

const U := preload("res://utils/desktop_app_updater.gd")
const LDI := preload("res://utils/linux_desktop_integration.gd")
var _checks := 0
var _failures := 0
var _temp_root := ""
var _pwsh := ""
var _is_root := false


func _init() -> void:
	call_deferred("_run")


func _run() -> void:
	_temp_root = _make_temp_dir("kyodai-app-update-tests-")
	_is_root = OS.get_name() != "Windows" and _run_cmd("id", ["-u"]) == "0"
	_pwsh = _find_pwsh()

	_test_native_paths_and_appimage_resolution()
	_test_windows_sibling_paths()
	_test_writability_probe()
	_test_stale_staging_cleanup_and_symlinks()
	_test_staged_windows_payload_validation()
	_test_powershell_literals_and_argv_quoting()
	_test_script_generation_and_bom()
	_test_linux_appimage_atomic_rename_semantics()
	_test_ico_godot_frames()
	_test_linux_desktop_integration()

	if _pwsh != "":
		_test_live_ps_successful_swap()
		_test_live_ps_missing_staging_fails_before_touching_install()
		_test_live_ps_mid_swap_failure_rolls_back()
	else:
		print("[app-update] WARN: pwsh not found on PATH - skipping live PowerShell swap tests")

	_cleanup_temp_root()
	print("[app-update] %d/%d checks passed, %d failed" % [_checks - _failures, _checks, _failures])
	quit(1 if _failures > 0 else 0)


func _cleanup_temp_root() -> void:
	if _temp_root != "" and DirAccess.dir_exists_absolute(_temp_root):
		U.remove_tree(_temp_root)


func _expect(condition: bool, label: String) -> void:
	_checks += 1
	if condition:
		return
	_failures += 1
	push_error("[app-update] FAIL: " + label)


func _make_temp_dir(prefix: String) -> String:
	var base := OS.get_temp_dir()
	var path := base.path_join(prefix + str(OS.get_process_id()) + "-" + str(int(Time.get_ticks_usec() % 1000000)))
	DirAccess.make_dir_recursive_absolute(path)
	return path


func _run_cmd(path: String, args: Array) -> String:
	var output: Array = []
	var code := OS.execute(path, args, output, true)
	if code != 0:
		return ""
	return "".join(output).strip_edges()


func _find_pwsh() -> String:
	var override_bin := OS.get_environment("KYODAI_TEST_PWSH")
	if override_bin != "" and FileAccess.file_exists(override_bin):
		return override_bin
	if OS.get_name() == "Windows":
		var found := _run_cmd("where", ["pwsh"])
		if found != "":
			return found.split("\n")[0].strip_edges().replace("\\", "/")
		return ""
	return _run_cmd("sh", ["-c", "command -v pwsh"])


func _write_text(path: String, text: String) -> bool:
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	var file := FileAccess.open(path, FileAccess.WRITE)
	if file == null:
		return false
	file.store_string(text)
	file.close()
	return true


func _write_ps1(path: String, script_text: String) -> bool:
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	var file := FileAccess.open(path, FileAccess.WRITE)
	if file == null:
		return false
	file.store_buffer(U.script_file_bytes(script_text))
	file.close()
	return true


func _read_text(path: String) -> String:
	if not FileAccess.file_exists(path):
		return "<missing>"
	return FileAccess.get_file_as_string(path)


# ============================================================================
# Pure helper tests
# ============================================================================

func _test_native_paths_and_appimage_resolution() -> void:
	_expect(U.native_abs_path("") == "", "empty path stays empty")
	_expect(U.native_abs_path("C:\\Games\\My App\\") == "C:/Games/My App", "backslashes normalized and trailing slash trimmed")
	_expect(not U.native_abs_path("user://updates").begins_with("user://"), "user:// is globalized")

	var app_dir := _temp_root.path_join("linux appimage cases")
	DirAccess.make_dir_recursive_absolute(app_dir)
	var env_appimage := app_dir.path_join("Kyodai-x86_64.AppImage")
	_write_text(env_appimage, "APPIMAGE_BYTES")
	var fallback_appimage := app_dir.path_join("Kyodai-standalone.AppImage")
	_write_text(fallback_appimage, "APPIMAGE_BYTES")
	var raw_bin := app_dir.path_join("Kyodai.x86_64")
	_write_text(raw_bin, "ELF")
	var mount_dir := _make_temp_dir("fake_mount_") + "/.mount_xyz"
	DirAccess.make_dir_recursive_absolute(mount_dir)
	var mount_exe := mount_dir + "/Kyodai.AppImage"
	_write_text(mount_exe, "MOUNTED")

	# APPIMAGE env wins over transient FUSE executable path.
	_expect(
		U.resolve_linux_appimage_path(env_appimage, mount_exe.get_base_dir() + "/usr/bin/Kyodai.x86_64") == env_appimage,
		"APPIMAGE env preferred over FUSE mount path"
	)
	# Missing APPIMAGE env file falls back to real executable .AppImage.
	_expect(
		U.resolve_linux_appimage_path(app_dir + "/nonexistent.AppImage", fallback_appimage) == fallback_appimage,
		"executable .AppImage fallback when APPIMAGE env file missing"
	)
	# FUSE mount path without APPIMAGE is rejected (transient, vanishes on exit).
	_expect(
		U.resolve_linux_appimage_path("", mount_exe) == "",
		"refuses /.mount_ path even if named .AppImage without APPIMAGE env"
	)
	# Raw non-AppImage Linux executable is rejected (no Linux zip release asset).
	_expect(
		U.resolve_linux_appimage_path("", raw_bin) == "",
		"raw non-AppImage Linux binary is not auto-updated"
	)
	# APPIMAGE pointing to a directory is ignored.
	_expect(
		U.resolve_linux_appimage_path(app_dir, raw_bin) == "",
		"directory in APPIMAGE env ignored"
	)
	U.remove_tree(mount_dir.get_base_dir())


func _test_windows_sibling_paths() -> void:
	var install := "C:/Games/Kyodai Folder"
	_expect(U.windows_install_dir("C:\\Games\\Kyodai Folder\\Kyodai.exe") == install, "windows_install_dir extracts exe parent")
	var work := U.windows_work_dir(install, 4242)
	var backup := U.windows_backup_dir(install, 4242)
	_expect(work == "C:/Games/.kyodai-update-4242", "windows_work_dir is deterministic sibling: " + work)
	_expect(backup == "C:/Games/.kyodai-backup-4242", "windows_backup_dir is deterministic sibling: " + backup)
	_expect(work != install and not work.begins_with(install + "/"), "work_dir is NOT inside install_dir")
	_expect(backup != install and not backup.begins_with(install + "/"), "backup_dir is NOT inside install_dir")

	var staged := U.staged_appimage_path("/home/user/Apps/Kyodai-x86_64.AppImage", 777)
	_expect(staged == "/home/user/Apps/.kyodai-update-777.AppImage", "staged_appimage_path sits beside target AppImage: " + staged)


func _test_writability_probe() -> void:
	var rw_dir := _temp_root.path_join("writable dir")
	DirAccess.make_dir_recursive_absolute(rw_dir)
	_expect(U.is_dir_writable(rw_dir), "writable temp dir reports writable")
	_expect(not U.is_dir_writable(rw_dir + "/does_not_exist"), "nonexistent dir reports not writable")

	if OS.get_name() != "Windows" and not _is_root:
		var ro_dir := _temp_root.path_join("read_only_dir")
		DirAccess.make_dir_recursive_absolute(ro_dir)
		_expect(OS.execute("chmod", ["555", ro_dir], [], true) == 0, "chmod 555 on test dir succeeded")
		_expect(not U.is_dir_writable(ro_dir), "read-only dir reports not writable")
		OS.execute("chmod", ["755", ro_dir], [], true)


func _test_stale_staging_cleanup_and_symlinks() -> void:
	var parent := _temp_root.path_join("stale cleanup")
	DirAccess.make_dir_recursive_absolute(parent)
	_write_text(parent + "/.kyodai-update-111/Kyodai.exe", "stale dir payload")
	_write_text(parent + "/.kyodai-update-222.AppImage", "stale image")
	_write_text(parent + "/.kyodai-update-333/keep.txt", "current run")
	_write_text(parent + "/.kyodai-backup-111/Kyodai.exe", "valuable rollback backup")
	_write_text(parent + "/unrelated.txt", "user file")

	var stale := U.find_stale_staging_entries(parent, ".kyodai-update-333")
	_expect(stale.size() == 2, "stale finder finds exactly the 2 non-kept staging entries, got %d" % stale.size())

	# Symlink safety: removing a tree containing a symlink must not delete target.
	var outside_target := _temp_root.path_join("outside_target")
	_write_text(outside_target + "/precious.txt", "must survive")
	var symlink_inside := parent + "/.kyodai-update-111/link_out"
	if OS.get_name() != "Windows" and OS.execute("ln", ["-s", outside_target, symlink_inside], [], true) == 0:
		U.remove_tree(parent + "/.kyodai-update-111")
		_expect(FileAccess.file_exists(outside_target + "/precious.txt"), "remove_tree never follows symlinks into target")
		# Recreate for cleanup_stale_staging check.
		_write_text(parent + "/.kyodai-update-111/other.tmp", "x")

	_expect(not U.remove_tree("/"), "remove_tree refuses filesystem root '/'")
	_expect(not U.remove_tree(""), "remove_tree refuses empty path")

	U.cleanup_stale_staging(parent, ".kyodai-update-333")
	_expect(not DirAccess.dir_exists_absolute(parent + "/.kyodai-update-111"), "stale dir removed")
	_expect(not FileAccess.file_exists(parent + "/.kyodai-update-222.AppImage"), "stale staged AppImage file removed")
	_expect(FileAccess.file_exists(parent + "/.kyodai-update-333/keep.txt"), "kept current-run staging untouched")
	_expect(FileAccess.file_exists(parent + "/.kyodai-backup-111/Kyodai.exe"), "backup dir never auto-deleted")
	_expect(FileAccess.file_exists(parent + "/unrelated.txt"), "unrelated file untouched")


func _test_staged_windows_payload_validation() -> void:
	var payload := _temp_root.path_join("win payload validation")
	_expect(not U.validate_staged_windows_payload(payload)["ok"], "missing payload dir rejected")

	DirAccess.make_dir_recursive_absolute(payload)
	_write_text(payload + "/Kyodai.exe", "exe")
	_expect(not U.validate_staged_windows_payload(payload)["ok"], "payload missing Kyodai.pck rejected")

	_write_text(payload + "/Kyodai.pck", "")
	_expect(not U.validate_staged_windows_payload(payload)["ok"], "empty Kyodai.pck rejected")

	_write_text(payload + "/Kyodai.pck", "pck")
	_expect(U.validate_staged_windows_payload(payload)["ok"], "valid flat payload accepted")

	if OS.get_name() != "Windows":
		_expect(OS.execute("ln", ["-s", payload + "/Kyodai.exe", payload + "/evil_link"], [], true) == 0, "test symlink created")
		_expect(not U.validate_staged_windows_payload(payload)["ok"], "payload containing a symlink rejected")
		DirAccess.remove_absolute(payload + "/evil_link")


func _test_powershell_literals_and_argv_quoting() -> void:
	_expect(U.ps_literal("plain") == "'plain'", "ps_literal simple")
	_expect(U.ps_literal("O'Brien $dir \"x\"") == "'O''Brien $dir \"x\"'", "ps_literal escapes single quote by doubling and keeps $ literal")

	_expect(U.quote_windows_arg("abc") == "abc", "simple arg unquoted")
	_expect(U.quote_windows_arg("") == "\"\"", "empty arg quoted")
	_expect(U.quote_windows_arg("hello world") == "\"hello world\"", "arg with space quoted")
	_expect(U.quote_windows_arg("C:\\Program Files\\App\\") == "\"C:\\Program Files\\App\\\\\"", "trailing backslash doubled before closing quote")
	_expect(U.quote_windows_arg("say \"hi\"") == "\"say \\\"hi\\\"\"", "embedded quotes backslash-escaped")
	_expect(
		U.format_windows_arg_string(PackedStringArray(["--flag", "two words"])) == "--flag \"two words\"",
		"format_windows_arg_string joins pre-quoted args with single space"
	)
	_expect(U.format_windows_arg_string(PackedStringArray()) == "", "empty args format to empty string")


func _test_script_generation_and_bom() -> void:
	var script := U.build_windows_update_script({
		"pid": 12345,
		"install_dir": "C:/Games/O'Brien Kyodai",
		"work_dir": "C:/Games/.kyodai-update-12345",
		"backup_dir": "C:/Games/.kyodai-backup-12345",
		"log_path": "C:/Logs/update log.txt",
		"relaunch_args": PackedStringArray(["--foo", "bar baz"]),
	})
	_expect(script.contains("'C:/Games/O''Brien Kyodai'"), "script escapes apostrophe in install_dir")
	_expect(script.contains("$targetPid = 12345"), "script embeds numeric PID")
	_expect(script.contains("$argString = '--foo \"bar baz\"'"), "script embeds pre-quoted argString in literal")
	_expect(script.contains("WaitForExit(60000)"), "script waits for Kyodai process exit")
	_expect(script.contains("-PathType Leaf"), "script validates Leaf file type not just existence")
	_expect(script.contains("Rolling back to previous version"), "script contains rollback path")
	_expect(script.contains("$PSCommandPath"), "script self-deletes via $PSCommandPath")
	for token in ["__PID__", "__INSTALL_DIR__", "__WORK_DIR__", "__BACKUP_DIR__", "__LOG_FILE__", "__ARG_STRING__"]:
		_expect(not script.contains(token), "placeholder replaced: " + token)

	var bytes: PackedByteArray = U.script_file_bytes(script)
	_expect(bytes.size() > 3 and bytes[0] == 0xEF and bytes[1] == 0xBB and bytes[2] == 0xBF, "script_file_bytes prepends UTF-8 BOM")
	var body := bytes.slice(3)
	_expect(body.get_string_from_utf8() == script, "script_file_bytes body round-trips UTF-8 text exactly")


func _test_linux_appimage_atomic_rename_semantics() -> void:
	if OS.get_name() == "Windows":
		return
	var dir := _temp_root.path_join("appimage rename test")
	DirAccess.make_dir_recursive_absolute(dir)
	var target := dir.path_join("Kyodai-x86_64.AppImage")
	_write_text(target, "OLD_APPIMAGE_INODE")
	OS.execute("chmod", ["755", target], [], true)

	# Open handle stands in for the running FUSE mount reading the live inode.
	var open_handle := FileAccess.open(target, FileAccess.READ)
	_expect(open_handle != null, "opened old AppImage handle")

	var staged := U.staged_appimage_path(target)
	_write_text(staged, "NEW_APPIMAGE_BYTES_LONGER")
	OS.execute("chmod", ["755", staged], [], true)
	_expect(staged.get_base_dir() == target.get_base_dir(), "staged AppImage is on same directory/filesystem")

	var rename_err := DirAccess.rename_absolute(staged, target)
	_expect(rename_err == OK, "atomic rename succeeded: " + error_string(rename_err))
	_expect(FileAccess.get_file_as_string(target) == "NEW_APPIMAGE_BYTES_LONGER", "path immediately resolves to NEW AppImage bytes")
	_expect(open_handle.get_buffer("OLD_APPIMAGE_INODE".length()).get_string_from_ascii() == "OLD_APPIMAGE_INODE", "open handle still reads OLD inode safely (no FUSE SIGBUS corruption)")
	open_handle.close()
	_expect(not FileAccess.file_exists(staged), "staged path consumed by rename")
	_expect(OS.execute("test", ["-x", target], [], true) == 0, "renamed AppImage is executable (0755 preserved)")


func _test_ico_godot_frames() -> void:
	# Parse res://kyodai_icon.ico using the exact byte layout Godot's Windows
	# exporter _process_icon() uses (ICONDIR + ICONDIRENTRY, FileAccess get_16/32/8).
	# Verifies all 6 sizes Godot looks for are present and decode as valid PNGs
	# of their declared dimensions, so CI exports embed icons with no warnings.
	var ico_abs := ProjectSettings.globalize_path("res://kyodai_icon.ico")
	_expect(FileAccess.file_exists(ico_abs), "kyodai_icon.ico exists at res://")
	if not FileAccess.file_exists(ico_abs):
		return
	var f := FileAccess.open(ico_abs, FileAccess.READ)
	_expect(f != null, "opened kyodai_icon.ico")
	if f == null:
		return
	f.get_16() # Reserved = 0
	var ico_type := f.get_16()
	var count := f.get_16()
	_expect(ico_type == 1 and count >= 6, ".ico ICONDIR type=1 and has >=6 entries (got type=%d count=%d)" % [ico_type, count])

	var frames := {}
	var all_valid := true
	for i in count:
		var w := f.get_8()
		var h := f.get_8()
		f.get_8() # pal_colors
		f.get_8() # reserved
		f.get_16() # planes
		f.get_16() # bpp
		var img_size := f.get_32()
		var img_offset := f.get_32()
		var prev_pos := f.get_position()
		# ICO spec encodes 256px width/height as byte 0 (Godot's icon_size[] uses 0 for 256 too).
		var eff_w := 256 if w == 0 else w
		var eff_h := 256 if h == 0 else h
		if w != h or img_offset + img_size > f.get_length():
			all_valid = false
			continue
		f.seek(img_offset)
		var blob := f.get_buffer(img_size)
		f.seek(prev_pos)
		var img := Image.new()
		if img.load_png_from_buffer(blob) != OK or img.get_width() != eff_w or img.get_height() != eff_h:
			all_valid = false
		frames[eff_w] = true
	f.close()

	_expect(all_valid, "all .ico entries are square in-bounds valid PNG images matching their header size")
	var godot_sizes := [16, 32, 48, 64, 128, 256]
	var all_present := true
	for s in godot_sizes:
		if not frames.has(s):
			all_present = false
	_expect(all_present, "all Godot Windows icon sizes {16,32,48,64,128,256} present (no missing-size export warnings)")


func _test_linux_desktop_integration() -> void:
	# XDG data home resolution
	_expect(LDI.resolve_xdg_data_home("/custom/xdg", "/home/u") == "/custom/xdg", "absolute XDG_DATA_HOME wins")
	_expect(LDI.resolve_xdg_data_home("relative/xdg", "/home/u") == "/home/u/.local/share", "relative XDG_DATA_HOME ignored per spec (falls back to HOME)")
	_expect(LDI.resolve_xdg_data_home("", "/home/u") == "/home/u/.local/share", "empty XDG_DATA_HOME falls back to ~/.local/share")
	_expect(LDI.resolve_xdg_data_home("", "") == "", "missing XDG and HOME yields empty")

	# Exec quoting per freedesktop spec
	_expect(LDI.quote_exec_path("/opt/My Apps/Kyodai.AppImage") == "\"/opt/My Apps/Kyodai.AppImage\"", "path with spaces is double-quoted")
	_expect(LDI.quote_exec_path("/opt/100%/$x/\"q\"/a\\b.AppImage") == "\"/opt/100%%/\\$x/\\\"q\\\"/a\\\\b.AppImage\"", "percent and special chars escaped in Exec value: " + LDI.quote_exec_path("/opt/100%/$x/\"q\"/a\\b.AppImage"))

	# Sync gating (must never run for headless game-companion or dev/editor runs)
	var fake_img := _temp_root.path_join("gate test/Kyodai.AppImage")
	_write_text(fake_img, "img")
	_expect(LDI.resolve_sync_target(true, false, false, false, fake_img, "") == fake_img, "normal Linux AppImage syncs")
	_expect(LDI.resolve_sync_target(true, false, false, true, fake_img, "") == "", "headless run does NOT sync")
	_expect(LDI.resolve_sync_target(true, true, false, false, fake_img, "") == "", "editor run does NOT sync")
	_expect(LDI.resolve_sync_target(true, false, true, false, fake_img, "") == "", "dev build run does NOT sync")
	_expect(LDI.resolve_sync_target(false, false, false, false, fake_img, "") == "", "non-Linux run does NOT sync")
	_expect(LDI.resolve_sync_target(true, false, false, false, "", "/usr/local/bin/Kyodai.x86_64") == "", "raw non-AppImage Linux binary does NOT sync")

	# Desktop entry patching preserving user customizations & action sub-groups
	var user_entry := """[Desktop Entry]
Type=Application
Name=Kyodai
Comment=Game launcher with RomM save sync (v0.9.0-alpha)
Exec=/home/carter/Downloads/Kyodai-x86_64.AppImage
Exec=/home/carter/old-duplicate.AppImage
Icon=/home/carter/.local/share/icons/kyodai.svg
Categories=Game;Emulator;
Terminal=false
StartupNotify=true
StartupWMClass=kyodai
Keywords=rom;launcher;
# user comment

[Desktop Action sync]
Name=Force Sync
Exec=/usr/bin/true
"""
	var new_appimage := "/home/carter/Apps 100%/Kyodai's AppImage.AppImage"
	var patched := LDI.build_desktop_entry_text(user_entry, new_appimage, "0.9.2-alpha")
	_expect(patched.contains("Exec=" + LDI.quote_exec_path(new_appimage)), "Exec updated to current quoted AppImage path")
	_expect(patched.contains("Icon=kyodai"), "Icon switched to named theme icon 'kyodai'")
	_expect(not patched.contains("kyodai.svg"), "stale absolute SVG Icon path removed")
	_expect(patched.contains("Categories=Game;Emulator;"), "user Categories preserved")
	_expect(patched.contains("Keywords=rom;launcher;"), "user Keywords preserved")
	_expect(patched.contains("# user comment"), "user comments preserved")
	_expect(patched.contains("Comment=Game launcher with RomM save sync (v0.9.2-alpha)"), "default Comment version tag refreshed to current version")
	_expect(patched.contains("[Desktop Action sync]\nName=Force Sync\nExec=/usr/bin/true"), "Desktop Action group Exec/Name untouched")

	# Count Exec lines inside [Desktop Entry] only — must be exactly 1.
	var main_section := patched.split("[Desktop Action")[0]
	var exec_lines := 0
	for line in main_section.split("\n"):
		if line.begins_with("Exec="):
			exec_lines += 1
	_expect(exec_lines == 1, "duplicate Exec keys collapsed to exactly one (got %d)" % exec_lines)
	_expect(LDI.build_desktop_entry_text(patched, new_appimage, "0.9.2-alpha") == patched, "build_desktop_entry_text is idempotent")

	# Custom non-default comment is left untouched
	var custom_comment_entry := "[Desktop Entry]\nName=Kyodai\nComment=My personal custom note\nExec=/old\n"
	var custom_patched := LDI.build_desktop_entry_text(custom_comment_entry, "/new/Kyodai.AppImage", "0.9.2-alpha")
	_expect(custom_patched.contains("Comment=My personal custom note"), "custom user Comment text is not overwritten")

	# Missing entry builds a clean canonical template
	var fresh := LDI.build_desktop_entry_text("", "/opt/Kyodai.AppImage", "0.9.2-alpha")
	_expect(fresh.begins_with("[Desktop Entry]\n") and fresh.contains("Exec=\"/opt/Kyodai.AppImage\"\n") and fresh.contains("StartupWMClass=kyodai"), "new desktop file built from template when missing")

	# Full sync_to_dirs with real rendered icon PNG from imported SVG texture
	var png_bytes: PackedByteArray = LDI.render_icon_png("res://kyodai_icon.svg", 256)
	_expect(png_bytes.size() > 1000, "render_icon_png produced PNG bytes from imported SVG texture (%d bytes)" % png_bytes.size())
	var img := Image.new()
	_expect(img.load_png_from_buffer(png_bytes) == OK and img.get_width() == 256 and img.get_height() == 256, "rendered icon PNG decodes to 256x256 RGBA image")

	var data_home := _temp_root.path_join("xdg data home")
	var img_a := _temp_root.path_join("Apps Folder/Kyodai A.AppImage")
	_write_text(img_a, "APPIMAGE_A")
	var first := LDI.sync_to_dirs(data_home, img_a, png_bytes, "0.9.2-alpha")
	_expect(first["ok"] and first["icon_changed"] and first["desktop_changed"], "first sync_to_dirs writes icons + desktop file")

	var icon_path: String = data_home.path_join(LDI.ICON_REL_PATH)
	var pix_path: String = data_home.path_join(LDI.PIXMAP_REL_PATH)
	var desk_path: String = data_home.path_join(LDI.DESKTOP_REL_PATH)
	_expect(FileAccess.file_exists(icon_path) and FileAccess.file_exists(pix_path) and FileAccess.file_exists(desk_path), "hicolor icon, pixmaps icon, and .desktop all exist")

	var icon_file := Image.new()
	_expect(icon_file.load(icon_path) == OK and icon_file.get_width() == 256, "saved host kyodai.png is a valid 256x256 PNG")

	var mtime_desk_before := int(FileAccess.get_modified_time(desk_path))
	var second := LDI.sync_to_dirs(data_home, img_a, png_bytes, "0.9.2-alpha")
	_expect(second["ok"] and not second["icon_changed"] and not second["desktop_changed"], "second identical sync is a pure no-op (changed flags false)")
	_expect(int(FileAccess.get_modified_time(desk_path)) == mtime_desk_before, "no-op sync does not touch .desktop mtime")

	# Move AppImage to a new folder: Exec heals while user fields stay intact.
	var img_b := _temp_root.path_join("Other Location/New Name.AppImage")
	_write_text(img_b, "APPIMAGE_B")
	var third := LDI.sync_to_dirs(data_home, img_b, png_bytes, "0.9.2-alpha")
	_expect(third["ok"] and third["desktop_changed"] and not third["icon_changed"], "AppImage move updates desktop file only")
	_expect(FileAccess.get_file_as_string(desk_path).contains("Exec=\"" + img_b + "\""), "Exec now points at moved AppImage path")


# ============================================================================
# Live PowerShell integration tests (real .ps1 execution)
# ============================================================================

func _make_fake_install_tree(case_name: String) -> Dictionary:
	# Apostrophe + spaces in path to stress PowerShell quoting.
	var root := _temp_root.path_join(case_name + "/Kyodai's Parent Folder")
	var install := root.path_join("Kyodai App")
	var work := root.path_join(".kyodai-update-987654")
	var backup := root.path_join(".kyodai-backup-987654")
	var marker := root.path_join("relaunch-marker.txt")
	DirAccess.make_dir_recursive_absolute(install)
	DirAccess.make_dir_recursive_absolute(work)

	var old_exe := "#!/bin/sh\necho OLD_LAUNCH \"$@\" >> \"%s\"\necho OLD_ARGC=$# >> \"%s\"\n# OLD_EXE\n" % [marker, marker]
	_write_text(install.path_join("Kyodai.exe"), old_exe)
	OS.execute("chmod", ["755", install.path_join("Kyodai.exe")], [], true)
	_write_text(install.path_join("Kyodai.pck"), "OLD_PCK")
	_write_text(install.path_join("old_extra.dll"), "KEEP_ME_SINCE_SURGICAL")
	_write_text(install.path_join("user_notes.txt"), "DO NOT TOUCH")
	_write_text(install.path_join("user_folder/nested.txt"), "ALSO_DO_NOT_TOUCH")
	# Sentinel user settings/db files that must survive both update and rollback.
	_write_text(install.path_join("user_prefs.tres"), "USER_PREFS_SENTINEL")
	_write_text(install.path_join("kyodai.db"), "DB_SENTINEL_BYTES")

	var new_exe := "#!/bin/sh\necho NEW_LAUNCH \"$@\" >> \"%s\"\necho NEW_ARGC=$# >> \"%s\"\n# NEW_EXE\n" % [marker, marker]
	_write_text(work.path_join("Kyodai.exe"), new_exe)
	OS.execute("chmod", ["755", work.path_join("Kyodai.exe")], [], true)
	_write_text(work.path_join("Kyodai.pck"), "NEW_PCK")
	_write_text(work.path_join("new_lib.dll"), "NEW_DLL")

	return {
		"root": root,
		"install": install,
		"work": work,
		"backup": backup,
		"marker": marker,
		"script": root.path_join("apply test.ps1"),
		"wrapper": root.path_join("wrapper test.ps1"),
		"log": root.path_join("logs/update log.log"),
	}


func _run_ps_file(script_abs: String) -> Dictionary:
	var output: Array = []
	var exit_code := OS.execute(_pwsh, ["-NoProfile", "-NoLogo", "-File", script_abs], output, true, false)
	return {"exit_code": exit_code, "output": output}


func _with_target_pid(script_text: String, target_pid: int) -> String:
	var lines := script_text.split("\n")
	for i in lines.size():
		if lines[i].begins_with("$targetPid = "):
			lines[i] = "$targetPid = %d" % target_pid
			break
	return "\n".join(lines)


func _test_live_ps_successful_swap() -> void:
	var ctx := _make_fake_install_tree("live success")
	# Spawn an outer shell that reaps its inner sleep child before exiting so the
	# tracked PID leaves the process table entirely (Godot's create_process doesn't
	# reap direct children on Linux, leaving unreaped zombies visible to Get-Process).
	var child_pid := 999999
	var pid_file := _temp_root.path_join("child-pid.txt")
	if OS.get_name() != "Windows":
		OS.create_process("sh", ["-c", "sleep 0.8 & p=$!; echo $p > '%s'; wait $p" % pid_file], false)
		var deadline_ms := Time.get_ticks_msec() + 3000
		while Time.get_ticks_msec() < deadline_ms and child_pid == 999999:
			if FileAccess.file_exists(pid_file):
				child_pid = FileAccess.get_file_as_string(pid_file).strip_edges().to_int()
			if child_pid == 999999:
				OS.delay_msec(20)

	var script_text := U.build_windows_update_script({
		"pid": child_pid,
		"install_dir": ctx["install"],
		"work_dir": ctx["work"],
		"backup_dir": ctx["backup"],
		"log_path": ctx["log"],
		"relaunch_args": PackedStringArray(["--custom", "two words"]),
	})

	var script_abs: String = ctx["script"]
	_write_ps1(script_abs, script_text)
	var start_ms := Time.get_ticks_msec()
	var result := _run_ps_file(script_abs)
	var elapsed_ms := Time.get_ticks_msec() - start_ms
	print("[app-update] live success pwsh exit=%d elapsed=%dms output=%s" % [result["exit_code"], elapsed_ms, str(result["output"])])
	print("[app-update] live success log:\n" + _read_text(ctx["log"]))

	_expect(int(result["exit_code"]) == 0, "live successful swap exits 0")
	if child_pid != 999999:
		_expect(elapsed_ms < 10000 and elapsed_ms >= 100, "helper actually waited for child process to exit (elapsed %d ms)" % elapsed_ms)
	_expect(_read_text(ctx["install"] + "/Kyodai.exe").contains("# NEW_EXE"), "Kyodai.exe replaced with new version")
	_expect(_read_text(ctx["install"] + "/Kyodai.pck") == "NEW_PCK", "Kyodai.pck replaced with new version")
	_expect(_read_text(ctx["install"] + "/new_lib.dll") == "NEW_DLL", "new DLL present in install")
	_expect(_read_text(ctx["install"] + "/user_notes.txt") == "DO NOT TOUCH", "unrelated user file untouched")
	_expect(_read_text(ctx["install"] + "/user_folder/nested.txt") == "ALSO_DO_NOT_TOUCH", "unrelated user subfolder untouched")
	_expect(_read_text(ctx["install"] + "/user_prefs.tres") == "USER_PREFS_SENTINEL", "user_prefs.tres untouched after update")
	_expect(_read_text(ctx["install"] + "/kyodai.db") == "DB_SENTINEL_BYTES", "kyodai.db untouched after update")
	_expect(not DirAccess.dir_exists_absolute(ctx["work"]), "staging work_dir cleaned up after success")
	_expect(not DirAccess.dir_exists_absolute(ctx["backup"]), "backup_dir cleaned up after success")
	_expect(not FileAccess.file_exists(script_abs), "PowerShell helper deleted itself after run")
	_expect(_read_text(ctx["log"]).contains("Swap complete, relaunching Kyodai"), "log records successful swap")
	if OS.get_name() != "Windows":
		var marker_deadline := Time.get_ticks_msec() + 2000
		while Time.get_ticks_msec() < marker_deadline and not FileAccess.file_exists(ctx["marker"]):
			OS.delay_msec(50)
		_expect(FileAccess.file_exists(ctx["marker"]), "relaunch actually started the new Kyodai.exe (marker written)")
		if FileAccess.file_exists(ctx["marker"]):
			var marker_text := _read_text(ctx["marker"])
			_expect(marker_text.contains("NEW_LAUNCH"), "relaunched process is the NEW Kyodai.exe, not old one")
			# "two words" must survive as ONE argument ($# == 2), not split into three.
			_expect(marker_text.contains("NEW_ARGC=2") and marker_text.contains("NEW_LAUNCH --custom two words"), "Start-Process -ArgumentList preserved quoted multi-word arg without splitting: " + marker_text.strip_edges())


func _test_live_ps_missing_staging_fails_before_touching_install() -> void:
	var ctx := _make_fake_install_tree("live missing staging")
	# Remove staged Kyodai.pck so preflight validation must abort before swap.
	DirAccess.remove_absolute(ctx["work"] + "/Kyodai.pck")
	var script_text := U.build_windows_update_script({
		"pid": 999999,  # already-exited PID
		"install_dir": ctx["install"],
		"work_dir": ctx["work"],
		"backup_dir": ctx["backup"],
		"log_path": ctx["log"],
	})
	var script_abs: String = ctx["script"]
	_write_ps1(script_abs, script_text)
	var result := _run_ps_file(script_abs)
	print("[app-update] live missing-staging pwsh exit=%d output=%s" % [result["exit_code"], str(result["output"])])
	print("[app-update] live missing-staging log:\n" + _read_text(ctx["log"]))

	_expect(int(result["exit_code"]) != 0, "missing staged payload returns non-zero exit code")
	_expect(_read_text(ctx["install"] + "/Kyodai.exe").contains("# OLD_EXE"), "old Kyodai.exe untouched when staging invalid")
	_expect(_read_text(ctx["install"] + "/Kyodai.pck") == "OLD_PCK", "old Kyodai.pck untouched when staging invalid")
	_expect(_read_text(ctx["install"] + "/user_notes.txt") == "DO NOT TOUCH", "user file untouched when staging invalid")
	_expect(not DirAccess.dir_exists_absolute(ctx["work"]), "staging cleaned up after validation failure")
	_expect(not FileAccess.file_exists(script_abs), "helper self-deleted on validation failure")
	_expect(_read_text(ctx["log"]).contains("Staged Kyodai.pck missing"), "log explains staged Kyodai.pck missing")


func _test_live_ps_mid_swap_failure_rolls_back() -> void:
	var ctx := _make_fake_install_tree("live rollback")
	var script_text := U.build_windows_update_script({
		"pid": 999999,
		"install_dir": ctx["install"],
		"work_dir": ctx["work"],
		"backup_dir": ctx["backup"],
		"log_path": ctx["log"],
	})

	# Shadow Move-Item BEFORE the script body so moving a staged payload item to
	# installDir/Kyodai.pck persistently fails across Move-WithRetry retries
	# (simulating AV/lock failure after backups already succeeded). Rollback
	# moves source from $backupDir (not $workDir) and pass through to the real cmdlet.
	var wrapper_prefix := (
		"function Move-Item {\n"
		+ "    param([string]$LiteralPath, [string]$Destination, [switch]$Force, [string]$ErrorAction = 'Continue')\n"
		+ "    if ($LiteralPath.StartsWith(" + U.ps_literal(ctx["work"]) + ") -and $Destination.EndsWith('Kyodai.pck')) {\n"
		+ "        throw 'Injected simulated Move-Item failure for Kyodai.pck'\n"
		+ "    }\n"
		+ "    Microsoft.PowerShell.Management\\Move-Item -LiteralPath $LiteralPath -Destination $Destination -Force -ErrorAction $ErrorAction\n"
		+ "}\n"
	)

	var wrapper_abs: String = ctx["wrapper"]
	_write_ps1(wrapper_abs, wrapper_prefix + script_text)
	var result := _run_ps_file(wrapper_abs)
	print("[app-update] live rollback pwsh exit=%d output=%s" % [result["exit_code"], str(result["output"])])
	print("[app-update] live rollback log:\n" + _read_text(ctx["log"]))

	_expect(int(result["exit_code"]) != 0, "mid-swap failure returns non-zero exit code")
	_expect(_read_text(ctx["install"] + "/Kyodai.exe").contains("# OLD_EXE"), "rollback restored original Kyodai.exe")
	_expect(_read_text(ctx["install"] + "/Kyodai.pck") == "OLD_PCK", "rollback restored original Kyodai.pck")
	_expect(FileAccess.file_exists(ctx["install"] + "/old_extra.dll"), "rollback preserved pre-existing DLL")
	_expect(_read_text(ctx["install"] + "/user_notes.txt") == "DO NOT TOUCH", "rollback left user_notes.txt untouched")
	_expect(_read_text(ctx["install"] + "/user_folder/nested.txt") == "ALSO_DO_NOT_TOUCH", "rollback left user subfolder untouched")
	_expect(_read_text(ctx["install"] + "/user_prefs.tres") == "USER_PREFS_SENTINEL", "user_prefs.tres untouched after rollback")
	_expect(_read_text(ctx["install"] + "/kyodai.db") == "DB_SENTINEL_BYTES", "kyodai.db untouched after rollback")
	_expect(not DirAccess.dir_exists_absolute(ctx["work"]), "staging cleaned up after rollback")
	_expect(not FileAccess.file_exists(wrapper_abs), "script self-deleted after rollback")
	_expect(_read_text(ctx["log"]).contains("Rolling back to previous version"), "log records rollback execution")
