extends Node
class_name BlackScreenWatchdog

## Engine errors arrive on the render thread. The logger only records matching
## events behind a mutex; the watchdog consumes them on the main thread. In
## particular, Engine.get_frames_drawn() can advance while vkQueuePresentKHR
## keeps returning VK_ERROR_SURFACE_LOST_KHR, so frame progress alone cannot
## prove that anything reached the display.
class SurfaceLossLogger:
	extends Logger

	const SURFACE_LOST := "VK_ERROR_SURFACE_LOST_KHR"
	var _mutex := Mutex.new()
	var _pending_count: int = 0

	func _log_message(message: String, error: bool) -> void:
		if error:
			_record(message)

	func _log_error(
		_function: String,
		_file: String,
		_line: int,
		code: String,
		rationale: String,
		_editor_notify: bool,
		_error_type: int,
		_script_backtraces: Array[ScriptBacktrace]
	) -> void:
		_record(code + "\n" + rationale)

	func _record(text: String) -> void:
		if not text.contains(SURFACE_LOST):
			return
		_mutex.lock()
		_pending_count += 1
		_mutex.unlock()

	func consume_count() -> int:
		_mutex.lock()
		var count := _pending_count
		_pending_count = 0
		_mutex.unlock()
		return count

## Last-resort recovery for the Android "black screen with a live engine"
## failure (observed on Odin 3, 0.8.7): after an activity recreate, the Godot
## surface can be lost without the engine ever presenting another frame. The
## SceneTree keeps running (input, vibration, sync all work) but the user
## sees permanent black, and soft relaunches (HOME/recents) just re-attach a
## new activity to the same broken process.
##
## Godot 4.7.2 fixes the cold-start half of this upstream (godot#121670 and
## follow-up godot#121917: swapchain creation racing surface destruction).
## This watchdog covers two remaining in-process variants:
##   1. A reported VK_ERROR_SURFACE_LOST_KHR triggers a fresh-process restart
##      once the app is visible/eligible, even if the frame counter advances.
##   2. "Resumed + display on + rendering enabled, yet zero frames presented"
##      first forces the root viewport to UPDATE_ALWAYS, then hard-restarts if
##      frames still don't advance through KyodaiBridge.restartApp().
## A persisted cooldown prevents restart loops: after one watchdog-initiated
## restart, further restarts are refused for COOLDOWN_MS and the watchdog
## disarms itself for the rest of the session.
##
## Android-only; on other platforms it frees itself immediately.

const CHECK_INTERVAL_MS: int = 1000
## Cold start runs long (shader prewarm, DB warm, theme walks) before frames
## flow steadily; never fire inside this window.
const STARTUP_GRACE_MS: int = 45000
## How long "visible but no new frames" must hold before stage 1.
const STALL_THRESHOLD_MS: int = 12000
## Extra time stage 1 gets to recover before the hard restart.
const RECOVERY_GRACE_MS: int = 6000
## Minimum time between watchdog-initiated process restarts.
const COOLDOWN_MS: int = 10 * 60 * 1000
const STATE_PATH: String = "user://black_screen_watchdog_state.json"

var _accum_ms: int = 0
var _created_ms: int = 0
var _last_frame_ms: int = 0
var _last_frames_drawn: int = 0
var _recovery_started_ms: int = -1
var _app_paused: bool = false
var _disarmed: bool = false
var _restart_requested: bool = false
var _surface_loss_pending: bool = false
var _surface_loss_wait_logged: bool = false
var _surface_loss_count: int = 0
var _logger: SurfaceLossLogger = null


func _ready() -> void:
	if not OS.has_feature("android"):
		# Desktop minimize/hide legitimately stops frames; the failure mode
		# this guards against is Android-specific surface handling.
		queue_free()
		return
	_created_ms = Time.get_ticks_msec()
	_last_frame_ms = _created_ms
	_last_frames_drawn = Engine.get_frames_drawn()
	_logger = SurfaceLossLogger.new()
	OS.add_logger(_logger)
	var last_restart := _read_last_restart_ms()
	if last_restart > 0:
		print("[BlackScreenWatchdog] armed; last watchdog restart was %d ms ago" % [_wall_clock_ms() - last_restart])
	else:
		print("[BlackScreenWatchdog] armed (no prior watchdog restarts)")


func _exit_tree() -> void:
	if _logger:
		OS.remove_logger(_logger)
		_logger = null


func _notification(what: int) -> void:
	if what == NOTIFICATION_APPLICATION_PAUSED:
		_app_paused = true
	elif what == NOTIFICATION_APPLICATION_RESUMED:
		_app_paused = false
		# Reset the stall clock on resume: surface re-creation may take a
		# moment, and this is exactly where the failure starts.
		_last_frame_ms = Time.get_ticks_msec()
		_last_frames_drawn = Engine.get_frames_drawn()
		_recovery_started_ms = -1
		# A teardown error while paused can be followed by a perfectly healthy
		# surface recreation. Require a fresh error after resume instead of
		# restarting an app that has already recovered; persistent loss will
		# report again on the next present attempt.
		_surface_loss_pending = false
		_surface_loss_wait_logged = false


func _process(delta: float) -> void:
	if _disarmed:
		return
	_accum_ms += int(delta * 1000.0)
	if _accum_ms < CHECK_INTERVAL_MS:
		return
	_accum_ms = 0
	_check()


