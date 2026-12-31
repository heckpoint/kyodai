# desktop_app_updater.gd
extends RefCounted
class_name DesktopAppUpdater

## Pure helpers for desktop (Windows zip / Linux AppImage) self-update.
##
## Kept free of autoload (SystemManager / DataManager) references so headless
## tests can load and exercise path resolution, writability probes, staging
## validation, and PowerShell script generation in an isolated project.

const STAGING_PREFIX := ".kyodai-update-"
const BACKUP_PREFIX := ".kyodai-backup-"

## Resolves "user://" or normalizes a native path to an absolute path with
## forward slashes (usable by Godot File/Dir APIs and PowerShell on Windows).
static func native_abs_path(path: String) -> String:
	var trimmed := path.strip_edges()
	if trimmed.is_empty():
		return ""
	if trimmed.begins_with("user://") or trimmed.begins_with("res://"):
		return ProjectSettings.globalize_path(trimmed).replace("\\", "/").simplify_path()
	return trimmed.replace("\\", "/").simplify_path()


## Locates the persistent AppImage file for a running Linux instance.
## Under FUSE, OS.get_executable_path() points to a transient /tmp/.mount_*
## mount that vanishes on exit, so APPIMAGE wins when it points to a real file.
## Returns "" when this is not a self-contained AppImage launch (e.g. raw binary).
static func resolve_linux_appimage_path(appimage_env: String, executable_path: String) -> String:
	var env_path := appimage_env.strip_edges()
	if env_path != "" and _is_regular_file(env_path):
		return native_abs_path(env_path)

	var exe := executable_path.strip_edges()
	if (
		exe.get_extension().to_lower() == "appimage"
		and not exe.contains("/.mount_")
		and not DirAccess.dir_exists_absolute(exe)
		and FileAccess.file_exists(exe)
	):
		return native_abs_path(exe)
	return ""


## Windows install directory (folder containing the running Kyodai.exe).
static func windows_install_dir(executable_path: String) -> String:
	return native_abs_path(executable_path).get_base_dir()


## Per-process sibling staging directory for a Windows install.
## Sibling to install_dir (not inside it) so PowerShell can move payload files
## between work_dir, install_dir, and backup_dir with same-volume renames.
static func windows_work_dir(install_dir: String, pid: int = -1) -> String:
	var effective_pid := OS.get_process_id() if pid < 0 else pid
	var parent := native_abs_path(install_dir).get_base_dir()
	return parent.path_join(STAGING_PREFIX + str(effective_pid))


## Per-process sibling backup directory (outside install_dir so iterating
## install_dir can never move the backup into itself).
static func windows_backup_dir(install_dir: String, pid: int = -1) -> String:
	var effective_pid := OS.get_process_id() if pid < 0 else pid
	var parent := native_abs_path(install_dir).get_base_dir()
	return parent.path_join(BACKUP_PREFIX + str(effective_pid))


## Staging path for a downloaded AppImage: same directory as the target so
## DirAccess.rename_absolute() is an atomic same-filesystem rename(2).
static func staged_appimage_path(appimage_path: String, pid: int = -1) -> String:
	var effective_pid := OS.get_process_id() if pid < 0 else pid
	var parent := native_abs_path(appimage_path).get_base_dir()
	return parent.path_join(STAGING_PREFIX + str(effective_pid) + ".AppImage")


## Checks write access to a directory by creating and removing a tiny probe file.
## An access check alone is insufficient on ACL-controlled folders, so write it.
static func is_dir_writable(dir_path: String) -> bool:
	var abs_dir := native_abs_path(dir_path)
	if abs_dir.is_empty() or not DirAccess.dir_exists_absolute(abs_dir):
		return false
	var probe := abs_dir.path_join(STAGING_PREFIX + "write-probe-%d.tmp" % OS.get_process_id())
	if FileAccess.file_exists(probe):
		DirAccess.remove_absolute(probe)
	var file := FileAccess.open(probe, FileAccess.WRITE)
	if file == null:
		return false
	file.store_string("ok")
	file.close()
	if DirAccess.remove_absolute(probe) != OK:
		return false
	return true


