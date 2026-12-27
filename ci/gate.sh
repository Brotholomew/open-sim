#!/usr/bin/env bash
# P0.1 validation gate for open-sim.
# Run from the repo root:  bash ci/gate.sh
# Exits 0 only when every check passes. Prints one PASS/FAIL line per check
# plus the real measured outputs (sha256, timings, render stats, PNG diffs, ...).

set -u
set -o pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || { echo "FAIL PREP cannot cd to repo root"; echo "GATE: FAIL"; exit 1; }

# ---- Pinned toolchain defaults (overridable from the environment) -----------
GODOT="${GODOT:-/srv/shared/workspaces/sim-research/spikes/engine-stack/tools/Godot_v4.8-stable_linux.x86_64}"
export RUSTUP_HOME="${RUSTUP_HOME:-/srv/shared/workspaces/sim-research/toolchain/rustup}"
export PATH="/srv/shared/workspaces/sim-research/toolchain/cargo/bin:$PATH"
export CARGO_HOME="${CARGO_HOME:-$ROOT/.cargo-home}"
export GODOT_SILENCE_ROOT_WARNING=1
mkdir -p "$CARGO_HOME"

OUT="out"
mkdir -p "$OUT"

FAILS=0
pass() { echo "PASS $1"; }
fail() { echo "FAIL $1"; FAILS=$((FAILS + 1)); }

sha() {
  sha256sum "$1" 2>/dev/null | awk '{print $1}' || true
}
now_ns() { date +%s%N; }
elapsed_s() {
  python3 -c 'import sys; print(f"{(int(sys.argv[2]) - int(sys.argv[1])) / 1e9:.3f}")' "$1" "$2"
}
le5() {
  python3 -c 'import sys; sys.exit(0 if float(sys.argv[1]) <= 5.0 else 1)' "$1"
}

# ---- PREP: build + stage via ci/build.sh, seed extension_list.cfg -----------
# Always regenerate the Godot 4.8 API JSON, build against it and stage the .so.
# Keep gate output short; full build output goes to out/build.log (cargo log is
# build/cargo_build.log).
if bash ci/build.sh > "$OUT/build.log" 2>&1; then
  build_summary="$(grep -E '^(API header|build: cargo|stage:)' "$OUT/build.log" | tr '\n' ' | ' | sed 's/ | $//' || true)"
  pass "PREP build (ran ci/build.sh; ${build_summary:-built sim-gdext + staged .so})"
else
  echo "--- tail out/build.log ---"
  tail -n 60 "$OUT/build.log" 2>/dev/null || true
  fail "PREP build (ci/build.sh failed)"
  echo "GATE: FAIL"
  exit 1
fi

# Godot 4.8 fresh --import abort workaround: see docs/build.md. Seeding
# godot/.godot/extension_list.cfg before the first --import lets the single
# import in CHECK 2 exit 0 (without it a clean import finishes the scan then
# aborts with rc=134 when the extension registers a class).
EXT_LIST="godot/.godot/extension_list.cfg"
if [ ! -f "$EXT_LIST" ]; then
  mkdir -p godot/.godot
  printf '%s\n' 'res://addons/sim_core/sim_core.gdextension' > "$EXT_LIST"
  echo "PREP: seeded $EXT_LIST (res://addons/sim_core/sim_core.gdextension) to avoid the Godot 4.8 fresh-import rc=134 abort; see docs/build.md."
else
  echo "PREP: $EXT_LIST already present."
fi

# ---- Check 1: sim-core unit tests -------------------------------------------
if cargo test -p sim-core > "$OUT/test.log" 2>&1; then
  summary="$(grep -E '^test result:' "$OUT/test.log" | tr '\n' ' ' || true)"
  [ -n "$summary" ] || summary="(no 'test result:' summary line)"
  pass "CHECK 1 sim-core tests | $summary"
else
  echo "--- tail out/test.log ---"
  tail -n 40 "$OUT/test.log" 2>/dev/null || true
  fail "CHECK 1 sim-core tests"
fi

# ---- Check 2: import + agent CLI deterministic run, both <= 5 s ------------
rm -f "$OUT/p0_1_state.json" "$OUT/city_state_run2.json"

# PREP seeded godot/.godot/extension_list.cfg, so this single --import exits 0.
t0="$(now_ns)"
"$GODOT" --headless --path godot --import > "$OUT/import.log" 2>&1
rc_import=$?
t1="$(now_ns)"
t_import="$(elapsed_s "$t0" "$t1")"

t0="$(now_ns)"
"$GODOT" --headless --path godot -- run scripts/p0_1_smoke.json dump out/p0_1_state.json > "$OUT/run1.log" 2>&1
rc_run1=$?
t1="$(now_ns)"
t_run1="$(elapsed_s "$t0" "$t1")"
sha1="$(sha "$OUT/p0_1_state.json")"

t0="$(now_ns)"
"$GODOT" --headless --path godot -- run scripts/p0_1_smoke.json dump out/city_state_run2.json > "$OUT/run2.log" 2>&1
rc_run2=$?
t1="$(now_ns)"
t_run2="$(elapsed_s "$t0" "$t1")"
sha2="$(sha "$OUT/city_state_run2.json")"

c2_ok=1
[ "$rc_import" -eq 0 ] || c2_ok=0
[ "$rc_run1" -eq 0 ] || c2_ok=0
[ "$rc_run2" -eq 0 ] || c2_ok=0
[ -n "$sha1" ] && [ "$sha1" = "$sha2" ] || c2_ok=0
le5 "$t_import" || c2_ok=0
le5 "$t_run1" || c2_ok=0
le5 "$t_run2" || c2_ok=0

echo "  import: rc=$rc_import time=${t_import}s (target <= 5.000s)"
echo "  run1:   rc=$rc_run1 time=${t_run1}s (target <= 5.000s) sha256=${sha1:-<missing>}"
echo "  run2:   rc=$rc_run2 time=${t_run2}s (target <= 5.000s) sha256=${sha2:-<missing>}"
if [ "$c2_ok" -eq 1 ]; then
  pass "CHECK 2 import + CLI smoke x2 (equal sha256, all <= 5s)"
else
  fail "CHECK 2 import + CLI smoke x2 (need rc=0, equal sha256, all <= 5s)"
fi

# ---- Check 3: canonical state dump of the smoke run -------------------------
if [ -f "$OUT/p0_1_state.json" ]; then
  if python3 - "$OUT/p0_1_state.json" <<'PY'
import json
import sys

path = sys.argv[1]

# P0.2 initial dump (coordinator contract): 18 top-level keys; new P0.2 keys
# blocks [], road_draft null, road_preset "custom".
INITIAL = (
    '{"blocks":[],"budget":"unlimited",'
    '"camera":{"distance":240.0,"pitch":55.0,"target_x":0.0,"target_z":0.0,"yaw":35.0},'
    '"date":"2026-01-01","day":0,"parcels":[],"playing":false,"projects":[],"recreations":[],'
    '"render_stats":{"draw_calls":0,"frame_p95_ms":null,"instances":0,"primitives":0},'
    '"road_draft":null,"road_preset":"custom","roads":[],"seed":1,"selection":null,'
    '"speed":1,"tool":"select","version":1}'
)
EXPECTED_KEYS = [
    "blocks", "budget", "camera", "date", "day", "parcels", "playing", "projects",
    "recreations", "render_stats", "road_draft", "road_preset", "roads", "seed",
    "selection", "speed", "tool", "version",
]


def sorted_hook(pairs):
    keys = [k for k, _ in pairs]
    if keys != sorted(keys):
        raise ValueError(f"object keys not sorted: {keys}")
    return dict(pairs)


errs = []
try:
    with open(path, "rb") as fh:
        raw = fh.read()
    data = json.loads(raw.decode("utf-8"), object_pairs_hook=sorted_hook)
except Exception as exc:  # noqa: BLE001
    print(f"  parse error: {exc}")
    sys.exit(1)

print(
    "  keys=%s" % ",".join(data.keys())
)
if list(data.keys()) != EXPECTED_KEYS:
    errs.append(f"top-level keys != expected P0.2 18 keys: {list(data.keys())}")
print(
    "  version=%r seed=%r day=%r date=%r speed=%r playing=%r tool=%r budget=%r"
    % (
        data.get("version"),
        data.get("seed"),
        data.get("day"),
        data.get("date"),
        data.get("speed"),
        data.get("playing"),
        data.get("tool"),
        data.get("budget"),
    )
)
print(
    "  arrays: roads=%r parcels=%r recreations=%r projects=%r selection=%r"
    % (
        data.get("roads"),
        data.get("parcels"),
        data.get("recreations"),
        data.get("projects"),
        data.get("selection"),
    )
)

if data.get("version") != 1:
    errs.append(f"version != 1: {data.get('version')!r}")
if data.get("seed") != 1:
    errs.append(f"seed != 1: {data.get('seed')!r}")
if type(data.get("day")) is not int or data.get("day") != 0:
    errs.append(f"day is not int 0: {data.get('day')!r}")
if data.get("date") != "2026-01-01":
    errs.append(f"date != 2026-01-01: {data.get('date')!r}")
if data.get("speed") != 1:
    errs.append(f"speed != 1: {data.get('speed')!r}")
if data.get("playing") is not False:
    errs.append(f"playing != false: {data.get('playing')!r}")
if data.get("tool") != "select":
    errs.append(f"tool != select: {data.get('tool')!r}")
if data.get("selection") is not None:
    errs.append(f"selection != null: {data.get('selection')!r}")
if data.get("budget") != "unlimited":
    errs.append(f"budget != unlimited: {data.get('budget')!r}")
for key in ("roads", "parcels", "recreations", "projects"):
    if data.get(key) != []:
        errs.append(f"{key} != []: {data.get(key)!r}")
if data.get("blocks") != []:
    errs.append(f"blocks != []: {data.get('blocks')!r}")
if data.get("road_draft") is not None:
    errs.append(f"road_draft != null: {data.get('road_draft')!r}")
if data.get("road_preset") != "custom":
    errs.append(f"road_preset != 'custom': {data.get('road_preset')!r}")
text = raw.decode("utf-8")
exact_ok = text == INITIAL
print(f"  exact initial dump byte-identical: {exact_ok}")
if not exact_ok:
    errs.append("dump bytes differ from INITIAL")

rs = data.get("render_stats")
print(f"  render_stats={rs!r}")
if not isinstance(rs, dict):
    errs.append("render_stats is not an object")
else:
    if set(rs.keys()) != {"draw_calls", "frame_p95_ms", "instances", "primitives"}:
        errs.append(f"render_stats keys wrong: {sorted(rs.keys())}")
    if type(rs.get("draw_calls")) is not int or rs.get("draw_calls") != 0:
        errs.append(f"render_stats.draw_calls != 0: {rs.get('draw_calls')!r}")
    if rs.get("frame_p95_ms") is not None:
        errs.append(f"render_stats.frame_p95_ms != null: {rs.get('frame_p95_ms')!r}")
    if type(rs.get("instances")) is not int or rs.get("instances") != 0:
        errs.append(f"render_stats.instances != 0: {rs.get('instances')!r}")
    if type(rs.get("primitives")) is not int or rs.get("primitives") != 0:
        errs.append(f"render_stats.primitives != 0: {rs.get('primitives')!r}")

if errs:
    for e in errs:
        print(f"  error: {e}")
    sys.exit(1)
PY
  then
    pass "CHECK 3 smoke dump schema (P0.2 18 keys, exact initial dump, initial values, render_stats keys)"
  else
    fail "CHECK 3 smoke dump schema (P0.2 18 keys, exact initial dump, initial values, render_stats keys)"
  fi
else
  fail "CHECK 3 smoke dump schema (out/p0_1_state.json missing)"
fi

# ---- Check 4: unknown cmd fails non-zero, prints stderr, no state change ----
# Order: dump before -> run unknown (non-zero + stderr) -> dump after (equal sha).
printf '%s\n' '[{"cmd":"nope"}]' > "$OUT/city_unknown.json"
rm -f "$OUT/city_before.json" "$OUT/city_after.json" \
  "$OUT/unknown.log" "$OUT/unknown_stdout.txt" "$OUT/unknown_stderr.txt"

"$GODOT" --headless --path godot -- dump out/city_before.json > "$OUT/unknown.log" 2>&1
rc_before=$?
"$GODOT" --headless --path godot -- run out/city_unknown.json \
  > "$OUT/unknown_stdout.txt" 2> "$OUT/unknown_stderr.txt"
rc_unknown=$?
{
  echo "--- unknown stdout ---"
  cat "$OUT/unknown_stdout.txt" 2>/dev/null || true
  echo "--- unknown stderr ---"
  cat "$OUT/unknown_stderr.txt" 2>/dev/null || true
} >> "$OUT/unknown.log"
"$GODOT" --headless --path godot -- dump out/city_after.json >> "$OUT/unknown.log" 2>&1
rc_after=$?

stderr_nonempty=0
if [ -s "$OUT/unknown_stderr.txt" ] && [ -n "$(tr -d '[:space:]' < "$OUT/unknown_stderr.txt")" ]; then
  stderr_nonempty=1
fi
stderr_msg="$(tr '\n' ' ' < "$OUT/unknown_stderr.txt" 2>/dev/null | head -c 400 || true)"
sha_before="$(sha "$OUT/city_before.json")"
sha_after="$(sha "$OUT/city_after.json")"
# Remove the temporary stdout/stderr capture files (already appended to unknown.log).
rm -f "$OUT/unknown_stdout.txt" "$OUT/unknown_stderr.txt"

echo "  before: rc=$rc_before sha256=${sha_before:-<missing>}"
echo "  unknown: rc=$rc_unknown (expect non-zero) stderr_nonempty=$stderr_nonempty"
echo "  stderr: ${stderr_msg:-<empty>}"
echo "  after:  rc=$rc_after sha256=${sha_after:-<missing>}"

if [ "$rc_before" -eq 0 ] && [ "$rc_after" -eq 0 ] \
  && [ "$rc_unknown" -ne 0 ] && [ "$stderr_nonempty" -eq 1 ] \
  && [ -n "$sha_before" ] && [ "$sha_before" = "$sha_after" ]; then
  pass "CHECK 4 unknown cmd rejected, stderr non-empty, state unchanged"
else
  fail "CHECK 4 unknown cmd rejected, stderr non-empty, state unchanged"
fi

# ---- Check 5: timeline.step advances day by exactly 1 ----------------------
printf '%s\n' '[{"cmd":"timeline.step","days":1}]' > "$OUT/city_step.json"
rm -f "$OUT/city_step_before.json" "$OUT/city_step_after.json" "$OUT/step.log"

"$GODOT" --headless --path godot -- dump out/city_step_before.json > "$OUT/step.log" 2>&1
rc_step_before=$?
"$GODOT" --headless --path godot -- run out/city_step.json dump out/city_step_after.json \
  >> "$OUT/step.log" 2>&1
rc_step_after=$?

if [ "$rc_step_before" -eq 0 ] && [ "$rc_step_after" -eq 0 ] \
  && python3 - "$OUT/city_step_before.json" "$OUT/city_step_after.json" <<'PY'
import datetime
import json
import sys

before = json.load(open(sys.argv[1], "rb"))
after = json.load(open(sys.argv[2], "rb"))
day_b = before.get("day")
day_a = after.get("day")
date_b = before.get("date")
date_a = after.get("date")
print(f"  day before={day_b!r} date={date_b!r} -> after={day_a!r} date={date_a!r}")
errs = []
if type(day_b) is not int or type(day_a) is not int:
    errs.append("day is not an int")
elif day_a != day_b + 1:
    errs.append(f"day_after ({day_a}) != day_before + 1 ({day_b})")
try:
    expect_b = datetime.date(2026, 1, 1) + datetime.timedelta(days=int(day_b))
    expect_a = datetime.date(2026, 1, 1) + datetime.timedelta(days=int(day_a))
    if date_b != expect_b.isoformat():
        errs.append(f"date_before {date_b!r} != {expect_b.isoformat()!r} (epoch 2026-01-01)")
    if date_a != expect_a.isoformat():
        errs.append(f"date_after {date_a!r} != {expect_a.isoformat()!r} (epoch 2026-01-01)")
except Exception as exc:  # noqa: BLE001
    errs.append(str(exc))
if date_a == date_b:
    errs.append("date did not change")
if errs:
    for e in errs:
        print(f"  error: {e}")
    sys.exit(1)
PY
then
  pass "CHECK 5 timeline.step +1 day (date advanced)"
else
  fail "CHECK 5 timeline.step +1 day (date advanced)"
fi

# ---- Check 6: save/load round-trip and .osim limits ------------------------
cat > "$OUT/city_save.json" <<'JSON'
[
  {"cmd": "world.set_seed", "seed": 7},
  {"cmd": "timeline.set_day", "day": 42},
  {"cmd": "camera.set", "target_x": 12.5, "target_z": -8.0, "distance": 300.0, "yaw": 80.0, "pitch": 40.0},
  {"cmd": "save", "path": "out/city.osim"}
]
JSON
cat > "$OUT/city_load.json" <<'JSON'
[
  {"cmd": "load", "path": "out/city.osim"}
]
JSON

rm -f "$OUT/city.osim" "$OUT/city_a.json" "$OUT/city_b.json"
"$GODOT" --headless --path godot -- run out/city_save.json dump out/city_a.json \
  > "$OUT/save.log" 2>&1
rc_save=$?
"$GODOT" --headless --path godot -- run out/city_load.json dump out/city_b.json \
  > "$OUT/load.log" 2>&1
rc_load=$?

sha_a="$(sha "$OUT/city_a.json")"
sha_b="$(sha "$OUT/city_b.json")"
osim_size=0
[ -f "$OUT/city.osim" ] && osim_size="$(wc -c < "$OUT/city.osim" | tr -d ' ')"
echo "  save rc=$rc_save dumpA sha256=${sha_a:-<missing>}"
echo "  load rc=$rc_load dumpB sha256=${sha_b:-<missing>}"
echo "  out/city.osim bytes=${osim_size} (limit 102400)"

if [ "$rc_save" -eq 0 ] && [ "$rc_load" -eq 0 ] \
  && [ -n "$sha_a" ] && [ "$sha_a" = "$sha_b" ] \
  && [ -f "$OUT/city.osim" ] && [ "$osim_size" -le 102400 ] \
  && python3 - "$OUT/city.osim" "$OUT/city_a.json" <<'PY'
import json
import sys


def sorted_hook(pairs):
    keys = [k for k, _ in pairs]
    if keys != sorted(keys):
        raise ValueError(f"object keys not sorted: {keys}")
    return dict(pairs)


