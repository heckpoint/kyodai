# app_update_checker.gd
extends RefCounted
class_name AppUpdateChecker

## Self-update check against Kyodai's own GitHub releases.
##
## Compares the newest release on the user's configured channel (Stable =
## non-prerelease only, Experimental = include prereleases) against the
## running build's version and, when a newer one exists, shows a dialog.
##
## Install behavior is platform-specific:
## - Android: "Download & Install" downloads the APK in-app. Rooted builds
##   replace it through the privileged backend and relaunch automatically;
##   other devices use the system package installer. App data survives because
##   all releases share one signature.
## - Windows (zip): "Download & Install" downloads + SHA-256-verifies the zip,
##   extracts it to isolated staging via FSM.extract_archive_async, then hands
##   off to a detached PowerShell helper that waits for Kyodai to exit, swaps
##   only payload files (with backup + rollback), relaunches, and self-cleans.
## - Linux (AppImage): "Download & Install" downloads + SHA-256-verifies the
##   AppImage, copies it next to the target AppImage, chmods it, and atomically
##   renames it over the APPIMAGE path (so FUSE never reads a half-written image),
##   then relaunches and exits cleanly. Raw non-AppImage Linux binaries and
##   read-only install folders fall back to opening the release page.
## Dev builds (custom feature "dev", e.g. the Android Dev preset) skip the
## check entirely - they're pushed directly from dev environments.

const REPO := "carter-lilley/kyodai"
const RELEASE_PAGE_BASE := "https://github.com/" + REPO + "/releases/tag/"
const UPDATES_DIR := "user://updates/"

const FSM := preload("res://managers/system_manager/filesystem_sub_manager.gd")
const DesktopUpdater := preload("res://utils/desktop_app_updater.gd")
const ExtractionPolicy := preload("res://utils/filesystem/emulator_extraction.gd")

## Guards against concurrent desktop installs (startup check + manual "Check
## Now", or two stacked update dialogs). Cleared on any failure or if the new
## process fails to spawn so the user can retry.
static var _update_in_progress: bool = false

## Fire-and-forget: safe to call during startup. Automatic checks fail
## silently (logged only) so a flaky network can never interrupt boot;
## manual checks (settings "Check Now" button) report every outcome via
## snackbar, since the user is actively waiting on a result.
static func check_for_updates(from_manual_trigger: bool = false) -> void:
	if not DataManager or not SystemManager or not SystemManager.network:
		return

	# Editor/dev runs have no meaningful version relationship to releases.
	if OS.has_feature("editor"):
		if from_manual_trigger:
			_notify("Update checks are disabled in editor builds", SystemManager.notifications.Type.INFO)
		return

	# Dev builds are deployed directly; self-updating them makes no sense.
	if OS.has_feature("dev"):
		if from_manual_trigger:
			_notify("Update checks are disabled in dev builds", SystemManager.notifications.Type.INFO)
		return

	if _update_in_progress:
		if from_manual_trigger:
			_notify("Kyodai is already installing an update", SystemManager.notifications.Type.INFO)
		return

	if not from_manual_trigger:
		var toggle: SettingsVar = DataManager.get_setting("update_check_on_startup")
		if toggle and not toggle.value:
			return

		# First run: the OOBE wizard owns the screen, and a fresh install is
		# almost certainly current.
		var first_run: SettingsVar = DataManager.get_setting("first_run_completed")
		if first_run and not first_run.value:
			return

	var current := str(ProjectSettings.get_setting("application/config/version", "")).strip_edges()
	if current == "":
		return

	var asset_pattern := _platform_asset_pattern()
	if asset_pattern == "":
		return  # No release artifacts exist for this platform.

	var channel: SettingsVar = DataManager.get_setting("release_channel")
	# Channel index 1 (Experimental) opts into prereleases; anything else
	# (including a missing setting) stays on Stable.
	var include_prereleases := channel != null and channel.value is int and int(channel.value) == 1

	var on_release := func(download_url: String, tag: String, error: String, size: int, _published: String, _asset_updated: String, sha256: String):
		if error != "":
			print("[AppUpdateChecker] Update check failed: " + error)
			if from_manual_trigger:
				_notify("Update check failed: " + error, SystemManager.notifications.Type.ERROR)
			return
		if tag == "":
			return
		# When every release is a prerelease, /releases/latest 404s and the
		# network fallback returns a prerelease even for Stable users. Tags
		# carry the prerelease marker (v0.7.0-beta.1), so filter it here.
		if not include_prereleases and tag.contains("-"):
			print("[AppUpdateChecker] Up to date on Stable (%s; newest is prerelease %s)" % [current, tag])
			if from_manual_trigger:
				_notify("You're up to date on Stable (%s; %s is an Experimental prerelease)" % [current, tag], SystemManager.notifications.Type.SUCCESS)
			return
		if VersionCompare.is_newer(tag, current):
			print("[AppUpdateChecker] Update available: %s -> %s" % [current, tag])
			# Deferred: the HTTP callback can land during early startup,
			# before the dialog layer is ready to host an M3Dialog.
			_show_update_dialog.call_deferred(tag, current, download_url, size, sha256)
		else:
			print("[AppUpdateChecker] Up to date (%s, latest %s)" % [current, tag])
			if from_manual_trigger:
				_notify("You're up to date (v%s)" % current, SystemManager.notifications.Type.SUCCESS)

	SystemManager.network.fetch_repo_release(REPO, asset_pattern, on_release, "", "", include_prereleases)

