extends Manager
class_name NetworkSubManager

# SystemManager.network - Basic HTTP operations only
# Handles all HTTP requests: RomM API calls, returns raw responses
# All download logic moved to SystemManager.download

const FSM = preload("res://managers/system_manager/filesystem_sub_manager.gd")
const IdentityPolicy = preload("res://utils/identity/identity_policy.gd")

signal network_status_changed(online: bool)
signal authentication_failed()
signal api_request_completed(endpoint: String, success: bool, data: Variant)

var _base_url: String = ""
var _username: String = ""
var _password: String = ""
var _token: String = ""
var _is_online: bool = false
var _is_configured: bool = false

# Live RomM activity reporting. Android uses the native background executor;
# desktop uses a SceneTree timer because its main loop remains active.
var _activity_reporting := false
var _activity_romm_id := 0
var _activity_device_id := ""
var _activity_timer: Timer = null
var _activity_inflight: bool = false

# HTTP Request Pool for efficient reuse during batch operations
# Note: Pooling is disabled on Android to save memory, enabled on desktop for performance
var _request_pool: Array[HTTPRequest] = []
var _max_pool_size: int = 6

# Response cache for client-side hash-based caching
# endpoint -> {hash, data}
var _response_cache: Dictionary = {}
const MAX_RESPONSE_CACHE_SIZE: int = 200
var _response_cache_order: Array[String] = []

# Cache statistics for sync reporting
var _cache_hits: int = 0
var _cache_misses: int = 0
var _games_from_cache: int = 0  # Number of games served from cache

func _use_pooling() -> bool:
	"""Check if we should use HTTP request pooling. Disabled on Android to save memory."""
	return not OS.get_name() == "Android"

func _ready():
	DataManager.setting_changed.connect(_on_setting_changed)
	authentication_failed.connect(_on_authentication_failed)
	network_status_changed.connect(_on_activity_network_changed)
	_load_credentials()

## Show one auth-failure snackbar per cooldown window rather than one per
## failing endpoint (authentication_failed fires from many call sites).
const AUTH_NOTIFICATION_COOLDOWN_MSEC := 60000
var _last_auth_notification_msec: int = -AUTH_NOTIFICATION_COOLDOWN_MSEC

func _on_authentication_failed() -> void:
	var now = Time.get_ticks_msec()
	if now - _last_auth_notification_msec < AUTH_NOTIFICATION_COOLDOWN_MSEC:
		return
	_last_auth_notification_msec = now
	if SystemManager.notifications:
		if _token != "":
			SystemManager.notifications.show_notification("RomM rejected the pairing token - re-pair this device in Settings", SystemManager.notifications.Type.ERROR)
		else:
			SystemManager.notifications.show_notification("RomM authentication failed - check your credentials", SystemManager.notifications.Type.ERROR)

func _on_setting_changed(value, setting):
	if setting.property_name in ["romm_url", "romm_username", "romm_password", "romm_token"]:
		_activity_reporting = false
		_activity_romm_id = 0
		_activity_device_id = ""
		_stop_activity_transport()
	match setting.property_name:
		"romm_url":
			_base_url = value if value else ""
			_clear_current_user()
			_load_credentials()
		"romm_username":
			_username = value if value else ""
			_clear_current_user()
			_load_credentials()
		"romm_password":
			_password = value if value else ""
			_clear_current_user()
			_load_credentials()
		"romm_token":
			_token = value if value else ""
			_clear_current_user()
			_load_credentials()

func _clear_current_user() -> void:
	if not current_user.is_empty():
		current_user = {}
		current_user_changed.emit(current_user)

func _load_credentials():
	# Load credentials from settings
	if _base_url.is_empty():
		var url_setting = DataManager.get_setting("romm_url")
		if url_setting:
			_base_url = url_setting.value if url_setting.value else ""

	if _username.is_empty():
		var user_setting = DataManager.get_setting("romm_username")
		if user_setting:
			_username = user_setting.value if user_setting.value else ""

	if _password.is_empty():
		var pass_setting = DataManager.get_setting("romm_password")
		if pass_setting:
			_password = pass_setting.value if pass_setting.value else ""

	var token_setting = DataManager.get_setting("romm_token")
	_token = token_setting.value if token_setting and token_setting.value else ""
	if _token != "" and not is_valid_client_token(_token):
		# Settings saved by the old char-wise settings encryption could come
		# back corrupted (NUL-mangling); such a token can never authenticate,
		# so drop it and let the user re-pair (cheap: the stable device
		# identifier makes the server reuse the same device).
		push_warning("[SystemManager.network] Stored RomM token is malformed - discarding; re-pair this device")
		_token = ""
		if token_setting:
			DataManager.set_setting("", token_setting)
			DataManager.save_settings()

	_check_configuration()

func _check_configuration():
	# A paired Client API Token is sufficient on its own; username/password is
	# the legacy path for RomM servers without device auth (< 5.0).
	_is_configured = _base_url != "" and (_token != "" or (_username != "" and _password != ""))
	if _is_configured:
		# Warm up the host first (wakes sleeping servers, establishes CSRF
		# cache, and orders the startup request burst), then verify as before.
		fetch_heartbeat(func(_data, _error):
			_check_connection()
		)

## Lightweight readiness probe using RomM's canonical config/CSRF endpoint.
## Used to warm up the host at startup before real API calls.
func fetch_heartbeat(callback: Callable) -> void:
	make_request("/heartbeat", callback, true, false)

# ==================== DEVICE PAIRING / CLIENT API TOKENS ====================
# RomM 5.0+ device authorization flow (RFC 8628-style). Endpoints are
# unauthenticated by design (the device has no credentials yet) but
# rate-limited server-side; pending codes have a hard 10-minute TTL.
# A successful pairing yields a Client API Token (rmm_...) used as a Bearer
# credential from then on. See docs.romm.app -> Client API Tokens.

## Scopes requested when pairing. Mirrors Argosy's set: library, saves/states,
## firmware, ratings and device management in one grant, so unlocking a
## feature later never requires re-pairing.
const PAIRING_SCOPES := [
	"me.read", "me.write",
	"platforms.read", "platforms.write",
	"roms.read", "roms.write",
	"roms.user.read", "roms.user.write",
	"assets.read", "assets.write",
	"firmware.read", "firmware.write",
	"collections.read", "collections.write",
	"devices.read", "devices.write",
]

## Minimum RomM version with the /api/auth/device flow.
const DEVICE_AUTH_MIN_VERSION := "5.0.0"

## Client API Tokens are "rmm_" + 64 hex chars. Anything else (e.g. a value
## mangled by a settings-serialization bug) is rejected before use.
static func is_valid_client_token(token: String) -> bool:
	if token.length() != 68 or not token.begins_with("rmm_"):
		return false
	var body := token.substr(4)
	var re := RegEx.new()
	re.compile("^[0-9a-f]{64}$")
	return re.search(body) != null

## Compares dotted versions, tolerating suffixes ("5.1.0-beta.1") and a leading
## "v". "development" builds are treated as supporting everything.
static func version_at_least(version: String, minimum: String) -> bool:
	var v := version.strip_edges()
	if v == "":
		return false
	if v == "development":
		return true
	v = v.trim_prefix("v").split("-")[0].split("+")[0]
	var v_parts := v.split(".")
	var m_parts := minimum.split(".")
	for i in range(m_parts.size()):
		var have := int(v_parts[i]) if i < v_parts.size() and v_parts[i].is_valid_int() else 0
		var want := int(m_parts[i])
		if have != want:
			return have > want
	return true

## Stable per-install identifier sent on every pairing. RomM dedupes devices
## on (user, client_device_identifier), so re-pairing after token loss or
## revocation reuses the same server device instead of piling up duplicates.
func get_client_device_identifier() -> String:
	var setting = DataManager.get_setting("romm_client_device_identifier")
	if setting and str(setting.value) != "":
		return str(setting.value)
	var bytes := Crypto.new().generate_random_bytes(16)
	# UUID v4 layout (version + variant bits); only stability matters here.
	bytes[6] = (bytes[6] & 0x0F) | 0x40
	bytes[8] = (bytes[8] & 0x3F) | 0x80
	var hex := bytes.hex_encode()
	var uuid := "%s-%s-%s-%s-%s" % [
		hex.substr(0, 8), hex.substr(8, 4), hex.substr(12, 4),
		hex.substr(16, 4), hex.substr(20, 12)]
	if setting:
		DataManager.set_setting(uuid, setting)
		DataManager.save_settings()
	return uuid

## POSTs JSON to {base_url}/api{path} WITHOUT any Authorization header.
## Used only for the pairing endpoints, which are open by design.
## callback(result: Dictionary): {status: int, data: Variant, error: String}
## status is 0 on transport failure (error set), otherwise the HTTP code and
## data is the parsed JSON body ({} when unparseable/empty).
func _post_json_unauthenticated(base_url: String, path: String, payload: Dictionary, callback: Callable) -> void:
	var http = _get_pooled_request()
	http.timeout = 30.0
	var url = base_url.rstrip("/") + "/api" + path
	var headers = ["Content-Type: application/json"]
	var error = http.request(url, headers, HTTPClient.METHOD_POST, JSON.stringify(payload))
	if error != OK:
		_return_request(http)
		callback.call({"status": 0, "data": {}, "error": "Failed to start request: " + str(error)})
		return
	http.request_completed.connect(func(result, response_code, _response_headers, body):
		_return_request(http)
		if result != HTTPRequest.RESULT_SUCCESS:
			callback.call({"status": 0, "data": {}, "error": "Request failed with result: " + str(result)})
			return
		var parsed: Variant = {}
		if body.size() > 0:
			var json = JSON.new()
			if json.parse(body.get_string_from_utf8()) == OK:
				parsed = json.data
		callback.call({"status": response_code, "data": parsed, "error": ""})
	)

## Unauthenticated heartbeat against an arbitrary server URL (the settings
## may not point there yet during first-run pairing).
## callback(version: String, error: String) - version is "" when unknown.
func fetch_server_version(base_url: String, callback: Callable) -> void:
	var http = _get_pooled_request()
	http.timeout = 15.0
	var error = http.request(base_url.rstrip("/") + "/api/heartbeat", [], HTTPClient.METHOD_GET)
	if error != OK:
		_return_request(http)
		callback.call("", "Failed to start request: " + str(error))
		return
	http.request_completed.connect(func(result, response_code, _response_headers, body):
		_return_request(http)
		if result != HTTPRequest.RESULT_SUCCESS:
			callback.call("", "Server unreachable (result " + str(result) + ")")
			return
		if response_code != 200:
			callback.call("", "Server returned HTTP " + str(response_code))
			return
		var json = JSON.new()
		if json.parse(body.get_string_from_utf8()) != OK or not json.data is Dictionary:
			callback.call("", "Not a RomM server (unexpected heartbeat response)")
			return
		callback.call(heartbeat_version(json.data), "")
	)