errs = []
osim_path, dump_path = sys.argv[1], sys.argv[2]
try:
    with open(osim_path, "rb") as fh:
        osim = json.loads(fh.read().decode("utf-8"), object_pairs_hook=sorted_hook)
except Exception as exc:  # noqa: BLE001
    print(f"  error: cannot parse .osim: {exc}")
    sys.exit(1)

print(
    "  osim: format=%r version=%r state_keys=%s"
    % (osim.get("format"), osim.get("version"), ",".join(osim.get("state", {}).keys()))
)
if osim.get("format") != "osim":
    errs.append(f"format != 'osim': {osim.get('format')!r}")
if osim.get("version") != 1:
    errs.append(f"version != 1: {osim.get('version')!r}")
state = osim.get("state")
if not isinstance(state, dict):
    errs.append("state missing or not an object")
else:
    expect_state_keys = [
        "budget", "camera", "date", "day", "parcels", "playing", "projects",
        "recreations", "road_draft", "road_preset", "roads", "seed", "selection",
        "speed", "tool", "version",
    ]
    print(f"  state key count={len(state.keys())} (expect 16)")
    if list(state.keys()) != expect_state_keys:
        errs.append(f"state keys != P0.2 16 keys: {list(state.keys())}")
    if "render_stats" in state:
        errs.append("state contains render_stats")
    if "blocks" in state:
        errs.append("state contains derived blocks")
    if state.get("road_preset") != "custom":
        errs.append(f"state.road_preset != 'custom': {state.get('road_preset')!r}")
    if state.get("road_draft") is not None:
        errs.append(f"state.road_draft != null: {state.get('road_draft')!r}")
    if state.get("seed") != 7:
        errs.append(f"state.seed != 7: {state.get('seed')!r}")
    if state.get("day") != 42:
        errs.append(f"state.day != 42: {state.get('day')!r}")
    cam = state.get("camera", {})
    expect_cam = {"target_x": 12.5, "target_z": -8.0, "distance": 300.0, "yaw": 80.0, "pitch": 40.0}
    for k, v in expect_cam.items():
        if cam.get(k) != v:
            errs.append(f"state.camera.{k} != {v!r}: {cam.get(k)!r}")

try:
    dump = json.load(open(dump_path, "rb"))
except Exception as exc:  # noqa: BLE001
    errs.append(f"cannot parse dump A: {exc}")
    dump = None
if isinstance(dump, dict):
    if dump.get("seed") != 7 or dump.get("day") != 42:
        errs.append(f"dump A seed/day wrong: seed={dump.get('seed')!r} day={dump.get('day')!r}")
if errs:
    for e in errs:
        print(f"  error: {e}")
    sys.exit(1)
PY
then
  pass "CHECK 6 save/load byte-identical, .osim schema/size (P0.2 16-key state, no blocks/render_stats)"
else
  fail "CHECK 6 save/load byte-identical, .osim schema/size (P0.2 16-key state, no blocks/render_stats)"
fi

# ---- Check 7: windowed shots under xvfb; PNG dims and camera-view equality --
rm -f "$OUT/p0_1_shell.png" "$OUT/p0_1_view.png" "$OUT/shot.log" "$OUT/view.log"

xvfb-run -a -s "-screen 0 1280x720x24" "$GODOT" --path godot -- shot out/p0_1_shell.png \
  > "$OUT/shot.log" 2>&1
rc_shell=$?
xvfb-run -a -s "-screen 0 1280x720x24" "$GODOT" --path godot \
  -- run scripts/p0_1_camera.json shot out/p0_1_view.png > "$OUT/view.log" 2>&1
rc_view=$?

validate_png() {
  python3 - "$1" <<'PY'
import os
import struct
import sys

p = sys.argv[1]
errs = []
try:
    with open(p, "rb") as fh:
        b = fh.read()
except Exception as exc:  # noqa: BLE001
    print(f"  PNG {p}: cannot read: {exc}")
    sys.exit(1)
if b[:8] != b"\x89PNG\r\n\x1a\n":
    errs.append("bad PNG signature")
if len(b) < 33 or b[12:16] != b"IHDR":
    print(f"  PNG {p}: missing IHDR")
    sys.exit(1)
w, h, bd, ct = struct.unpack(">IIBB", b[16:26])
if w != 1280:
    errs.append(f"width {w} != 1280")
if h != 720:
    errs.append(f"height {h} != 720")
if bd not in (1, 2, 4, 8, 16):
    errs.append(f"invalid bit depth {bd}")
if ct not in (0, 2, 3, 4, 6):
    errs.append(f"invalid color type {ct}")
print(f"  PNG {os.path.basename(p)}: {w}x{h} bit_depth={bd} color_type={ct} bytes={len(b)}")
if errs:
    for e in errs:
        print(f"  error: {e}")
    sys.exit(1)
PY
}

png_ok=1
if [ "$rc_shell" -eq 0 ]; then
  validate_png "$OUT/p0_1_shell.png" || png_ok=0
else
  echo "  shot rc=$rc_shell (shell shot failed)"
  png_ok=0
fi
if [ "$rc_view" -eq 0 ]; then
  validate_png "$OUT/p0_1_view.png" || png_ok=0
else
  echo "  view shot rc=$rc_view (camera script shot failed)"
  png_ok=0
fi

sha_shell="$(sha "$OUT/p0_1_shell.png")"
sha_view="$(sha "$OUT/p0_1_view.png")"
echo "  shell rc=$rc_shell sha256=${sha_shell:-<missing>}"
echo "  view  rc=$rc_view sha256=${sha_view:-<missing>}"

check7_mode=""
if [ "$png_ok" -eq 1 ] && [ "$rc_shell" -eq 0 ] && [ "$rc_view" -eq 0 ] \
  && [ -n "$sha_shell" ] && [ "$sha_shell" = "$sha_view" ]; then
  check7_mode="byte-identical"
elif [ "$png_ok" -eq 1 ] && [ "$rc_shell" -eq 0 ] && [ "$rc_view" -eq 0 ] \
  && [ -n "$sha_shell" ] && [ -n "$sha_view" ] && [ "$sha_shell" != "$sha_view" ]; then
  # Bytes differ: investigate whether the only change is the status-line right
  # `cmd:` text (camera.json dispatches camera.set -> last_cmd changes). Decode
  # both PNGs with stdlib only (zlib) and check the map viewport is identical.
  if python3 - "$OUT/p0_1_shell.png" "$OUT/p0_1_view.png" <<'PY'
import struct
import sys
import zlib


def decode_png(path):
    with open(path, "rb") as fh:
        data = fh.read()
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError(f"{path}: bad PNG signature")
    pos = 8
    w = h = bd = ct = interlace = None
    idat = bytearray()
    while pos + 8 <= len(data):
        length = struct.unpack(">I", data[pos:pos + 4])[0]
        typ = data[pos + 4:pos + 8]
        chunk = data[pos + 8:pos + 8 + length]
        pos += 12 + length
        if typ == b"IHDR":
            w, h, bd, ct, _comp, _filt, interlace = struct.unpack(">IIBBBBB", chunk)
        elif typ == b"IDAT":
            idat += chunk
        elif typ == b"IEND":
            break
    if w is None or h is None:
        raise ValueError(f"{path}: missing IHDR")
    if bd != 8 or ct not in (2, 6):
        raise ValueError(f"{path}: unsupported PNG format (bit_depth={bd} color_type={ct}); need 8-bit RGB/RGBA")
    if interlace != 0:
        raise ValueError(f"{path}: interlaced PNG unsupported")
    if (w, h) != (1280, 720):
        raise ValueError(f"{path}: dimensions {w}x{h} != 1280x720")
    raw = zlib.decompress(bytes(idat))
    bpp = 4 if ct == 6 else 3
    stride = w * bpp
    if len(raw) != (stride + 1) * h:
        raise ValueError(f"{path}: decompressed size {len(raw)} != {(stride + 1) * h}")
    out = bytearray(stride * h)
    prev = bytearray(stride)
    rp = 0
    for y in range(h):
        ft = raw[rp]
        rp += 1
        row = bytearray(raw[rp:rp + stride])
        rp += stride
        if ft == 0:
            pass
        elif ft == 1:  # Sub
            for i in range(bpp, stride):
                row[i] = (row[i] + row[i - bpp]) & 0xFF
        elif ft == 2:  # Up
            for i in range(stride):
                row[i] = (row[i] + prev[i]) & 0xFF
        elif ft == 3:  # Average
            for i in range(stride):
                left = row[i - bpp] if i >= bpp else 0
                row[i] = (row[i] + ((left + prev[i]) >> 1)) & 0xFF
        elif ft == 4:  # Paeth
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                b = prev[i]
                c = prev[i - bpp] if i >= bpp else 0
                p = a + b - c
                pa = abs(p - a)
                pb = abs(p - b)
                pc = abs(p - c)
                if pa <= pb and pa <= pc:
                    pr = a
                elif pb <= pc:
                    pr = b
                else:
                    pr = c
                row[i] = (row[i] + pr) & 0xFF
        else:
            raise ValueError(f"{path}: invalid PNG filter {ft} on row {y}")
        out[y * stride:(y + 1) * stride] = row
        prev = row
    return w, h, bpp, out


try:
    w1, h1, bpp1, img1 = decode_png(sys.argv[1])
    w2, h2, bpp2, img2 = decode_png(sys.argv[2])
except Exception as exc:  # noqa: BLE001
    print(f"  pixel-diff decode error: {exc}")
    sys.exit(2)
if bpp1 != bpp2:
    print(f"  pixel-diff decode error: color formats differ (bpp {bpp1} vs {bpp2})")
    sys.exit(2)

w, h = w1, h1
stride = w * bpp1
diffs = 0
map_diffs = 0
min_x, max_x = w, -1
min_y, max_y = h, -1
for y in range(h):
    ro = y * stride
    row_a = img1[ro:ro + stride]
    row_b = img2[ro:ro + stride]
    if row_a == row_b:
        continue
    for x in range(w):
        off = x * bpp1
        if row_a[off:off + bpp1] != row_b[off:off + bpp1]:
            diffs += 1
            if x < min_x:
                min_x = x
            if x > max_x:
                max_x = x
            if y < min_y:
                min_y = y
            if y > max_y:
                max_y = y
            if 56 <= x < 960 and 44 <= y < 612:
                map_diffs += 1

print(f"  pixel-diff: {diffs} differing pixels")
if diffs > 0:
    print(f"  pixel-diff bbox: x {min_x}..{max_x} y {min_y}..{max_y}")
print(f"  pixel-diff map viewport (56<=x<960, 44<=y<612) diffs={map_diffs}")

errs = []
if diffs <= 0:
    errs.append("PNG bytes differ but no differing pixels decoded")
if map_diffs != 0:
    errs.append(f"map viewport changed: {map_diffs} differing pixels")
if diffs > 0 and (min_y < 692 or min_x < 1100):
    errs.append(
        f"differences outside the status-line right cmd area (need y>=692 and x>=1100): bbox x {min_x}..{max_x} y {min_y}..{max_y}"
    )
if errs:
    for e in errs:
        print(f"  pixel-diff error: {e}")
    sys.exit(1)

print(
    "  pixel-diff explanation: only the status-line right `cmd:` text differs "
    "(`cmd: select` in p0_1_shell.png vs `cmd: camera.set` in p0_1_view.png); "
    "the map viewport is identical (0 diff pixels) - same map view, required "
    "last_cmd update from camera.json dispatching camera.set."
)
PY
  then
    check7_mode="status-line-cmd-only"
  fi
fi

if [ -n "$check7_mode" ]; then
  pass "CHECK 7 PNG 1280x720 and camera script view matches plain shot ($check7_mode)"
else
  echo "  note: shell and view PNG bytes differ and the pixel diff is not limited to the"
  echo "        status-line right cmd text (or a shot/PNG check failed). Investigate camera state"
  echo "        sync / render determinism before weakening this check."
  fail "CHECK 7 PNG 1280x720 and camera script view matches plain shot"
fi

# ---- Check 8: render.measure under xvfb (draw calls, p95, instances) --------
printf '%s\n' '[{"cmd":"render.measure","frames":30}]' > "$OUT/city_measure.json"
rm -f "$OUT/city_measure_state.json" "$OUT/measure.log"
xvfb-run -a -s "-screen 0 1280x720x24" "$GODOT" --path godot \
  -- run out/city_measure.json dump out/city_measure_state.json > "$OUT/measure.log" 2>&1
rc_measure=$?
echo "  measure rc=$rc_measure"

if [ "$rc_measure" -eq 0 ] && [ -f "$OUT/city_measure_state.json" ] \
  && python3 - "$OUT/city_measure_state.json" <<'PY'
import json
import sys

state = json.load(open(sys.argv[1], "rb"))
rs = state.get("render_stats")
print(f"  render_stats={rs!r}")
errs = []
if not isinstance(rs, dict):
    errs.append("render_stats is not an object")
else:
    dc = rs.get("draw_calls")
    p95 = rs.get("frame_p95_ms")
    prim = rs.get("primitives")
    inst = rs.get("instances")
    if type(dc) is not int or not (0 < dc <= 50):
        errs.append(f"draw_calls must be int in (0, 50]: {dc!r}")
    if isinstance(p95, bool) or not isinstance(p95, (int, float)) or not (p95 > 0):
        errs.append(f"frame_p95_ms must be a recorded number > 0: {p95!r}")
    if type(prim) is not int or prim < 0:
        errs.append(f"primitives must be an int >= 0: {prim!r}")
    if type(inst) is not int or inst != 4096:
        errs.append(f"instances must be int 4096: {inst!r}")
if errs:
    for e in errs:
        print(f"  error: {e}")
    sys.exit(1)
PY
then
  pass "CHECK 8 render.measure (draw_calls <= 50, frame_p95_ms recorded, instances 4096)"
else
  fail "CHECK 8 render.measure (draw_calls <= 50, frame_p95_ms recorded, instances 4096)"
fi

# ---- Check 9: input self-test (windowed, synthesized InputEvents) ----------
rm -f "$OUT/p0_1_input_selftest.json" "$OUT/input_selftest.log"
xvfb-run -a -s "-screen 0 1280x720x24" "$GODOT" --path godot \
  -- input.selftest out/p0_1_input_selftest.json > "$OUT/input_selftest.log" 2>&1
rc_input=$?
echo "  input.selftest rc=$rc_input"

if [ "$rc_input" -ne 0 ]; then
  echo "--- tail out/input_selftest.log ---"
  tail -n 30 "$OUT/input_selftest.log" 2>/dev/null || true
fi

if [ "$rc_input" -eq 0 ] && [ -f "$OUT/p0_1_input_selftest.json" ] \
  && python3 - "$OUT/p0_1_input_selftest.json" <<'PY'
import json
import sys

REQUIRED = [
    "rmb_orbit",
    "mmb_pan",
    "wheel_zoom",
    "tool_keys",
    "space_play_pause",
    "esc_select_clear",
    "esc_cancels_draft",
    "home_default_camera",
]
DEFAULTS = {
    "target_x": 0.0,
    "target_z": 0.0,
    "distance": 240.0,
    "yaw": 35.0,
    "pitch": 55.0,
}


def cam_matches(cam):
    if not isinstance(cam, dict):
        return False
    for key, want in DEFAULTS.items():
        if key not in cam:
            return False
        val = cam.get(key)
        if isinstance(val, bool) or not isinstance(val, (int, float)):
            return False
        if abs(float(val) - want) > 1e-4:
            return False
    return True


def cam_str(cam):
    if not isinstance(cam, dict):
        return repr(cam)
    return "{" + ",".join(f"{k}={cam.get(k)!r}" for k in sorted(DEFAULTS)) + "}"


errs = []
try:
    with open(sys.argv[1], "rb") as fh:
        data = json.load(fh)
except Exception as exc:  # noqa: BLE001
    print(f"  evidence parse error: {exc}")
    sys.exit(1)
if not isinstance(data, dict):
    print("  evidence root is not an object")
    sys.exit(1)

if data.get("ok") is not True:
    errs.append(f"ok != true: {data.get('ok')!r}")

for key in ("before", "after", "before_dump", "after_dump"):
    if not isinstance(data.get(key), dict):
        errs.append(f"{key} missing or not an object: {data.get(key)!r}")

checks = data.get("checks")
check_names = []
mutating_checks = []
if not isinstance(checks, list) or not checks:
    errs.append(f"checks must be a non-empty array: {checks!r}")
else:
    for idx, item in enumerate(checks):
        if not isinstance(item, dict):
            errs.append(f"checks[{idx}] is not an object")
            continue
        name = item.get("name")
        passed = item.get("pass")
        if not isinstance(name, str) or not name:
            errs.append(f"checks[{idx}].name missing/not a string: {name!r}")
            continue
        check_names.append(name)
        if passed is not True:
            errs.append(f"check {name!r} pass != true: {passed!r}")
        for field in ("expected", "actual"):
            if field not in item:
                errs.append(f"check {name!r} missing {field!r}")
        # Informational: did the check's actual change a default camera/tool/playing state?
        actual = item.get("actual")
        if isinstance(actual, dict):
            cam = actual.get("camera")
            if isinstance(cam, dict) and not cam_matches(cam):
                mutating_checks.append(name)
            elif actual.get("tool") not in (None, "select"):
                mutating_checks.append(name)
            elif actual.get("playing") is True:
                mutating_checks.append(name)
    missing = [n for n in REQUIRED if n not in check_names]
    if missing:
        errs.append(f"missing required check names: {', '.join(missing)}")

after = data.get("after") if isinstance(data.get("after"), dict) else None
before = data.get("before") if isinstance(data.get("before"), dict) else None
bd = data.get("before_dump") if isinstance(data.get("before_dump"), dict) else None
ad = data.get("after_dump") if isinstance(data.get("after_dump"), dict) else None

if before is not None:
    if before.get("tool") != "select":
        errs.append(f"before.tool != 'select': {before.get('tool')!r}")
    if before.get("playing") is not False:
        errs.append(f"before.playing is not false: {before.get('playing')!r}")
    if not cam_matches(before.get("camera")):
        errs.append(f"before.camera != defaults: {cam_str(before.get('camera'))}")
if after is not None:
    if after.get("tool") != "select":
        errs.append(f"after.tool != 'select': {after.get('tool')!r}")
    if after.get("playing") is not False:
        errs.append(f"after.playing is not false: {after.get('playing')!r}")
    if not cam_matches(after.get("camera")):
        errs.append(f"after.camera != defaults: {cam_str(after.get('camera'))}")