## Finds leftover .kyodai-update-* staging entries (Windows work dirs or staged
## AppImage files) from interrupted runs. Never touches .kyodai-backup-* folders,
## which may hold the only copy of a previous install for manual recovery.
static func find_stale_staging_entries(parent_dir: String, keep_name: String = "") -> Array[String]:
	var result: Array[String] = []
	var abs_parent := native_abs_path(parent_dir)
	var dir := DirAccess.open(abs_parent)
	if dir == null:
		return result
	# Staging entries begin with '.', which DirAccess treats as hidden by default.
	dir.set_include_hidden(true)
	dir.list_dir_begin()
	var entry := dir.get_next()
	while entry != "":
		if (
			entry != "."
			and entry != ".."
			and entry != keep_name
			and entry.begins_with(STAGING_PREFIX)
		):
			result.append(abs_parent.path_join(entry))
		entry = dir.get_next()
	dir.list_dir_end()
	return result


static func cleanup_stale_staging(parent_dir: String, keep_name: String = "") -> void:
	for path in find_stale_staging_entries(parent_dir, keep_name):
		remove_tree(path)


## Symlink-safe recursive delete. Unlinks symlinks instead of following them and
## refuses to remove filesystem roots.
static func remove_tree(path: String) -> bool:
	var abs_path := native_abs_path(path)
	if abs_path == "" or abs_path == "/" or abs_path == "." or (abs_path.length() == 3 and abs_path.ends_with(":/")):
		return false

	var parent := DirAccess.open(abs_path.get_base_dir())
	if parent != null and parent.is_link(abs_path.get_file()):
		return DirAccess.remove_absolute(abs_path) == OK
	if FileAccess.file_exists(abs_path):
		return DirAccess.remove_absolute(abs_path) == OK

	var dir := DirAccess.open(abs_path)
	if dir == null:
		return false

	var ok := true
	dir.set_include_hidden(true)
	dir.list_dir_begin()
	var entry := dir.get_next()
	while entry != "":
		if entry != "." and entry != "..":
			var child_path := abs_path.path_join(entry)
			if dir.is_link(entry):
				if DirAccess.remove_absolute(child_path) != OK:
					ok = false
			elif dir.current_is_dir():
				if not remove_tree(child_path):
					ok = false
			else:
				if DirAccess.remove_absolute(child_path) != OK:
					ok = false
		entry = dir.get_next()
	dir.list_dir_end()

	if DirAccess.remove_absolute(abs_path) != OK:
		ok = false
	return ok


## Validates an extracted + normalized Windows payload before handing off to
## the updater helper: Kyodai.exe / Kyodai.pck exist, non-empty, and the staging
## tree contains no symlinks (which 7z can materialize from zip entries).
static func validate_staged_windows_payload(payload_dir: String, exe_name: String = "Kyodai.exe", pck_name: String = "Kyodai.pck") -> Dictionary:
	var abs_dir := native_abs_path(payload_dir)
	if abs_dir.is_empty() or not DirAccess.dir_exists_absolute(abs_dir):
		return {"ok": false, "error": "Update staging folder is missing"}

	for required_name in [exe_name, pck_name]:
		var file_path := abs_dir.path_join(required_name)
		if not FileAccess.file_exists(file_path):
			return {"ok": false, "error": required_name + " is missing from the update archive"}
		var file := FileAccess.open(file_path, FileAccess.READ)
		var length := file.get_length() if file != null else 0
		if file != null:
			file.close()
		if length <= 0:
			return {"ok": false, "error": required_name + " in the update archive is empty"}

	var symlink_path := _find_symlink_in_tree(abs_dir)
	if symlink_path != "":
		return {"ok": false, "error": "Symbolic links are not allowed in update archives"}

	return {"ok": true, "error": ""}


## Single-quoted PowerShell string literal. In PowerShell single-quoted strings
## every character (including $ and ") is literal and only ' is escaped ('').
static func ps_literal(value: String) -> String:
	return "'" + value.replace("'", "''") + "'"


## Windows CommandLineToArgvW-compatible quoting for a single argument.
static func quote_windows_arg(arg: String) -> String:
	if arg.is_empty():
		return "\"\""
	if not arg.contains(" ") and not arg.contains("\t") and not arg.contains("\""):
		return arg

	var out := "\""
	var backslashes := 0
	for i in arg.length():
		var ch := arg[i]
		if ch == "\\":
			backslashes += 1
		elif ch == "\"":
			out += "\\".repeat(backslashes * 2 + 1) + "\""
			backslashes = 0
		else:
			if backslashes > 0:
				out += "\\".repeat(backslashes)
				backslashes = 0
			out += ch
	if backslashes > 0:
		out += "\\".repeat(backslashes * 2)
	out += "\""
	return out