static func _platform_asset_pattern() -> String:
	if not SystemManager or not SystemManager.platform:
		return ""
	if SystemManager.platform.is_windows():
		return "Kyodai-windows-x64\\.zip"
	if SystemManager.platform.is_linux():
		return "Kyodai-.*\\.AppImage"
	if SystemManager.platform.is_android():
		# Distribution channels are locked: legacy users never migrate to the
		# standard artifact, and standard users never migrate to legacy. The
		# installed target SDK determines which asset is eligible, not recency.
		if Engine.has_singleton("KyodaiBridge"):
			var target = Engine.get_singleton("KyodaiBridge").call("getAppTargetSdkVersion")
			if target >= 0 and target <= 22:
				return "Kyodai-legacy\\.apk"
		return "Kyodai\\.apk"
	return ""

static func _notify(text: String, type: int) -> void:
	# Deferred for the same reason as the dialog: the HTTP callback can land
	# before the snackbar layer is ready during early startup.
	if SystemManager and SystemManager.notifications:
		SystemManager.notifications.show_notification.call_deferred(text, type)

static func _show_update_dialog(tag: String, current: String, download_url: String, size: int, sha256: String = "") -> void:
	if _update_in_progress:
		_notify("Kyodai is already installing an update", SystemManager.notifications.Type.INFO)
		return

	var dialog := M3Dialog.new()
	dialog.title_text = "Update Available"
	var on_android := SystemManager.platform.is_android() and download_url != ""
	var size_mb := "%.0f MB" % (size / (1024.0 * 1024.0)) if size > 0 else "unknown size"

	# Desktop install support + honest reason when we must use the browser.
	var desktop_supported := false
	var fallback_note := ""
	if not on_android and (SystemManager.platform.is_windows() or SystemManager.platform.is_linux()) and download_url != "":
		if SystemManager.platform.is_windows():
			var install_dir := DesktopUpdater.windows_install_dir(OS.get_executable_path())
			if DesktopUpdater.is_dir_writable(install_dir):
				desktop_supported = true
			else:
				fallback_note = "Kyodai's folder isn't writable without administrator permission, so it can't update itself."
		else:
			var appimage_path := DesktopUpdater.resolve_linux_appimage_path(OS.get_environment("APPIMAGE"), OS.get_executable_path())
			if appimage_path == "":
				fallback_note = "In-app updates on Linux are available for AppImage builds."
			elif DesktopUpdater.is_dir_writable(appimage_path.get_base_dir()):
				desktop_supported = true
			else:
				fallback_note = "This AppImage's folder isn't writable by your user."

	if on_android:
		dialog.body_text = "Kyodai %s is available (you have %s).\n\nDownload (%s) and install now? Your library and settings carry over." % [tag, current, size_mb]
	elif desktop_supported:
		dialog.body_text = "Kyodai %s is available (you have %s).\n\nDownload (%s) and install now? Kyodai will close, install the update, and reopen. Your library, settings, and shortcuts are kept." % [tag, current, size_mb]
	else:
		var prefix := "Kyodai %s is available (you have %s).\n\n" % [tag, current]
		if fallback_note != "":
			dialog.body_text = prefix + fallback_note + "\n\nDownload it from the GitHub release page?"
		else:
			dialog.body_text = prefix + "Download it from the GitHub release page?"

	dialog.add_action("Later", func(): dialog.dismiss(), false)
	if on_android:
		dialog.add_action("Download & Install", func():
			# Gate before downloading: the install at the end needs the
			# grant. When blocked, the continuation resumes the download
			# automatically once the user grants - no manual retry.
			var start_download := func(): _download_update(tag, download_url, size)
			if SystemManager.platform.ensure_install_permission("this update", start_download):
				start_download.call()
			dialog.dismiss()
		, true)
	elif desktop_supported:
		dialog.add_action("Download & Install", func():
			dialog.dismiss()
			_start_desktop_update(tag, download_url, size, sha256)
		, true)
	else:
		dialog.add_action("Download", func():
			OS.shell_open(RELEASE_PAGE_BASE + tag)
			dialog.dismiss()
		, true)
	M3Dialog.show_dialog(dialog)