## Extracts the server version from a heartbeat response. RomM nests it under
## SYSTEM.VERSION; flat VERSION/version keys are accepted as a fallback.
static func heartbeat_version(data: Dictionary) -> String:
	var system_dict: Variant = data.get("SYSTEM", {})
	if system_dict is Dictionary:
		var v := str(system_dict.get("VERSION", system_dict.get("version", "")))
		if v != "":
			return v
	return str(data.get("VERSION", data.get("version", "")))

## Step 1 of device pairing. callback(result) as above; on HTTP 201 data holds
## {device_code, user_code, verification_path, verification_path_complete,
## expires_in, interval}.
func device_auth_init(base_url: String, callback: Callable) -> void:
	var device_name = "Kyodai (" + OS.get_name().capitalize() + ")"
	_post_json_unauthenticated(base_url, "/auth/device/init", {
		"client_device_identifier": get_client_device_identifier(),
		"name": device_name,
		"client": "kyodai",
		"platform": OS.get_name(),
		"client_version": ProjectSettings.get_setting("application/config/version", ""),
		"requested_scopes": PAIRING_SCOPES,
	}, callback)

## Single poll of the pairing flow. On approval (HTTP 200) data holds
## {access_token, device_id, scopes, expires_at}; pending states come back as
## HTTP 400 with data.detail = authorization_pending / slow_down /
## access_denied / expired_token.
func device_auth_token(base_url: String, device_code: String, callback: Callable) -> void:
	_post_json_unauthenticated(base_url, "/auth/device/token", {"device_code": device_code}, callback)

## Exchanges an 8-digit code generated in the RomM web UI (Administration ->
## Client API Tokens) for the full token. On success data.raw_token holds the
## rmm_... token; data.device_id is set only for device-bound tokens.
func exchange_pairing_code(base_url: String, code: String, callback: Callable) -> void:
	_post_json_unauthenticated(base_url, "/client-tokens/exchange", {"code": code.strip_edges()}, callback)

## Persists a freshly paired token and switches this client to Bearer auth.
## Legacy username/password are wiped: the token replaces them and they should
## not linger on disk (migration path for existing Basic-auth users).
func store_paired_credentials(base_url: String, token: String, bound_device_id: String) -> void:
	_base_url = base_url.rstrip("/")
	_token = token
	_username = ""
	_password = ""
	var url_setting = DataManager.get_setting("romm_url")
	var token_setting = DataManager.get_setting("romm_token")
	var bound_setting = DataManager.get_setting("romm_bound_device_id")
	if url_setting:
		DataManager.set_setting(_base_url, url_setting)
	if token_setting:
		DataManager.set_setting(token, token_setting)
	if bound_setting:
		DataManager.set_setting(bound_device_id, bound_setting)
	# Fresh installs have no legacy save-sync device yet: adopt the paired
	# bound device so save sync doesn't register a second, duplicate device.
	# Existing users keep their legacy device_id and its sync history.
	if bound_device_id != "" and DataManager.get_romm_device_id() == "":
		DataManager.set_romm_device_id(bound_device_id)
	for key in ["romm_username", "romm_password"]:
		var legacy = DataManager.get_setting(key)
		if legacy:
			DataManager.set_setting("", legacy)
	DataManager.save_settings()
	_load_credentials()

## Forgets the paired token (user-initiated "Disconnect"/re-pair). The server
## token itself is revoked from the RomM web UI; the legacy device registration
## used by save sync is intentionally left untouched.
func clear_paired_credentials() -> void:
	_token = ""
	var token_setting = DataManager.get_setting("romm_token")
	var bound_setting = DataManager.get_setting("romm_bound_device_id")
	if token_setting:
		DataManager.set_setting("", token_setting)
	if bound_setting:
		DataManager.set_setting("", bound_setting)
	DataManager.save_settings()
	_clear_current_user()
	_load_credentials()
	if _is_online:
		_is_online = false
		network_status_changed.emit(false)

# ==================== CURRENT USER ====================

signal current_user_changed(user: Dictionary)

## Cached profile of the currently authenticated user (GET /api/users/me).
var current_user: Dictionary = {}

## Fetches the currently authenticated user. On success the result is cached
## on `current_user` and announced via `current_user_changed` when it changes.
func fetch_current_user(callback: Callable = Callable()) -> void:
	make_request("/users/me", func(data, error):
		if error == "" and data is Dictionary and not data.is_empty() and data != current_user:
			current_user = data
			current_user_changed.emit(current_user)
		if callback.is_valid():
			callback.call(data, error)
	, true, false)

## Downloads a user's avatar image (GET /api/users/{id}/avatar).
## callback(success: bool, body: PackedByteArray, status_code: int, error_message: String)
func download_avatar(user_id: int, callback: Callable) -> void:
	var url = get_base_url().rstrip("/") + "/api/users/" + str(user_id) + "/avatar"
	http_get(url, get_auth_headers_for_url(url), callback)

# ==================== HTTP REQUEST POOLING ====================
# Pooling is enabled on desktop for better performance (connection reuse)
# Pooling is disabled on Android to save memory (fresh connections)

func _get_pooled_request() -> HTTPRequest:
	"""Get an HTTPRequest from the pool or create a new one."""
	var http: HTTPRequest
	if _use_pooling() and _request_pool.size() > 0:
		http = _request_pool.pop_back()
		# Cancel any pending requests on reused node
		http.cancel_request()
		# Reset all stateful properties so a prior file download doesn't leak into buffer-based requests
		http.download_file = ""
		http.download_chunk_size = 65536
		http.body_size_limit = -1
		# Finite default for API calls. Large downloads override this with 0.0
		# and rely on their existing progress/stall watchdog instead.
		http.timeout = 30.0
		http.accept_gzip = true
		http.use_threads = false
		return http

	http = HTTPRequest.new()
	add_child(http)
	# Fresh requests need the same bound as pooled ones (always on Android).
	http.timeout = 30.0
	return http

func _return_request(http: HTTPRequest) -> void:
	"""Return an HTTPRequest to the pool for reuse (desktop only)."""
	if http == null or not is_instance_valid(http):
		return

	# Always free on Android to save memory
	if not _use_pooling():
		http.queue_free()
		return

	# On desktop, try to pool it
	for conn in http.request_completed.get_connections():
		http.request_completed.disconnect(conn.callable)

	if _request_pool.size() < _max_pool_size:
		_request_pool.append(http)
	else:
		http.queue_free()

func _get_auth_header() -> String:
	if _token != "":
		return "Bearer " + _token
	var credentials = _username + ":" + _password
	var encoded = Marshalls.utf8_to_base64(credentials)
	return "Basic " + encoded

## True when a paired Client API Token is configured (Bearer auth).
func has_token() -> bool:
	return _token != ""

func get_base_url() -> String:
	if _base_url.is_empty():
		_load_credentials()
	return _base_url

## Builds a fully-qualified media URL from a RomM-provided path.
## Server-relative paths are prefixed with the configured RomM base URL.
## Absolute URLs pointing at a DIFFERENT origin are refused (return ""):
## media URLs are server-controlled data, and fetching an attacker-chosen
## host would leak our Authorization header there (KYD-10).
## Spaces are percent-encoded: RomM appends cache-busters like ?ts=2026-02-19 22:28:09
## which otherwise produce malformed request lines (HTTP 400).
func build_media_url(path: String) -> String:
	if path.strip_edges() == "":
		return ""
	var url := path
	if not url.begins_with("http"):
		url = get_base_url().rstrip("/") + path
	elif not _is_same_origin(url, get_base_url()):
		push_warning("[SystemManager.network] Refusing off-origin media URL from server: " + path)
		return ""
	return url.replace(" ", "%20")

## True when url points at exactly the same origin (scheme, host, port) as
## base_url. A string-prefix check is NOT sufficient: hosts like
## "romm.example.com.evil.net" or "romm.example.com@evil.net" share a prefix
## with the configured server but are different origins (KYD-10).
func _is_same_origin(url: String, base_url: String) -> bool:
	if base_url.strip_edges() == "":
		return false
	var base := parse_url(base_url)
	var target := parse_url(url)
	if base.host == "" or target.host == "":
		return false
	return base.protocol == target.protocol \
		and base.host.to_lower() == target.host.to_lower() \
		and base.port == target.port

## Returns Authorization headers for URLs hosted on the configured RomM
## server (exact origin match), or an empty array for anything else.
func get_auth_headers_for_url(url: String) -> Array:
	if _is_same_origin(url, get_base_url()):
		return ["Authorization: " + _get_auth_header()]
	return []

# ==================== CACHE HELPERS ====================

func _get_cached_response(endpoint: String) -> Dictionary:
	"""Get cached response data for an endpoint if it exists."""
	var key = endpoint
	if _response_cache.has(key):
		# Refresh LRU order on access
		var idx = _response_cache_order.find(key)
		if idx != -1:
			_response_cache_order.remove_at(idx)
			_response_cache_order.append(key)
		return _response_cache[key]
	return {}

func _store_cached_response(endpoint: String, response_hash: String, data: Variant):
	"""Store response data in cache with its hash."""
	var key = endpoint

	# If key already exists, just update and refresh LRU order
	if _response_cache.has(key):
		_response_cache[key] = {"hash": response_hash, "data": data}
		var idx = _response_cache_order.find(key)
		if idx != -1:
			_response_cache_order.remove_at(idx)
			_response_cache_order.append(key)
		return

	# Evict oldest entries if at capacity
	if _response_cache.size() >= MAX_RESPONSE_CACHE_SIZE:
		var to_evict = _response_cache.size() - MAX_RESPONSE_CACHE_SIZE + 1
		for i in range(to_evict):
			if _response_cache_order.size() > 0:
				var oldest_key = _response_cache_order.pop_front()
				_response_cache.erase(oldest_key)

	_response_cache[key] = {
		"hash": response_hash,
		"data": data
	}
	_response_cache_order.append(key)

func _extract_header(headers: PackedStringArray, header_name: String) -> String:
	"""Extract a specific header value from response headers."""
	var prefix = header_name.to_lower() + ": "
	for header in headers:
		if header.to_lower().begins_with(prefix):
			return header.substr(prefix.length()).strip_edges()
	return ""

func is_configured() -> bool:
	return _is_configured

func is_online() -> bool:
	return _is_online

func _check_connection():
	if not _is_configured:
		_is_online = false
		network_status_changed.emit(false)
		return

	# Try to fetch platforms to verify connection
	fetch_platforms(func(_data, error):
		var was_online = _is_online
		_is_online = error == ""

		if was_online != _is_online:
			network_status_changed.emit(_is_online)
	)

# ==================== CORE HTTP METHOD ====================

## Delay before the single automatic retry of a transient connect-level failure.
const API_RETRY_DELAY_SECONDS := 0.75

## Timeouts for the synchronous (HTTPClient) request path used by the sync
## thread. The connect phase already has a 10s cap below; these cover the
## phases that previously spun forever when the server wedged mid-request,
## making sync look frozen (found 2026-10-17 via a hung RomM worker).
const SYNC_RESPONSE_TIMEOUT_MS := 30000  # waiting for response headers
const SYNC_STALL_TIMEOUT_MS := 30000     # no body bytes received
const SYNC_HEARTBEAT_MS := 10000         # "still waiting" log cadence