## Formats user args as ONE pre-quoted command-line string for Start-Process
## -ArgumentList (PowerShell joins string[] without quoting elements containing
## spaces, so pre-quoting ourselves and passing a single string is required).
static func format_windows_arg_string(args: PackedStringArray) -> String:
	var quoted: PackedStringArray = []
	for arg in args:
		quoted.append(quote_windows_arg(arg))
	return " ".join(quoted)


## Generates a standalone PowerShell updater script that:
##   1. Waits for Kyodai's PID to exit (bounded timeout).
##   2. Validates staged Kyodai.exe / Kyodai.pck before touching the install.
##   3. Moves only existing payload entries into backup_dir (sibling, same volume).
##   4. Moves staged payload into install_dir and verifies it.
##   5. Relaunches Kyodai, cleans backup/staging, and self-deletes the script.
## On any failure after swap start it removes only newly-installed entries and
## restores backed-up originals from backup_dir, then relaunches old Kyodai.
## Unrelated user files in install_dir are never touched.
static func build_windows_update_script(opts: Dictionary) -> String:
	var pid := int(opts.get("pid", OS.get_process_id()))
	var install_dir := native_abs_path(str(opts.get("install_dir", "")))
	var work_dir := native_abs_path(str(opts.get("work_dir", windows_work_dir(install_dir, pid))))
	var backup_dir := native_abs_path(str(opts.get("backup_dir", windows_backup_dir(install_dir, pid))))
	var log_path := native_abs_path(str(opts.get("log_path", install_dir.get_base_dir().path_join("kyodai-update-%d.log" % pid))))
	var relaunch_args: PackedStringArray = []
	var raw_args: Variant = opts.get("relaunch_args", PackedStringArray())
	if raw_args is PackedStringArray:
		relaunch_args = raw_args
	elif raw_args is Array:
		for item in raw_args:
			relaunch_args.append(str(item))
	var arg_string := format_windows_arg_string(relaunch_args)

	return SCRIPT_TEMPLATE \
		.replace("__PID__", str(pid)) \
		.replace("__INSTALL_DIR__", ps_literal(install_dir)) \
		.replace("__WORK_DIR__", ps_literal(work_dir)) \
		.replace("__BACKUP_DIR__", ps_literal(backup_dir)) \
		.replace("__LOG_FILE__", ps_literal(log_path)) \
		.replace("__ARG_STRING__", ps_literal(arg_string))


## PowerShell with BOM bytes (UTF-8 BOM required by Windows PowerShell 5.1 to
## avoid reading UTF-8 paths as ANSI when user names contain non-ASCII chars).
static func script_file_bytes(script_text: String) -> PackedByteArray:
	return PackedByteArray([0xEF, 0xBB, 0xBF]) + script_text.to_utf8_buffer()


static func _is_regular_file(path: String) -> bool:
	return FileAccess.file_exists(path) and not DirAccess.dir_exists_absolute(path)


static func _find_symlink_in_tree(root_dir: String) -> String:
	var dir := DirAccess.open(root_dir)
	if dir == null:
		return ""
	var found := ""
	dir.set_include_hidden(true)
	dir.list_dir_begin()
	var entry := dir.get_next()
	while entry != "" and found == "":
		if entry != "." and entry != "..":
			if dir.is_link(entry):
				found = root_dir.path_join(entry)
			elif dir.current_is_dir():
				found = _find_symlink_in_tree(root_dir.path_join(entry))
		entry = dir.get_next()
	dir.list_dir_end()
	return found


