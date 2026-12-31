#!/usr/bin/env bash
# Runs app-update tests against an isolated project with stub-free pure helpers
# and isolated XDG_DATA_HOME / XDG_CONFIG_HOME / HOME.
# Never point the test runner at the production Kyodai project: Godot starts
# project autoloads even in -s mode, which can mutate real application data.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
godot_bin="${GODOT_BIN:-godot}"
test_root="$(mktemp -d "${TMPDIR:-/tmp}/kyodai-app-update-tests.XXXXXX")"
trap 'rm -rf "$test_root"' EXIT

mkdir -p \
  "$test_root/utils/update" \
  "$test_root/xdg-data" \
  "$test_root/xdg-config" \
  "$test_root/home"

ln -s "$repo_root/utils/desktop_app_updater.gd" "$test_root/utils/desktop_app_updater.gd"
ln -s "$repo_root/utils/linux_desktop_integration.gd" "$test_root/utils/linux_desktop_integration.gd"
ln -s "$repo_root/utils/update/run_app_update_tests.gd" "$test_root/utils/update/run_app_update_tests.gd"
ln -s "$repo_root/kyodai_icon.svg" "$test_root/kyodai_icon.svg"
ln -s "$repo_root/kyodai_icon.ico" "$test_root/kyodai_icon.ico"

cat > "$test_root/project.godot" <<'EOF'
config_version=5

[application]
config/name="KyodaiAppUpdateTestsIsolated"
config/features=PackedStringArray("4.7")
EOF

mkdir -p "$test_root/tmp"
export TMPDIR="$test_root/tmp"
export XDG_DATA_HOME="$test_root/xdg-data"
export XDG_CONFIG_HOME="$test_root/xdg-config"
export HOME="$test_root/home"
export POWERSHELL_TELEMETRY_OPTOUT=1

"$godot_bin" --headless --path "$test_root" --import >/dev/null 2>&1
"$godot_bin" --headless --path "$test_root" --check-only -s "utils/update/run_app_update_tests.gd"
set -o pipefail
"$godot_bin" --headless --path "$test_root" --quit-after 1200 -s "utils/update/run_app_update_tests.gd" 2>&1 | tee "$test_root/results.log"
grep -Eq '\[app-update\] [0-9]{2,}/[0-9]+ checks passed, 0 failed' "$test_root/results.log"
if [[ "${REQUIRE_PWSH_TESTS:-0}" == "1" ]]; then
  grep -q 'live success pwsh exit=0' "$test_root/results.log"
  grep -q 'live rollback pwsh exit=' "$test_root/results.log"
fi
