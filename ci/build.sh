#!/usr/bin/env bash
# Build sim-gdext (gdext 0.5.6, api-custom-json) against the pinned Godot 4.8
# API JSON and stage the .so into the Godot project.
#
# Works from a clean checkout (no build/, target/, staged .so, .cargo-home/).
# Does NOT touch godot/.godot (ci/gate.sh seeds extension_list.cfg instead).
#
# Run from anywhere:  bash ci/build.sh

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

# ---- Pinned toolchain defaults (overridable from the environment) -----------
GODOT="${GODOT:-/srv/shared/workspaces/sim-research/spikes/engine-stack/tools/Godot_v4.8-stable_linux.x86_64}"
export RUSTUP_HOME="${RUSTUP_HOME:-/srv/shared/workspaces/sim-research/toolchain/rustup}"
export PATH="/srv/shared/workspaces/sim-research/toolchain/cargo/bin:$PATH"
export CARGO_HOME="${CARGO_HOME:-$ROOT/.cargo-home}"
export GODOT_SILENCE_ROOT_WARNING=1
# Default to 1 parallel rustc job to fit the shared pve host's memory budget even
# when other services are resident; override with CARGO_BUILD_JOBS if you have headroom.
export CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-1}"
mkdir -p "$ROOT/build" "$CARGO_HOME"

API_JSON="$ROOT/build/extension_api.json"
API_STAMP="$ROOT/build/.api_json.sha256"
TARGET_SO="$ROOT/target/release/libsim_gdext.so"
SO="$ROOT/godot/addons/sim_core/bin/libsim_gdext.so"

# ---- 1. Regenerate the Godot 4.8 extension API JSON -------------------------
echo "build: generating build/extension_api.json with $("$GODOT" --version 2>/dev/null || echo "$GODOT")"
rm -f "$API_JSON"
if ! ( cd "$ROOT/build" && "$GODOT" --headless --dump-extension-api > dump_api.log 2>&1 ); then
  echo "build: godot --headless --dump-extension-api failed; tail of build/dump_api.log:" >&2
  tail -n 40 "$ROOT/build/dump_api.log" >&2 || true
  exit 1
fi
if [ ! -s "$API_JSON" ]; then
  echo "build: extension_api.json was not produced; tail of build/dump_api.log:" >&2
  tail -n 40 "$ROOT/build/dump_api.log" >&2 || true
  exit 1
fi

# Verify the JSON is a Godot 4.8 API dump.
python3 - "$API_JSON" <<'PY'
import json
import sys

path = sys.argv[1]
try:
    with open(path, "r", encoding="utf-8") as fh:
        data = json.load(fh)
except Exception as exc:  # noqa: BLE001
    print(f"build: cannot parse {path}: {exc}", file=sys.stderr)
    sys.exit(1)
header = data.get("header") if isinstance(data, dict) else None
if not isinstance(header, dict):
    print(f"build: {path} has no header object", file=sys.stderr)
    sys.exit(1)
maj = header.get("version_major")
minr = header.get("version_minor")
if maj != 4 or minr != 8:
    print(
        f"build: API JSON is not Godot 4.8 (version_major={maj!r} version_minor={minr!r})",
        file=sys.stderr,
    )
    sys.exit(1)
full = header.get("version_full_name", "Godot 4.8")
print(f"API header: {full} (version_major={maj} version_minor={minr})")
PY

NEW_SHA="$(sha256sum "$API_JSON" | awk '{print $1}')"
OLD_SHA=""
if [ -f "$API_STAMP" ]; then
  OLD_SHA="$(tr -d '[:space:]' < "$API_STAMP")"
fi

NEED_CLEAN=0
if [ "$NEW_SHA" != "$OLD_SHA" ]; then
  NEED_CLEAN=1
fi
if [ ! -f "$TARGET_SO" ] || [ ! -f "$SO" ]; then
  NEED_CLEAN=1
fi
if [ "$NEED_CLEAN" -eq 1 ]; then
  echo "build: API JSON changed or build/.so missing -> cleaning gdext bindings"
  cargo clean -p godot-bindings -p godot-core -p godot -p sim-gdext >/dev/null 2>&1 || true
fi

# ---- 2. Build sim-gdext against the generated 4.8 API JSON ------------------
export GODOT4_GDEXTENSION_JSON="$API_JSON"
if ! cargo build --release -p sim-gdext > "$ROOT/build/cargo_build.log" 2>&1; then
  echo "build: cargo build --release -p sim-gdext failed; tail of build/cargo_build.log:" >&2
  tail -n 60 "$ROOT/build/cargo_build.log" >&2 || true
  exit 1
fi
if [ ! -f "$TARGET_SO" ]; then
  echo "build: cargo succeeded but $TARGET_SO is missing" >&2
  exit 1
fi
printf '%s\n' "$NEW_SHA" > "$API_STAMP"
echo "build: cargo build --release -p sim-gdext OK"

# ---- 3. Stage the shared library into the Godot project ---------------------
mkdir -p "$(dirname "$SO")"
cp "$TARGET_SO" "$SO"
size="$(wc -c < "$SO" | tr -d ' ')"
echo "stage: godot/addons/sim_core/bin/libsim_gdext.so (${size} bytes) OK"