const SCRIPT_TEMPLATE := r'''# Kyodai desktop self-update helper. Generated per-update; deletes itself when done.
$ErrorActionPreference = 'Stop'
$targetPid = __PID__
$installDir = __INSTALL_DIR__
$workDir = __WORK_DIR__
$backupDir = __BACKUP_DIR__
$logFile = __LOG_FILE__
$exeName = 'Kyodai.exe'
$pckName = 'Kyodai.pck'
$exePath = Join-Path $installDir $exeName
$argString = __ARG_STRING__
$swapStarted = $false
$backedUp = New-Object System.Collections.Generic.List[string]
$installed = New-Object System.Collections.Generic.List[string]

function Write-UpdLog {
    param([string]$msg)
    try {
        $logParent = Split-Path -Parent $logFile
        if ($logParent -and -not (Test-Path -LiteralPath $logParent)) {
            New-Item -ItemType Directory -Path $logParent -Force -ErrorAction Stop | Out-Null
        }
        Add-Content -LiteralPath $logFile -Value ("{0:yyyy-MM-dd HH:mm:ss} {1}" -f (Get-Date), $msg) -ErrorAction Stop
    } catch {}
}

function Move-WithRetry {
    param([string]$src, [string]$dst)
    $lastError = $null
    for ($i = 0; $i -lt 12; $i++) {
        try {
            Move-Item -LiteralPath $src -Destination $dst -Force -ErrorAction Stop
            return
        } catch {
            $lastError = $_
            Start-Sleep -Milliseconds 500
        }
    }
    throw $lastError
}

function Start-Kyodai {
    try {
        if (-not (Test-Path -LiteralPath $exePath -PathType Leaf)) { return }
        if ($argString -ne '') {
            Start-Process -FilePath $exePath -WorkingDirectory $installDir -ArgumentList $argString
        } else {
            Start-Process -FilePath $exePath -WorkingDirectory $installDir
        }
    } catch {
        Write-UpdLog ("Relaunch failed: " + $_.Exception.Message)
    }
}

try {
    Write-UpdLog ("Update helper started (script PID " + $PID + ", waiting on app PID " + $targetPid + ")")

    # Never touch Kyodai's files while the old process is still alive.
    $proc = Get-Process -Id $targetPid -ErrorAction SilentlyContinue
    if ($null -ne $proc) {
        try { $proc.WaitForExit(60000) | Out-Null } catch {}
        Start-Sleep -Milliseconds 500
    }
    if ($null -ne (Get-Process -Id $targetPid -ErrorAction SilentlyContinue)) {
        throw ("Kyodai (PID " + $targetPid + ") did not exit within 60 seconds")
    }

    # Validate staged payload BEFORE touching the install directory.
    if (-not (Test-Path -LiteralPath (Join-Path $workDir $exeName) -PathType Leaf)) {
        throw ("Staged " + $exeName + " missing")
    }
    if (-not (Test-Path -LiteralPath (Join-Path $workDir $pckName) -PathType Leaf)) {
        throw ("Staged " + $pckName + " missing")
    }

    if (Test-Path -LiteralPath $backupDir) {
        Remove-Item -LiteralPath $backupDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    New-Item -ItemType Directory -Path $backupDir -Force | Out-Null

    $swapStarted = $true

    # 1. Move existing versions of payload items into backup (same-volume rename).
    #    Once moved out, none of the payload destinations exist yet, so moving
    #    new items in always renames cleanly (never nests inside a directory).
    foreach ($item in Get-ChildItem -LiteralPath $workDir -Force) {
        $dest = Join-Path $installDir $item.Name
        if (Test-Path -LiteralPath $dest) {
            Move-WithRetry $dest (Join-Path $backupDir $item.Name)
            $backedUp.Add($item.Name)
        }
    }

    # 2. Move staged payload into install directory.
    foreach ($item in Get-ChildItem -LiteralPath $workDir -Force) {
        Move-WithRetry $item.FullName (Join-Path $installDir $item.Name)
        $installed.Add($item.Name)
    }

    # 3. Verify the new install before relaunching.
    if (-not (Test-Path -LiteralPath (Join-Path $installDir $exeName) -PathType Leaf)) { throw ($exeName + " missing after swap") }
    if (-not (Test-Path -LiteralPath (Join-Path $installDir $pckName) -PathType Leaf)) { throw ($pckName + " missing after swap") }

    Write-UpdLog "Swap complete, relaunching Kyodai"
    Start-Kyodai

    # 4. Clean up backup and staging (keep log for diagnostics).
    Remove-Item -LiteralPath $backupDir -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue
    exit 0
} catch {
    Write-UpdLog ("Update failed: " + $_.Exception.Message)
    if ($swapStarted) {
        Write-UpdLog "Rolling back to previous version"
        foreach ($name in $installed) {
            $p = Join-Path $installDir $name
            if (Test-Path -LiteralPath $p) {
                Remove-Item -LiteralPath $p -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
        foreach ($name in $backedUp) {
            $b = Join-Path $backupDir $name
            if (Test-Path -LiteralPath $b) {
                try {
                    Move-WithRetry $b (Join-Path $installDir $name)
                } catch {
                    Write-UpdLog ("Rollback failed for " + $name + ": " + $_.Exception.Message)
                }
            }
        }
        Start-Kyodai
    }
    # Remove staging so a failed attempt never wedges future updates; keep
    # backupDir intact in case an individual restore failed and needs recovery.
    Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue
    exit 1
} finally {
    Remove-Item -LiteralPath $PSCommandPath -Force -ErrorAction SilentlyContinue
}
'''