## Result codes that are usually transient (server/network still waking up).
const RETRYABLE_RESULTS := [
	HTTPRequest.RESULT_CHUNKED_BODY_SIZE_MISMATCH,
	HTTPRequest.RESULT_CANT_CONNECT,
	HTTPRequest.RESULT_CONNECTION_ERROR,
	HTTPRequest.RESULT_TIMEOUT,
	HTTPRequest.RESULT_CANT_RESOLVE,
]

func make_request(endpoint: String, callback: Callable, authenticated: bool = true, use_cache: bool = false, _retries_left: int = 1):
	var http = _get_pooled_request()

	# JSON API calls must fail within a bounded time: a hung request never
	# emits request_completed, which would also defeat the retry logic below.
	# (File downloads use a different path with their own stall watchdogs.)
	http.timeout = 30.0

	var url = _base_url.rstrip("/") + "/api" + endpoint

	var headers = []
	if authenticated:
		var auth_header = _get_auth_header()
		headers.append("Authorization: " + auth_header)

	# Get cached data for hash comparison
	var cached = _get_cached_response(endpoint) if use_cache else {}

	var error = http.request(url, headers, HTTPClient.METHOD_GET)

	if error != OK:
		callback.call({}, "Failed to start request: " + str(error))
		_return_request(http)
		return

	http.request_completed.connect(func(result, response_code, _response_headers, body):
		WarmupBudget.tag("net_handler")
		_return_request(http)

		if response_code == 401:
			authentication_failed.emit()
			_invoke_callback(endpoint, callback, {}, "Authentication failed")
			return

		if result != HTTPRequest.RESULT_SUCCESS:
			# Transient connect-level failures (sleeping server, network still
			# coming up): retry once silently before surfacing the error.
			if result in RETRYABLE_RESULTS and _retries_left > 0:
				await get_tree().create_timer(API_RETRY_DELAY_SECONDS).timeout
				if not is_instance_valid(self):
					return
				make_request(endpoint, callback, authenticated, use_cache, _retries_left - 1)
				return
			_invoke_callback(endpoint, callback, {}, "Request failed with result: " + str(result))
			return

		if response_code != 200:
			_invoke_callback(endpoint, callback, {}, "HTTP error: " + str(response_code))
			return

		var parse_start_us := Time.get_ticks_usec()
		var body_text = body.get_string_from_utf8()

		var json = JSON.new()
		var parse_result = json.parse(body_text)

		if parse_result != OK:
			_invoke_callback(endpoint, callback, {}, "Failed to parse JSON: " + json.get_error_message())
			return

		# Client-side hash-based caching: compute hash of sorted rom IDs
		var body_hash = _compute_content_hash(json.data)
		var parse_us := Time.get_ticks_usec() - parse_start_us
		if parse_us > 20000:
			print("[Network] parse+hash '", endpoint, "' bytes=", body.size(), " elapsed_us=", parse_us)

		if use_cache and not cached.is_empty():
			var cached_hash = cached.get("hash", "")
			if body_hash == cached_hash:
				_cache_hits += 1
				# Count games in cached response
				var cached_data = cached.get("data", {})
				var game_count = _count_games_in_data(cached_data)
				_games_from_cache += game_count
				_invoke_callback(endpoint, callback, cached_data, "")
				return

		if use_cache:
			_cache_misses += 1
			var store_start_us := Time.get_ticks_usec()
			_store_cached_response(endpoint, body_hash, json.data)
			var store_us := Time.get_ticks_usec() - store_start_us
			if store_us > 10000:
				print("[Network] cache store '", endpoint, "' elapsed_us=", store_us)

		_invoke_callback(endpoint, callback, json.data, "")
	)

## Runs a response callback with timing so a slow handler is attributed to its
## endpoint instead of showing up as an anonymous frame spike.
func _invoke_callback(endpoint: String, callback: Callable, data: Variant, error: String) -> void:
	var start_us := Time.get_ticks_usec()
	callback.call(data, error)
	var cb_us := Time.get_ticks_usec() - start_us
	if cb_us > 16000:
		var err_detail: String = "none" if error.is_empty() else error
		print("[Network] slow callback '", endpoint, "' elapsed_us=", cb_us, " error=", err_detail)

func _compute_content_hash(data: Variant) -> String:
	"""Compute a stable hash of the response content (sorted rom IDs)."""
	var rom_ids: Array[int] = []

	if data is Dictionary and data.has("items") and data["items"] is Array:
		for item in data["items"]:
			if item is Dictionary and item.has("id"):
				rom_ids.append(int(item["id"]))
	elif data is Array:
		for item in data:
			if item is Dictionary and item.has("id"):
				rom_ids.append(int(item["id"]))

	rom_ids.sort()
	return str(rom_ids).md5_text()

func _count_games_in_data(data: Variant) -> int:
	"""Count the number of games in the response data."""
	if data is Dictionary and data.has("items") and data["items"] is Array:
		return data["items"].size()
	elif data is Array:
		return data.size()
	return 0

# ==================== ROMM API OPERATIONS ====================

## Synchronous fetch for sync thread - uses HTTPClient directly
## Returns: {"success": bool, "data": Dictionary, "error": String}
## This is thread-safe and does not depend on the scene tree
func fetch_games_sync(platform_slug: String = "", offset: int = 0, limit: int = 250, updated_after: String = "", with_files: bool = false) -> Dictionary:
	if not _is_configured:
		return {"success": false, "data": {}, "error": "Not configured"}

	var endpoint = "/roms?offset=%d&limit=%d" % [offset, limit]
	if with_files:
		endpoint += "&with_files=true"
	if platform_slug != "":
		endpoint += "&platform_ids=" + platform_slug
	if updated_after != "":
		endpoint += "&updated_after=" + updated_after.uri_encode()

	var url = _base_url.rstrip("/") + "/api" + endpoint
	var headers = ["Authorization: " + _get_auth_header()]

	return _http_get_sync(url, headers)

## Synchronous HTTP GET using HTTPClient - thread-safe, no scene tree dependency
func _http_get_sync(url: String, headers: Array = []) -> Dictionary:
	var result = _http_request_sync(url, headers)
	if not result.success:
		return result

	# Parse JSON from bytes
	var body_text = result.body.get_string_from_utf8()
	var json = JSON.new()
	var parse_result = json.parse(body_text)

	if parse_result != OK:
		return {"success": false, "data": {}, "error": "Failed to parse JSON: " + json.get_error_message()}

	return {"success": true, "data": json.data, "error": ""}

## Downloads raw bytes from URL using HTTPClient - thread-safe, no scene tree dependency
## Returns: {"success": bool, "body": PackedByteArray, "error": String}
func _http_get_bytes_sync(url: String, headers: Array = []) -> Dictionary:
	var result = _http_request_sync(url, headers)
	if not result.success:
		return {"success": false, "body": PackedByteArray(), "error": result.error}
	return {"success": true, "body": result.body, "error": ""}

## Parses a URL into its components.
## Returns: {"protocol": String, "host": String, "port": int, "path": String, "query": String}
## Any userinfo ("user:pass@host") is stripped from the authority: only the
## host:port after the final '@' identifies the real origin (KYD-10).
func parse_url(url: String) -> Dictionary:
	var result = {"protocol": "http", "host": "", "port": 80, "path": "/", "query": ""}

	var protocol_end = url.find("://")
	if protocol_end != -1:
		result.protocol = url.substr(0, protocol_end)
		url = url.substr(protocol_end + 3)

	if result.protocol == "https":
		result.port = 443

	var path_start = url.find("/")
	var authority := url if path_start == -1 else url.substr(0, path_start)

	# userinfo trick: "http://romm.local:8080@evil.net/x" really targets
	# evil.net - anything before the last '@' is userinfo, not host.
	var at_pos := authority.rfind("@")
	if at_pos != -1:
		authority = authority.substr(at_pos + 1)

	var port_str := ""
	var host_part := authority
	if authority.begins_with("["):
		# Bracketed IPv6 literal: [::1]:8080
		var bracket_end := authority.find("]")
		if bracket_end == -1:
			result.host = ""
			result.port = 0
			return result
		host_part = authority.substr(0, bracket_end + 1)
		var rest := authority.substr(bracket_end + 1)
		if rest.begins_with(":"):
			port_str = rest.substr(1)
		elif rest != "":
			result.host = ""
			result.port = 0
			return result
	else:
		var port_start := authority.find(":")
		if port_start != -1:
			host_part = authority.substr(0, port_start)
			port_str = authority.substr(port_start + 1)

	if port_str != "":
		# The port must be strictly numeric. Authorities like
		# "romm.local:8080.evil.net" would otherwise parse as host
		# "romm.local" (to_int stops at '.') while real HTTP stacks resolve
		# the full "romm.local:8080.evil.net" as a hostname - fail closed so
		# origin checks and connections can never disagree (KYD-10).
		if not port_str.is_valid_int():
			result.host = ""
			result.port = 0
			return result
		var parsed_port := port_str.to_int()
		if parsed_port < 0 or parsed_port > 65535:
			result.host = ""
			result.port = 0
			return result
		result.port = parsed_port
	result.host = host_part

	if path_start != -1:
		var remainder = url.substr(path_start)
		var query_start = remainder.find("?")
		if query_start == -1:
			result.path = remainder
		else:
			result.path = remainder.substr(0, query_start)
			result.query = remainder.substr(query_start)

	return result