if bd is not None:
    if bd.get("seed") != 1 or isinstance(bd.get("seed"), bool):
        errs.append(f"before_dump.seed != 1: {bd.get('seed')!r}")
    if bd.get("day") != 0 or isinstance(bd.get("day"), bool):
        errs.append(f"before_dump.day != 0: {bd.get('day')!r}")
    if not cam_matches(bd.get("camera")):
        errs.append(f"before_dump.camera != defaults: {cam_str(bd.get('camera'))}")
if ad is not None:
    if ad.get("seed") != 1 or isinstance(ad.get("seed"), bool):
        errs.append(f"after_dump.seed != 1: {ad.get('seed')!r}")
    if ad.get("day") != 0 or isinstance(ad.get("day"), bool):
        errs.append(f"after_dump.day != 0: {ad.get('day')!r}")
    if not cam_matches(ad.get("camera")):
        errs.append(f"after_dump.camera != defaults: {cam_str(ad.get('camera'))}")

print(f"  input selftest checks ({len(check_names)}): {', '.join(check_names)}")
if mutating_checks:
    print(f"  checks with non-default actual state: {', '.join(mutating_checks)}")
if before is not None:
    print(
        "  before: tool=%r playing=%r camera=%s"
        % (before.get("tool"), before.get("playing"), cam_str(before.get("camera")))
    )
if after is not None:
    print(
        "  after:  tool=%r playing=%r camera=%s"
        % (after.get("tool"), after.get("playing"), cam_str(after.get("camera")))
    )
if bd is not None and ad is not None:
    print(
        "  dumps: before seed=%r day=%r camera=%s; after seed=%r day=%r camera=%s"
        % (
            bd.get("seed"),
            bd.get("day"),
            "defaults" if cam_matches(bd.get("camera")) else cam_str(bd.get("camera")),
            ad.get("seed"),
            ad.get("day"),
            "defaults" if cam_matches(ad.get("camera")) else cam_str(ad.get("camera")),
        )
    )
if errs:
    for e in errs:
        print(f"  error: {e}")
    sys.exit(1)
PY
then
  pass "CHECK 9 input selftest (windowed InputEvents, all required checks pass, resets to select/paused/default camera)"
else
  fail "CHECK 9 input selftest (windowed InputEvents, all required checks pass, resets to select/paused/default camera)"
fi

# ============================================================================
# P0.2 checks (lane-level road builder, blocks, forecast, evidence)
# ============================================================================

# ---- P0.2 demo evidence dump (committed: out/p0_2_state.json) ---------------
rm -f "$OUT/p0_2_state.json" "$OUT/demo.log"
"$GODOT" --headless --path godot -- run scripts/p0_2_demo.json dump out/p0_2_state.json \
  > "$OUT/demo.log" 2>&1
rc_demo=$?
sha_demo="$(sha "$OUT/p0_2_state.json")"
echo "  P0.2 demo: rc=$rc_demo sha256=${sha_demo:-<missing>} (out/p0_2_state.json)"

# ---- Check 11: road preset/draft/finish/cancel + project.create/list/forecast
cat > "$OUT/city_11_bad_preset.json" <<'JSON'
[{"cmd":"road.preset","preset":"bogus"}]
JSON
cat > "$OUT/city_11_draft.json" <<'JSON'
[
  {"cmd":"project.create","name":"Riverside first block"},
  {"cmd":"road.preset","preset":"custom"},
  {"cmd":"road.place","point":[0.0,0.0]},
  {"cmd":"road.place","point":[50.0,0.0]}
]
JSON
cat > "$OUT/city_11_finish.json" <<'JSON'
[
  {"cmd":"project.create","name":"Riverside first block"},
  {"cmd":"road.preset","preset":"custom"},
  {"cmd":"road.place","point":[0.0,0.0]},
  {"cmd":"road.place","point":[50.0,0.0]},
  {"cmd":"road.finish"}
]
JSON
cat > "$OUT/city_11_cancel.json" <<'JSON'
[
  {"cmd":"project.create","name":"Riverside first block"},
  {"cmd":"road.preset","preset":"custom"},
  {"cmd":"road.place","point":[0.0,0.0]},
  {"cmd":"road.place","point":[50.0,0.0]},
  {"cmd":"road.cancel"}
]
JSON
cat > "$OUT/city_11_proj.json" <<'JSON'
[
  {"cmd":"project.create","name":"Alpha"},
  {"cmd":"project.create"},
  {"cmd":"road.preset","preset":"custom"},
  {"cmd":"road.place","points":[[0.0,10.0],[50.0,10.0]]},
  {"cmd":"road.place","points":[[0.0,20.0],[50.0,20.0]],"project_id":"p1"},
  {"cmd":"project.list"},
  {"cmd":"project.forecast","id":"p1"},
  {"cmd":"project.forecast"}
]
JSON
cat > "$OUT/city_11_proj_unknown.json" <<'JSON'
[
  {"cmd":"project.create","name":"Alpha"},
  {"cmd":"road.preset","preset":"custom"},
  {"cmd":"road.place","points":[[0.0,10.0],[50.0,10.0]],"project_id":"p9"}
]
JSON

: > "$OUT/check11.log"
"$GODOT" --headless --path godot -- run out/city_11_bad_preset.json \
  > "$OUT/city_11_tmp.txt" 2>&1
rc_11_bad=$?
err_11_bad="$(tr '\n' ' ' < "$OUT/city_11_tmp.txt" 2>/dev/null || true)"
cat "$OUT/city_11_tmp.txt" >> "$OUT/check11.log" 2>/dev/null || true
"$GODOT" --headless --path godot -- run out/city_11_draft.json dump out/city_11_draft_dump.json >> "$OUT/check11.log" 2>&1
rc_11_draft=$?
"$GODOT" --headless --path godot -- run out/city_11_finish.json dump out/city_11_finish_dump.json >> "$OUT/check11.log" 2>&1
rc_11_finish=$?
"$GODOT" --headless --path godot -- run out/city_11_cancel.json dump out/city_11_cancel_dump.json >> "$OUT/check11.log" 2>&1
rc_11_cancel=$?
"$GODOT" --headless --path godot -- run out/city_11_proj.json dump out/city_11_proj_dump.json >> "$OUT/check11.log" 2>&1
rc_11_proj=$?
"$GODOT" --headless --path godot -- run out/city_11_proj_unknown.json \
  > "$OUT/city_11_tmp.txt" 2>&1
rc_11_punk=$?
err_11_punk="$(tr '\n' ' ' < "$OUT/city_11_tmp.txt" 2>/dev/null || true)"
cat "$OUT/city_11_tmp.txt" >> "$OUT/check11.log" 2>/dev/null || true
rm -f "$OUT/city_11_tmp.txt"

c11_out=""
c11_rc=1
if [ "$rc_11_bad" -ne 0 ] && grep -Fq invalid_preset <<< "$err_11_bad" \
  && [ "$rc_11_punk" -ne 0 ] && grep -Fq project_not_found <<< "$err_11_punk" \
  && [ "$rc_11_draft" -eq 0 ] && [ "$rc_11_finish" -eq 0 ] \
  && [ "$rc_11_cancel" -eq 0 ] && [ "$rc_11_proj" -eq 0 ]; then
  c11_out="$(python3 - "$OUT/city_11_draft_dump.json" "$OUT/city_11_finish_dump.json" \
    "$OUT/city_11_cancel_dump.json" "$OUT/city_11_proj_dump.json" <<'PY'
import json
import sys

draft = json.load(open(sys.argv[1], "rb"))
fin = json.load(open(sys.argv[2], "rb"))
cancel = json.load(open(sys.argv[3], "rb"))
proj = json.load(open(sys.argv[4], "rb"))
errs = []
IMPACT_KEYS = {"bike_lanes", "car_lanes", "mixed_lanes", "pedestrian_lanes",
               "sidewalk_m", "speed_kmh", "throughput", "transit_lanes", "trees"}
PROJECT_KEYS = {"forecast", "id", "name", "road_ids", "state"}
ZERO_IMPACT = {"bike_lanes": 0, "car_lanes": 0, "mixed_lanes": 0, "pedestrian_lanes": 0,
               "sidewalk_m": 0.0, "speed_kmh": 0, "throughput": 0, "transit_lanes": 0, "trees": 0}


def forecast_ok(f, label):
    if not isinstance(f, dict) or set(f.keys()) != {"cost", "duration_days", "impact"}:
        errs.append(f"{label}: forecast keys wrong: {sorted(f.keys()) if isinstance(f, dict) else f!r}")
        return False
    if type(f.get("cost")) is not int or type(f.get("duration_days")) is not int:
        errs.append(f"{label}: cost/duration_days not ints: {f.get('cost')!r}/{f.get('duration_days')!r}")
        return False
    imp = f.get("impact")
    if not isinstance(imp, dict) or set(imp.keys()) != IMPACT_KEYS:
        errs.append(f"{label}: impact keys wrong: {sorted(imp.keys()) if isinstance(imp, dict) else imp!r}")
        return False
    return True


def project_shape(p, label):
    if not isinstance(p, dict):
        errs.append(f"{label}: project not object")
        return
    if set(p.keys()) != PROJECT_KEYS:
        errs.append(f"{label}: project keys wrong: {sorted(p.keys())}")
    if p.get("state") != "draft":
        errs.append(f"{label}: state != 'draft': {p.get('state')!r}")
    forecast_ok(p.get("forecast"), label + ".forecast")


# draft (two point clicks)
if draft.get("roads") != []:
    errs.append(f"draft: roads not empty: {draft.get('roads')!r}")
if draft.get("road_draft") != {"points": [[0.0, 0.0], [50.0, 0.0]]}:
    errs.append(f"draft: road_draft wrong: {draft.get('road_draft')!r}")
if draft.get("road_preset") != "custom":
    errs.append(f"draft: road_preset wrong: {draft.get('road_preset')!r}")
dp = draft.get("projects") or []
if len(dp) != 1:
    errs.append(f"draft: projects len != 1: {len(dp)}")
else:
    project_shape(dp[0], "draft p1")
    if dp[0].get("id") != "p1" or dp[0].get("name") != "Riverside first block" or dp[0].get("road_ids") != []:
        errs.append(f"draft p1 fields wrong: {dp[0]!r}")
    f0 = dp[0].get("forecast", {})
    if f0.get("cost") != 0 or f0.get("duration_days") != 0 or f0.get("impact") != ZERO_IMPACT:
        errs.append(f"draft p1 empty forecast wrong: {f0!r}")
    elif type(f0["impact"].get("sidewalk_m")) is not float:
        errs.append(f"draft p1 empty forecast sidewalk_m not float: {f0['impact'].get('sidewalk_m')!r}")

# road.finish commits the draft
if fin.get("road_draft") is not None:
    errs.append(f"finish: road_draft not cleared: {fin.get('road_draft')!r}")
froads = fin.get("roads") or []
if len(froads) != 1:
    errs.append(f"finish: roads len != 1: {len(froads)}")
else:
    r = froads[0]
    if r.get("id") != "r1":
        errs.append(f"finish: road id != r1: {r.get('id')!r}")
    if r.get("geometry") != {"kind": "polyline", "points": [[0.0, 0.0], [50.0, 0.0]]}:
        errs.append(f"finish: geometry wrong: {r.get('geometry')!r}")
    if r.get("project_id") != "p1":
        errs.append(f"finish: project_id != p1: {r.get('project_id')!r}")
    if r.get("width_m") != 17.5 or r.get("level") != "medium" or r.get("material") != "asphalt":
        errs.append(f"finish: preset defaults wrong: width={r.get('width_m')!r} level={r.get('level')!r} material={r.get('material')!r}")
    if r.get("sidewalk_m") != 2.5 or r.get("reserve_m") != 3.0:
        errs.append(f"finish: sidewalk/reserve wrong: {r.get('sidewalk_m')!r}/{r.get('reserve_m')!r}")
    trees = r.get("trees") or {}
    if trees.get("enabled") is not True or trees.get("spacing_m") != 8.0:
        errs.append(f"finish: trees wrong: {trees!r}")
    if trees.get("count") != 12:
        errs.append(f"finish: trees.count != floor(2*50/8)=12: {trees.get('count')!r}")
    want_lanes = [
        {"count": 1, "dir": "fwd", "id": "r1-l1", "type": "car"},
        {"count": 1, "dir": "bwd", "id": "r1-l2", "type": "car"},
    ]
    if r.get("lanes") != want_lanes:
        errs.append(f"finish: custom preset lanes wrong: {r.get('lanes')!r}")
    forecast_ok(r.get("forecast"), "finish r1")
    fp = fin.get("projects") or []
    if len(fp) != 1:
        errs.append(f"finish: projects len != 1: {len(fp)}")
    else:
        p = fp[0]
        project_shape(p, "finish p1")
        if p.get("road_ids") != ["r1"]:
            errs.append(f"finish: p1.road_ids != ['r1']: {p.get('road_ids')!r}")
        if p.get("forecast") != r.get("forecast"):
            errs.append(f"finish: p1.forecast != r1.forecast: {p.get('forecast')!r} vs {r.get('forecast')!r}")

# road.cancel discards the draft
if cancel.get("roads") != []:
    errs.append(f"cancel: roads not empty: {cancel.get('roads')!r}")
if cancel.get("road_draft") is not None:
    errs.append(f"cancel: road_draft != null: {cancel.get('road_draft')!r}")
cp = cancel.get("projects") or []
if len(cp) != 1 or cp[0].get("road_ids") != []:
    errs.append(f"cancel: project road_ids wrong: {cp!r}")

# project.create/list/forecast + newest-project attach + explicit project_id
pp = proj.get("projects") or []
if len(pp) != 2:
    errs.append(f"proj: projects len != 2: {len(pp)}")
else:
    p1, p2 = pp[0], pp[1]
    for p, label in ((p1, "proj p1"), (p2, "proj p2")):
        project_shape(p, label)
    if p1.get("id") != "p1" or p1.get("name") != "Alpha":
        errs.append(f"proj p1 wrong: id={p1.get('id')!r} name={p1.get('name')!r}")
    if p2.get("id") != "p2" or p2.get("name") != "project":
        errs.append(f"proj p2 wrong: id={p2.get('id')!r} name={p2.get('name')!r}")
    pr = proj.get("roads") or []
    if len(pr) != 2:
        errs.append(f"proj: roads len != 2: {len(pr)}")
    else:
        r1, r2 = pr[0], pr[1]
        if r1.get("id") != "r1" or r1.get("project_id") != "p2":
            errs.append(f"proj: newest-project attach failed on r1: {r1.get('id')!r}/{r1.get('project_id')!r}")
        if r2.get("id") != "r2" or r2.get("project_id") != "p1":
            errs.append(f"proj: explicit project_id failed on r2: {r2.get('id')!r}/{r2.get('project_id')!r}")
        if p2.get("road_ids") != ["r1"] or p1.get("road_ids") != ["r2"]:
            errs.append(f"proj: project road_ids wrong: p1={p1.get('road_ids')!r} p2={p2.get('road_ids')!r}")
        if p2.get("forecast") != r1.get("forecast"):
            errs.append(f"proj: p2.forecast != r1.forecast: {p2.get('forecast')!r} vs {r1.get('forecast')!r}")
        if p1.get("forecast") != r2.get("forecast"):
            errs.append(f"proj: p1.forecast != r2.forecast: {p1.get('forecast')!r} vs {r2.get('forecast')!r}")

if errs:
    for e in errs:
        print(f"  error: {e}")
    sys.exit(1)

r0 = froads[0]
fm = r0.get("forecast", {})
p_names = [p.get("name") for p in pp]
print(f"  draft: roads=0 draft_points={len((draft.get('road_draft') or {}).get('points', []))}; "
      f"finish: r1 width={r0.get('width_m')} lanes={len(r0.get('lanes', []))} trees={((r0.get('trees') or {}).get('count'))}; "
      f"cancel: roads=0 draft=null; project names={p_names}")
print(f"SUMMARY draft/finish/cancel ok; p1/p2 projects ok; attach r1->p2 r2->p1; r1 cost={fm.get('cost')} days={fm.get('duration_days')}")
PY
)"
  c11_rc=$?
fi
[ -n "$c11_out" ] && printf '%s\n' "$c11_out"
if [ "$c11_rc" -eq 0 ]; then
  c11_sum="$(printf '%s\n' "$c11_out" | tail -n 1)"
  pass "CHECK 11 road preset/draft/finish/cancel + project basics | ${c11_sum#SUMMARY }"
else
  fail "CHECK 11 road preset/draft/finish/cancel + project basics (bad_preset rc=$rc_11_bad, unknown project rc=$rc_11_punk, draft=$rc_11_draft finish=$rc_11_finish cancel=$rc_11_cancel proj=$rc_11_proj)"
fi

# ---- Check 12: road schema + width formula ---------------------------------
cat > "$OUT/city_12_a.json" <<'JSON'
[
  {"cmd": "road.preset", "preset": "custom"},
  {"cmd": "road.place", "points": [[0.0, 0.0], [50.0, 0.0]]}
]
JSON
cat > "$OUT/city_12_b.json" <<'JSON'
[
  {"cmd": "road.preset", "preset": "custom"},
  {"cmd": "road.place", "points": [[0.0, 0.0], [50.0, 0.0]]},
  {"cmd": "road.set_lanes", "id": "r1", "lanes": [{"dir": "fwd", "type": "car", "count": 2}, {"dir": "bwd", "type": "car", "count": 2}]}
]
JSON
cat > "$OUT/city_12_c.json" <<'JSON'
[
  {"cmd": "road.preset", "preset": "street_2"},
  {"cmd": "road.place", "arc": {"center": [1.0, 2.0], "radius": 10.0, "start_deg": 0.0, "sweep_deg": 90.0}}
]
JSON

: > "$OUT/width.log"
"$GODOT" --headless --path godot -- run out/city_12_a.json dump out/city_12_a_dump.json >> "$OUT/width.log" 2>&1
rc_12_a=$?
"$GODOT" --headless --path godot -- run out/city_12_b.json dump out/city_12_b_dump.json >> "$OUT/width.log" 2>&1
rc_12_b=$?
"$GODOT" --headless --path godot -- run out/city_12_c.json dump out/city_12_c_dump.json >> "$OUT/width.log" 2>&1
rc_12_c=$?

c12_out=""
c12_rc=1
if [ "$rc_12_a" -eq 0 ] && [ "$rc_12_b" -eq 0 ] && [ "$rc_12_c" -eq 0 ] && [ -f "$OUT/p0_2_state.json" ]; then
  c12_out="$(python3 - "$OUT/city_12_a_dump.json" "$OUT/city_12_b_dump.json" \
    "$OUT/city_12_c_dump.json" "$OUT/p0_2_state.json" <<'PY'
