#!/bin/bash
# Smoke-test the real Godot runtime's override.cfg user:// behavior using a
# synthetic project, never the commercial game or any existing save directory.
set -euo pipefail
engine="${1:-$HOME/Library/Application Support/STS2MacLauncher/bridge-runtime/godot-template/macos_template.app/Contents/MacOS/godot_macos_release.universal}"
if [ ! -x "$engine" ]; then
    echo "Godot runtime not found: $engine" >&2
    exit 1
fi
project="$(mktemp -d "${TMPDIR:-/tmp}/sts2-userdir-probe.XXXXXX")"
name="STS2-Profile-Probe-$(uuidgen)"
base="STS2-Base-Probe-$(uuidgen)"
cleanup() {
    rm -rf "$project" "$HOME/Library/Application Support/$name" "$HOME/Library/Application Support/$base"
}
trap cleanup EXIT
cat > "$project/project.godot" <<EOF
config_version=5
[application]
config/name="$base"
config/use_custom_user_dir=true
[rendering]
renderer/rendering_method="gl_compatibility"
EOF
cat > "$project/override.cfg" <<EOF
[application]
config/use_custom_user_dir=true
config/custom_user_dir_name="$name"
EOF
cat > "$project/probe.gd" <<'EOF'
extends SceneTree
func _initialize():
    print("USER_DIR=" + OS.get_user_data_dir())
    print("GLOBALIZED=" + ProjectSettings.globalize_path("user://"))
    quit()
EOF
output="$("$engine" --headless --path "$project" --script "$project/probe.gd" 2>&1)"
printf '%s\n' "$output"
expected="$HOME/Library/Application Support/$name"
grep -Fx "USER_DIR=$expected" <<< "$output"
grep -Fx "GLOBALIZED=$expected/" <<< "$output" || grep -Fx "GLOBALIZED=$expected" <<< "$output"
echo "PASS: Godot resolves user:// to the isolated override directory."