## Shared HTTP request implementation - returns raw bytes
func _http_request_sync(url: String, headers: Array = []) -> Dictionary:
	var http = HTTPClient.new()

	# Parse URL
	var url_parts = parse_url(url)
	var protocol = url_parts.protocol
	var host = url_parts.host
	var port = url_parts.port
	var path = url_parts.path
	var query = url_parts.query

	# Connect
	var err: int
	if protocol == "https":
		var tls = TLSOptions.client()
		err = http.connect_to_host(host, port, tls)
	else:
		err = http.connect_to_host(host, port)

	if err != OK:
		return {"success": false, "body": PackedByteArray(), "error": "Failed to connect: " + str(err)}

	# Wait for connection
	var timeout = 0
	while http.get_status() == HTTPClient.STATUS_CONNECTING or http.get_status() == HTTPClient.STATUS_RESOLVING:
		http.poll()
		OS.delay_usec(1000)
		timeout += 1
		if timeout > 10000:  # 10 seconds
			return {"success": false, "body": PackedByteArray(), "error": "Connection timeout"}

	if http.get_status() != HTTPClient.STATUS_CONNECTED:
		return {"success": false, "body": PackedByteArray(), "error": "Not connected, status: " + str(http.get_status())}

	# Make request
	var request_headers = headers.duplicate()
	var has_host = false
	for header in request_headers:
		if header.to_lower().begins_with("host:"):
			has_host = true
			break
	if not has_host:
		request_headers.append("Host: " + host)

	var has_user_agent = false
	for header in request_headers:
		if header.begins_with("User-Agent:"):
			has_user_agent = true
			break
	if not has_user_agent:
		request_headers.append("User-Agent: Kyodai-Launcher/1.0")

	err = http.request(HTTPClient.METHOD_GET, path + query, request_headers)
	if err != OK:
		return {"success": false, "body": PackedByteArray(), "error": "Failed to make request: " + str(err)}

	# Wait for response headers (bounded: a wedged server must not hang sync)
	var header_wait_start = Time.get_ticks_msec()
	var last_heartbeat_ms = header_wait_start
	while http.get_status() == HTTPClient.STATUS_REQUESTING:
		http.poll()
		OS.delay_usec(1000)
		var now_ms = Time.get_ticks_msec()
		if now_ms - last_heartbeat_ms > SYNC_HEARTBEAT_MS:
			print("[SystemManager.network] Still waiting for server response... (%ds)" % int((now_ms - header_wait_start) / 1000.0))
			last_heartbeat_ms = now_ms
		if now_ms - header_wait_start > SYNC_RESPONSE_TIMEOUT_MS:
			http.close()
			return {"success": false, "body": PackedByteArray(), "error": "Response timeout: no headers for %ds" % int(SYNC_RESPONSE_TIMEOUT_MS / 1000.0)}

	var response_code = http.get_response_code()

	if response_code == 401:
		return {"success": false, "body": PackedByteArray(), "error": "Authentication failed"}

	if response_code != 200:
		return {"success": false, "body": PackedByteArray(), "error": "HTTP error: " + str(response_code)}

	# Read body (bounded stall: connection alive but delivering nothing)
	var body = PackedByteArray()
	var last_progress_ms = Time.get_ticks_msec()
	var body_heartbeat_ms = last_progress_ms
	while http.get_status() == HTTPClient.STATUS_BODY:
		http.poll()
		var chunk = http.read_response_body_chunk()
		if chunk.size() > 0:
			body.append_array(chunk)
			last_progress_ms = Time.get_ticks_msec()
		else:
			OS.delay_usec(1000)
			var now_ms = Time.get_ticks_msec()
			if now_ms - body_heartbeat_ms > SYNC_HEARTBEAT_MS:
				print("[SystemManager.network] Response stalled, still waiting... (%ds without data)" % int((now_ms - last_progress_ms) / 1000.0))
				body_heartbeat_ms = now_ms
			if now_ms - last_progress_ms > SYNC_STALL_TIMEOUT_MS:
				http.close()
				return {"success": false, "body": PackedByteArray(), "error": "Response stalled: no data for %ds" % int(SYNC_STALL_TIMEOUT_MS / 1000.0)}

	return {"success": true, "body": body, "error": ""}

func fetch_platforms(callback: Callable, use_cache: bool = true):
	if not _is_configured:
		callback.call({}, "Not configured")
		return

	make_request("/platforms", func(data, error):
		var success = error == ""
		api_request_completed.emit("platforms", success, data if success else error)
		callback.call(data, error)
	, true, use_cache)  # authenticated=true, use_cache=parameter

func fetch_collections(callback: Callable, use_cache: bool = true):
	if not _is_configured:
		callback.call({}, "Not configured")
		return

	make_request("/collections", func(data, error):
		var success = error == ""
		api_request_completed.emit("collections", success, data if success else error)
		if success:
			callback.call({"collections": data if data is Array else []}, "")
		else:
			callback.call({}, error)
	, true, use_cache)

func clear_response_cache() -> void:
	"""Drop all cached API responses (e.g. during launch hibernation).
	Hash-based revalidation repopulates the cache on the next fetch."""
	_response_cache.clear()
	_response_cache_order.clear()

func get_and_reset_cache_stats() -> Dictionary:
	"""Get cache statistics and reset counters."""
	var stats = {
		"hits": _cache_hits,
		"misses": _cache_misses,
		"games_from_cache": _games_from_cache
	}
	_cache_hits = 0
	_cache_misses = 0
	_games_from_cache = 0
	return stats

func fetch_game_details(game_id: int, callback: Callable):
	if not _is_online:
		callback.call({}, "Not connected")
		return

	make_request("/roms/" + str(game_id), func(data, error):
		var success = error == ""
		api_request_completed.emit("game_details", success, data if success else error)
		callback.call(data, error)
	)

# ==================== BASIC HTTP OPERATIONS ====================

## Timeout for generic GETs (image downloads). Must not be 0: if the OS
## suspends mid-transfer the socket dies silently and request_completed never
## fires, wedging the image download queue and the sync cover drain until
## restart. A timeout makes the request fail so callbacks fire.
const HTTP_GET_TIMEOUT_SECONDS: float = 45.0

## Makes a generic HTTP GET request - returns body bytes and status via callback
## callback(success: bool, body: PackedByteArray, status_code: int, error_message: String)
func http_get(url: String, headers: Array = [], callback: Callable = Callable()) -> HTTPRequest:
	var http = _get_pooled_request()
	http.timeout = HTTP_GET_TIMEOUT_SECONDS

	# Raw spaces are never valid in a request line; tolerate unencoded URLs
	# from any source (e.g. DB rows synced before build_media_url encoding).
	url = url.replace(" ", "%20")

	var error = http.request(url, headers)

	if error != OK:
		if callback.is_valid():
			callback.call(false, PackedByteArray(), 0, "Failed to start request: " + str(error))
		_return_request(http)
		return null

	http.request_completed.connect(func(result, response_code, _response_headers, body):
		_return_request(http)

		if not callback.is_valid():
			return

		if result != HTTPRequest.RESULT_SUCCESS:
			callback.call(false, PackedByteArray(), response_code, "Request failed: " + str(result))
			return

		if response_code >= 400:
			if response_code == 401:
				authentication_failed.emit()
			callback.call(false, body, response_code, "HTTP error: " + str(response_code))
			return

		callback.call(true, body, response_code, "")
	)

	return http

## Downloads a large file directly to disk - avoids memory issues with big files
## Uses HTTPRequest's download_file property for streaming downloads
## callback(success: bool, status_code: int, error_message: String)
## Returns: Dictionary with download info {http, callback, path, completed}
func http_download_file(url: String, destination_path: String, headers: Array = [], callback: Callable = Callable(), expected_size: int = 0) -> Dictionary:
	var http = HTTPRequest.new()
	add_child(http)

	# Normalize path separators for the platform
	var normalized_path = destination_path.replace("\\", "/")

	# Defense in depth: never write outside the intended directory via
	# traversal segments, however the caller built the path (KYD-01).
	if normalized_path.split("/").has(".."):
		push_error("[SystemManager.network] Refusing download destination with '..' segment: " + destination_path)
		if callback.is_valid():
			callback.call(false, 0, "Unsafe destination path")
		http.queue_free()
		return {}

	# Verify directory exists before starting download
	var dest_dir = normalized_path.get_base_dir()
	if not FSM.dir_exists(dest_dir):
		if not FSM.make_dir_recursive(dest_dir):
			if callback.is_valid():
				callback.call(false, 0, "Failed to create destination directory")
			http.queue_free()
			return {}

	# Configure HTTPRequest for large file downloads
	http.download_file = normalized_path
	http.timeout = 0.0  # Never timeout - let SystemManager.download handle this
	# Threading is enabled on Android and on desktop when the speed profile allows.
	http.use_threads = _use_threads_for_downloads()
	http.accept_gzip = false  # Disable compression to get accurate file sizes
	http.body_size_limit = -1  # No limit

	# Dynamic chunk size based on expected file size and platform
	# Note: download_file is only used for large files (games), images use http_get
	# Desktop uses larger buffers for better throughput on fast connections
	if SystemManager.platform.is_android():
		# Android: Smaller buffers to conserve memory
		if expected_size > 1024 * 1024 * 1024:  # > 1GB
			http.download_chunk_size = 8 * 1024 * 1024  # 8MB chunks
		elif expected_size > 100 * 1024 * 1024:  # > 100MB
			http.download_chunk_size = 4 * 1024 * 1024  # 4MB chunks
		elif expected_size > 10 * 1024 * 1024:  # > 10MB
			http.download_chunk_size = 1024 * 1024  # 1MB chunks
		else:
			http.download_chunk_size = 256 * 1024  # 256KB chunks
	else:
		# Desktop: Larger buffers for better performance (8MB for faster downloads)
		if expected_size > 1024 * 1024 * 1024:  # > 1GB
			http.download_chunk_size = 8 * 1024 * 1024  # 8MB chunks
		elif expected_size > 100 * 1024 * 1024:  # > 100MB
			http.download_chunk_size = 8 * 1024 * 1024  # 8MB chunks
		elif expected_size > 10 * 1024 * 1024:  # > 10MB
			http.download_chunk_size = 4 * 1024 * 1024  # 4MB chunks
		else:
			http.download_chunk_size = 1 * 1024 * 1024  # 1MB chunks

	var error = http.request(url, headers)

	if error != OK:
		if callback.is_valid():
			callback.call(false, 0, "Failed to start download: " + str(error))
		http.queue_free()
		return {}

	# Store callback for later use (SystemManager.download will poll for completion)
	var result = {
		"http": http,
		"callback": callback,
		"path": normalized_path,
		"completed": false
	}

	http.request_completed.connect(func(request_result, response_code, _response_headers, _body):
		# Check callback validity first
		if not callback.is_valid():
			http.queue_free()
			return

		if request_result != HTTPRequest.RESULT_SUCCESS:
			result["error"] = "Download failed: " + str(request_result)
			# This path has no resume support - never leave a partial file behind.
			if FSM.file_exists(normalized_path):
				FSM.delete_file(normalized_path)
			callback.call(false, response_code, result.error)
			http.queue_free()
			return

		if response_code >= 400:
			if response_code == 401:
				authentication_failed.emit()
			# HTTPRequest streams the body into download_file regardless of
			# status, so an error body (e.g. RomM's JSON error) would otherwise
			# stay on disk masquerading as the ROM - and the next filesystem
			# scan would match it by name as a completed download.
			if FSM.file_exists(normalized_path):
				FSM.delete_file(normalized_path)
			result["error"] = "HTTP error: " + str(response_code)
			callback.call(false, response_code, result.error)
			http.queue_free()
			return

		if not FSM.file_exists(normalized_path):
			result["error"] = "Download file not created"
			callback.call(false, response_code, result.error)
			http.queue_free()
			return

		var file_size = FSM.get_file_size(normalized_path)
		print("[SystemManager.network] Download complete: " + normalized_path + " (response=" + str(response_code) + ", size=" + str(file_size) + " bytes)")

		# Only mark as completed on success
		result.completed = true
		callback.call(true, response_code, "")
		http.queue_free()
	)

	return result

## Gets the RomM download URL for a game (SystemManager.download will handle the actual download)
func get_romm_download_url(game_id: int, file_name: String) -> String:
	var encoded_filename = file_name.uri_encode()
	return _base_url.rstrip("/") + "/api/roms/" + str(game_id) + "/content/" + encoded_filename

## Gets the raw per-RomFile download URL (RomFile.id, not romm_id). Used for
## individual members of multi-file/folder ROM packs so no ZIP is returned.
func get_romm_file_download_url(file_id: int, file_name: String) -> String:
	return _base_url.rstrip("/") + "/api/roms/" + str(file_id) + "/files/content/" + file_name.uri_encode()

## Returns the authentication header for RomM requests
func get_auth_header() -> String:
	return _get_auth_header()