import json
import math
import sys

a, b, c, demo = (json.load(open(p, "rb")) for p in sys.argv[1:5])
errs = []
IMPACT_KEYS = {"bike_lanes", "car_lanes", "mixed_lanes", "pedestrian_lanes",
               "sidewalk_m", "speed_kmh", "throughput", "transit_lanes", "trees"}
ROAD_KEYS = {"forecast", "geometry", "id", "lanes", "level", "material",
             "project_id", "reserve_m", "sidewalk_m", "trees", "width_m"}
LANE_KEYS = {"count", "dir", "id", "type"}
LANE_WIDTH = {"car": 3.25, "transit": 3.5, "bike": 1.8, "pedestrian": 2.0, "mixed": 4.0}


def round3(x):
    return math.floor(x * 1000.0 + 0.5) / 1000.0


def check_road(r, label):
    if not isinstance(r, dict):
        errs.append(f"{label}: road not object")
        return
    if set(r.keys()) != ROAD_KEYS:
        errs.append(f"{label}: road keys != 11 expected: {sorted(r.keys())}")
    f = r.get("forecast")
    if not isinstance(f, dict) or set(f.keys()) != {"cost", "duration_days", "impact"}:
        errs.append(f"{label}: forecast keys wrong: {sorted(f.keys()) if isinstance(f, dict) else f!r}")
    else:
        if type(f.get("cost")) is not int:
            errs.append(f"{label}: forecast.cost not int: {f.get('cost')!r}")
        if type(f.get("duration_days")) is not int:
            errs.append(f"{label}: forecast.duration_days not int: {f.get('duration_days')!r}")
        imp = f.get("impact")
        if not isinstance(imp, dict) or set(imp.keys()) != IMPACT_KEYS:
            errs.append(f"{label}: impact keys != 9 expected: {sorted(imp.keys()) if isinstance(imp, dict) else imp!r}")
    lanes = r.get("lanes")
    if not isinstance(lanes, list):
        errs.append(f"{label}: lanes not list")
    else:
        for i, ln in enumerate(lanes):
            if not isinstance(ln, dict) or set(ln.keys()) != LANE_KEYS:
                errs.append(f"{label}: lanes[{i}] keys wrong: {sorted(ln.keys()) if isinstance(ln, dict) else ln!r}")
    trees = r.get("trees")
    if not isinstance(trees, dict) or set(trees.keys()) != {"count", "enabled", "spacing_m"}:
        errs.append(f"{label}: trees keys wrong: {sorted(trees.keys()) if isinstance(trees, dict) else trees!r}")


ra = a.get("roads") or []
rb = b.get("roads") or []
rc = c.get("roads") or []
if len(ra) != 1:
    errs.append(f"A: roads len != 1: {len(ra)}")
if len(rb) != 1:
    errs.append(f"B: roads len != 1: {len(rb)}")
if len(rc) != 1:
    errs.append(f"C: roads len != 1: {len(rc)}")
width_a = width_b = width_c = None
if len(ra) == 1:
    r = ra[0]
    check_road(r, "A r1")
    width_a = r.get("width_m")
    if r.get("geometry") != {"kind": "polyline", "points": [[0.0, 0.0], [50.0, 0.0]]}:
        errs.append(f"A: polyline geometry not echoed: {r.get('geometry')!r}")
    want = [
        {"count": 1, "dir": "fwd", "id": "r1-l1", "type": "car"},
        {"count": 1, "dir": "bwd", "id": "r1-l2", "type": "car"},
    ]
    if r.get("lanes") != want:
        errs.append(f"A: lanes wrong: {r.get('lanes')!r}")
    if r.get("project_id") is not None:
        errs.append(f"A: project_id not null: {r.get('project_id')!r}")
    if r.get("trees") != {"count": 12, "enabled": True, "spacing_m": 8.0}:
        errs.append(f"A: trees wrong: {r.get('trees')!r}")
if len(rb) == 1:
    r = rb[0]
    check_road(r, "B r1")
    width_b = r.get("width_m")
    want = [
        {"count": 2, "dir": "fwd", "id": "r1-l1", "type": "car"},
        {"count": 2, "dir": "bwd", "id": "r1-l2", "type": "car"},
    ]
    if r.get("lanes") != want:
        errs.append(f"B: set_lanes result wrong: {r.get('lanes')!r}")
if len(rc) == 1:
    r = rc[0]
    check_road(r, "C r1")
    width_c = r.get("width_m")
    want_geom = {"kind": "arc", "center": [1.0, 2.0], "radius": 10.0, "start_deg": 0.0, "sweep_deg": 90.0}
    if r.get("geometry") != want_geom:
        errs.append(f"C: arc geometry not echoed: {r.get('geometry')!r}")
if width_a != 17.5:
    errs.append(f"width_A != 17.5: {width_a!r}")
if width_b != 24.0:
    errs.append(f"width_B != 24.0: {width_b!r}")
delta = None if (width_a is None or width_b is None) else round(width_b - width_a, 9)
if delta != 6.5:
    errs.append(f"width_B - width_A != 6.5: {delta!r}")
if width_c != 17.5:
    errs.append(f"width_C (street_2 arc) != 17.5: {width_c!r}")

# General width formula on every demo road.
demo_roads = demo.get("roads") or []
demo_widths = {}
for r in demo_roads:
    lane_sum = sum(int(l["count"]) * LANE_WIDTH[l["type"]] for l in r.get("lanes", []))
    expect = round3(lane_sum + 2 * float(r.get("sidewalk_m", 0.0)) + 2 * float(r.get("reserve_m", 0.0)))
    wm = r.get("width_m")
    demo_widths[r.get("id")] = (wm, expect)
    if not isinstance(wm, (int, float)) or isinstance(wm, bool) or abs(wm - expect) > 1e-9:
        errs.append(f"demo {r.get('id')}: width_m {wm!r} != formula {expect!r}")
if len(demo_roads) != 4:
    errs.append(f"demo roads len != 4: {len(demo_roads)}")
for rid in ("r1", "r2"):
    if demo_widths.get(rid, (None,))[0] != 27.6:
        errs.append(f"demo arterial {rid} width != 27.6: {demo_widths.get(rid)!r}")
for rid in ("r3", "r4"):
    if demo_widths.get(rid, (None,))[0] != 17.5:
        errs.append(f"demo side street {rid} width != 17.5: {demo_widths.get(rid)!r}")

if errs:
    for e in errs:
        print(f"  error: {e}")
    sys.exit(1)
dw = ", ".join(f"{rid}={v[0]}/{v[1]}" for rid, v in demo_widths.items())
print(f"  widths: A={width_a} B={width_b} delta={delta} (2 x 3.25 = 6.5); C_arc_street2={width_c}")
print(f"  demo widths (dump/formula): {dw}; r1,r2 arterial=27.6 r3,r4 side=17.5")
print(f"SUMMARY width_A={width_a} width_B={width_b} delta={delta} demo_arterial=27.6 demo_side=17.5")
PY
)"
  c12_rc=$?
fi
[ -n "$c12_out" ] && printf '%s\n' "$c12_out"
if [ "$c12_rc" -eq 0 ]; then
  c12_sum="$(printf '%s\n' "$c12_out" | tail -n 1)"
  pass "CHECK 12 road schema + width formula | ${c12_sum#SUMMARY }"
else
  fail "CHECK 12 road schema + width formula (rc A=$rc_12_a B=$rc_12_b C=$rc_12_c)"
fi

# ---- Check 13: every invalid config error, state unchanged; shared lane ids --
python3 - "$OUT" <<'PY'
import json
import os
import sys

out = sys.argv[1]
BASE = [
    {"cmd": "project.create", "name": "errbase"},
    {"cmd": "road.preset", "preset": "custom"},
    {"cmd": "road.place", "points": [[0.0, 0.0], [100.0, 0.0]]},
]


def place(pts, **kw):
    d = {"cmd": "road.place", "points": pts}
    d.update(kw)
    return d


def set_lanes(lanes, **kw):
    d = {"cmd": "road.set_lanes", "id": "r1", "lanes": lanes}
    d.update(kw)
    return d


cases = [
    ("invalid_preset", "invalid_preset", [{"cmd": "road.preset", "preset": "bogus"}]),
    ("invalid_level_set", "invalid_level", [{"cmd": "road.set_level", "id": "r1", "level": "huge"}]),
    ("invalid_level_place", "invalid_level", [place([[0.0, 10.0], [50.0, 10.0]], level="huge")]),
    ("invalid_material_set", "invalid_material", [{"cmd": "road.set_material", "id": "r1", "material": "gold"}]),
    ("invalid_material_place", "invalid_material", [place([[0.0, 10.0], [50.0, 10.0]], material="gold")]),
    ("invalid_dir", "invalid_dir", [set_lanes([{"dir": "sideways", "type": "car", "count": 1}])]),
    ("unknown_lane_type", "unknown_lane_type", [set_lanes([{"dir": "fwd", "type": "bus", "count": 1}])]),
    ("invalid_lane_count_0", "invalid_lane_count", [set_lanes([{"dir": "fwd", "type": "car", "count": 0}])]),
    ("invalid_lane_count_7", "invalid_lane_count", [set_lanes([{"dir": "fwd", "type": "car", "count": 7}])]),
    ("invalid_lane_count_1p5", "invalid_lane_count", [set_lanes([{"dir": "fwd", "type": "car", "count": 1.5}])]),
    ("invalid_lane_count_str", "invalid_lane_count", [set_lanes([{"dir": "fwd", "type": "car", "count": "2"}])]),
    ("duplicate_lane_id_set", "duplicate_lane_id", [set_lanes([
        {"id": "x", "dir": "fwd", "type": "car", "count": 1},
        {"id": "x", "dir": "bwd", "type": "car", "count": 1},
    ])]),
    ("duplicate_lane_id_place", "duplicate_lane_id", [place([[0.0, 20.0], [50.0, 20.0]], lanes=[
        {"id": "y", "dir": "fwd", "type": "car", "count": 1},
        {"id": "y", "dir": "bwd", "type": "car", "count": 1},
    ])]),
    ("no_lanes", "no_lanes", [set_lanes([])]),
    ("invalid_reserve_set_neg", "invalid_reserve", [{"cmd": "road.set_reserve", "id": "r1", "reserve_m": -0.1}]),
    ("invalid_reserve_set_high", "invalid_reserve", [{"cmd": "road.set_reserve", "id": "r1", "reserve_m": 20.1}]),
    ("invalid_reserve_place_neg", "invalid_reserve", [place([[0.0, 30.0], [50.0, 30.0]], reserve_m=-0.1)]),
    ("invalid_reserve_place_high", "invalid_reserve", [place([[0.0, 30.0], [50.0, 30.0]], reserve_m=20.1)]),
    ("invalid_sidewalk_set_neg", "invalid_sidewalk", [{"cmd": "road.set_sidewalk", "id": "r1", "width_m": -1.0}]),
    ("invalid_sidewalk_set_high", "invalid_sidewalk", [{"cmd": "road.set_sidewalk", "id": "r1", "width_m": 10.5}]),
    ("invalid_sidewalk_place_neg", "invalid_sidewalk", [place([[0.0, 40.0], [50.0, 40.0]], sidewalk_m=-1.0)]),
    ("invalid_sidewalk_place_high", "invalid_sidewalk", [place([[0.0, 40.0], [50.0, 40.0]], sidewalk_m=10.5)]),
    ("bad_geometry_lt2", "bad_geometry", [place([[0.0, 40.0]])]),
    ("bad_geometry_zero_len", "bad_geometry", [place([[10.0, 40.0], [10.0, 40.0]])]),
    ("bad_geometry_arc_radius", "bad_geometry", [{"cmd": "road.place", "arc": {
        "center": [0.0, 0.0], "radius": 0.0, "start_deg": 0.0, "sweep_deg": 90.0}}]),
    ("bad_geometry_arc_sweep", "bad_geometry", [{"cmd": "road.place", "arc": {
        "center": [0.0, 0.0], "radius": 10.0, "start_deg": 0.0, "sweep_deg": 0.0}}]),
    ("bad_geometry_finish_coincident", "bad_geometry", [
        {"cmd": "road.place", "point": [5.0, 5.0]},
        {"cmd": "road.place", "point": [5.0, 5.0]},
        {"cmd": "road.finish"},
    ]),
    ("empty_draft", "empty_draft", [{"cmd": "road.finish"}]),
    ("road_not_found_set_level", "road_not_found", [{"cmd": "road.set_level", "id": "r999", "level": "large"}]),
    ("road_not_found_delete", "road_not_found", [{"cmd": "road.delete", "id": "r999"}]),
    ("road_not_found_select", "road_not_found", [{"cmd": "road.select", "id": "r999"}]),
    ("road_not_found_set_lanes", "road_not_found", [{"cmd": "road.set_lanes", "id": "r999", "lanes": [
        {"dir": "fwd", "type": "car", "count": 1}]}]),
    ("road_not_found_set_sidewalk", "road_not_found", [{"cmd": "road.set_sidewalk", "id": "r999", "width_m": 2.0}]),
    ("road_not_found_forecast", "road_not_found", [{"cmd": "road.forecast", "id": "r999"}]),
    ("bad_args_missing_id", "bad_args", [{"cmd": "road.set_level", "level": "large"}]),
    ("bad_args_missing_lanes", "bad_args", [{"cmd": "road.set_lanes", "id": "r1"}]),
    ("bad_args_side_left", "bad_args", [{"cmd": "road.set_sidewalk", "id": "r1", "side": "left", "width_m": 2.0}]),
    ("bad_args_trees_empty", "bad_args", [{"cmd": "road.set_trees", "id": "r1"}]),
    ("bad_args_place_point_and_points", "bad_args", [{"cmd": "road.place", "point": [0.0, 50.0], "points": [[0.0, 50.0], [10.0, 50.0]]}]),
    ("bad_args_place_none", "bad_args", [{"cmd": "road.place"}]),
    ("bad_args_place_arc_and_points", "bad_args", [{"cmd": "road.place", "arc": {
        "center": [0.0, 0.0], "radius": 10.0, "start_deg": 0.0, "sweep_deg": 90.0},
        "points": [[0.0, 50.0], [10.0, 50.0]]}]),
    ("bad_args_project_forecast_type", "bad_args", [{"cmd": "project.forecast", "id": 5}]),
    ("project_not_found_place", "project_not_found", [place([[0.0, 60.0], [50.0, 60.0]], project_id="p999")]),
    ("project_not_found_forecast", "project_not_found", [{"cmd": "project.forecast", "id": "p999"}]),
    ("atomic_set_lanes_invalid_material", "invalid_material", [set_lanes(
        [{"dir": "fwd", "type": "car", "count": 2}, {"dir": "bwd", "type": "car", "count": 2}],
        material="gold")]),
]

with open(os.path.join(out, "city_13_base.json"), "w") as fh:
    json.dump(BASE, fh)

lines = []
for name, code, extra in cases:
    path = os.path.join(out, f"city_13_{name}.json")
    with open(path, "w") as fh:
        json.dump(BASE + extra, fh)
    lines.append(f"{name}\t{code}\t{path}")

shared = [
    {"cmd": "project.create", "name": "shared"},
    {"cmd": "road.preset", "preset": "custom"},
    {"cmd": "road.place", "points": [[0.0, 0.0], [50.0, 0.0]], "lanes": [
        {"id": "shared", "dir": "fwd", "type": "car", "count": 1},
        {"dir": "bwd", "type": "car", "count": 1}]},
    {"cmd": "road.place", "points": [[0.0, 20.0], [50.0, 20.0]], "lanes": [
        {"id": "shared", "dir": "fwd", "type": "car", "count": 1},
        {"dir": "bwd", "type": "car", "count": 1}]},
]
with open(os.path.join(out, "city_13_shared.json"), "w") as fh:
    json.dump(shared, fh)
with open(os.path.join(out, "city_13_manifest.txt"), "w") as fh:
    fh.write("\n".join(lines) + "\n")
print(f"  generated {len(cases)} error-case scripts")
PY

: > "$OUT/errors.log"
"$GODOT" --headless --path godot -- run out/city_13_base.json dump out/city_13_base_dump.json > "$OUT/errors.log" 2>&1
rc_13_base=$?

err_cases=0
err_bad=0
err_detail=""
while IFS=$'\t' read -r e_name e_code e_script; do
  [ -n "$e_name" ] || continue
  err_cases=$((err_cases + 1))
  : > "$OUT/city_13_out.txt"
  "$GODOT" --headless --path godot -- run "$e_script" > "$OUT/city_13_out.txt" 2>&1
  e_rc=$?
  e_out="$(tr '\n' ' ' < "$OUT/city_13_out.txt" 2>/dev/null || true)"
  {
    echo "--- error case ${e_name} expect=${e_code} rc=${e_rc} ---"
    cat "$OUT/city_13_out.txt" 2>/dev/null || true
  } >> "$OUT/errors.log"
  if [ "$e_rc" -eq 0 ]; then
    err_bad=$((err_bad + 1))
    err_detail="${err_detail}${e_name}:accepted-invalid; "
  elif ! grep -Fq -- "$e_code" <<< "$e_out"; then
    err_bad=$((err_bad + 1))
    err_detail="${err_detail}${e_name}:wrong-code(expect ${e_code}); "
  fi
done < "$OUT/city_13_manifest.txt"
rm -f "$OUT/city_13_out.txt"

"$GODOT" --headless --path godot -- dump out/city_13_initial_after.json >> "$OUT/errors.log" 2>&1
rc_13_after=$?
"$GODOT" --headless --path godot -- run out/city_13_shared.json dump out/city_13_shared_dump.json >> "$OUT/errors.log" 2>&1
rc_13_pos=$?

c13_out=""
c13_rc=1
if [ "$rc_13_base" -eq 0 ] && [ "$rc_13_after" -eq 0 ] && [ "$rc_13_pos" -eq 0 ] && [ "$err_cases" -gt 0 ]; then
  c13_out="$(python3 - "$OUT/city_13_base_dump.json" "$OUT/city_13_initial_after.json" \
    "$OUT/city_13_shared_dump.json" "$OUT/city_13_manifest.txt" \
    "$err_cases" "$err_bad" "$err_detail" <<'PY'
import hashlib
import json
import sys

