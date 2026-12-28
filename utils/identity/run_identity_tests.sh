#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
godot_bin="${GODOT_BIN:-godot}"
test_root="$(mktemp -d "${TMPDIR:-/tmp}/kyodai-identity-tests.XXXXXX")"
server_pid=""
cleanup() {
  if [[ -n "$server_pid" ]]; then
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
  fi
  rm -rf "$test_root"
}
trap cleanup EXIT

mkdir -p "$test_root/utils/identity" "$test_root/utils/sync" "$test_root/managers/system_manager" "$test_root/managers/launch_manager" "$test_root/stubs" "$test_root/data" "$test_root/base_class/abstract"
ln -s "$repo_root/utils/filesystem" "$test_root/utils/filesystem"
mkdir -p "$test_root/utils/launch"
ln -s "$repo_root/utils/launch/android_binary_extractor.gd" "$test_root/utils/launch/android_binary_extractor.gd"
ln -s "$repo_root/utils/identity/identity_policy.gd" "$test_root/utils/identity/identity_policy.gd"
ln -s "$repo_root/utils/identity/sigil_runner.gd" "$test_root/utils/identity/sigil_runner.gd"
mkdir -p "$test_root/utils/saves"
ln -s "$repo_root/utils/saves/sigil_cli_runner.gd" "$test_root/utils/saves/sigil_cli_runner.gd"
ln -s "$repo_root/utils/saves/sigil_save_sync.gd" "$test_root/utils/saves/sigil_save_sync.gd"
ln -s "$repo_root/utils/identity/run_identity_tests.gd" "$test_root/utils/identity/run_identity_tests.gd"
ln -s "$repo_root/utils/identity/run_identity_provisioning_tests.gd" "$test_root/utils/identity/run_identity_provisioning_tests.gd"
ln -s "$repo_root/utils/identity/run_sigil_save_sync_tests.gd" "$test_root/utils/identity/run_sigil_save_sync_tests.gd"
ln -s "$repo_root/utils/sync/content_hash.gd" "$test_root/utils/sync/content_hash.gd"
ln -s "$repo_root/base_class/abstract/manager.gd" "$test_root/base_class/abstract/manager.gd"
ln -s "$repo_root/base_class/abstract/game.gd" "$test_root/base_class/abstract/game.gd"
ln -s "$repo_root/managers/system_manager/resolution_sub_manager.gd" "$test_root/managers/system_manager/resolution_sub_manager.gd"
ln -s "$repo_root/data/config_resolvers" "$test_root/data/config_resolvers"
mkdir -p "$test_root/managers/data_manager"
ln -s "$repo_root/managers/data_manager/game_save_sub_manager.gd" "$test_root/managers/data_manager/game_save_sub_manager.gd"
ln -s "$repo_root/data/emulators" "$test_root/data/emulators"
ln -s "$repo_root/managers/system_manager/filesystem_sub_manager.gd" "$test_root/managers/system_manager/filesystem_sub_manager.gd"
ln -s "$repo_root/managers/system_manager/network_sub_manager.gd" "$test_root/managers/system_manager/network_sub_manager.gd"
ln -s "$repo_root/managers/system_manager/config_sub_manager.gd" "$test_root/managers/system_manager/config_sub_manager.gd"
ln -s "$repo_root/managers/launch_manager/identity_sub_manager.gd" "$test_root/managers/launch_manager/identity_sub_manager.gd"

cat > "$test_root/project.godot" <<'EOF'
config_version=5

[application]
config/name="KyodaiIdentityTestsIsolated"
config/features=PackedStringArray("4.7")

[autoload]
SystemManager="*res://stubs/system_manager.gd"
DataManager="*res://stubs/data_manager.gd"
LaunchManager="*res://stubs/launch_manager.gd"
UIManager="*res://stubs/ui_manager.gd"
EOF

cat > "$test_root/stubs/system_manager.gd" <<'EOF'
extends Node

class PlatformStub:
	extends RefCounted
	func is_android() -> bool: return false
	func is_linux() -> bool: return true
	func is_windows() -> bool: return false
	func get_platform_name() -> String:
		var override_name := OS.get_environment("PLATFORM_NAME_OVERRIDE")
		return override_name if override_name != "" else "Linux"
	func access_route(_path: String) -> int: return 1