## Returns true if connected to RomM
func is_romm_connected() -> bool:
	return _is_online

# ==================== CHUNKED DOWNLOAD SUPPORT ====================

func _use_threads_for_downloads() -> bool:
	"""Return true if HTTPRequest should use background threads for file downloads.

	Threading is always enabled on Android. On desktop it is enabled unless the
	download speed profile is set to Conservative (0), matching the previous
	CPU-conscious default.
	"""
	if SystemManager.platform.is_android():
		return true
	if DataManager.is_settings_loaded():
		var setting = DataManager.get_setting("download_speed_profile")
		if setting and setting.value is int:
			return setting.value > 0  # Conservative = no threads
	return true

## Checks if the server supports HTTP Range requests
## callback(supports_range: bool, error_message: String)
func check_range_support(url: String, headers: Array = [], callback: Callable = Callable()) -> void:
	var http = _get_pooled_request()

	# Add HEAD method to check capabilities without downloading
	var error = http.request(url, headers, HTTPClient.METHOD_HEAD)

	if error != OK:
		if callback.is_valid():
			callback.call(false, "Failed to start HEAD request: " + str(error), 0)
		_return_request(http)
		return

	http.request_completed.connect(func(result, _response_code, response_headers, _body):

		if result != HTTPRequest.RESULT_SUCCESS:
			if callback.is_valid():
				callback.call(false, "HEAD request failed: " + str(result), 0)
			_return_request(http)
			return

		# Check for Accept-Ranges header
		var supports_range = false
		var content_length = 0
		for header in response_headers:
			var lower_header = header.to_lower()
			if lower_header.begins_with("accept-ranges:"):
				var value = header.split(":", false, 1)[1].strip_edges().to_lower()
				if value == "bytes":
					supports_range = true
			elif lower_header.begins_with("content-length:"):
				var length_str = header.split(":", false, 1)[1].strip_edges()
				content_length = int(length_str)

		if callback.is_valid():
			callback.call(supports_range, "", content_length)

		_return_request(http)
	)

# ==================== UTILITY ====================

func test_connection(callback: Callable = Callable()):
	if not _is_configured:
		_is_online = false
		if callback.is_valid():
			callback.call(false)
		return

	# Perform a direct request instead of relying on the cached _is_online state.
	# _check_connection() is asynchronous; a fixed timer races the HTTP round-trip.
	make_request("/platforms", func(_data, error):
		var success = error == ""
		var was_online = _is_online
		_is_online = success
		if was_online != _is_online:
			network_status_changed.emit(_is_online)
		if callback.is_valid():
			callback.call(success)
	, true, false)  # authenticated=true, use_cache=false

## Fetches the latest release from a GitHub-compatible repository API
## Supports GitHub, Gitea, Forgejo, and other platforms with GitHub-compatible API
## @param repo: Repository path (e.g., "owner/repo")
## @param asset_pattern: Regex pattern to match the desired asset filename
## @param callback: Called with (download_url: String, tag: String, error: String, file_size: int, published_at: String, asset_updated_at: String, asset_sha256: String)
##   asset_sha256 is the API-attested asset digest ("" when the host publishes none)
## @param release_tag: Specific tag to fetch (empty or "latest" for latest release)
## @param api_base_url: API base URL (default: "https://api.github.com", e.g., "https://git.example.com/api/v1")
## @param include_prereleases: When true (and no specific tag requested), query the
## full releases list instead of /releases/latest so prereleases are eligible
func fetch_repo_release(repo: String, asset_pattern: String, callback: Callable, release_tag: String = "", api_base_url: String = "", include_prereleases: bool = false):
	# Use GitHub as default if no api_base_url provided
	var base_url = api_base_url if api_base_url != "" else "https://api.github.com"

	var url = ""
	if release_tag != "" and release_tag != "latest":
		url = base_url + "/repos/" + repo + "/releases/tags/" + release_tag
	else:
		url = base_url + "/repos/" + repo + "/releases/latest"
	var headers = ["Accept: application/vnd.github.v3+json", "User-Agent: Kyodai-Launcher"]

	# Matches the asset pattern against a release dict and fires the callback
	# with the first match. Returns true when a match was found.
	var match_asset = func(data: Dictionary) -> bool:
		var regex = RegEx.new()
		regex.compile(asset_pattern)
		var tag_name = data.get("tag_name", "")
		var published_at = data.get("published_at", "")
		for asset in data.get("assets", []):
			var asset_name = asset.get("name", "")
			if regex.search(asset_name) != null:
				var download_url = asset.get("browser_download_url", "")
				var asset_size = asset.get("size", 0)
				var asset_updated_at = asset.get("updated_at", "")
				# GitHub-compatible APIs attest each asset's SHA-256 in the
				# release listing ("digest": "sha256:<hex>"). Captured so the
				# downloaded bytes can be verified against it (KYD-09).
				# Empty when the host publishes no digest (e.g. Gitea/Forgejo).
				var asset_sha256 := str(asset.get("digest", ""))
				if asset_sha256.begins_with("sha256:"):
					asset_sha256 = asset_sha256.substr(7).to_lower()
				else:
					asset_sha256 = ""
				callback.call(download_url, tag_name, "", asset_size, published_at, asset_updated_at, asset_sha256)
				return true
		return false

	# Experimental-channel consumers want the newest release overall, not the
	# newest stable: /releases/latest never returns prereleases, so skip it.
	if include_prereleases and (release_tag == "" or release_tag == "latest"):
		_fetch_repo_release_from_list(base_url, repo, headers, match_asset, callback)
		return

	var http = _get_pooled_request()
	http.timeout = 15.0

	var error = http.request(url, headers)

	if error != OK:
		callback.call("", "", "Failed to start request: " + str(error), 0, "", "", "")
		_return_request(http)
		return

	http.request_completed.connect(func(result, response_code, _response_headers, body):
			_return_request(http)

			if result == HTTPRequest.RESULT_TIMEOUT:
				callback.call("", "", "Request timed out", 0, "", "", "")
				return
			if result != HTTPRequest.RESULT_SUCCESS:
				callback.call("", "", "Request failed: " + str(result), 0, "", "", "")
				return

			if response_code == 404 and url.ends_with("/releases/latest"):
				# /releases/latest ignores prereleases, so repos whose newest (or
				# only) releases are prereleases 404 here. Fall back to the full
				# releases list and take the newest non-draft entry.
				_fetch_repo_release_from_list(base_url, repo, headers, match_asset, callback)
				return

			if response_code != 200:
				callback.call("", "", "HTTP error: " + str(response_code), 0, "", "", "")
				return

			var body_text = body.get_string_from_utf8()
			var json = JSON.new()
			var parse_result = json.parse(body_text)

			if parse_result != OK:
				callback.call("", "", "Failed to parse JSON: " + json.get_error_message(), 0, "", "", "")
				return

			var data = json.data
			if not data.has("assets"):
				callback.call("", "", "No assets in release", 0, "", "", "")
				return

			if not match_asset.call(data):
				callback.call("", "", "No asset matched pattern: " + asset_pattern, 0, "", "", "")
			)

## Fallback for repos with no stable release (GitHub's /releases/latest 404s
## there): picks the newest non-draft release from the full list, prereleases
## included, and runs the same asset matching.
func _fetch_repo_release_from_list(base_url: String, repo: String, headers: Array, match_asset: Callable, callback: Callable):
	var http = _get_pooled_request()
	http.timeout = 15.0

	var error = http.request(base_url + "/repos/" + repo + "/releases?per_page=10", headers)

	if error != OK:
		callback.call("", "", "Failed to start request: " + str(error), 0, "", "", "")
		_return_request(http)
		return

	http.request_completed.connect(func(result, response_code, _response_headers, body):
			_return_request(http)

			if result == HTTPRequest.RESULT_TIMEOUT:
				callback.call("", "", "Request timed out", 0, "", "", "")
				return
			if result != HTTPRequest.RESULT_SUCCESS:
				callback.call("", "", "Request failed: " + str(result), 0, "", "", "")
				return
			if response_code != 200:
				callback.call("", "", "HTTP error: " + str(response_code), 0, "", "", "")
				return

			var json = JSON.new()
			if json.parse(body.get_string_from_utf8()) != OK or not json.data is Array:
				callback.call("", "", "Failed to parse releases list", 0, "", "", "")
				return

			for release in json.data:
				if release.get("draft", false):
					continue
				if match_asset.call(release):
					return
			callback.call("", "", "No release with a matching asset found", 0, "", "", "")
			)

func fetch_scraped_release(scrape_url: String, version_pattern: String, url_template: String, callback: Callable, match_strategy: String = "first", json_path: String = ""):
	var http = _get_pooled_request()
	http.timeout = 15.0

	var error = http.request(scrape_url, ["User-Agent: Kyodai-Launcher"])

	if error != OK:
		callback.call("", "", "Failed to start request: " + str(error))
		_return_request(http)
		return

	http.request_completed.connect(func(result, response_code, _response_headers, body):
		_return_request(http)

		if result == HTTPRequest.RESULT_TIMEOUT:
			callback.call("", "", "Request timed out")
			return
		if result != HTTPRequest.RESULT_SUCCESS:
			callback.call("", "", "Request failed: " + str(result))
			return

		if response_code != 200:
			callback.call("", "", "HTTP error: " + str(response_code))
			return

		var body_text = body.get_string_from_utf8()
		var version: String = ""

		if json_path != "":
			# JSON API mode: parse JSON and extract version via path
			var json = JSON.new()
			var parse_result = json.parse(body_text)
			if parse_result != OK:
				callback.call("", "", "Failed to parse JSON: " + json.get_error_message())
				return

			# Check if path contains a wildcard array iterator [*]
			var wildcard_idx = json_path.find("[*]")
			if wildcard_idx != -1:
				# Array iteration mode: prefix[*].suffix
				var prefix_path = json_path.substr(0, wildcard_idx)
				var suffix_path = json_path.substr(wildcard_idx + 3)  # skip "[*]"
				if suffix_path.begins_with("."):
					suffix_path = suffix_path.substr(1)

				var array_data = _extract_json_value(json.data, prefix_path)
				if array_data == null or not (array_data is Array):
					callback.call("", "", "JSON path did not resolve to an array: " + prefix_path)
					return

				print("[SystemManager.network] Fetched " + str(array_data.size()) + " tags from GitHub API")

				var regex = RegEx.new()
				if version_pattern != "":
					regex.compile(version_pattern)

				for item in array_data:
					var item_value = item
					if suffix_path != "":
						item_value = _extract_json_value(item, suffix_path)

					if item_value == null:
						continue

					var item_str = str(item_value)
					print("[SystemManager.network] Checking tag: " + item_str)

					if version_pattern != "":
						var match_result = regex.search(item_str)
						if match_result != null:
							version = match_result.get_string(1) if match_result.get_group_count() >= 1 else item_str
							print("[SystemManager.network] Matched tag: " + item_str + " -> version=" + version)
							break
					else:
						version = item_str
						break

				if version == "":
					callback.call("", "", "No array item matched version pattern: " + version_pattern)
					return
			else:
				# Single value extraction mode
				var extracted = _extract_json_value(json.data, json_path)
				if extracted == null or extracted == "":
					callback.call("", "", "Could not extract version from JSON path: " + json_path)
					return
				version = str(extracted)
		else:
			# HTML scraping mode: use regex on response body
			var regex = RegEx.new()
			regex.compile(version_pattern)

			if match_strategy == "latest_semver":
				var all_matches = regex.search_all(body_text)
				if all_matches.is_empty():
					callback.call("", "", "Could not find version pattern in page")
					return

				var versions: Array[String] = []
				for m in all_matches:
					var v = m.get_string(1)
					if v not in versions:
						versions.append(v)

				if versions.is_empty():
					callback.call("", "", "Could not find version pattern in page")
					return

				# Parse and sort by semver (descending)
				versions.sort_custom(func(a: String, b: String) -> int:
					var a_parts = a.split(".")
					var b_parts = b.split(".")
					var max_len = max(a_parts.size(), b_parts.size())
					for i in range(max_len):
						var av = int(a_parts[i]) if i < a_parts.size() else 0
						var bv = int(b_parts[i]) if i < b_parts.size() else 0
						if av > bv:
							return true
						elif av < bv:
							return false
					return false
				)
				version = versions[0]
			else:
				# Default: first match
				var match_result = regex.search(body_text)
				if match_result == null:
					callback.call("", "", "Could not find version pattern in page")
					return
				version = match_result.get_string(1)

		var download_url = url_template.replace("{version}", version)

		callback.call(download_url, version, "")
	)