base_path, after_path, shared_path, manifest_path = sys.argv[1:5]
err_cases = int(sys.argv[5])
err_bad = int(sys.argv[6])
err_detail = sys.argv[7] if len(sys.argv) > 7 else ""
errs = []
INITIAL = (
    '{"blocks":[],"budget":"unlimited",'
    '"camera":{"distance":240.0,"pitch":55.0,"target_x":0.0,"target_z":0.0,"yaw":35.0},'
    '"date":"2026-01-01","day":0,"parcels":[],"playing":false,"projects":[],"recreations":[],'
    '"render_stats":{"draw_calls":0,"frame_p95_ms":null,"instances":0,"primitives":0},'
    '"road_draft":null,"road_preset":"custom","roads":[],"seed":1,"selection":null,'
    '"speed":1,"tool":"select","version":1}'
)

base_raw = open(base_path, "rb").read()
base = json.loads(base_raw.decode("utf-8"))
if base.get("road_preset") != "custom":
    errs.append(f"base road_preset != custom: {base.get('road_preset')!r}")
if base.get("road_draft") is not None:
    errs.append(f"base road_draft != null: {base.get('road_draft')!r}")
roads = base.get("roads") or []
if len(roads) != 1 or roads[0].get("id") != "r1":
    errs.append(f"base roads wrong: {roads!r}")
else:
    if roads[0].get("width_m") != 17.5:
        errs.append(f"base r1 width != 17.5: {roads[0].get('width_m')!r}")
    if roads[0].get("project_id") != "p1":
        errs.append(f"base r1 project_id != p1: {roads[0].get('project_id')!r}")
proj = base.get("projects") or []
if len(proj) != 1 or proj[0].get("id") != "p1" or proj[0].get("road_ids") != ["r1"]:
    errs.append(f"base project wrong: {proj!r}")

after_raw = open(after_path, "rb").read()
if after_raw.decode("utf-8") != INITIAL:
    errs.append("fresh dump after failed runs != P0.2 initial dump")
manifest_lines = [ln for ln in open(manifest_path).read().splitlines() if ln.strip()]
if err_cases != len(manifest_lines):
    errs.append(f"executed cases {err_cases} != manifest count {len(manifest_lines)}")
if err_bad != 0:
    errs.append(f"{err_bad} error case(s) failed: {err_detail}")
if len(manifest_lines) < 40:
    errs.append(f"manifest too small (expected >= 40 cases): {len(manifest_lines)}")

shared = json.loads(open(shared_path, "rb").read())
sroads = shared.get("roads") or []
if len(sroads) != 2:
    errs.append(f"shared-lane script: roads len != 2: {len(sroads)}")
else:
    l1 = sroads[0].get("lanes") or []
    l2 = sroads[1].get("lanes") or []
    if not l1 or l1[0].get("id") != "shared" or len(l1) < 2 or l1[1].get("id") != "r1-l2":
        errs.append(f"shared-lane r1 lanes wrong: {l1!r}")
    if not l2 or l2[0].get("id") != "shared" or len(l2) < 2 or l2[1].get("id") != "r2-l2":
        errs.append(f"shared-lane r2 lanes wrong: {l2!r}")
if shared.get("road_preset") != "custom":
    errs.append(f"shared-lane road_preset wrong: {shared.get('road_preset')!r}")

if errs:
    for e in errs:
        print(f"  error: {e}")
    sys.exit(1)
after_sha = hashlib.sha256(after_raw).hexdigest()
print(f"  base: r1 width={roads[0].get('width_m')} project={proj[0].get('id')}; "
      f"fresh dump after {len(manifest_lines)} failed runs == initial dump sha256={after_sha}")
print(f"  shared lane id across roads allowed: r1 lanes={[l.get('id') for l in sroads[0].get('lanes', [])]} "
      f"r2 lanes={[l.get('id') for l in sroads[1].get('lanes', [])]}")
print(f"SUMMARY error_cases={len(manifest_lines)} rejected_with_code={len(manifest_lines)} "
      f"fresh_dump_sha256={after_sha} base_r1_width={roads[0].get('width_m')}")
PY
)"
  c13_rc=$?
fi
[ -n "$c13_out" ] && printf '%s\n' "$c13_out"
if [ "$c13_rc" -eq 0 ]; then
  c13_sum="$(printf '%s\n' "$c13_out" | tail -n 1)"
  pass "CHECK 13 invalid configs rejected with documented code, shared lane ids allowed | ${c13_sum#SUMMARY }"
else
  echo "  error cases executed=$err_cases failures=$err_bad ${err_detail}"
  fail "CHECK 13 invalid configs rejected with documented code, shared lane ids allowed (base=$rc_13_base after=$rc_13_after pos=$rc_13_pos)"
fi

# ---- Check 14: blocks on the demo network (1 block, area, simple, frontage) -
c14_out=""
c14_rc=1
if [ "$rc_demo" -eq 0 ] && [ -f "$OUT/p0_2_state.json" ]; then
  c14_out="$(python3 - "$OUT/p0_2_state.json" <<'PY'
import hashlib
import json
import math
import sys

path = sys.argv[1]
try:
    raw = open(path, "rb").read()
    data = json.loads(raw.decode("utf-8"))
except Exception as exc:
    print(f"  error: cannot parse {path}: {exc}")
    sys.exit(1)
errs = []


def round3(x):
    return math.floor(x * 1000.0 + 0.5) / 1000.0


def orient(a, b, c):
    return (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0])


def on_seg(a, b, c):
    return (min(a[0], b[0]) - 1e-12 <= c[0] <= max(a[0], b[0]) + 1e-12
            and min(a[1], b[1]) - 1e-12 <= c[1] <= max(a[1], b[1]) + 1e-12)


def seg_intersect(a, b, c, d):
    eps = 1e-9
    o1, o2 = orient(a, b, c), orient(a, b, d)
    o3, o4 = orient(c, d, a), orient(c, d, b)
    if ((o1 > eps and o2 < -eps) or (o1 < -eps and o2 > eps)) and \
       ((o3 > eps and o4 < -eps) or (o3 < -eps and o4 > eps)):
        return True
    if abs(o1) <= eps and on_seg(a, b, c):
        return True
    if abs(o2) <= eps and on_seg(a, b, d):
        return True
    if abs(o3) <= eps and on_seg(c, d, a):
        return True
    if abs(o4) <= eps and on_seg(c, d, b):
        return True
    return False


def point_in_poly(px, pz, poly):
    inside = False
    n = len(poly)
    j = n - 1
    for i in range(n):
        xi, zi = poly[i]
        xj, zj = poly[j]
        if (zi > pz) != (zj > pz):
            xint = xi + (pz - zi) * (xj - xi) / (zj - zi)
            if px < xint:
                inside = not inside
        j = i
    return inside


blocks = data.get("blocks")
if not isinstance(blocks, list):
    print("  error: blocks missing or not an array")
    sys.exit(1)
demo_sha = hashlib.sha256(raw).hexdigest()
print(f"  blocks={len(blocks)} demo_dump_sha256={demo_sha}")
shoelace = 0.0
frontage = []
n_verts = 0
if len(blocks) != 1:
    errs.append(f"expected exactly 1 block, got {len(blocks)}")
else:
    b = blocks[0]
    bid = b.get("id")
    if bid != "b1":
        errs.append(f"block id != 'b1': {bid!r}")
    if "holes" in b and b.get("holes"):
        errs.append(f"block has holes: {b.get('holes')!r}")
    poly = b.get("polygon")
    area = b.get("area_m2")
    if not isinstance(poly, list) or len(poly) < 3:
        errs.append("polygon missing/too short")
        poly = []
    n_verts = len(poly)
    print(f"  block id={bid!r} keys={sorted(b.keys())} vertices={n_verts} area_m2={area!r}")
    if poly:
        bad_round = 0
        for pt in poly:
            if (not isinstance(pt, list)) or len(pt) != 2 or any(
                    isinstance(v, bool) or not isinstance(v, (int, float)) for v in pt):
                errs.append(f"bad polygon vertex: {pt!r}")
                break
            for v in pt:
                if abs(v * 1000.0 - round(v * 1000.0)) > 1e-6:
                    bad_round += 1
        if bad_round:
            errs.append(f"polygon has {bad_round} coordinates not rounded to <=3 decimals")
        if tuple(poly[0]) == tuple(poly[-1]):
            errs.append("polygon ring is closed (first == last), must be open")
        n = len(poly)
        dup_consec = sum(1 for i in range(n) if tuple(poly[i]) == tuple(poly[(i + 1) % n]))
        if dup_consec:
            errs.append(f"polygon has {dup_consec} duplicate consecutive vertices")
        sh = 0.0
        for i in range(n):
            x1, z1 = poly[i]
            x2, z2 = poly[(i + 1) % n]
            sh += x1 * z2 - x2 * z1
        shoelace = 0.5 * sh
        if shoelace <= 0.0:
            errs.append(f"polygon not counter-clockwise / shoelace <= 0: {shoelace!r}")
        if not isinstance(area, (int, float)) or isinstance(area, bool):
            errs.append(f"area_m2 not a number: {area!r}")
        else:
            rel = abs(area - shoelace) / shoelace if shoelace > 0 else 1.0
            r3 = round3(shoelace)
            print(f"  shoelace={shoelace!r} round3={r3!r} rel_diff={rel:.6g} abs(area-round3)={abs(area - r3):.6g}")
            if abs(area - r3) > 1e-6:
                errs.append(f"area_m2 {area!r} != round3(shoelace) {r3!r}")
            if rel > 0.01:
                errs.append(f"area_m2 differs from shoelace by {rel:.4%} (> 1%)")
        edges = [(poly[i], poly[(i + 1) % n]) for i in range(n)]
        self_x = 0
        for i in range(n):
            for j in range(i + 1, n):
                if j == i + 1 or (i == 0 and j == n - 1):
                    continue
                if seg_intersect(edges[i][0], edges[i][1], edges[j][0], edges[j][1]):
                    self_x += 1
        print(f"  self-intersections={self_x}")
        if self_x:
            errs.append(f"polygon not simple: {self_x} non-adjacent edge intersections")
        frontage = [math.hypot(x, z) for x, z in poly if math.hypot(x, z) > 40.0]
        print(f"  frontage_vertices={len(frontage)} (need >=20)")
        if len(frontage) < 20:
            errs.append(f"frontage vertex count {len(frontage)} < 20")
        if frontage:
            fmin, fmax = min(frontage), max(frontage)
            print(f"  frontage radius min={fmin:.6f} max={fmax:.6f} (target 66.2 +/- 0.1)")
            badr = [r for r in frontage if abs(r - 66.2) > 0.1]
            if badr:
                errs.append(f"{len(badr)} frontage vertices off 66.2 by > 0.1 "
                            f"(max dev {max(abs(r - 66.2) for r in badr):.6f})")
        bad_in, bad_out = [], []
        for deg in (0.0, 30.0, 60.0, 75.0):
            a = math.radians(deg)
            pin = (65.7 * math.cos(a), 65.7 * math.sin(a))
            pout = (66.7 * math.cos(a), 66.7 * math.sin(a))
            if not point_in_poly(pin[0], pin[1], poly):
                bad_in.append(deg)
            if point_in_poly(pout[0], pout[1], poly):
                bad_out.append(deg)
        print(f"  sample points: inside(65.7) failed={bad_in}, outside(66.7) failed={bad_out}")
        if bad_in:
            errs.append(f"inside sample points not in polygon at angles {bad_in}")
        if bad_out:
            errs.append(f"outside sample points in polygon at angles {bad_out}")

if errs:
    for e in errs:
        print(f"  error: {e}")
    sys.exit(1)
b0 = blocks[0]
print(f"  demo_dump_sha256={demo_sha}")
print(f"SUMMARY blocks=1 id=b1 area_m2={b0.get('area_m2')} shoelace={shoelace:.6f} "
      f"vertices={n_verts} frontage={len(frontage)} demo_sha256={demo_sha}")
PY
)"
  c14_rc=$?
fi
[ -n "$c14_out" ] && printf '%s\n' "$c14_out"
if [ "$c14_rc" -eq 0 ]; then
  c14_sum="$(printf '%s\n' "$c14_out" | tail -n 1)"
  pass "CHECK 14 demo blocks (1 block b1, area==shoelace, simple, curved frontage 66.2) | ${c14_sum#SUMMARY }"
else
  fail "CHECK 14 demo blocks (1 block b1, area==shoelace, simple, curved frontage 66.2)"
fi

# ---- Check 15: 5 mutating commands -> 5 undo -> initial; 5 redo -> final -----
python3 - "$OUT" <<'PY'
import json
import os
import sys

out = sys.argv[1]
G = [
    {"cmd": "project.create", "name": "undo five"},
    {"cmd": "road.preset", "preset": "street_2"},
    {"cmd": "road.place", "point": [0.0, 0.0]},
    {"cmd": "road.place", "point": [50.0, 0.0]},
    {"cmd": "road.finish"},
]
undo5 = [{"cmd": "undo"} for _ in range(5)]
redo5 = [{"cmd": "redo"} for _ in range(5)]
for name, steps in (
    ("city_15_g_u.json", G + undo5),
    ("city_15_g.json", G),
    ("city_15_g_u_r.json", G + undo5 + redo5),
):
    with open(os.path.join(out, name), "w") as fh:
        json.dump(steps, fh)
PY

: > "$OUT/undo.log"
"$GODOT" --headless --path godot -- dump out/city_15_i.json > "$OUT/undo.log" 2>&1
rc_15_i=$?
"$GODOT" --headless --path godot -- run out/city_15_g_u.json dump out/city_15_u.json >> "$OUT/undo.log" 2>&1
rc_15_u=$?
"$GODOT" --headless --path godot -- run out/city_15_g.json dump out/city_15_f.json >> "$OUT/undo.log" 2>&1
rc_15_f=$?
"$GODOT" --headless --path godot -- run out/city_15_g_u_r.json dump out/city_15_r.json >> "$OUT/undo.log" 2>&1
rc_15_r=$?
sha_15_i="$(sha "$OUT/city_15_i.json")"
sha_15_u="$(sha "$OUT/city_15_u.json")"
sha_15_f="$(sha "$OUT/city_15_f.json")"
sha_15_r="$(sha "$OUT/city_15_r.json")"
echo "  undo/redo sha256: initial=${sha_15_i:-<missing>} after5undo=${sha_15_u:-<missing>} final=${sha_15_f:-<missing>} after5redo=${sha_15_r:-<missing>}"
c15_ok=0
if [ "$rc_15_i" -eq 0 ] && [ "$rc_15_u" -eq 0 ] && [ "$rc_15_f" -eq 0 ] && [ "$rc_15_r" -eq 0 ] \
  && [ -n "$sha_15_i" ] && [ "$sha_15_i" = "$sha_15_u" ] \
  && [ -n "$sha_15_f" ] && [ "$sha_15_f" = "$sha_15_r" ]; then
  c15_ok=1
fi
if [ "$c15_ok" -eq 1 ]; then
  pass "CHECK 15 5 mutations -> 5 undo == initial, 5 redo == final | initial=after5undo=${sha_15_i} final=after5redo=${sha_15_f}"
else
  fail "CHECK 15 5 mutations -> 5 undo == initial, 5 redo == final (rc i=$rc_15_i u=$rc_15_u f=$rc_15_f r=$rc_15_r)"
fi

# ---- Check 16: save/load round-trip with the demo network, <= 100000 bytes ---
python3 - "$OUT" <<'PY'
import json
import sys

out = sys.argv[1]
demo = json.load(open("scripts/p0_2_demo.json"))
demo.append({"cmd": "save", "path": "out/city_p0_2.osim"})
with open(out + "/city_16_save.json", "w") as fh:
    json.dump(demo, fh)
PY
rm -f "$OUT/city_p0_2.osim" "$OUT/city_p0_2_a.json" "$OUT/city_p0_2_b.json"
: > "$OUT/save_demo.log"
"$GODOT" --headless --path godot -- run out/city_16_save.json dump out/city_p0_2_a.json > "$OUT/save_demo.log" 2>&1
rc_16_save=$?
"$GODOT" --headless --path godot -- load out/city_p0_2.osim dump out/city_p0_2_b.json >> "$OUT/save_demo.log" 2>&1
rc_16_load=$?
osim_16_bytes=0
[ -f "$OUT/city_p0_2.osim" ] && osim_16_bytes="$(wc -c < "$OUT/city_p0_2.osim" | tr -d ' ')"
sha_16_a="$(sha "$OUT/city_p0_2_a.json")"
sha_16_b="$(sha "$OUT/city_p0_2_b.json")"
echo "  demo save rc=$rc_16_save load rc=$rc_16_load bytes=$osim_16_bytes (limit 100000)"
echo "  dumpA sha256=${sha_16_a:-<missing>} dumpB sha256=${sha_16_b:-<missing>} demo_dump sha256=${sha_demo:-<missing>}"

c16_out=""
c16_rc=1
if [ "$rc_16_save" -eq 0 ] && [ "$rc_16_load" -eq 0 ] \
  && [ "$osim_16_bytes" -gt 0 ] && [ "$osim_16_bytes" -le 100000 ] \
  && [ -n "$sha_16_a" ] && [ "$sha_16_a" = "$sha_16_b" ] && [ "$sha_16_a" = "$sha_demo" ]; then
  c16_out="$(python3 - "$OUT/city_p0_2.osim" "$OUT/city_p0_2_a.json" <<'PY'
import json
import sys


def sorted_hook(pairs):
    keys = [k for k, _ in pairs]
    if keys != sorted(keys):
        raise ValueError(f"object keys not sorted: {keys}")
    return dict(pairs)


errs = []
osim_path, dump_path = sys.argv[1], sys.argv[2]
try:
    osim = json.loads(open(osim_path, "rb").read().decode("utf-8"), object_pairs_hook=sorted_hook)
except Exception as exc:
    print(f"  error: cannot parse .osim: {exc}")
    sys.exit(1)
try:
    dump = json.loads(open(dump_path, "rb").read().decode("utf-8"), object_pairs_hook=sorted_hook)
except Exception as exc:
    print(f"  error: cannot parse dump A: {exc}")
    sys.exit(1)
state = osim.get("state")
EXPECTED = ["budget", "camera", "date", "day", "parcels", "playing", "projects",
            "recreations", "road_draft", "road_preset", "roads", "seed", "selection",
            "speed", "tool", "version"]
if not isinstance(state, dict):
    errs.append("state missing/not an object")