# ============================================================================
# Android: download + install
# ============================================================================

static func _download_update(tag: String, download_url: String, size: int) -> void:
	FSM.make_dir_recursive(UPDATES_DIR)
	# Drop stale APKs from previous (cancelled or superseded) update attempts.
	for file_name in FSM.list_dir(UPDATES_DIR):
		if file_name.ends_with(".apk"):
			FSM.delete_file(FSM.join_paths(UPDATES_DIR, file_name))

	var destination := FSM.join_paths(UPDATES_DIR, "Kyodai-" + tag + ".apk")
	var item_id: String = SystemManager.download.queue_download(
		download_url,
		destination,
		"file",
		"Kyodai " + tag,
		false,  # auto_extract
		"",     # extract_dir
		null,   # game
		{},     # callbacks - the download_completed signal carries both outcomes
		0,      # romm_id
		true,   # delete_after_extract (unused - no extraction)
		false,  # suppress_notification: keep the progress snackbar visible
		size    # expected_file_size: known from the release, enables progress %
	)
	if item_id == "":
		_notify("Couldn't start the update download", SystemManager.notifications.Type.ERROR)
		return

	# Dictionary capture so the closure sees the assigned Callable by reference
	# (GDScript lambdas otherwise capture plain locals by value at creation time).
	var cb_ref := {}
	cb_ref["cb"] = func(completed_id: String, success: bool, message: String):
		if completed_id != item_id:
			return
		if SystemManager.download.download_completed.is_connected(cb_ref["cb"]):
			SystemManager.download.download_completed.disconnect(cb_ref["cb"])
		if success:
			print("[AppUpdateChecker] Update downloaded: " + destination)
			_install_apk(destination)
		else:
			push_warning("[AppUpdateChecker] Update download failed: " + message)
			_notify("Update download failed: " + message, SystemManager.notifications.Type.ERROR)
	SystemManager.download.download_completed.connect(cb_ref["cb"])

## Hands the downloaded APK to the self-update installer. Rooted builds detach
## the replace and relaunch automatically; other devices use the system
## package-installer intent. The permission gate is skipped when root is usable.
static func _install_apk(apk_path: String) -> void:
	if not Engine.has_singleton("KyodaiBridge"):
		push_error("[AppUpdateChecker] KyodaiBridge plugin unavailable; falling back to browser")
		_notify("Couldn't start the installer - opening the release page instead", SystemManager.notifications.Type.WARNING)
		return
	var plugin = Engine.get_singleton("KyodaiBridge")

	# Android 8+ silently blocks installs until the user grants "Install
	# unknown apps" for Kyodai. The platform helper owns the explainer
	# dialog and the just-in-time grant lifecycle.
	if not SystemManager.platform.ensure_install_permission("this update"):
		return

	var absolute_path: String = FSM.resolve_path(apk_path, {"format": FSM.PathFormat.ABSOLUTE})
	var success = plugin.call("installApkSelfUpdate", absolute_path)
	if success == null:
		success = plugin.call("installApk", absolute_path)
	if success:
		SystemManager.platform.notify_install_started()
	else:
		push_error("[AppUpdateChecker] installApk failed for: " + absolute_path)
		_notify("Couldn't start the installer - the APK is saved at:\n" + apk_path, SystemManager.notifications.Type.ERROR)