## Extracts a value from parsed JSON data using a dot-and-bracket path.
## Examples: "[0].name", "data.version", "items[2].url"
func _extract_json_value(data, path: String):
	var current = data
	var i = 0
	while i < path.length():
		if path[i] == "[":
			# Array index: find closing bracket
			var close_idx = path.find("]", i)
			if close_idx == -1:
				return null
			var index = int(path.substr(i + 1, close_idx - i - 1))
			if current is Array and index >= 0 and index < current.size():
				current = current[index]
			else:
				return null
			i = close_idx + 1
			# Skip dot after bracket if present
			if i < path.length() and path[i] == ".":
				i += 1
		else:
			# Object key: find next dot or bracket
			var next_dot = path.find(".", i)
			var next_bracket = path.find("[", i)
			var end_idx = path.length()
			if next_dot != -1 and (next_bracket == -1 or next_dot < next_bracket):
				end_idx = next_dot
			elif next_bracket != -1 and (next_dot == -1 or next_bracket < next_dot):
				end_idx = next_bracket
			var key = path.substr(i, end_idx - i)
			if current is Dictionary and current.has(key):
				current = current[key]
			else:
				return null
			i = end_idx
			if i < path.length() and path[i] == ".":
				i += 1
	return current

# ==================== ROMM SAVE API OPERATIONS ====================

## Raw byte GET that preserves status, ETag, and body bytes.
## callback(result: {status: int, body: PackedByteArray, etag: String, content_hash: String, error: String})
func _fetch_raw_appdata_bytes(endpoint: String, extra_headers: Array, callback: Callable) -> void:
	var http = _get_pooled_request()
	http.timeout = HTTP_GET_TIMEOUT_SECONDS
	var url = get_base_url().rstrip("/") + "/api" + endpoint
	var headers = ["Authorization: " + _get_auth_header()]
	headers.append_array(extra_headers)
	var error = http.request(url, headers, HTTPClient.METHOD_GET)
	if error != OK:
		_return_request(http)
		callback.call({"status": 0, "body": PackedByteArray(), "etag": "", "content_hash": "", "error": "Failed to start request: " + str(error)})
		return

	http.request_completed.connect(func(result, response_code, response_headers, body):
		_return_request(http)
		var etag := _extract_header(response_headers, "ETag")
		var error_text := ""
		if response_code == 401:
			authentication_failed.emit()
		if result != HTTPRequest.RESULT_SUCCESS:
			error_text = "Request failed with result: " + str(result)
		elif response_code >= 400 and response_code != 404:
			error_text = "HTTP error: " + str(response_code)
		var content_hash := IdentityPolicy.md5_bytes(body) if response_code == 200 and error_text == "" else ""
		callback.call({
			"status": response_code,
			"body": body,
			"etag": etag,
			"content_hash": content_hash,
			"error": error_text,
		})
	)

## GET current app data. 200/304/404 are represented in result.status; transport errors use status 0.
## callback(result: Dictionary)
func fetch_appdata_value(ns_name: String, key: String, if_none_match: String = "", callback: Callable = Callable()) -> void:
	var extra_headers: Array = []
	if if_none_match != "":
		extra_headers.append("If-None-Match: " + if_none_match)
	var endpoint := "/users/me/appdata/" + ns_name.uri_encode() + "/" + key.uri_encode()
	_fetch_raw_appdata_bytes(endpoint, extra_headers, func(result: Dictionary):
		if result.get("status", 0) == 200 and result.get("error", "") == "":
			var etag_hash := IdentityPolicy.normalize_etag(str(result.get("etag", "")))
			if etag_hash != "" and etag_hash != str(result.get("content_hash", "")):
				result["error"] = "App-data ETag does not match package bytes"
		if callback.is_valid():
			callback.call(result)
	)

## GET a pinned package by the appdata_hash recorded on a save.
## callback(result: Dictionary)
func fetch_pinned_appdata(content_hash: String, if_none_match: String = "", callback: Callable = Callable()) -> void:
	if not IdentityPolicy.is_valid_hash(content_hash):
		if callback.is_valid():
			callback.call({"status": 422, "body": PackedByteArray(), "etag": "", "content_hash": "", "error": "Invalid appdata_hash"})
		return
	var extra_headers: Array = []
	if if_none_match != "":
		extra_headers.append("If-None-Match: " + if_none_match)
	var endpoint := "/users/me/appdata-pinned/" + content_hash
	_fetch_raw_appdata_bytes(endpoint, extra_headers, func(result: Dictionary):
		if result.get("status", 0) == 200 and result.get("error", "") == "":
			if str(result.get("content_hash", "")) != content_hash:
				result["error"] = "Pinned app-data bytes do not match requested hash"
		if callback.is_valid():
			callback.call(result)
	)

## Upload a save file to RomM via multipart/form-data
## callback(data: Dictionary, error: String)
func upload_save(rom_id: int, file_path: String, emulator: String = "", slot: String = "", device_id: String = "", overwrite: bool = true, callback: Callable = Callable(), appdata_hash: String = "") -> void:
	if not _is_online:
		if callback.is_valid():
			callback.call({}, "Not connected")
		return

	if not FSM.file_exists(file_path):
		if callback.is_valid():
			callback.call({}, "File not found: " + file_path)
		return
	if appdata_hash != "" and not IdentityPolicy.is_valid_hash(appdata_hash):
		if callback.is_valid():
			callback.call({}, "Invalid appdata_hash")
		return

	var file = FSM.open_file_read(file_path)
	if not file:
		if callback.is_valid():
			callback.call({}, "Cannot open file: " + file_path)
		return
	var file_data = file.get_buffer(file.get_length())
	file.close()

	var boundary = "----KyodaiBoundary" + str(Time.get_ticks_msec())
	var file_name = file_path.get_file()

	var body = PackedByteArray()
	body.append_array(("--" + boundary + "\r\n").to_utf8_buffer())
	body.append_array(("Content-Disposition: form-data; name=\"saveFile\"; filename=\"" + file_name + "\"\r\n").to_utf8_buffer())
	body.append_array("Content-Type: application/octet-stream\r\n\r\n".to_utf8_buffer())
	body.append_array(file_data)
	body.append_array(("\r\n--" + boundary + "--\r\n").to_utf8_buffer())

	var url = _base_url.rstrip("/") + "/api/saves?rom_id=" + str(rom_id) + "&overwrite=" + str(overwrite).to_lower()
	if emulator != "":
		url += "&emulator=" + emulator.uri_encode()
	if slot != "":
		url += "&slot=" + slot.uri_encode()
	if device_id != "":
		url += "&device_id=" + device_id.uri_encode()
	if appdata_hash != "":
		url += "&appdata_hash=" + appdata_hash.uri_encode()

	var headers = [
		"Content-Type: multipart/form-data; boundary=" + boundary,
		"Authorization: " + _get_auth_header()
	]

	var http = _get_pooled_request()

	print("[SystemManager.network] upload_save URL: " + url)
	var error = http.request_raw(url, headers, HTTPClient.METHOD_POST, body)
	if error != OK:
		if callback.is_valid():
			callback.call({}, "Failed to start upload: " + str(error))
		_return_request(http)
		return

	http.request_completed.connect(func(result, response_code, _response_headers, response_body):
		_return_request(http)

		if response_code == 401:
			authentication_failed.emit()
			if callback.is_valid():
				callback.call({}, "Authentication failed")
			return

		if result != HTTPRequest.RESULT_SUCCESS:
			if callback.is_valid():
				callback.call({}, "Upload failed: " + str(result))
			return

		var body_text = response_body.get_string_from_utf8()

		if response_code < 200 or response_code >= 300:
			var error_msg = "HTTP error: " + str(response_code)
			if response_code == 404:
				error_msg = "RomM server does not support save syncing (404). Please update RomM to a version that includes the saves API."
			print("[SystemManager.network] upload_save failed: " + error_msg + " | body: " + body_text)
			if callback.is_valid():
				callback.call({}, error_msg)
			return

		var json = JSON.new()
		var parse_result = json.parse(body_text)
		if parse_result != OK:
			print("[SystemManager.network] upload_save parse error: " + json.get_error_message() + " | body: " + body_text)
			if callback.is_valid():
				callback.call({}, "Failed to parse response: " + json.get_error_message())
			return

		print("[SystemManager.network] upload_save success: " + str(json.data))
		if callback.is_valid():
			callback.call(json.data, "")
	)