var platform = PlatformStub.new()
var notifications = null
var network = null
EOF

cat > "$test_root/stubs/data_manager.gd" <<'EOF'
extends Node

signal setting_changed(value, setting)
signal database_ready

var sync_records: Array = []
var last_sync_record := {}
func get_save_sync_records(_romm_id: int, _emulator_id: String = "") -> Array:
	return sync_records.duplicate(true)
func update_save_sync_record(romm_id: int, emulator_id: String, file_name: String, file_path: String, _time: String, _id: int, _slot: String = "", local_hash: String = "", server_hash: String = "", local_size: int = 0) -> bool:
	last_sync_record = {"romm_id": romm_id, "emulator_id": emulator_id, "file_name": file_name, "file_path": file_path, "local_hash": local_hash, "server_hash": server_hash, "local_size": local_size}
	sync_records = [last_sync_record.duplicate(true)]
	return true
func delete_save_sync_record(_romm_id: int, _emulator_id: String, _file_name: String, _slot: String = "") -> bool:
	return true

func get_setting(_name: String):
	return null
func is_settings_loaded() -> bool:
	return false
func get_romm_device_id() -> String:
	return "device-test"

var database = null
EOF

cat > "$test_root/stubs/launch_manager.gd" <<'EOF'
extends Node

var registry = null
var identity = null
func get_emulator(emulator_id: String) -> Dictionary:
	return registry.get_emulator(emulator_id) if registry != null else {}
func resolve_core_for_game(_game) -> String:
	return ""
func _get_emulator_directory(_emulator_id: String) -> String:
	return OS.get_environment("XBOX_TEST_EMULATOR_DIR")
func get_app_data_path(_emulator_id: String) -> String:
	return OS.get_environment("XBOX_TEST_APP_DATA")
func get_retroarch_core_name(_platform_slug: String) -> String:
	return ""
EOF

cat > "$test_root/stubs/memory_sub_manager.gd" <<'EOF'
class_name MemorySubManager
extends Node

static func is_shutting_down() -> bool:
	return false
static func queue_os_execute_task(work, callback) -> void:
	callback.call(work.call())
static func queue_extraction_task(work, callback) -> void:
	callback.call(work.call())
EOF

cat > "$test_root/stubs/warmup_budget.gd" <<'EOF'
class_name WarmupBudget
extends RefCounted

static func tag(_name: String) -> void:
	pass
static func is_startup_mode() -> bool:
	return false
EOF

cat > "$test_root/server.py" <<'PY'
import hashlib
import json
from http.server import BaseHTTPRequestHandler, HTTPServer

PACKAGE = b"identity-package-v1"
DIGEST = hashlib.md5(PACKAGE).hexdigest()
ETAG = f'"{DIGEST}"'