# ============================================================================
# Desktop: download -> verify -> stage while running, swap after exit
# ============================================================================

static func _start_desktop_update(tag: String, download_url: String, size: int, sha256: String) -> void:
	if _update_in_progress:
		_notify("Kyodai is already installing an update", SystemManager.notifications.Type.INFO)
		return

	var is_windows := SystemManager.platform.is_windows()
	var install_dir := ""
	var appimage_path := ""

	if is_windows:
		install_dir = DesktopUpdater.windows_install_dir(OS.get_executable_path())
		if not DesktopUpdater.is_dir_writable(install_dir):
			_notify("Kyodai's install folder isn't writable - opening the release page instead", SystemManager.notifications.Type.WARNING)
			OS.shell_open(RELEASE_PAGE_BASE + tag)
			return
	elif SystemManager.platform.is_linux():
		appimage_path = DesktopUpdater.resolve_linux_appimage_path(OS.get_environment("APPIMAGE"), OS.get_executable_path())
		if appimage_path == "" or not DesktopUpdater.is_dir_writable(appimage_path.get_base_dir()):
			_notify("Couldn't update this AppImage automatically - opening the release page instead", SystemManager.notifications.Type.WARNING)
			OS.shell_open(RELEASE_PAGE_BASE + tag)
			return
	else:
		OS.shell_open(RELEASE_PAGE_BASE + tag)
		return

	_update_in_progress = true
	FSM.make_dir_recursive(UPDATES_DIR)
	_cleanup_stale_desktop_downloads()

	# Clean abandoned staging from interrupted runs, keeping this run's paths.
	if is_windows:
		var work_name := DesktopUpdater.windows_work_dir(install_dir).get_file()
		DesktopUpdater.cleanup_stale_staging(install_dir.get_base_dir(), work_name)
	else:
		var staged_name := DesktopUpdater.staged_appimage_path(appimage_path).get_file()
		DesktopUpdater.cleanup_stale_staging(appimage_path.get_base_dir(), staged_name)

	var archive_name := ("Kyodai-" + tag + "-windows.zip") if is_windows else ("Kyodai-" + tag + ".AppImage")
	var destination := FSM.join_paths(UPDATES_DIR, archive_name)
	if FSM.file_exists(destination):
		FSM.delete_file(destination)

	_notify("Downloading Kyodai " + tag + "...", SystemManager.notifications.Type.INFO)
	var item_id: String = SystemManager.download.queue_download(
		download_url,
		destination,
		"file",
		"Kyodai " + tag,
		false,  # auto_extract: staged explicitly after integrity verification
		"",     # extract_dir
		null,   # game (never treated as a ROM download)
		{},     # callbacks
		0,      # romm_id
		true,   # delete_after_extract (unused)
		false,  # suppress_notification: keep the progress snackbar visible
		size    # expected_file_size
	)
	if item_id == "":
		_fail_desktop_update("Couldn't start the update download")
		return

	var cb_ref := {}
	cb_ref["cb"] = func(completed_id: String, success: bool, message: String):
		if completed_id != item_id:
			return
		if SystemManager.download.download_completed.is_connected(cb_ref["cb"]):
			SystemManager.download.download_completed.disconnect(cb_ref["cb"])
		if not success:
			_fail_desktop_update("Update download failed: " + message)
			return
		_verify_desktop_archive(destination, sha256, install_dir, appimage_path)
	SystemManager.download.download_completed.connect(cb_ref["cb"])


## Unlike Android (where PackageManager enforces matching APK signatures),
## desktop files are replaced raw - so verify GitHub's API-attested SHA-256
## digest before staging whenever the release metadata provides it.
static func _verify_desktop_archive(archive_path: String, sha256: String, install_dir: String, appimage_path: String) -> void:
	_run_worker_task(func():
		var expected := sha256.strip_edges().to_lower()
		if expected != "":
			var actual := FSM.sha256_file(archive_path).to_lower()
			if actual != expected:
				return {"ok": false, "error": "Downloaded update failed its SHA-256 integrity check and was discarded."}
		return {"ok": true}
	, func(result: Dictionary):
		if not result.get("ok", false):
			FSM.delete_file(archive_path)
			_fail_desktop_update(str(result.get("error", "Update verification failed")))
			return
		if SystemManager.platform.is_windows():
			_stage_windows_update(archive_path, install_dir)
		else:
			_stage_linux_appimage_update(archive_path, appimage_path)
	)


