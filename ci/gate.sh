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
    pass "CHECK 3 smoke dump schema (canonical sorted keys, initial values, render_stats keys)"
  else
    fail "CHECK 3 smoke dump schema (canonical sorted keys, initial values, render_stats keys)"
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
    if "render_stats" in state:
        errs.append("state contains render_stats")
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
  pass "CHECK 6 save/load byte-identical, .osim schema/size"
else
  fail "CHECK 6 save/load byte-identical, .osim schema/size"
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

# ---- Check 11: window resize (canvas_items + keep, letterbox bands) --------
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

c11_rc_ok=1
report_shot_rc "1280x720" "$rc_w1280" "$OUT/window_1280.log" || c11_rc_ok=0
report_shot_rc "1600x900" "$rc_w1600x900" "$OUT/window_1600x900.log" || c11_rc_ok=0
report_shot_rc "1600x1000" "$rc_w1600x1000" "$OUT/window_1600x1000.log" || c11_rc_ok=0
report_shot_rc "1024x600" "$rc_w1024x600" "$OUT/window_1024x600.log" || c11_rc_ok=0
report_shot_rc "back 1280x720" "$rc_wback1280" "$OUT/window_back_1280.log" || c11_rc_ok=0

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
if [ "$c11_rc_ok" -eq 0 ]; then
  echo "  error: one or more window.shot invocations exited non-zero (see tails above)"
fi
if [ "$c11_rc_ok" -eq 1 ] && [ "$py_rc" -eq 0 ]; then
  pass "CHECK 11 window resize (canvas_items+keep: 1280x720 diff=0, 1600x900 fills, 1600x1000/1024x600 letterbox bands uniform, resize round-trip diff=0, baseline sha ok)"
else
  fail "CHECK 11 window resize (canvas_items+keep: 1280x720 diff=0, 1600x900 fills, 1600x1000/1024x600 letterbox bands uniform, resize round-trip diff=0, baseline sha ok)"
fi

# ---- Check 10 (criterion 9): no ERROR / SCRIPT ERROR in any Godot log ------
logs=()
for f in "$OUT/import.log" "$OUT/run1.log" "$OUT/run2.log" "$OUT/unknown.log" \
  "$OUT/step.log" "$OUT/save.log" "$OUT/load.log" "$OUT/shot.log" \
  "$OUT/view.log" "$OUT/measure.log" "$OUT/input_selftest.log" \
  "$OUT/window_1280.log" "$OUT/window_1600x900.log" \
  "$OUT/window_1600x1000.log" "$OUT/window_1024x600.log" \
  "$OUT/window_back_1280.log" "$OUT/import_retry.log"; do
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