else:
    if list(state.keys()) != EXPECTED:
        errs.append(f"state keys != 16 P0.2 keys: {list(state.keys())}")
    if "blocks" in state:
        errs.append("state contains derived blocks")
    if "render_stats" in state:
        errs.append("state contains render_stats")
    roads = state.get("roads")
    projects = state.get("projects")
    if not isinstance(roads, list) or len(roads) != 4:
        errs.append(f"state.roads len != 4: {len(roads) if isinstance(roads, list) else roads!r}")
    if not isinstance(projects, list) or len(projects) != 1:
        errs.append(f"state.projects len != 1: {len(projects) if isinstance(projects, list) else projects!r}")
    sel = state.get("selection")
    if sel != {"id": "r1", "kind": "road"}:
        errs.append(f"state.selection wrong: {sel!r}")
    if state.get("road_draft") is not None:
        errs.append(f"state.road_draft != null: {state.get('road_draft')!r}")
    if state.get("road_preset") != "street_2":
        errs.append(f"state.road_preset != 'street_2': {state.get('road_preset')!r}")
    if isinstance(roads, list) and isinstance(projects, list) and len(projects) == 1:
        p = projects[0]
        if p.get("road_ids") != ["r1", "r2", "r3", "r4"]:
            errs.append(f"project road_ids wrong: {p.get('road_ids')!r}")
if errs:
    for e in errs:
        print(f"  error: {e}")
    sys.exit(1)
print(f"  osim: format={osim.get('format')!r} version={osim.get('version')!r} "
      f"state_keys={len(state.keys())} roads={len(state.get('roads', []))} "
      f"projects={len(state.get('projects', []))} blocks_in_state={'blocks' in state} "
      f"render_stats_in_state={'render_stats' in state}")
print(f"  dump: blocks={len(dump.get('blocks', []))} roads={len(dump.get('roads', []))} "
      f"selection={dump.get('selection')!r}")
print(f"SUMMARY osim_state_keys={len(state.keys())} roads=4 projects=1 "
      f"blocks_in_state=False sorted_keys=True selection=r1")
PY
)"
  c16_rc=$?
fi
[ -n "$c16_out" ] && printf '%s\n' "$c16_out"
if [ "$c16_rc" -eq 0 ]; then
  c16_sum="$(printf '%s\n' "$c16_out" | tail -n 1)"
  pass "CHECK 16 demo save/load byte-identical, .osim ${osim_16_bytes} bytes <= 100000 | ${c16_sum#SUMMARY }"
else
  fail "CHECK 16 demo save/load byte-identical, .osim <= 100000 bytes (bytes=$osim_16_bytes save=$rc_16_save load=$rc_16_load)"
fi

# ---- Check 17: forecast per road/project, formulas, unlimited budget ---------
cat > "$OUT/city_17_budget.json" <<'JSON'
[
  {"cmd": "project.create", "name": "Big spend"},
  {"cmd": "road.preset", "preset": "arterial_4"},
  {"cmd": "road.place", "points": [[0.0, 200.0], [2000.0, 200.0]]},
  {"cmd": "budget.get"},
  {"cmd": "road.forecast", "id": "r1"},
  {"cmd": "road.forecast"},
  {"cmd": "project.forecast", "id": "p1"},
  {"cmd": "project.forecast"},
  {"cmd": "project.list"},
  {"cmd": "road.set_material", "id": "r1", "material": "cobble"},
  {"cmd": "road.set_level", "id": "r1", "level": "large"}
]
JSON
: > "$OUT/budget.log"
"$GODOT" --headless --path godot -- run out/city_17_budget.json dump out/city_17_budget_state.json > "$OUT/budget.log" 2>&1
rc_17_budget=$?

c17_out=""
c17_rc=1
if [ "$rc_17_budget" -eq 0 ] && [ -f "$OUT/p0_2_state.json" ] && [ -f "$OUT/city_17_budget_state.json" ]; then
  c17_out="$(python3 - "$OUT/p0_2_state.json" "$OUT/city_17_budget_state.json" <<'PY'
import json
import math
import sys

try:
    demo = json.load(open(sys.argv[1], "rb"))
    bstate = json.load(open(sys.argv[2], "rb"))
except Exception as exc:
    print(f"  error: cannot parse dumps: {exc}")
    sys.exit(1)
errs = []
IMPACT_KEYS = ["bike_lanes", "car_lanes", "mixed_lanes", "pedestrian_lanes",
               "sidewalk_m", "speed_kmh", "throughput", "transit_lanes", "trees"]
IMPACT_SET = set(IMPACT_KEYS)
LANE_RATE = {"pedestrian": 8, "bike": 6, "car": 20, "transit": 30, "mixed": 18}
LANE_WIDTH = {"car": 3.25, "transit": 3.5, "bike": 1.8, "pedestrian": 2.0, "mixed": 4.0}
LANE_CAP = {"car": 1800, "transit": 6000, "bike": 2500, "pedestrian": 3000, "mixed": 2200}
LEVEL_RATE = {"small": 40, "medium": 55, "large": 75}
MAT_MULT = {"asphalt": 1.0, "concrete": 1.15, "cobble": 1.3, "gravel": 0.85}
DAYS_RATE = {"small": 15, "medium": 25, "large": 35}
SPEED = {"small": 30, "medium": 50, "large": 70}
LEVEL_FACTOR = {"small": 1.0, "medium": 1.25, "large": 1.5}


def round3(x):
    return math.floor(x * 1000.0 + 0.5) / 1000.0


def rround(x):
    return int(math.floor(x + 0.5)) if x >= 0 else -int(math.floor(-x + 0.5))


def length_m(geom):
    if geom.get("kind") == "polyline":
        pts = geom["points"]
        total = 0.0
        for i in range(len(pts) - 1):
            dx = pts[i + 1][0] - pts[i][0]
            dz = pts[i + 1][1] - pts[i][1]
            total += math.sqrt(dx * dx + dz * dz)
        return total
    if geom.get("kind") == "arc":
        return float(geom["radius"]) * abs(float(geom["sweep_deg"])) * math.pi / 180.0
    return 0.0


def recompute(road):
    L = length_m(road["geometry"])
    level = road["level"]
    lanes = road["lanes"]
    lane_rate = sum(int(l["count"]) * LANE_RATE[l["type"]] for l in lanes)
    mat = road["material"]
    sw = float(road["sidewalk_m"])
    res = float(road["reserve_m"])
    t = road["trees"]
    spacing = float(t.get("spacing_m", 8.0))
    trees = math.floor(2.0 * L / spacing) if t.get("enabled") else 0
    cost_f = (L * (LEVEL_RATE[level] + lane_rate) * MAT_MULT[mat]
              + trees * 120 + 2 * sw * L * 12 + 2 * res * L * 6)
    cost = rround(cost_f)
    days = max(1, math.ceil(L / DAYS_RATE[level]))
    counts = {k: 0 for k in ("pedestrian", "bike", "car", "transit", "mixed")}
    cap = 0
    for l in lanes:
        c = int(l["count"])
        counts[l["type"]] += c
        cap += c * LANE_CAP[l["type"]]
    throughput = rround(cap * LEVEL_FACTOR[level])
    impact = {
        "bike_lanes": counts["bike"],
        "car_lanes": counts["car"],
        "mixed_lanes": counts["mixed"],
        "pedestrian_lanes": counts["pedestrian"],
        "sidewalk_m": round3(2.0 * L) if sw > 0 else 0.0,
        "speed_kmh": SPEED[level],
        "throughput": throughput,
        "transit_lanes": counts["transit"],
        "trees": trees,
    }
    width = round3(sum(int(l["count"]) * LANE_WIDTH[l["type"]] for l in lanes)
                   + 2 * sw + 2 * res)
    return {"cost": cost, "duration_days": days, "impact": impact,
            "length_m": L, "trees_count": trees, "width_m": width}


def check_forecast_shape(f, label):
    if not isinstance(f, dict) or set(f.keys()) != {"cost", "duration_days", "impact"}:
        errs.append(f"{label}: forecast keys wrong: {sorted(f.keys()) if isinstance(f, dict) else f!r}")
        return
    if type(f.get("cost")) is not int:
        errs.append(f"{label}: forecast.cost not int: {f.get('cost')!r}")
    if type(f.get("duration_days")) is not int:
        errs.append(f"{label}: forecast.duration_days not int: {f.get('duration_days')!r}")
    imp = f.get("impact")
    if not isinstance(imp, dict) or set(imp.keys()) != IMPACT_SET:
        errs.append(f"{label}: impact keys wrong: {sorted(imp.keys()) if isinstance(imp, dict) else imp!r}")
        return
    for k in ("bike_lanes", "car_lanes", "mixed_lanes", "pedestrian_lanes",
              "speed_kmh", "throughput", "transit_lanes", "trees"):
        if type(imp.get(k)) is not int:
            errs.append(f"{label}: impact.{k} not int: {imp.get(k)!r}")
    if isinstance(imp.get("sidewalk_m"), bool) or not isinstance(imp.get("sidewalk_m"), (int, float)):
        errs.append(f"{label}: impact.sidewalk_m not number: {imp.get('sidewalk_m')!r}")


def compare_forecast(got, want, label):
    if not isinstance(got, dict):
        errs.append(f"{label}: missing forecast")
        return
    if got.get("cost") != want["cost"]:
        errs.append(f"{label}: cost {got.get('cost')!r} != {want['cost']!r}")
    if got.get("duration_days") != want["duration_days"]:
        errs.append(f"{label}: duration_days {got.get('duration_days')!r} != {want['duration_days']!r}")
    gi = got.get("impact") or {}
    for k in IMPACT_KEYS:
        g = gi.get(k)
        w = want["impact"][k]
        if k == "sidewalk_m":
            if not isinstance(g, (int, float)) or isinstance(g, bool) or abs(g - w) > 1e-9:
                errs.append(f"{label}: impact.sidewalk_m {g!r} != {w!r}")
        elif g != w or type(g) is not int:
            errs.append(f"{label}: impact.{k} {g!r} != {w!r}")


# --- demo state: forecast present per road + recomputed
if demo.get("budget") != "unlimited":
    errs.append(f"demo budget != unlimited: {demo.get('budget')!r}")
demo_roads = demo.get("roads") or []
if len(demo_roads) != 4:
    errs.append(f"demo roads len != 4: {len(demo_roads)}")
roads_by_id = {}
for r in demo_roads:
    rid = r.get("id")
    f = r.get("forecast")
    check_forecast_shape(f, f"demo {rid}")
    rec = recompute(r)
    compare_forecast(f, rec, f"demo {rid}")
    if type(f.get("cost")) is int and f.get("cost", 0) <= 0:
        errs.append(f"demo {rid}: forecast.cost not > 0: {f.get('cost')!r}")
    if type(f.get("duration_days")) is int and f.get("duration_days", 0) < 1:
        errs.append(f"demo {rid}: forecast.duration_days not >= 1: {f.get('duration_days')!r}")
    trees = r.get("trees") or {}
    if trees.get("count") != rec["trees_count"]:
        errs.append(f"demo {rid}: trees.count {trees.get('count')!r} != {rec['trees_count']}")
    if r.get("width_m") != rec["width_m"]:
        errs.append(f"demo {rid}: width_m {r.get('width_m')!r} != formula {rec['width_m']!r}")
    roads_by_id[rid] = {"dump": r, "recomputed": rec}

demo_projects = demo.get("projects") or []
if len(demo_projects) != 1:
    errs.append(f"demo projects len != 1: {len(demo_projects)}")
for p in demo_projects:
    check_forecast_shape(p.get("forecast"), f"demo {p.get('id')}")
    rids = p.get("road_ids") or []
    if rids != ["r1", "r2", "r3", "r4"]:
        errs.append(f"demo project road_ids != r1..r4: {rids!r}")
    pf = {"cost": 0, "duration_days": 0, "impact": {k: 0 for k in IMPACT_KEYS}}
    sidewalk_sum = 0.0
    for rid in rids:
        if rid not in roads_by_id:
            errs.append(f"demo project references unknown road {rid}")
            continue
        rf = roads_by_id[rid]["recomputed"]
        pf["cost"] += rf["cost"]
        pf["duration_days"] += rf["duration_days"]
        for k in IMPACT_KEYS:
            if k == "sidewalk_m":
                sidewalk_sum += rf["impact"]["sidewalk_m"]
            elif k == "speed_kmh":
                pf["impact"]["speed_kmh"] = max(pf["impact"]["speed_kmh"], rf["impact"]["speed_kmh"])
            else:
                pf["impact"][k] += rf["impact"][k]
    pf["impact"]["sidewalk_m"] = round3(sidewalk_sum)
    compare_forecast(p.get("forecast"), pf, f"demo project {p.get('id')}")

# --- unlimited budget script: budget.get ok, expensive road edit succeeds
if bstate.get("budget") != "unlimited":
    errs.append(f"budget state budget != unlimited: {bstate.get('budget')!r}")
broads = bstate.get("roads") or []
if len(broads) != 1:
    errs.append(f"budget script roads len != 1: {len(broads)}")
else:
    br = broads[0]
    check_forecast_shape(br.get("forecast"), "budget r1")
    rec = recompute(br)
    compare_forecast(br.get("forecast"), rec, "budget r1")
    if rec["width_m"] != 27.6:
        errs.append(f"budget r1 width != 27.6: {rec['width_m']!r}")
    if rec["cost"] < 100000:
        errs.append(f"budget r1 high cost not reached: {rec['cost']}")
    if br.get("material") != "cobble" or br.get("level") != "large":
        errs.append(f"budget r1 edit not applied: material={br.get('material')!r} level={br.get('level')!r}")
    if br.get("project_id") != "p1":
        errs.append(f"budget r1 project_id != p1: {br.get('project_id')!r}")
    bproj = bstate.get("projects") or []
    if len(bproj) != 1 or bproj[0].get("forecast") != br.get("forecast"):
        errs.append(f"budget project forecast != r1 forecast: {bproj[0].get('forecast') if bproj else None!r}")

if errs:
    for e in errs:
        print(f"  error: {e}")
    sys.exit(1)
r1 = roads_by_id.get("r1", {})
r1f = r1.get("dump", {}).get("forecast", {})
p1f = demo_projects[0].get("forecast", {})
print(f"  demo r1 (arterial arc): forecast={r1f.get('cost')}/{r1f.get('duration_days')} "
      f"impact={r1f.get('impact')}")
print(f"  demo project p1: cost={p1f.get('cost')} duration_days={p1f.get('duration_days')} "
      f"throughput={p1f.get('impact', {}).get('throughput')} speed_kmh={p1f.get('impact', {}).get('speed_kmh')} "
      f"impact={p1f.get('impact')}")
print(f"  unlimited budget: budget.get ok; high-cost road r1 cost={recompute(broads[0])['cost']} "
      f"(material cobble, level large) edit succeeded; budget={bstate.get('budget')!r}")
print(f"SUMMARY roads=4 all forecasts exact; p1 cost={p1f.get('cost')} days={p1f.get('duration_days')} "
      f"r1 cost={r1f.get('cost')} days={r1f.get('duration_days')} budget=unlimited high_cost={recompute(broads[0])['cost']}")
PY
)"
  c17_rc=$?
fi
[ -n "$c17_out" ] && printf '%s\n' "$c17_out"
if [ "$c17_rc" -eq 0 ]; then
  c17_sum="$(printf '%s\n' "$c17_out" | tail -n 1)"
  pass "CHECK 17 forecasts present + formula-exact per road/project, budget unlimited never gates | ${c17_sum#SUMMARY }"
else
  fail "CHECK 17 forecasts present + formula-exact per road/project, budget unlimited never gates (budget script rc=$rc_17_budget)"
fi

# ---- Check 18: render.measure in the demo state (xvfb) -----------------------
python3 - "$OUT" <<'PY'
import json
import sys

demo = json.load(open("scripts/p0_2_demo.json"))
demo.append({"cmd": "render.measure", "frames": 30})
with open(sys.argv[1] + "/city_18_measure.json", "w") as fh:
    json.dump(demo, fh)
PY
rm -f "$OUT/city_p0_2_measure_state.json" "$OUT/measure_demo.log"
xvfb-run -a -s "-screen 0 1280x720x24" "$GODOT" --path godot \
  -- run out/city_18_measure.json dump out/city_p0_2_measure_state.json > "$OUT/measure_demo.log" 2>&1
rc_18=$?
echo "  measure (demo state) rc=$rc_18"
c18_out=""
c18_rc=1
if [ "$rc_18" -eq 0 ] && [ -f "$OUT/city_p0_2_measure_state.json" ]; then
  c18_out="$(python3 - "$OUT/city_p0_2_measure_state.json" <<'PY'
import json
import sys

state = json.load(open(sys.argv[1], "rb"))
rs = state.get("render_stats")
errs = []
if not isinstance(rs, dict):
    print(f"  render_stats not an object: {rs!r}")
    sys.exit(1)
dc = rs.get("draw_calls")
p95 = rs.get("frame_p95_ms")
prim = rs.get("primitives")
inst = rs.get("instances")
print(f"  render_stats={rs!r}")
if type(dc) is not int or not (0 < dc <= 50):
    errs.append(f"draw_calls must be int in (0, 50]: {dc!r}")
if isinstance(p95, bool) or not isinstance(p95, (int, float)) or not (0 < p95 <= 400):
    errs.append(f"frame_p95_ms must be number in (0, 400]: {p95!r}")
if type(inst) is not int or inst != 4096:
    errs.append(f"instances must be int 4096: {inst!r}")
if type(prim) is not int or prim < 0:
    errs.append(f"primitives must be int >= 0: {prim!r}")
if errs:
    for e in errs:
        print(f"  error: {e}")
    sys.exit(1)
print(f"SUMMARY draw_calls={dc} frame_p95_ms={p95} instances={inst} primitives={prim}")
PY
)"
  c18_rc=$?
fi
[ -n "$c18_out" ] && printf '%s\n' "$c18_out"
if [ "$c18_rc" -eq 0 ]; then
  c18_sum="$(printf '%s\n' "$c18_out" | tail -n 1)"
  pass "CHECK 18 render.measure in demo state | ${c18_sum#SUMMARY }"
else
  fail "CHECK 18 render.measure in demo state (draw_calls <= 50, frame_p95_ms <= 400, instances 4096) rc=$rc_18"
fi

# ---- Check 19: bench.rebuild p95 <= 50 ms (xvfb, evidence out/city_bench.json) -
python3 - "$OUT" <<'PY'
import json
import sys

demo = json.load(open("scripts/p0_2_demo.json"))
demo.append({"cmd": "bench.rebuild", "samples": 30})
with open(sys.argv[1] + "/city_19_bench.json", "w") as fh:
    json.dump(demo, fh)
PY
rm -f "$OUT/city_bench.json" "$OUT/bench.log"
xvfb-run -a -s "-screen 0 1280x720x24" "$GODOT" --path godot \
  -- run out/city_19_bench.json > "$OUT/bench.log" 2>&1
rc_19=$?
echo "  bench.rebuild rc=$rc_19"
c19_out=""
c19_rc=1
if [ "$rc_19" -eq 0 ] && [ -f "$OUT/city_bench.json" ]; then
  c19_out="$(python3 - "$OUT/city_bench.json" <<'PY'