func _check() -> void:
	if _disarmed or _restart_requested:
		return
	var now := Time.get_ticks_msec()

	# A surface-loss error is actionable even while the engine's frame counter
	# continues to advance. Consume it before the frame-progress early return.
	if _logger:
		var new_losses := _logger.consume_count()
		if new_losses > 0:
			_surface_loss_count += new_losses
			_surface_loss_pending = true
			_surface_loss_wait_logged = false
			print("[BlackScreenWatchdog] Vulkan surface loss reported (%d new, %d total)" % [new_losses, _surface_loss_count])

	if _surface_loss_pending:
		if not _eligible(now):
			# Surface teardown while paused/display-off can be legitimate. Carry
			# the event forward and decide on the next visible resume instead of
			# restarting a sleeping device or forgetting the failure.
			if not _surface_loss_wait_logged:
				print("[BlackScreenWatchdog] surface-loss recovery deferred until resumed with an interactive display")
				_surface_loss_wait_logged = true
			return
		_restart_process(now, maxi(0, now - _last_frame_ms), "Vulkan surface loss")
		return

	var frames := Engine.get_frames_drawn()
	if frames != _last_frames_drawn:
		_last_frames_drawn = frames
		_last_frame_ms = now
		if _recovery_started_ms >= 0:
			print("[BlackScreenWatchdog] frames flowing again after viewport force-enable; restart avoided")
			_recovery_started_ms = -1
		return

	if not _eligible(now):
		# While ineligible (startup, paused, display off, intentional render
		# suspension) the absence of new frames is expected, so keep the
		# stall clock reset instead of accumulating false stall time.
		_last_frame_ms = now
		return

	var stalled_ms := now - _last_frame_ms
	if stalled_ms < STALL_THRESHOLD_MS:
		return

	if _recovery_started_ms < 0:
		_recovery_started_ms = now
		push_warning("[BlackScreenWatchdog] no frames presented for %d ms while visible; forcing root viewport UPDATE_ALWAYS" % [stalled_ms])
		var root_rid := get_tree().root.get_viewport_rid()
		RenderingServer.viewport_set_update_mode(root_rid, RenderingServer.VIEWPORT_UPDATE_ALWAYS)
		return

	if now - _recovery_started_ms >= RECOVERY_GRACE_MS:
		_restart_process(now, stalled_ms)


## True when the app should be presenting frames right now. All intentional
## no-render states (startup, app paused, display off, display-off render
## suspension) return false so they can never trip the watchdog.
func _eligible(now: int) -> bool:
	if now - _created_ms < STARTUP_GRACE_MS:
		return false
	if _app_paused:
		return false
	var root_rid := get_tree().root.get_viewport_rid()
	if RenderingServer.viewport_get_update_mode(root_rid) == RenderingServer.VIEWPORT_UPDATE_DISABLED:
		# main.gd only sets this for intentional display-off suspension.
		return false
	if Engine.has_singleton("KyodaiBridge"):
		# NB: call directly - has_method() is unreliable on the Java plugin bridge.
		var plugin = Engine.get_singleton("KyodaiBridge")
		if plugin and not bool(plugin.isDisplayInteractive()):
			return false
	return true


func _restart_process(now: int, stalled_ms: int, reason: String = "frame stall") -> void:
	if _restart_requested or _disarmed:
		return
	var last_restart := _read_last_restart_ms()
	var wall_now := _wall_clock_ms()
	if last_restart > 0 and wall_now - last_restart < COOLDOWN_MS:
		push_error("[BlackScreenWatchdog] recovery required (%s, stall=%d ms) but restart cooldown has %d ms left; disarming to avoid a restart loop" % [reason, stalled_ms, COOLDOWN_MS - (wall_now - last_restart)])
		_disarmed = true
		return

	_restart_requested = true
	if reason == "frame stall":
		push_error("[BlackScreenWatchdog] no frames for %d ms despite viewport force-enable; restarting process" % [stalled_ms])
	else:
		push_error("[BlackScreenWatchdog] %s; restarting process (frame-counter stall=%d ms)" % [reason, stalled_ms])
	# Persist wall time before restarting so the next process sees the cooldown.
	# Time.get_ticks_msec() is process-local and would look like a future
	# timestamp after the fresh process starts, disabling the loop guard.
	_write_last_restart_ms(wall_now)
	if Engine.has_singleton("KyodaiBridge"):
		var plugin = Engine.get_singleton("KyodaiBridge")
		if plugin:
			# Schedules an alarm relaunch and kills this process; does not return.
			plugin.restartApp()
	# Fallback if the bridge is unavailable: quitting still lets the system
	# relaunch the HOME app on the next home press.
	get_tree().quit()


func _wall_clock_ms() -> int:
	return int(Time.get_unix_time_from_system() * 1000.0)


## Unix wall-clock milliseconds of the last watchdog-initiated restart, or 0.
## The legacy process-ticks key is intentionally ignored: it cannot be compared
## across the process boundary that this cooldown is meant to span.
func _read_last_restart_ms() -> int:
	if not FileAccess.file_exists(STATE_PATH):
		return 0
	var file := FileAccess.open(STATE_PATH, FileAccess.READ)
	if file == null:
		return 0
	var parsed = JSON.parse_string(file.get_as_text())
	if not parsed is Dictionary:
		return 0
	var last := int(parsed.get("last_restart_wall_ms", 0))
	# A changed/reset system clock must not engage an indefinite cooldown.
	if last <= 0 or last > _wall_clock_ms():
		return 0
	return last


func _write_last_restart_ms(now: int) -> void:
	var file := FileAccess.open(STATE_PATH, FileAccess.WRITE)
	if file == null:
		push_warning("[BlackScreenWatchdog] could not persist restart timestamp: %s" % error_string(FileAccess.get_open_error()))
		return
	file.store_string(JSON.stringify({"last_restart_wall_ms": now}))