## Linux AppImage: copy to a sibling on the same filesystem, chmod 755, atomic
## rename over APPIMAGE (old FUSE inode stays open until exit), relaunch, quit.
static func _stage_linux_appimage_update(archive_path: String, appimage_path: String) -> void:
	_notify("Installing update - Kyodai will restart shortly...", SystemManager.notifications.Type.INFO)
	var staged_path := DesktopUpdater.staged_appimage_path(appimage_path)
	_run_worker_task(func():
		if FSM.file_exists(staged_path):
			FSM.delete_file(staged_path)
		if not FSM.copy_file(archive_path, staged_path):
			return {"ok": false, "error": "Couldn't copy the update next to the AppImage (check folder permissions)"}
		var staged_abs := ProjectSettings.globalize_path(staged_path)
		var output: Array = []
		if OS.execute("chmod", ["755", staged_abs], output, true) != 0:
			return {"ok": false, "error": "Couldn't make the new AppImage executable"}
		return {
			"ok": true,
			"staged_abs": staged_abs,
			"target_abs": ProjectSettings.globalize_path(appimage_path),
		}
	, func(result: Dictionary):
		if not result.get("ok", false):
			FSM.delete_file(staged_path)
			_fail_desktop_update(str(result.get("error", "Couldn't stage the AppImage update")))
			return

		_flush_before_restart()
		FSM.delete_file(archive_path)

		var staged_abs := str(result["staged_abs"])
		var target_abs := str(result["target_abs"])
		if DirAccess.rename_absolute(staged_abs, target_abs) != OK:
			FSM.delete_file(staged_path)
			_fail_desktop_update("Couldn't atomically replace the AppImage file")
			return

		print("[AppUpdateChecker] AppImage replaced atomically at " + target_abs + "; relaunching")
		# setsid() in create_process detaches the child from our process group.
		# User args only (never engine flags like --path or --headless).
		var new_pid := OS.create_process(target_abs, OS.get_cmdline_user_args(), false)
		if new_pid <= 0:
			# The new file is already in place on disk; just tell the user to restart.
			_update_in_progress = false
			_notify("Update installed on disk - please restart Kyodai to use it", SystemManager.notifications.Type.SUCCESS)
			return
		_request_main_shutdown()
	)


## Windows: extract to a staging dir beside install_dir (same volume so the
## helper's Move-Item operations are renames), normalize layout against the
## Kyodai.exe anchor, validate, write PowerShell helper with UTF-8 BOM, launch
## it detached, and shut Kyodai down cleanly via Main.request_shutdown().
static func _stage_windows_update(archive_path: String, install_dir: String) -> void:
	var work_dir := DesktopUpdater.windows_work_dir(install_dir)
	DesktopUpdater.remove_tree(work_dir)
	if DirAccess.make_dir_recursive_absolute(work_dir) != OK and not DirAccess.dir_exists_absolute(work_dir):
		_fail_desktop_update("Couldn't create staging folder for the update")
		return

	_notify("Preparing update...", SystemManager.notifications.Type.INFO)
	var on_extract_done := func(success: bool, error_msg: String):
		if not success:
			DesktopUpdater.remove_tree(work_dir)
			_fail_desktop_update("Couldn't extract update archive: " + (error_msg if error_msg != "" else "unknown error"))
			return

		_run_worker_task(func():
			var cfg := {
				"extract_to": ".",
				"payload_anchor": "Kyodai.exe",
				"validate": {"action_type": "file_exists", "file": "Kyodai.exe"},
			}
			var norm := FSM.normalize_extraction_layout(work_dir, ExtractionPolicy.layout_options(cfg))
			var status := str(norm.get("status", ""))
			if status not in ["normalized", "already_canonical"]:
				return {"ok": false, "error": "Update archive layout was not recognized: " + str(norm.get("error", status))}
			return DesktopUpdater.validate_staged_windows_payload(work_dir)
		, func(result: Dictionary):
			if not result.get("ok", false):
				DesktopUpdater.remove_tree(work_dir)
				_fail_desktop_update(str(result.get("error", "Update archive failed validation")))
				return
			_launch_windows_swap_helper(work_dir, install_dir, archive_path)
		)

	FSM.extract_archive_async(archive_path, work_dir, "Kyodai update", false, Callable(), on_extract_done, true, true)


