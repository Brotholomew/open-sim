#!/usr/bin/env bash
# P0.1 validation gate for open-sim.
# Run from the repo root:  bash ci/gate.sh
# Exits 0 only when every check passes. Prints one PASS/FAIL line per check
# plus the real measured outputs (sha256, timings, render stats, PNG dims, ...).

set -u
set -o pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || { echo "FAIL PREP cannot cd to repo root"; echo "GATE: FAIL"; exit 1; }

# ---- Pinned toolchain defaults (overridable from the environment) -----------
GODOT="${GODOT:-/srv/shared/workspaces/sim-research/spikes/engine-stack/tools/Godot_v4.8-stable_linux.x86_64}"
export RUSTUP_HOME="${RUSTUP_HOME:-/srv/shared/workspaces/sim-research/toolchain/rustup}"
export PATH="/srv/shared/workspaces/sim-research/toolchain/cargo/bin:$PATH"
export CARGO_HOME="${CARGO_HOME:-$ROOT/.cargo-home}"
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

# ---- PREP: build sim-gdext and stage the .so into the Godot project ---------
SO="godot/addons/sim_core/bin/libsim_gdext.so"
NEED_BUILD=0
if [ ! -f "$SO" ]; then
  NEED_BUILD=1
else
  for p in sim-gdext/src sim-core/src Cargo.toml sim-gdext/Cargo.toml sim-core/Cargo.toml; do
    if [ -e "$p" ]; then
      hit="$(find "$p" -type f -newer "$SO" 2>/dev/null | head -n 1 || true)"
      if [ -n "$hit" ]; then
        NEED_BUILD=1
        break
      fi
    fi
  done
fi

if [ "$NEED_BUILD" -eq 1 ]; then
  echo "PREP: building sim-gdext (release) ..."
  if ! cargo build --release -p sim-gdext > "$OUT/build.log" 2>&1; then
    echo "--- tail out/build.log ---"
    tail -n 40 "$OUT/build.log" 2>/dev/null || true
    fail "PREP build"
    echo "GATE: FAIL"
    exit 1
  fi
  mkdir -p godot/addons/sim_core/bin
  if ! cp target/release/libsim_gdext.so "$SO" || [ ! -f "$SO" ]; then
    echo "--- failed to stage $SO ---"
    fail "PREP build"
    echo "GATE: FAIL"
    exit 1
  fi
  pass "PREP build (built sim-gdext release, staged $SO)"
else
  pass "PREP build (up to date: $SO)"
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
sha_before="$(sha "$OUT/city_before.json")"
sha_after="$(sha "$OUT/city_after.json")"
stderr_msg="$(tr '\n' ' ' < "$OUT/unknown_stderr.txt" 2>/dev/null | head -c 400 || true)"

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

if [ "$png_ok" -eq 1 ] && [ "$rc_shell" -eq 0 ] && [ "$rc_view" -eq 0 ] \
  && [ -n "$sha_shell" ] && [ "$sha_shell" = "$sha_view" ]; then
  pass "CHECK 7 PNG 1280x720 and camera script view sha256 matches plain shot"
else
  if [ -n "$sha_shell" ] && [ -n "$sha_view" ] && [ "$sha_shell" != "$sha_view" ]; then
    echo "  note: shell and view PNG bytes differ. scripts/p0_1_camera.json only sets the initial camera,"
    echo "        so investigate camera state sync / render determinism (yaw-pitch order, one-frame lag,"
    echo "        or asynchronous scene content) before weakening this check."
  fi
  fail "CHECK 7 PNG 1280x720 and camera script view sha256 matches plain shot"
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

# ---- Check 9: no ERROR / SCRIPT ERROR in any Godot log produced above ------
logs=()
for f in "$OUT/import.log" "$OUT/run1.log" "$OUT/run2.log" "$OUT/unknown.log" \
  "$OUT/step.log" "$OUT/save.log" "$OUT/load.log" "$OUT/shot.log" \
  "$OUT/view.log" "$OUT/measure.log"; do
  if [ -f "$f" ]; then
    logs+=("$f")
  fi
done

if [ "${#logs[@]}" -eq 0 ]; then
  echo "  no Godot logs found"
  fail "CHECK 9 no ERROR/SCRIPT ERROR in Godot logs"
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
    fail "CHECK 9 no ERROR/SCRIPT ERROR in Godot logs"
  else
    pass "CHECK 9 no ERROR/SCRIPT ERROR in Godot logs (${#logs[@]} files)"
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