import json
import sys

try:
    data = json.load(open(sys.argv[1], "rb"))
except Exception as exc:
    print(f"  error: cannot parse out/city_bench.json: {exc}")
    sys.exit(1)
errs = []
if not isinstance(data, dict):
    print(f"  city_bench.json root is not an object: {data!r}")
    sys.exit(1)
samples = data.get("samples")
mean_ms = data.get("mean_ms")
p95_ms = data.get("p95_ms")
max_ms = data.get("max_ms")
draw_calls = data.get("draw_calls")
print(f"  city_bench.json={data!r}")
if type(samples) is not int or samples != 30:
    errs.append(f"samples must be int 30: {samples!r}")
nums_ok = True
for name, val in (("mean_ms", mean_ms), ("p95_ms", p95_ms), ("max_ms", max_ms)):
    if isinstance(val, bool) or not isinstance(val, (int, float)) or not (val > 0):
        errs.append(f"{name} must be a number > 0: {val!r}")
        nums_ok = False
if nums_ok:
    if not (p95_ms <= 50.0):
        errs.append(f"p95_ms must be <= 50.0: {p95_ms!r}")
    if not (mean_ms <= max_ms):
        errs.append(f"mean_ms ({mean_ms}) > max_ms ({max_ms})")
    if not (p95_ms <= max_ms):
        errs.append(f"p95_ms ({p95_ms}) > max_ms ({max_ms})")
if type(draw_calls) is not int or draw_calls < 0:
    errs.append(f"draw_calls must be int >= 0: {draw_calls!r}")
if errs:
    for e in errs:
        print(f"  error: {e}")
    sys.exit(1)
print(f"SUMMARY samples={samples} mean_ms={mean_ms} p95_ms={p95_ms} max_ms={max_ms} draw_calls={draw_calls}")
PY
)"
  c19_rc=$?
fi
[ -n "$c19_out" ] && printf '%s\n' "$c19_out"
if [ "$c19_rc" -eq 0 ]; then
  c19_sum="$(printf '%s\n' "$c19_out" | tail -n 1)"
  pass "CHECK 19 bench.rebuild (p95 <= 50 ms, samples 30) | ${c19_sum#SUMMARY }"
else
  fail "CHECK 19 bench.rebuild (p95 <= 50 ms, samples 30) rc=$rc_19"
fi

# ---- Check 20: static docs check (roads cmd rows + error codes) --------------
c20_out="$(python3 - <<'PY'
import re
import sys

doc_path = "docs/agent-control.md"
try:
    text = open(doc_path, "rb").read().decode("utf-8")
except Exception as exc:
    print(f"  error: cannot read {doc_path}: {exc}")
    sys.exit(1)
CMDS = ["road.preset", "road.place", "road.finish", "road.cancel", "road.set_lanes",
        "road.set_sidewalk", "road.set_trees", "road.set_material", "road.set_level",
        "road.set_reserve", "road.forecast", "road.delete", "road.select", "project.create"]
EXTRA = ["project.list", "project.forecast", "select.set", "select.clear", "select.area",
         "camera.focus", "bench.rebuild"]
CODES = ["road_not_found", "invalid_preset", "invalid_level", "invalid_material", "invalid_dir",
         "unknown_lane_type", "invalid_lane_count", "duplicate_lane_id", "no_lanes",
         "invalid_reserve", "invalid_sidewalk", "bad_geometry", "empty_draft", "project_not_found"]
missing = []
for name in CMDS + EXTRA:
    pat = re.compile(r"^\|\s*`?" + re.escape(name) + r"`?\s*\|", re.MULTILINE)
    if not pat.search(text):
        missing.append(name)
missing_codes = [c for c in CODES if c not in text]
print(f"  docs: roads-page controls={len(CMDS)} extra rows={len(EXTRA)} error codes={len(CODES)}")
if missing:
    print("  missing command rows: " + ", ".join(missing))
if missing_codes:
    print("  missing error codes: " + ", ".join(missing_codes))
if missing or missing_codes:
    sys.exit(1)
print(f"SUMMARY road_rows={len(CMDS)} extra_rows={len(EXTRA)} error_codes={len(CODES)} all present")
PY
)"
c20_rc=$?
[ -n "$c20_out" ] && printf '%s\n' "$c20_out"
if [ "$c20_rc" -eq 0 ]; then
  c20_sum="$(printf '%s\n' "$c20_out" | tail -n 1)"
  pass "CHECK 20 docs/agent-control.md has rows for all roads commands + error codes | ${c20_sum#SUMMARY }"
else
  fail "CHECK 20 docs/agent-control.md has rows for all roads commands + error codes (Worker E docs update pending)"
fi

# ---- Check 21: out/p0_2_roads.png screenshot evidence (xvfb) -----------------
rm -f "$OUT/p0_2_roads.png" "$OUT/shot_roads.log"
xvfb-run -a -s "-screen 0 1280x720x24" "$GODOT" --path godot \
  -- run scripts/p0_2_roads.json shot out/p0_2_roads.png > "$OUT/shot_roads.log" 2>&1
rc_shot_roads=$?
c21_png_ok=1
if [ "$rc_shot_roads" -eq 0 ] && [ -f "$OUT/p0_2_roads.png" ]; then
  validate_png "$OUT/p0_2_roads.png" || c21_png_ok=0
else
  c21_png_ok=0
fi
sha_shot_roads="$(sha "$OUT/p0_2_roads.png")"
png_bytes_roads=0
[ -f "$OUT/p0_2_roads.png" ] && png_bytes_roads="$(wc -c < "$OUT/p0_2_roads.png" | tr -d ' ')"
echo "  shot roads rc=$rc_shot_roads bytes=$png_bytes_roads sha256=${sha_shot_roads:-<missing>}"

c21_out=""
c21_rc=1
if [ "$rc_shot_roads" -eq 0 ] && [ "$c21_png_ok" -eq 1 ] \
  && [ -f "$OUT/p0_1_shell.png" ] && [ -f "$OUT/p0_2_state.json" ]; then
  c21_out="$(python3 - "$OUT/p0_2_roads.png" "$OUT/p0_1_shell.png" "$OUT/p0_2_state.json" <<'PY'
import hashlib
import json
import struct
import sys
import zlib

roads_png, shell_png, state_path = sys.argv[1:4]


def decode_rgb(path):
    data = open(path, "rb").read()
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError(f"{path}: bad PNG signature")
    pos = 8
    w = h = bd = ct = interlace = None
    idat = bytearray()
    while pos + 8 <= len(data):
        length = struct.unpack(">I", data[pos:pos + 4])[0]
        typ = data[pos + 4:pos + 8]
        chunk = data[pos + 8:pos + 8 + length]
        pos += 12 + length
        if typ == b"IHDR":
            w, h, bd, ct, _comp, _filt, interlace = struct.unpack(">IIBBBBB", chunk)
        elif typ == b"IDAT":
            idat += chunk
        elif typ == b"IEND":
            break
    if w is None:
        raise ValueError(f"{path}: missing IHDR")
    if bd != 8 or ct not in (2, 6):
        raise ValueError(f"{path}: unsupported PNG (bit_depth={bd} color_type={ct})")
    if interlace != 0:
        raise ValueError(f"{path}: interlaced PNG unsupported")
    if (w, h) != (1280, 720):
        raise ValueError(f"{path}: dimensions {w}x{h} != 1280x720")
    raw = zlib.decompress(bytes(idat))
    bpp = 4 if ct == 6 else 3
    stride = w * bpp
    if len(raw) != (stride + 1) * h:
        raise ValueError(f"{path}: decompressed size mismatch")
    out = bytearray(stride * h)
    prev = bytearray(stride)
    rp = 0
    for y in range(h):
        ft = raw[rp]
        rp += 1
        row = bytearray(raw[rp:rp + stride])
        rp += stride
        if ft == 0:
            pass
        elif ft == 1:
            for i in range(bpp, stride):
                row[i] = (row[i] + row[i - bpp]) & 0xFF
        elif ft == 2:
            for i in range(stride):
                row[i] = (row[i] + prev[i]) & 0xFF
        elif ft == 3:
            for i in range(stride):
                left = row[i - bpp] if i >= bpp else 0
                row[i] = (row[i] + ((left + prev[i]) >> 1)) & 0xFF
        elif ft == 4:
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                b = prev[i]
                c = prev[i - bpp] if i >= bpp else 0
                p = a + b - c
                pa = abs(p - a)
                pb = abs(p - b)
                pc = abs(p - c)
                if pa <= pb and pa <= pc:
                    pr = a
                elif pb <= pc:
                    pr = b
                else:
                    pr = c
                row[i] = (row[i] + pr) & 0xFF
        else:
            raise ValueError(f"{path}: invalid filter {ft} on row {y}")
        out[y * stride:(y + 1) * stride] = row
        prev = row
    if bpp == 4:
        rgb = bytearray(w * 3 * h)
        for y in range(h):
            src = y * stride
            dst = y * w * 3
            for x in range(w):
                rgb[dst + x * 3:dst + x * 3 + 3] = out[src + x * 4:src + x * 4 + 3]
        return w, h, bytes(rgb)
    return w, h, bytes(out)


errs = []
try:
    w1, h1, img1 = decode_rgb(roads_png)
    w2, h2, img2 = decode_rgb(shell_png)
except Exception as exc:
    print(f"  error: {exc}")
    sys.exit(1)

stride = 1280 * 3
map_diffs = 0
total_diffs = 0
min_x, max_x = 1280, -1
min_y, max_y = 720, -1
for y in range(720):
    ro = y * stride
    ra = img1[ro:ro + stride]
    rb = img2[ro:ro + stride]
    if ra == rb:
        continue
    for x in range(1280):
        off = x * 3
        if ra[off:off + 3] != rb[off:off + 3]:
            total_diffs += 1
            if x < min_x:
                min_x = x
            if x > max_x:
                max_x = x
            if y < min_y:
                min_y = y
            if y > max_y:
                max_y = y
            if 56 <= x < 960 and 44 <= y < 612:
                map_diffs += 1

png_raw = open(roads_png, "rb").read()
png_sha = hashlib.sha256(png_raw).hexdigest()
print(f"  PNG roads bytes={len(png_raw)} sha256={png_sha}")
print(f"  pixel-diff total={total_diffs} map_viewport(56<=x<960,44<=y<612)={map_diffs} "
      f"bbox x {min_x}..{max_x} y {min_y}..{max_y}")
if map_diffs < 1000:
    errs.append(f"map viewport differs from P0.1 shell in only {map_diffs} pixels (< 1000)")

state_raw = open(state_path, "rb").read()
try:
    st = json.loads(state_raw.decode("utf-8"))
except Exception as exc:
    errs.append(f"cannot parse demo state: {exc}")
    st = {}
state_sha = hashlib.sha256(state_raw).hexdigest()
roads = st.get("roads") if isinstance(st, dict) else None
projects = st.get("projects") if isinstance(st, dict) else None
blocks = st.get("blocks") if isinstance(st, dict) else None
sel = st.get("selection") if isinstance(st, dict) else None
print(f"  demo state sha256={state_sha} roads={len(roads) if isinstance(roads, list) else roads!r} "
      f"projects={len(projects) if isinstance(projects, list) else projects!r} "
      f"blocks={len(blocks) if isinstance(blocks, list) else blocks!r} selection={sel!r}")
if sel != {"id": "r1", "kind": "road"}:
    errs.append(f"demo state selection wrong: {sel!r}")
if not isinstance(roads, list) or len(roads) != 4:
    errs.append(f"demo state roads != 4: {roads!r}")
if not isinstance(projects, list) or len(projects) != 1:
    errs.append(f"demo state projects != 1: {projects!r}")
if not isinstance(blocks, list) or len(blocks) != 1:
    errs.append(f"demo state blocks != 1: {blocks!r}")
if errs:
    for e in errs:
        print(f"  error: {e}")
    sys.exit(1)
print(f"SUMMARY png_bytes={len(png_raw)} png_sha256={png_sha} map_diffs={map_diffs} "
      f"state_sha256={state_sha} roads=4 projects=1 blocks=1 selection=r1")
PY
)"
  c21_rc=$?
fi
[ -n "$c21_out" ] && printf '%s\n' "$c21_out"
if [ "$c21_rc" -eq 0 ]; then
  c21_sum="$(printf '%s\n' "$c21_out" | tail -n 1)"
  pass "CHECK 21 out/p0_2_roads.png 1280x720, map viewport differs from P0.1 shell | ${c21_sum#SUMMARY }"
else
  fail "CHECK 21 out/p0_2_roads.png 1280x720, map viewport differs from P0.1 shell (shot rc=$rc_shot_roads png_ok=$c21_png_ok)"
fi

# ---- Check 22: window resize (canvas_items + keep, letterbox bands) --------
# window.shot resizes the OS window, waits a fixed frame count and captures the
# viewport texture. Run every shot on a 1920x1080 Xvfb screen so 1024x600,
# 1600x900 and 1600x1000 all fit.
rm -f "$OUT/p0_1_window_1280x720.png" "$OUT/p0_1_window_1600x900.png" \
  "$OUT/p0_1_window_1600x1000.png" "$OUT/p0_1_window_1024x600.png" \
  "$OUT/p0_1_window_back_1280x720.png" \
  "$OUT/window_1280.log" "$OUT/window_1600x900.log" \
  "$OUT/window_1600x1000.log" "$OUT/window_1024x600.log" \
  "$OUT/window_back_1280.log"

shot_window() {
  local dims="$1"
  local outpng="$2"
  local logfile="$3"
  xvfb-run -a -s "-screen 0 1920x1080x24" "$GODOT" --path godot \
    -- window.shot "$dims" "$outpng" > "$logfile" 2>&1
}

report_shot_rc() {
  local label="$1"
  local rc="$2"
  local logfile="$3"
  echo "  window.shot $label rc=$rc log=$logfile"
  if [ "$rc" -ne 0 ]; then
    echo "--- tail $logfile ---"
    tail -n 30 "$logfile" 2>/dev/null || true
    return 1
  fi
  return 0
}

shot_window 1280x720 "$OUT/p0_1_window_1280x720.png" "$OUT/window_1280.log"
rc_w1280=$?
shot_window 1600x900 "$OUT/p0_1_window_1600x900.png" "$OUT/window_1600x900.log"
rc_w1600x900=$?
shot_window 1600x1000 "$OUT/p0_1_window_1600x1000.png" "$OUT/window_1600x1000.log"
rc_w1600x1000=$?
shot_window 1024x600 "$OUT/p0_1_window_1024x600.png" "$OUT/window_1024x600.log"
rc_w1024x600=$?
shot_window 1280x720 "$OUT/p0_1_window_back_1280x720.png" "$OUT/window_back_1280.log"
rc_wback1280=$?

c22_rc_ok=1
report_shot_rc "1280x720" "$rc_w1280" "$OUT/window_1280.log" || c22_rc_ok=0
report_shot_rc "1600x900" "$rc_w1600x900" "$OUT/window_1600x900.log" || c22_rc_ok=0
report_shot_rc "1600x1000" "$rc_w1600x1000" "$OUT/window_1600x1000.log" || c22_rc_ok=0
report_shot_rc "1024x600" "$rc_w1024x600" "$OUT/window_1024x600.log" || c22_rc_ok=0
report_shot_rc "back 1280x720" "$rc_wback1280" "$OUT/window_back_1280.log" || c22_rc_ok=0

python3 - "$OUT/p0_1_shell.png" \
  "$OUT/p0_1_window_1280x720.png" "$OUT/window_1280.log" \
  "$OUT/p0_1_window_1600x900.png" "$OUT/window_1600x900.log" \
  "$OUT/p0_1_window_1600x1000.png" "$OUT/window_1600x1000.log" \
  "$OUT/p0_1_window_1024x600.png" "$OUT/window_1024x600.log" \
  "$OUT/p0_1_window_back_1280x720.png" "$OUT/window_back_1280.log" <<'PY'
import hashlib
import os
import re
import struct
import sys
import zlib

CLEAR = (18, 22, 29)
CLEAR_HEX = "#12161D"
BASELINE_SHA = "23182f6dcbdf33059bdfc0af1e1de69ab5845d9bac3f8c5f9fac4d016bb0fdfa"

WIN_RE = re.compile(
    r"window\.shot:\s*window=(\d+)x(\d+)\s+image=(\d+)x(\d+)\s+canvas_scale=([0-9]+(?:\.[0-9]+)?)"
)


def fmt_color(c):
    if c is None:
        return "<none>"
    return "#%02X%02X%02X" % c


def decode_png(path):
    with open(path, "rb") as fh:
        data = fh.read()
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError(f"{path}: bad PNG signature")
    pos = 8
    w = h = bd = ct = interlace = None
    idat = bytearray()
    while pos + 8 <= len(data):
        length = struct.unpack(">I", data[pos:pos + 4])[0]
        typ = data[pos + 4:pos + 8]
        chunk = data[pos + 8:pos + 8 + length]
        pos += 12 + length
        if typ == b"IHDR":
            w, h, bd, ct, _comp, _filt, interlace = struct.unpack(">IIBBBBB", chunk)
        elif typ == b"IDAT":
            idat += chunk
        elif typ == b"IEND":
            break
    if w is None or h is None:
        raise ValueError(f"{path}: missing IHDR")
    if bd != 8 or ct not in (2, 6):
        raise ValueError(
            f"{path}: unsupported PNG format (bit_depth={bd} color_type={ct}); need 8-bit RGB/RGBA"
        )
    if interlace != 0:
        raise ValueError(f"{path}: interlaced PNG unsupported")
    raw = zlib.decompress(bytes(idat))
    bpp = 4 if ct == 6 else 3
    stride = w * bpp
    if len(raw) != (stride + 1) * h:
        raise ValueError(f"{path}: decompressed size {len(raw)} != {(stride + 1) * h}")
    out = bytearray(stride * h)
    prev = bytearray(stride)
    rp = 0
    for y in range(h):
        ft = raw[rp]
        rp += 1
        row = bytearray(raw[rp:rp + stride])
        rp += stride
        if ft == 0:
            pass
        elif ft == 1:  # Sub
            for i in range(bpp, stride):
                row[i] = (row[i] + row[i - bpp]) & 0xFF
        elif ft == 2:  # Up
            for i in range(stride):
                row[i] = (row[i] + prev[i]) & 0xFF
        elif ft == 3:  # Average
            for i in range(stride):
                left = row[i - bpp] if i >= bpp else 0
                row[i] = (row[i] + ((left + prev[i]) >> 1)) & 0xFF
        elif ft == 4:  # Paeth
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                b = prev[i]
                c = prev[i - bpp] if i >= bpp else 0
                p = a + b - c
                pa = abs(p - a)
                pb = abs(p - b)
                pc = abs(p - c)
                if pa <= pb and pa <= pc:
                    pr = a
                elif pb <= pc:
                    pr = b
                else:
                    pr = c
                row[i] = (row[i] + pr) & 0xFF
        else:
            raise ValueError(f"{path}: invalid PNG filter {ft} on row {y}")
        out[y * stride:(y + 1) * stride] = row
        prev = row
    return w, h, bpp, out