## Upload a per-user gallery screenshot for a ROM (POST /api/screenshots).
## callback(screenshot_data: Dictionary, error: String) - screenshot_data is
## the ScreenshotSchema response on success.
func upload_screenshot(rom_id: int, file_path: String, callback: Callable = Callable()) -> void:
	if not _is_online:
		if callback.is_valid():
			callback.call({}, "Not connected")
		return

	if not FSM.file_exists(file_path):
		if callback.is_valid():
			callback.call({}, "File not found: " + file_path)
		return

	var file = FSM.open_file_read(file_path)
	if not file:
		if callback.is_valid():
			callback.call({}, "Cannot open file: " + file_path)
		return
	var file_data = file.get_buffer(file.get_length())
	file.close()

	var boundary = "----KyodaiBoundary" + str(Time.get_ticks_msec())
	var file_name = _screenshot_upload_filename(file_path, file_data)
	if file_name == "":
		if callback.is_valid():
			callback.call({}, "Unsupported image type: " + file_path)
		return

	var body = PackedByteArray()
	body.append_array(("--" + boundary + "\r\n").to_utf8_buffer())
	body.append_array(("Content-Disposition: form-data; name=\"screenshotFile\"; filename=\"" + file_name + "\"\r\n").to_utf8_buffer())
	body.append_array(("Content-Type: " + _screenshot_upload_mime_type(file_name.get_extension().to_lower()) + "\r\n\r\n").to_utf8_buffer())
	body.append_array(file_data)
	body.append_array(("\r\n--" + boundary + "--\r\n").to_utf8_buffer())

	var url = _base_url.rstrip("/") + "/api/screenshots?rom_id=" + str(rom_id)

	var headers = [
		"Content-Type: multipart/form-data; boundary=" + boundary,
		"Authorization: " + _get_auth_header()
	]

	var http = _get_pooled_request()

	print("[SystemManager.network] upload_screenshot URL: " + url)
	var error = http.request_raw(url, headers, HTTPClient.METHOD_POST, body)
	if error != OK:
		if callback.is_valid():
			callback.call({}, "Failed to start upload: " + str(error))
		_return_request(http)
		return

	http.request_completed.connect(func(result, response_code, _response_headers, response_body):
		_return_request(http)

		if response_code == 401:
			authentication_failed.emit()
			if callback.is_valid():
				callback.call({}, "Authentication failed")
			return

		if result != HTTPRequest.RESULT_SUCCESS:
			if callback.is_valid():
				callback.call({}, "Upload failed: " + str(result))
			return

		var body_text = response_body.get_string_from_utf8()

		if response_code < 200 or response_code >= 300:
			var error_msg = "HTTP error: " + str(response_code)
			print("[SystemManager.network] upload_screenshot failed: " + error_msg + " | body: " + body_text)
			if callback.is_valid():
				callback.call({}, error_msg)
			return

		var json = JSON.new()
		var parse_result = json.parse(body_text)
		if parse_result != OK:
			print("[SystemManager.network] upload_screenshot parse error: " + json.get_error_message() + " | body: " + body_text)
			if callback.is_valid():
				callback.call({}, "Failed to parse response: " + json.get_error_message())
			return

		print("[SystemManager.network] upload_screenshot success: " + str(json.data))
		if callback.is_valid():
			callback.call(json.data if json.data is Dictionary else {}, "")
	)

## Ensures the uploaded filename carries an extension RomM accepts. Android
## content:// URIs resolve to names without one, so sniff magic bytes and
## append the matching extension. Returns "" if the type is unsupported.
func _screenshot_upload_filename(file_path: String, file_data: PackedByteArray) -> String:
	const ALLOWED_EXTS := ["avif", "bmp", "gif", "jpeg", "jpg", "png", "tif", "tiff", "webp"]
	var file_name := file_path.get_file()
	if file_name == "":
		file_name = "screenshot"
	var ext := file_name.get_extension().to_lower()
	if ALLOWED_EXTS.has(ext):
		return file_name
	var sniffed := _sniff_image_extension(file_data)
	if sniffed == "":
		return ""
	return file_name + "." + sniffed

func _sniff_image_extension(data: PackedByteArray) -> String:
	if data.size() >= 8 and data.slice(0, 8) == PackedByteArray([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]):
		return "png"
	if data.size() >= 3 and data[0] == 0xFF and data[1] == 0xD8 and data[2] == 0xFF:
		return "jpg"
	if data.size() >= 6 and data.slice(0, 3) == PackedByteArray([0x47, 0x49, 0x46]):
		return "gif"
	if data.size() >= 12 and data.slice(0, 4).get_string_from_ascii() == "RIFF" and data.slice(8, 12).get_string_from_ascii() == "WEBP":
		return "webp"
	if data.size() >= 2 and data.slice(0, 2).get_string_from_ascii() == "BM":
		return "bmp"
	if data.size() >= 4 and (data.slice(0, 4) == PackedByteArray([0x49, 0x49, 0x2A, 0x00]) or data.slice(0, 4) == PackedByteArray([0x4D, 0x4D, 0x00, 0x2A])):
		return "tif"
	if data.size() >= 12 and data.slice(4, 8).get_string_from_ascii() == "ftyp" and ["avif", "avis"].has(data.slice(8, 12).get_string_from_ascii()):
		return "avif"
	return ""

func _screenshot_upload_mime_type(ext: String) -> String:
	match ext:
		"png": return "image/png"
		"jpg", "jpeg": return "image/jpeg"
		"gif": return "image/gif"
		"webp": return "image/webp"
		"bmp": return "image/bmp"
		"tif", "tiff": return "image/tiff"
		"avif": return "image/avif"
	return "application/octet-stream"


## Fetch remote saves for a ROM
## callback(saves: Array, error: String)
func fetch_saves(rom_id: int, device_id: String = "", callback: Callable = Callable()) -> void:
	if not _is_online:
		if callback.is_valid():
			callback.call([], "Not connected")
		return

	var endpoint = "/saves?rom_id=" + str(rom_id)
	if device_id != "":
		endpoint += "&device_id=" + device_id.uri_encode()

	print("[SystemManager.network] fetch_saves URL: " + (_base_url.rstrip("/") + "/api" + endpoint))

	make_request(endpoint, func(data, error):
		if error != "":
			print("[SystemManager.network] fetch_saves error: " + error)
		else:
			print("[SystemManager.network] fetch_saves response: " + str(data))
		if callback.is_valid():
			if error == "":
				if data is Array:
					callback.call(data, "")
				else:
					callback.call([], "Invalid response format")
			else:
				if error == "HTTP error: 404":
					error = "HTTP error: 404 (device_id not recognized by RomM)"
				callback.call([], error)
	)

## Download a save file from RomM
## Returns download info dictionary (same as http_download_file)
func download_save(save_id: int, device_id: String, destination_path: String, callback: Callable = Callable()) -> Dictionary:
	var url = _base_url.rstrip("/") + "/api/saves/" + str(save_id) + "/content"
	if device_id != "":
		url += "?device_id=" + device_id.uri_encode()

	var headers = ["Authorization: " + _get_auth_header()]
	return http_download_file(url, destination_path, headers, callback)

## Register a device with RomM for save syncing
## callback(data: Dictionary, error: String)
func register_device(_device_name: String, platform: String, client: String, client_version: String, callback: Callable = Callable()) -> void:
	if not _is_online:
		if callback.is_valid():
			callback.call({}, "Not connected")
		return

	# Hostname lets RomM's fingerprint dedupe (mac/hostname/platform) recognize
	# this device on re-registration instead of creating a new entry each time
	var hostname = OS.get_environment("COMPUTERNAME")
	if hostname == "":
		hostname = OS.get_environment("HOSTNAME")

	var url = _base_url.rstrip("/") + "/api/devices"
	var body = JSON.stringify({
		"name": _device_name,
		"platform": platform,
		"client": client,
		"client_version": client_version,
		"hostname": hostname,
		"allow_existing": true,
		"allow_duplicate": false
	})
	var headers = [
		"Content-Type: application/json",
		"Authorization: " + _get_auth_header()
	]

	var http = _get_pooled_request()
	var error = http.request(url, headers, HTTPClient.METHOD_POST, body)
	if error != OK:
		if callback.is_valid():
			callback.call({}, "Failed to start request: " + str(error))
		_return_request(http)
		return

	http.request_completed.connect(func(result, response_code, _response_headers, _response_body):
		_return_request(http)

		if response_code == 401:
			authentication_failed.emit()
			if callback.is_valid():
				callback.call({}, "Authentication failed")
			return

		if result != HTTPRequest.RESULT_SUCCESS:
			if callback.is_valid():
				callback.call({}, "Request failed: " + str(result))
			return

		if response_code < 200 or response_code >= 300:
			if callback.is_valid():
				callback.call({}, "HTTP error: " + str(response_code))
			return

		# Success - parse response body for device data
		var body_text = _response_body.get_string_from_utf8()
		var json = JSON.new()
		var parse_result = json.parse(body_text)
		var response_data = {}
		if parse_result == OK:
			response_data = json.data

		if callback.is_valid():
			callback.call(response_data, "")
	)

# ==================== ROM USER PROPS / FAVOURITES ====================

## Generic JSON-body request helper (PUT/POST/DELETE), modeled on register_device.
## callback(data: Variant, error: String)
func _make_json_request(endpoint: String, method: HTTPClient.Method, body_dict: Dictionary, callback: Callable = Callable()) -> void:
	if not _is_online:
		if callback.is_valid():
			callback.call({}, "Not connected")
		return

	var url = _base_url.rstrip("/") + "/api" + endpoint
	var headers = [
		"Content-Type: application/json",
		"Authorization: " + _get_auth_header()
	]

	var http = _get_pooled_request()
	var error = http.request(url, headers, method, JSON.stringify(body_dict))
	if error != OK:
		if callback.is_valid():
			callback.call({}, "Failed to start request: " + str(error))
		_return_request(http)
		return

	http.request_completed.connect(func(result, response_code, _response_headers, response_body):
		_return_request(http)

		if response_code == 401:
			authentication_failed.emit()
			if callback.is_valid():
				callback.call({}, "Authentication failed")
			return

		if result != HTTPRequest.RESULT_SUCCESS:
			if callback.is_valid():
				callback.call({}, "Request failed: " + str(result))
			return

		if response_code < 200 or response_code >= 300:
			if callback.is_valid():
				callback.call({}, "HTTP error: " + str(response_code))
			return

		var body_text = response_body.get_string_from_utf8()
		var json = JSON.new()
		var response_data: Variant = {}
		if json.parse(body_text) == OK:
			response_data = json.data

		if callback.is_valid():
			callback.call(response_data, "")
	)

## Update per-user rom props (status, now_playing, backlogged, hidden, rating, etc.)
## callback(data: Variant, error: String) - data is the updated RomUserSchema
func update_rom_user_props(romm_id: int, props: Dictionary, update_last_played: bool = false, callback: Callable = Callable()) -> void:
	var endpoint = "/roms/%d/props" % romm_id
	if update_last_played:
		endpoint += "?update_last_played=true"
	_make_json_request(endpoint, HTTPClient.METHOD_PUT, props, callback)

func start_activity_reporting(romm_id: int, device_id: String) -> void:
	if romm_id <= 0 or device_id.is_empty():
		return
	_activity_romm_id = romm_id
	_activity_device_id = device_id
	_activity_reporting = true
	_restart_activity_transport()

func stop_activity_reporting(device_id: String = "", clear_remote: bool = true) -> void:
	if not device_id.is_empty() and not _activity_device_id.is_empty() and device_id != _activity_device_id:
		return
	var old_device_id := _activity_device_id
	_activity_reporting = false
	_activity_romm_id = 0
	_activity_device_id = ""
	_stop_activity_transport()
	if clear_remote and not old_device_id.is_empty():
		clear_activity(old_device_id)

func _on_activity_network_changed(online: bool) -> void:
	if online and _activity_reporting:
		_restart_activity_transport()
	else:
		_stop_activity_transport()