class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/api/users/me/appdata/identity/3ds":
            if self.headers.get("If-None-Match") == ETAG:
                self.send_response(304)
                self.send_header("ETag", ETAG)
                self.end_headers()
                return
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("ETag", ETAG)
            self.send_header("Content-Length", str(len(PACKAGE)))
            self.end_headers()
            self.wfile.write(PACKAGE)
            return
        if self.path == f"/api/users/me/appdata-pinned/{DIGEST}":
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("ETag", ETAG)
            self.send_header("Content-Length", str(len(PACKAGE)))
            self.end_headers()
            self.wfile.write(PACKAGE)
            return
        self.send_response(404)
        self.send_header("Content-Length", "2")
        self.end_headers()
        self.wfile.write(b"{}")

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        self.rfile.read(length)
        payload = json.dumps({"id": 1, "content_hash": "save", "query": self.path}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def log_message(self, *_args):
        pass

server = HTTPServer(("127.0.0.1", 0), Handler)
with open("port.txt", "w") as f:
    f.write(str(server.server_address[1]))
server.serve_forever()
PY

(
  cd "$test_root"
  python3 server.py &
  echo $! > server.pid
)
server_pid="$(cat "$test_root/server.pid")"
for _ in $(seq 1 50); do
  [[ -s "$test_root/port.txt" ]] && break
  sleep 0.1
done
port="$(cat "$test_root/port.txt")"
expected_hash="$(python3 -c 'import hashlib; print(hashlib.md5(b"identity-package-v1").hexdigest())')"

export XDG_DATA_HOME="$test_root/xdg-data"
export XDG_CONFIG_HOME="$test_root/xdg-config"
export IDENTITY_TEST_PORT="$port"
export IDENTITY_EXPECTED_HASH="$expected_hash"

"$godot_bin" --headless --path "$test_root" --import --quit-after 60 >/dev/null 2>&1
"$godot_bin" --headless --path "$test_root" --check-only -s utils/identity/run_identity_tests.gd
cat > "$test_root/stubs/headless_launch_runner.gd" <<'EOF'
class_name HeadlessLaunchRunner
extends RefCounted

static func is_active() -> bool:
	return true
EOF

cat > "$test_root/stubs/overlay_layers.gd" <<'EOF'
class_name OverlayLayers
extends RefCounted

const LAUNCH_CRITICAL := 0
EOF

cat > "$test_root/stubs/m3_dialog.gd" <<'EOF'
class_name M3Dialog
extends Node

signal dismissed
var title_text := ""
var body_text := ""
var dismissible := true
var disable_default_action := false
var content_slot := Node.new()
func dismiss() -> void:
	dismissed.emit()
EOF

cat > "$test_root/stubs/platform_sub_manager.gd" <<'EOF'
class_name PlatformSubManager
extends RefCounted
enum AccessRoute { NONE, DIRECT, SAF }
EOF

cat > "$test_root/stubs/m3_button.gd" <<'EOF'
class_name M3Button
extends Button
enum Variant { TEXT, OUTLINED }
enum Size { MEDIUM, LARGE }
var button_variant := 0
var button_size := 0
EOF

cat > "$test_root/stubs/ui_manager.gd" <<'EOF'
extends Node

func show_custom_dialog(_build, _on_dismissed = Callable(), _options = {}):
	return null
EOF

"$godot_bin" --headless --path "$test_root" --quit-after 60 -s utils/identity/run_identity_tests.gd
"$godot_bin" --headless --path "$test_root" --import --quit-after 60 >/dev/null 2>&1
"$godot_bin" --headless --path "$test_root" --quit-after 60 -s utils/identity/run_identity_provisioning_tests.gd

mkdir -p "$test_root/bin/src"
ln -s "$repo_root/bin/src/argosy-sigil" "$test_root/bin/src/argosy-sigil"
ln -s "$repo_root/bin/sigil" "$test_root/bin/sigil"
ln -s "$repo_root/bin/7z" "$test_root/bin/7z"

cat > "$test_root/make_drive.c" <<'EOF'
#include <stdio.h>
#include <stdlib.h>
#include "tests/xbox_drive.h"

int main(int argc, char **argv) {
    if (argc != 2) return 2;
    xb_guest g;
    xb_init(&g);
    xb_format(&g);
    xb_put(&g, "UDATA/4d530064/save.dat", "XEMU-SAVE", 10);
    xb_put(&g, "TDATA/4d530064/settings.dat", "TDATA", 5);
    uint8_t *out = NULL;
    size_t len = 0;
    xb_qcow2(&g, 16, 3, 3, &out, &len);
    FILE *f = fopen(argv[1], "wb");
    if (!f) return 3;
    size_t written = fwrite(out, 1, len, f);
    fclose(f);
    free(out);
    xb_free(&g);
    return written == len ? 0 : 4;
}
EOF

gcc -I"$repo_root/bin/src/argosy-sigil" "$test_root/make_drive.c" -o "$test_root/make_drive" -lz
mkdir -p "$test_root/xbox-fixtures"
"$test_root/make_drive" "$test_root/xbox-fixtures/xemu-drive.qcow2"
python3 - "$test_root" <<'PY'
import json, struct, sys
from pathlib import Path
root = Path(sys.argv[1])
xbe = bytearray(0x500)
xbe[:4] = b"XBEH"
struct.pack_into("<I", xbe, 0x104, 0x10000)
struct.pack_into("<I", xbe, 0x118, 0x10200)
cert = 0x200
struct.pack_into("<I", xbe, cert, 0x100)
struct.pack_into("<I", xbe, cert+8, 0x4D530064)
xbe[cert+0xC0:cert+0xD0] = bytes(range(1, 17))
rom = root / "xbox-fixtures" / "default.xbe"
rom.write_bytes(xbe)
(root / "xbox-fixtures" / "rom_path.txt").write_text(str(rom))
(root / "xbox-fixtures" / "eeprom.bin").write_bytes(bytes((i * 7) % 256 for i in range(256)))
xdg = Path(root / "xdg-data")
xdg.mkdir(exist_ok=True)
PY

export XBOX_TEST_EMULATOR_DIR="$test_root/xbox-fixtures/xemu-emulator"
export XBOX_TEST_APP_DATA="$test_root/xbox-fixtures/x1box-app"
mkdir -p "$XBOX_TEST_EMULATOR_DIR" "$XBOX_TEST_APP_DATA/x1box"
cp "$test_root/xbox-fixtures/xemu-drive.qcow2" "$XBOX_TEST_EMULATOR_DIR/hdd.img"
cat > "$XBOX_TEST_EMULATOR_DIR/xemu.toml" <<EOF
[sys.files]
hdd_path = "$XBOX_TEST_EMULATOR_DIR/hdd.img"
eeprom_path = "$test_root/nonexistent/eeprom.bin"
EOF
cp "$test_root/xbox-fixtures/xemu-drive.qcow2" "$XBOX_TEST_APP_DATA/x1box/hdd.img"
cat > "$XBOX_TEST_APP_DATA/x1box/xemu.toml" <<EOF
[sys.files]
hdd_path = "$XBOX_TEST_APP_DATA/x1box/hdd.img"
EOF

export HOME="$test_root/home"
export XDG_DATA_HOME="$test_root/xdg-data"
mkdir -p "$HOME/.local/share/xbased/hdd/Partition1/UDATA/4d530064"
printf 'XBASED-SAVE' > "$HOME/.local/share/xbased/hdd/Partition1/UDATA/4d530064/save.dat"
printf 'hdd = hdd\n' > "$HOME/.local/share/xbased/xbased.ini"
export XBOX_ROM_PATH="$(cat "$test_root/xbox-fixtures/rom_path.txt")"
export XBOX_TEST_ROOT="$test_root"

"$godot_bin" --headless --path "$test_root" --import --quit-after 60 >/dev/null 2>&1
"$godot_bin" --headless --path "$test_root" --quit-after 60 -s utils/identity/run_sigil_save_sync_tests.gd

cat > "$test_root/stubs/gavel.gd" <<'EOF'
class_name Gavel
extends RefCounted

static func compute_sync_action(_a, _b, _c, _d, _e):
	return {"action": "skip", "reason": "stub"}
static func resolve_upload_conflict(_a, _b, _c, _d) -> String:
	return "skip"
EOF

cat > "$test_root/stubs/m3_units.gd" <<'EOF'
class_name M3Units
extends RefCounted

static func dp(value):
	return value
EOF

cat > "$test_root/stubs/m3_debug.gd" <<'EOF'
class_name M3Debug
extends RefCounted

static func geom(_area: String, _message: String) -> void:
	pass
EOF

ln -s "$repo_root/utils/identity/run_game_save_strategy_tests.gd" "$test_root/utils/identity/run_game_save_strategy_tests.gd"
cat > "$test_root/strategy.tscn" <<'EOF'
[gd_scene load_steps=2 format=3]

[ext_resource type="Script" path="res://utils/identity/run_game_save_strategy_tests.gd" id="1"]

[node name="StrategyTests" type="Node"]
script = ExtResource("1")
EOF

cat > "$test_root/project.godot" <<'EOF'
config_version=5

[application]
config/name="KyodaiGameSaveStrategyTests"
run/main_scene="res://strategy.tscn"
config/features=PackedStringArray("4.7")

[autoload]
SystemManager="*res://stubs/system_manager.gd"
DataManager="*res://stubs/data_manager.gd"
LaunchManager="*res://stubs/launch_manager.gd"
UIManager="*res://stubs/ui_manager.gd"
EOF

"$godot_bin" --headless --path "$test_root" --import --quit-after 60 >/dev/null 2>&1
"$godot_bin" --headless --path "$test_root" --quit-after 60