def load_image(name, path, expect_w, expect_h, errs):
    try:
        size = os.path.getsize(path)
        w, h, bpp, img = decode_png(path)
    except Exception as exc:  # noqa: BLE001
        errs.append(f"{name}: cannot decode PNG {path}: {exc}")
        return None
    print(f"  {name}: PNG {w}x{h} bpp={bpp} bytes={size}")
    if w != expect_w or h != expect_h:
        errs.append(f"{name}: PNG dimensions {w}x{h} != expected {expect_w}x{expect_h}")
        return None
    return (w, h, bpp, img)


def diff_images(a, b, label, errs):
    w1, h1, bpp1, img1 = a
    w2, h2, bpp2, img2 = b
    if (w1, h1) != (w2, h2):
        errs.append(f"{label}: dimension mismatch {w1}x{h1} vs {w2}x{h2}")
        return None
    diffs = 0
    min_x, max_x, min_y, max_y = w1, -1, h1, -1
    for y in range(h1):
        ro1 = y * w1 * bpp1
        ro2 = y * w2 * bpp2
        if bpp1 == bpp2 and img1[ro1:ro1 + w1 * bpp1] == img2[ro2:ro2 + w2 * bpp2]:
            continue
        for x in range(w1):
            o1 = ro1 + x * bpp1
            o2 = ro2 + x * bpp2
            if (
                img1[o1] != img2[o2]
                or img1[o1 + 1] != img2[o2 + 1]
                or img1[o1 + 2] != img2[o2 + 2]
            ):
                diffs += 1
                if x < min_x:
                    min_x = x
                if x > max_x:
                    max_x = x
                if y < min_y:
                    min_y = y
                if y > max_y:
                    max_y = y
    bbox = (min_x, max_x, min_y, max_y) if diffs else None
    return diffs, bbox


def region_nonbg(image, x0, x1, y0, y1):
    w, h, bpp, img = image
    x0 = max(0, x0)
    x1 = min(w - 1, x1)
    y0 = max(0, y0)
    y1 = min(h - 1, y1)
    if x1 < x0 or y1 < y0:
        return 0
    c0, c1, c2 = CLEAR
    count = 0
    for y in range(y0, y1 + 1):
        row = y * w * bpp
        for x in range(x0, x1 + 1):
            o = row + x * bpp
            if img[o] != c0 or img[o + 1] != c1 or img[o + 2] != c2:
                count += 1
    return count


def scan_band(image, y0, y1):
    w, h, bpp, img = image
    first = None
    uniform = True
    nonbg = 0
    sample_colors = set()
    for y in range(y0, y1 + 1):
        row = y * w * bpp
        for x in range(w):
            o = row + x * bpp
            c = (img[o], img[o + 1], img[o + 2])
            if first is None:
                first = c
            elif c != first:
                uniform = False
            if c != CLEAR:
                nonbg += 1
            if len(sample_colors) < 8:
                sample_colors.add(c)
    return first, uniform, nonbg, sample_colors


def check_window_log(name, path, exp_w, exp_h, exp_scale, errs):
    try:
        with open(path, "r", errors="replace") as fh:
            text = fh.read()
    except Exception as exc:  # noqa: BLE001
        errs.append(f"{name}: cannot read log {path}: {exc}")
        return
    lines = [ln.strip() for ln in text.splitlines() if "window.shot:" in ln]
    if not lines:
        errs.append(f"{name}: no 'window.shot:' stdout line in {path}")
        return
    matches = WIN_RE.findall(text)
    if not matches:
        errs.append(f"{name}: malformed window.shot line: {lines[-1]!r}")
        return
    for m in matches:
        ww, wh, iw, ih, sc = m
        print(
            f"  {name} line: window={ww}x{wh} image={iw}x{ih} canvas_scale={sc} "
            f"(expected window={exp_w}x{exp_h} image={exp_w}x{exp_h} scale={exp_scale:g})"
        )
        if int(ww) != exp_w or int(wh) != exp_h:
            errs.append(f"{name}: reported window={ww}x{wh}, expected {exp_w}x{exp_h}")
        if int(iw) != exp_w or int(ih) != exp_h:
            errs.append(f"{name}: reported image={iw}x{ih}, expected {exp_w}x{exp_h}")
        if abs(float(sc) - exp_scale) > 1e-3:
            errs.append(f"{name}: reported canvas_scale={sc}, expected {exp_scale}")


def main():
    (
        base_path,
        img_1280_path, log_1280_path,
        img_1600x900_path, log_1600x900_path,
        img_1600x1000_path, log_1600x1000_path,
        img_1024x600_path, log_1024x600_path,
        img_back_path, log_back_path,
    ) = sys.argv[1:12]

    errs = []

    # 6. Committed baseline sha256: fail visibly (report observed) if changed.
    try:
        with open(base_path, "rb") as fh:
            base_sha = hashlib.sha256(fh.read()).hexdigest()
        print(f"  baseline {base_path}: sha256={base_sha}")
        if base_sha != BASELINE_SHA:
            errs.append(
                f"baseline {base_path} sha256 {base_sha} != committed baseline {BASELINE_SHA}"
            )
    except Exception as exc:  # noqa: BLE001
        errs.append(f"baseline {base_path}: cannot read/hash: {exc}")

    base = load_image("baseline p0_1_shell.png", base_path, 1280, 720, errs)

    # Validate the parsed window.shot stdout line for each run.
    check_window_log("1280x720", log_1280_path, 1280, 720, 1.0, errs)
    check_window_log("1600x900", log_1600x900_path, 1600, 900, 1.25, errs)
    check_window_log("1600x1000", log_1600x1000_path, 1600, 1000, 1.25, errs)
    check_window_log("1024x600", log_1024x600_path, 1024, 600, 0.8, errs)
    check_window_log("back 1280x720", log_back_path, 1280, 720, 1.0, errs)

    # 1. 1280x720 window.shot must decode to the exact baseline pixels.
    img_1280 = load_image("window 1280x720", img_1280_path, 1280, 720, errs)
    if base is not None and img_1280 is not None:
        res = diff_images(base, img_1280, "1280x720 vs baseline", errs)
        if res is not None:
            diffs, bbox = res
            print(f"  1280x720 diff vs p0_1_shell.png: {diffs} differing pixels")
            if diffs != 0:
                bbox_s = f" (bbox x {bbox[0]}..{bbox[1]} y {bbox[2]}..{bbox[3]})" if bbox else ""
                errs.append(
                    f"window 1280x720 differs from baseline p0_1_shell.png by {diffs} pixels{bbox_s}"
                )

    # 2. 1600x900 exact 16:9 at scale 1.25: UI must fill the window.
    # Scaled top-bar save/menu live at x_logical 1158..1270 -> x 1447..1588,
    # y_logical 10..34 -> y 12..42; check x>=1300, y<60 (also includes the
    # full-width panel fill/buttons). Scaled status-line right `cmd:` text lives
    # at x_logical ~1200..1268 -> x ~1500..1585, y_logical ~699..711 -> y ~874..889;
    # check x>=1400, y>=850. Both regions are pure clear colour in the buggy build.
    img_1600x900 = load_image("window 1600x900", img_1600x900_path, 1600, 900, errs)
    if img_1600x900 is not None:
        top_n = region_nonbg(img_1600x900, 1300, 1599, 0, 59)
        botright_n = region_nonbg(img_1600x900, 1400, 1599, 850, 899)
        print(
            f"  1600x900 region x=1300..1599 y=0..59 "
            f"(scaled top-bar save/menu): non-bg={top_n}"
        )
        print(
            f"  1600x900 region x=1400..1599 y=850..899 "
            f"(scaled status-line cmd right): non-bg={botright_n}"
        )
        if top_n <= 0:
            errs.append(
                "1600x900 region x>=1300, y<60 has 0 non-background pixels "
                "(expected scaled top-bar save/menu)"
            )
        if botright_n <= 0:
            errs.append(
                "1600x900 region x>=1400, y>=850 has 0 non-background pixels "
                "(expected scaled status-line cmd right)"
            )

    # 3. 1600x1000 width-limited scale 1.25 -> content 1600x900 centred,
    # 50px top/bottom window-level letterbox bands (rows y 0..49 and y 950..999).
    # The band colour is measured, not assumed: observed pure black (0,0,0),
    # while the viewport background clear colour is #12161D (18,22,29). Require
    # each band to be one uniform RGB colour (and top == bottom as a measured
    # consistency check); do NOT require the band colour to equal CLEAR.
    img_1600x1000 = load_image("window 1600x1000", img_1600x1000_path, 1600, 1000, errs)
    if img_1600x1000 is not None:
        band_colors = {}
        for band_name, by0, by1 in (("top", 0, 49), ("bottom", 950, 999)):
            first, uniform, nonbg, samples = scan_band(img_1600x1000, by0, by1)
            sample_s = [fmt_color(c) for c in sorted(samples)]
            equals_clear = first == CLEAR
            print(
                f"  1600x1000 {band_name} band y={by0}..{by1}: "
                f"uniform={uniform} color={fmt_color(first)} rgb={first} "
                f"equals_clear({CLEAR_HEX})={equals_clear} "
                f"non_clear_px={nonbg} sample_colors={sample_s}"
            )
            if first is None:
                errs.append(f"1600x1000 {band_name} band y={by0}..{by1} is empty")
                continue
            band_colors[band_name] = first
            if not uniform:
                errs.append(
                    f"1600x1000 {band_name} band y={by0}..{by1} is not one uniform RGB colour "
                    f"(samples {sample_s})"
                )
        if (
            "top" in band_colors
            and "bottom" in band_colors
            and band_colors["top"] != band_colors["bottom"]
        ):
            errs.append(
                f"1600x1000 top/bottom letterbox band colours differ: "
                f"top={fmt_color(band_colors['top'])} rgb={band_colors['top']} vs "
                f"bottom={fmt_color(band_colors['bottom'])} rgb={band_colors['bottom']}"
            )
        # Content region (not a letterbox band): scaled top bar y_logical 0..44
        # -> y 50..105 and status line y_logical 692..720 -> y 915..950. Non-bg
        # is relative to viewport clear #12161D. Extra sub-counts printed for
        # diagnosis; the assertion is on x>=1300, y=50..949.
        content_n = region_nonbg(img_1600x1000, 1300, 1599, 50, 949)
        top_content_n = region_nonbg(img_1600x1000, 1300, 1599, 50, 110)
        bot_content_n = region_nonbg(img_1600x1000, 1300, 1599, 900, 949)
        print(
            f"  1600x1000 content x=1300..1599 y=50..949: non-bg={content_n} "
            f"(top y=50..110: {top_content_n}, bottom y=900..949: {bot_content_n})"
        )
        if content_n <= 0:
            errs.append(
                "1600x1000 content region x>=1300, y=50..949 has 0 non-background pixels "
                "(expected scaled chrome)"
            )

    # 4. 1024x600 scale min(1024/1280, 600/720)=0.8 -> content 1024x576
    # centred vertically, 12px top/bottom window-level letterbox bands (rows
    # y 0..11 and y 588..599). The band colour is measured, not assumed:
    # observed pure black (0,0,0), while the viewport background clear colour
    # is #12161D (18,22,29). Require each band to be one uniform RGB colour
    # (and top == bottom as a measured consistency check); do NOT require the
    # band colour to equal CLEAR.
    img_1024x600 = load_image("window 1024x600", img_1024x600_path, 1024, 600, errs)
    if img_1024x600 is not None:
        band_colors = {}
        for band_name, by0, by1 in (("top", 0, 11), ("bottom", 588, 599)):
            first, uniform, nonbg, samples = scan_band(img_1024x600, by0, by1)
            sample_s = [fmt_color(c) for c in sorted(samples)]
            equals_clear = first == CLEAR
            print(
                f"  1024x600 {band_name} band y={by0}..{by1}: "
                f"uniform={uniform} color={fmt_color(first)} rgb={first} "
                f"equals_clear({CLEAR_HEX})={equals_clear} "
                f"non_clear_px={nonbg} sample_colors={sample_s}"
            )
            if first is None:
                errs.append(f"1024x600 {band_name} band y={by0}..{by1} is empty")
                continue
            band_colors[band_name] = first
            if not uniform:
                errs.append(
                    f"1024x600 {band_name} band y={by0}..{by1} is not one uniform RGB colour "
                    f"(samples {sample_s})"
                )
        if (
            "top" in band_colors
            and "bottom" in band_colors
            and band_colors["top"] != band_colors["bottom"]
        ):
            errs.append(
                f"1024x600 top/bottom letterbox band colours differ: "
                f"top={fmt_color(band_colors['top'])} rgb={band_colors['top']} vs "
                f"bottom={fmt_color(band_colors['bottom'])} rgb={band_colors['bottom']}"
            )
        # Content region (not letterbox bands): scaled layout
        # y_content = 12 + 0.8 * y_logical. Timeline bar y_logical 612..692 ->
        # y 501.6..565.6; status line y_logical 692..720 -> y 565.6..588. Band
        # y=560..587 therefore covers the bottom of the scaled timeline bar
        # (solid C_PANEL fill) plus the scaled status line (border + text), both
        # missing in the buggy build. Non-bg is relative to viewport clear #12161D.
        bottom_n = region_nonbg(img_1024x600, 0, 1023, 560, 587)
        print(
            f"  1024x600 bottom content x=0..1023 y=560..587 "
            f"(scaled timeline bar bottom + status line): non-bg={bottom_n}"
        )
        if bottom_n <= 0:
            errs.append(
                "1024x600 bottom content rows y=560..587 have 0 non-background pixels "
                "(expected scaled timeline bar + status line)"
            )
        # Content region (not a letterbox band): Project panel
        # x_logical 960..1280 -> x 768..1024; panel y_logical 44..612 ->
        # y 47.2..501.6. Check columns just inside the right edge
        # (x=1000..1023) inside that vertical span (y=48..501), which are solid
        # C_PANEL fill when the right edge is not clipped. Non-bg is relative to
        # viewport clear #12161D (18,22,29).
        right_n = region_nonbg(img_1024x600, 1000, 1023, 48, 501)
        print(
            f"  1024x600 right edge columns x=1000..1023 y=48..501 "
            f"(Project panel): non-bg={right_n}"
        )
        if right_n <= 0:
            errs.append(
                "1024x600 right edge columns x>=1000 y=48..501 have 0 non-background pixels "
                "(expected Project panel edge not clipped)"
            )

    # 5. 1280x720 after resizes must still equal the baseline (no drift).
    img_back = load_image(
        "window back 1280x720", img_back_path, 1280, 720, errs
    )
    if base is not None and img_back is not None:
        res = diff_images(base, img_back, "back 1280x720 vs baseline", errs)
        if res is not None:
            diffs, bbox = res
            print(f"  1280x720 back diff vs p0_1_shell.png: {diffs} differing pixels")
            if diffs != 0:
                bbox_s = f" (bbox x {bbox[0]}..{bbox[1]} y {bbox[2]}..{bbox[3]})" if bbox else ""
                errs.append(
                    f"window back 1280x720 differs from baseline p0_1_shell.png "
                    f"by {diffs} pixels{bbox_s} (drift after resizes)"
                )

    if errs:
        for e in errs:
            print(f"  error: {e}")
        sys.exit(1)


if __name__ == "__main__":
    main()
PY
py_rc=$?
if [ "$c22_rc_ok" -eq 0 ]; then
  echo "  error: one or more window.shot invocations exited non-zero (see tails above)"
fi
if [ "$c22_rc_ok" -eq 1 ] && [ "$py_rc" -eq 0 ]; then
  pass "CHECK 22 window resize (canvas_items+keep: 1280x720 diff=0, 1600x900 fills, 1600x1000/1024x600 letterbox bands uniform, resize round-trip diff=0, baseline sha ok)"
else
  fail "CHECK 22 window resize (canvas_items+keep: 1280x720 diff=0, 1600x900 fills, 1600x1000/1024x600 letterbox bands uniform, resize round-trip diff=0, baseline sha ok)"
fi

# ---- Check 10 (criterion 9): no ERROR / SCRIPT ERROR in any Godot log ------
logs=()
for f in "$OUT/import.log" "$OUT/run1.log" "$OUT/run2.log" "$OUT/unknown.log" \
  "$OUT/step.log" "$OUT/save.log" "$OUT/load.log" "$OUT/shot.log" \
  "$OUT/view.log" "$OUT/measure.log" "$OUT/input_selftest.log" \
  "$OUT/window_1280.log" "$OUT/window_1600x900.log" \
  "$OUT/window_1600x1000.log" "$OUT/window_1024x600.log" \
  "$OUT/window_back_1280.log" \
  "$OUT/import_retry.log" "$OUT/demo.log" "$OUT/check11.log" "$OUT/width.log" \
  "$OUT/errors.log" "$OUT/undo.log" "$OUT/save_demo.log" "$OUT/budget.log" \
  "$OUT/measure_demo.log" "$OUT/bench.log" "$OUT/shot_roads.log"; do
  if [ -f "$f" ]; then
    logs+=("$f")
  fi
done

if [ "${#logs[@]}" -eq 0 ]; then
  echo "  no Godot logs found"
  fail "CHECK 10 no ERROR/SCRIPT ERROR in Godot logs"
else
  echo "  logs checked: ${logs[*]}"
  hits=""
  for f in "${logs[@]}"; do
    m="$(grep -nE 'ERROR|SCRIPT ERROR' "$f" || true)"
    if [ -n "$m" ]; then
      hits="${hits}${f}:${m}"$'\n'
    fi
  done
  if [ -n "$hits" ]; then
    printf '%s' "$hits"
    fail "CHECK 10 no ERROR/SCRIPT ERROR in Godot logs"
  else
    pass "CHECK 10 no ERROR/SCRIPT ERROR in Godot logs (${#logs[@]} files)"
  fi
fi

# ---- Summary ----------------------------------------------------------------
echo "---"
if [ "$FAILS" -eq 0 ]; then
  echo "GATE: PASS"
  exit 0
else
  echo "failed checks: $FAILS"
  echo "GATE: FAIL"
  exit 1
fi