func _restart_activity_transport() -> void:
	_stop_activity_transport()
	if not _activity_reporting or not _is_online:
		return
	if SystemManager.platform.is_android() and Engine.has_singleton("KyodaiBridge"):
		var plugin = Engine.get_singleton("KyodaiBridge")
		plugin.startActivityHeartbeat(_base_url.rstrip("/"), _get_auth_header(), _activity_romm_id, _activity_device_id)
		return
	if _activity_timer == null:
		_activity_timer = Timer.new()
		_activity_timer.wait_time = 30.0
		_activity_timer.timeout.connect(func():
			report_activity_heartbeat(_activity_romm_id, _activity_device_id)
		)
		add_child(_activity_timer)
	_activity_timer.start()
	report_activity_heartbeat(_activity_romm_id, _activity_device_id)

func _stop_activity_transport() -> void:
	if _activity_timer:
		_activity_timer.stop()
	if SystemManager.platform.is_android() and Engine.has_singleton("KyodaiBridge"):
		Engine.get_singleton("KyodaiBridge").stopActivityHeartbeat()

func report_activity_heartbeat(romm_id: int, device_id: String, callback: Callable = Callable()) -> void:
	if romm_id <= 0 or device_id.is_empty() or _activity_inflight:
		return
	_activity_inflight = true
	_make_json_request("/activity/heartbeat", HTTPClient.METHOD_POST, {"rom_id": romm_id, "device_id": device_id}, func(data, error):
		_activity_inflight = false
		if callback.is_valid():
			callback.call(data, error)
	)

func clear_activity(device_id: String, callback: Callable = Callable()) -> void:
	if device_id.is_empty():
		return
	_make_json_request("/activity/heartbeat?device_id=" + device_id.uri_encode(), HTTPClient.METHOD_DELETE, {}, callback)

func ingest_play_sessions(device_id: String, sessions: Array, callback: Callable = Callable()) -> void:
	_make_json_request("/play-sessions", HTTPClient.METHOD_POST, {"device_id": device_id, "sessions": sessions}, callback)

## Generic urlencoded-form request helper (for RomM endpoints that take Form()
## params instead of a JSON body). callback(data: Variant, error: String)
func _make_form_request(endpoint: String, method: HTTPClient.Method, fields: Dictionary, callback: Callable = Callable()) -> void:
	if not _is_online:
		if callback.is_valid():
			callback.call({}, "Not connected")
		return

	var url = _base_url.rstrip("/") + "/api" + endpoint
	var headers = [
		"Content-Type: application/x-www-form-urlencoded",
		"Authorization: " + _get_auth_header()
	]

	var pairs: Array[String] = []
	for key in fields.keys():
		pairs.append(str(key).uri_encode() + "=" + str(fields[key]).uri_encode())

	var http = _get_pooled_request()
	var error = http.request(url, headers, method, "&".join(pairs))
	if error != OK:
		if callback.is_valid():
			callback.call({}, "Failed to start request: " + str(error))
		_return_request(http)
		return

	http.request_completed.connect(func(result, response_code, _response_headers, response_body):
		_return_request(http)

		if response_code == 401:
			authentication_failed.emit()
			if callback.is_valid():
				callback.call({}, "Authentication failed")
			return

		if result != HTTPRequest.RESULT_SUCCESS:
			if callback.is_valid():
				callback.call({}, "Request failed: " + str(result))
			return

		if response_code < 200 or response_code >= 300:
			if callback.is_valid():
				callback.call({}, "HTTP error: " + str(response_code))
			return

		var body_text = response_body.get_string_from_utf8()
		var json = JSON.new()
		var response_data: Variant = {}
		if json.parse(body_text) == OK:
			response_data = json.data

		if callback.is_valid():
			callback.call(response_data, "")
	)

## Create the per-user "Favourites" collection (is_favorite=true) when the
## server doesn't have one yet. RomM takes Form params for collection creation.
## callback(data: Variant, error: String) - data is the created CollectionSchema
func create_favorite_collection(callback: Callable = Callable()) -> void:
	_make_form_request(
		"/collections?is_public=false&is_favorite=true",
		HTTPClient.METHOD_POST,
		{"name": "Favourites", "description": "", "url_cover": ""},
		callback
	)

## Add roms to a collection (e.g. the favorites collection)
func add_roms_to_collection(collection_id: int, rom_ids: Array, callback: Callable = Callable()) -> void:
	_make_json_request("/collections/%d/roms" % collection_id, HTTPClient.METHOD_POST, {"rom_ids": rom_ids}, callback)

## Remove roms from a collection
func remove_roms_from_collection(collection_id: int, rom_ids: Array, callback: Callable = Callable()) -> void:
	_make_json_request("/collections/%d/roms" % collection_id, HTTPClient.METHOD_DELETE, {"rom_ids": rom_ids}, callback)

# ==================== FIRMWARE DOWNLOAD ====================
## Fetches firmware information for a platform from RomM
## callback(data: Dictionary, error: String)
## Returns platform data including firmware list
func fetch_platform_firmware(platform_slug: String, callback: Callable = Callable()) -> void:
	if not _is_online:
		if callback.is_valid():
			callback.call({}, "Not connected")
		return

	var url = _base_url.rstrip("/") + "/api/platforms"
	var headers = [
		"Authorization: " + _get_auth_header()
	]

	var http = _get_pooled_request()
	var error = http.request(url, headers, HTTPClient.METHOD_GET)
	if error != OK:
		if callback.is_valid():
			callback.call({}, "Failed to start request: " + str(error))
		_return_request(http)
		return

	http.request_completed.connect(func(result, response_code, _response_headers, response_body):
		_return_request(http)

		if response_code == 401:
			authentication_failed.emit()
			if callback.is_valid():
				callback.call({}, "Authentication failed")
			return

		if result != HTTPRequest.RESULT_SUCCESS:
			if callback.is_valid():
				callback.call({}, "Request failed: " + str(result))
			return

		if response_code < 200 or response_code >= 300:
			if callback.is_valid():
				callback.call({}, "HTTP error: " + str(response_code))
			return

		var body_text = response_body.get_string_from_utf8()
		var json = JSON.new()
		var parse_result = json.parse(body_text)
		if parse_result != OK:
			if callback.is_valid():
				callback.call({}, "Failed to parse response")
			return

		# Find the platform in the list
		var platforms = json.data
		var platform_data = {}
		if platforms is Array:
			for platform in platforms:
				if platform.get("slug", "") == platform_slug:
					platform_data = platform
					break

		if callback.is_valid():
			callback.call(platform_data, "")
	)

## Downloads a firmware zip file from RomM
## callback(success: bool, error: String)
func download_firmware_zip(firmware_id: int, file_name: String, destination_path: String, callback: Callable = Callable(), progress_callback: Callable = Callable()) -> void:
	if not _is_online:
		if callback.is_valid():
			callback.call(false, "Not connected")
		return

	var url = _base_url.rstrip("/") + "/api/firmware/" + str(firmware_id) + "/content/" + file_name.uri_encode()
	var headers = [
		"Authorization: " + _get_auth_header()
	]

	# Ensure destination directory exists
	var dest_dir = destination_path.get_base_dir()
	if not FSM.dir_exists(dest_dir):
		FSM.make_dir_recursive(dest_dir)

	var http = _get_pooled_request()

	# Set up file download. Keep this long-running path on the pre-existing
	# unlimited lifetime; buffered API requests use the finite default above.
	http.download_file = destination_path
	http.timeout = 0.0

	# Track download progress with a timer
	var progress_timer: Timer = null
	var last_reported_mb = [-1]

	if progress_callback.is_valid():
		progress_timer = Timer.new()
		progress_timer.wait_time = 0.5
		progress_timer.one_shot = false
		add_child(progress_timer)

		progress_timer.timeout.connect(func():
			if FSM.file_exists(destination_path):
				var file_size = FSM.get_file_size(destination_path)
				var size_mb = int(file_size / (1024.0 * 1024.0))
				if size_mb != last_reported_mb[0]:
					last_reported_mb[0] = size_mb
					progress_callback.call(size_mb)
		)
		progress_timer.start()

	var error = http.request(url, headers, HTTPClient.METHOD_GET)
	if error != OK:
		if progress_timer:
			progress_timer.stop()
			progress_timer.queue_free()
		if callback.is_valid():
			callback.call(false, "Failed to start request: " + str(error))
		_return_request(http)
		return

	http.request_completed.connect(func(result, response_code, _response_headers, _response_body):
		if progress_timer:
			progress_timer.stop()
			progress_timer.queue_free()

		_return_request(http)

		if response_code == 401:
			authentication_failed.emit()
			if callback.is_valid():
				callback.call(false, "Authentication failed")
			return

		if result != HTTPRequest.RESULT_SUCCESS:
			if callback.is_valid():
				callback.call(false, "Download failed: " + str(result))
			return

		if response_code < 200 or response_code >= 300:
			if callback.is_valid():
				callback.call(false, "HTTP error: " + str(response_code))
			return

		print("[SystemManager.network] Firmware downloaded: " + destination_path)
		if callback.is_valid():
			callback.call(true, "")
	)

## Confirm a save was downloaded successfully
## callback(data: Dictionary, error: String)
func confirm_save_downloaded(save_id: int, device_id: String, callback: Callable = Callable()) -> void:
	if not _is_online:
		if callback.is_valid():
			callback.call({}, "Not connected")
		return

	var url = _base_url.rstrip("/") + "/api/saves/" + str(save_id) + "/downloaded"
	var body = JSON.stringify({"device_id": device_id})
	var headers = [
		"Content-Type: application/json",
		"Authorization: " + _get_auth_header()
	]

	var http = _get_pooled_request()
	var error = http.request(url, headers, HTTPClient.METHOD_POST, body)
	if error != OK:
		if callback.is_valid():
			callback.call({}, "Failed to start request: " + str(error))
		_return_request(http)
		return

	http.request_completed.connect(func(result, response_code, _response_headers, response_body):
		_return_request(http)

		if response_code == 401:
			authentication_failed.emit()
			if callback.is_valid():
				callback.call({}, "Authentication failed")
			return

		if result != HTTPRequest.RESULT_SUCCESS:
			if callback.is_valid():
				callback.call({}, "Request failed: " + str(result))
			return

		if response_code < 200 or response_code >= 300:
			var error_msg = "HTTP error: " + str(response_code)
			if response_code == 404:
				error_msg = "RomM server does not support save syncing (404). Please update RomM to a version that includes the saves API."
			if callback.is_valid():
				callback.call({}, error_msg)
			return

		var body_text = response_body.get_string_from_utf8()
		var json = JSON.new()
		var parse_result = json.parse(body_text)
		if parse_result != OK:
			if callback.is_valid():
				callback.call({}, "Failed to parse response")
			return

		if callback.is_valid():
			callback.call(json.data, "")
	)

func _exit_tree() -> void:
	shutdown()

func shutdown() -> void:
	"""Cancel all active HTTP requests and free the request pool.

	Called during app shutdown so pending requests don't stall tree teardown.
	"""
	_activity_reporting = false
	_stop_activity_transport()
	# Cancel and release any HTTPRequest nodes currently in flight.
	for child in get_children():
		if child is HTTPRequest:
			child.cancel_request()
			child.queue_free()

	# Free pooled requests.
	for http in _request_pool:
		if is_instance_valid(http):
			http.queue_free()
	_request_pool.clear()

	_response_cache.clear()
	_response_cache_order.clear()