static func _launch_windows_swap_helper(work_dir: String, install_dir: String, archive_path: String) -> void:
	FSM.make_dir_recursive(UPDATES_DIR)
	var pid := OS.get_process_id()
	var script_path := FSM.join_paths(UPDATES_DIR, "apply-update-%d.ps1" % pid)
	var script_abs := _globalize_abs(script_path)
	var log_abs := _globalize_abs(FSM.join_paths(UPDATES_DIR, "update-%d.log" % pid))

	var script_text := DesktopUpdater.build_windows_update_script({
		"pid": pid,
		"install_dir": install_dir,
		"work_dir": work_dir,
		"backup_dir": DesktopUpdater.windows_backup_dir(install_dir),
		"log_path": log_abs,
		"relaunch_args": OS.get_cmdline_user_args(),
	})
	if not FSM.write_file_bytes(script_path, DesktopUpdater.script_file_bytes(script_text)):
		DesktopUpdater.remove_tree(work_dir)
		_fail_desktop_update("Couldn't write the Windows update helper script")
		return

	# Prefer System32 PowerShell directly so a modified PATH can't break launch.
	var system_root := OS.get_environment("SystemRoot").replace("\\", "/")
	var ps_exe := (system_root + "/System32/WindowsPowerShell/v1.0/powershell.exe") if system_root != "" else ""
	if ps_exe == "" or not FileAccess.file_exists(ps_exe):
		ps_exe = "powershell.exe"

	var ps_pid := OS.create_process(ps_exe, [
		"-NoProfile",
		"-NoLogo",
		"-ExecutionPolicy", "Bypass",
		"-WindowStyle", "Hidden",
		"-File", script_abs,
	], false)
	if ps_pid <= 0:
		DesktopUpdater.remove_tree(work_dir)
		FSM.delete_file(script_path)
		_fail_desktop_update("Couldn't start the Windows update helper")
		return

	FSM.delete_file(archive_path)
	_flush_before_restart()
	_notify("Installing update - Kyodai will restart now...", SystemManager.notifications.Type.INFO)
	_request_main_shutdown()


static func _globalize_abs(path: String) -> String:
	return ProjectSettings.globalize_path(path).replace("\\", "/")


static func _flush_before_restart() -> void:
	if DataManager and DataManager.has_method("save_settings"):
		DataManager.save_settings()
	if SystemManager and SystemManager.display and SystemManager.display.has_method("save_last_window_size"):
		SystemManager.display.save_last_window_size()


static func _request_main_shutdown() -> void:
	var tree := Engine.get_main_loop() as SceneTree
	if tree == null:
		return
	var main_node := tree.root.get_node_or_null("Main")
	if main_node and main_node.has_method("request_shutdown"):
		main_node.call("request_shutdown", 0)
	else:
		tree.quit(0)


static func _fail_desktop_update(message: String) -> void:
	_update_in_progress = false
	push_error("[AppUpdateChecker] " + message)
	_notify(message, SystemManager.notifications.Type.ERROR)


static func _cleanup_stale_desktop_downloads() -> void:
	for file_name in FSM.list_dir(UPDATES_DIR):
		if file_name.ends_with(".zip") or file_name.ends_with(".AppImage"):
			FSM.delete_file(FSM.join_paths(UPDATES_DIR, file_name))


## Runs a closure on the MemorySubManager extraction worker with a timeout guard
## so a dropped worker callback can never wedge _update_in_progress forever.
static func _run_worker_task(task: Callable, on_done: Callable, timeout_sec: float = 120.0) -> void:
	var state := {"done": false}
	var finish := func(result: Variant):
		if state["done"]:
			return
		state["done"] = true
		if result is Dictionary:
			on_done.call(result)
		else:
			on_done.call({"ok": false, "error": "Background update task was interrupted"})

	MemorySubManager.queue_extraction_task(func():
		return task.call()
	, finish)

	var tree := Engine.get_main_loop() as SceneTree
	if tree:
		tree.create_timer(timeout_sec).timeout.connect(func():
			finish.call({"ok": false, "error": "Preparing the update timed out - please try again."})
		)
