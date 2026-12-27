# open-sim — P0.1 shell extended by P0.2: agent control surface reference

Every UI widget, keyboard shortcut and agent-CLI operation calls the same GDScript
`Dispatcher` (a thin wrapper over the gdext `SimCore` class, which delegates to the pure
Rust `sim-core` crate). There is no game logic in the Godot chrome. The P0.1 shell is
extended (not forked) by the P0.2 **lane-level road builder**: a road is a communication
lane — a centreline (polyline or circular arc) placed on the map, customised with lanes
per direction (pedestrian, bike, car, transit, mixed), sidewalk, trees, material, level
(small/medium/large) and a reserved strip on both sides. Roads form a planar graph in
`sim-core`; the bounded faces of that graph minus the road stroke are the derived
**blocks**. Every P0.2 feature is reachable through the same `Dispatcher` and the same
agent commands as the UI. This document is the complete P0.1 + P0.2 contract: CLI
operations, script format, every command with arguments, units, results and errors,
undo/redo, render measurement and the geometry-rebuild benchmark, canonical dump schema
(including roads, projects, selection, road_preset/road_draft and derived blocks), the
block-face algorithm, `view_json`, the `.osim` save format, and the Godot shell controls
(including the roads lane panel).

## 1. Invocation

```
$GODOT [--headless] --path godot -- <op> [arg] [<op> [arg] ...]
```

- Everything after `--` is the agent CLI. Arguments are processed **left to right**.
- On success the process exits **0** after running all operations.
- On the first failure the CLI writes a human-readable message (including the error code)
  to **stderr**, does not run the remaining operations, and exits **non-zero** (1).
- Paths given to CLI operations and to `save`/`load` resolve against the **repo root**
  (the parent directory of `godot/`), regardless of the process working directory.
  Absolute paths are used as given.
- `--headless` is for `run`/`dump`/`save`/`load`/`seed`. `shot`, `window.shot`,
  `render.measure` and `input.selftest` need a real windowed session: run them windowed
  under xvfb (`xvfb-run -a -s "-screen 0 1280x720x24" ... --path godot ...`; for
  `window.shot` the xvfb screen must fit the requested window, e.g. `1920x1080x24` covers
  1600x1000). `bench.rebuild` also reports real `draw_calls` only when windowed (0 under
  `--headless`). Under `--headless`, Godot's `RenderingServer` reports zero rendering
  info and `Input.parse_input_event` never reaches a real window, which is expected.
- Per rule 8 of the card, the Godot log of every scripted run must contain no `ERROR` /
  `SCRIPT ERROR` line.

Documented invocations:

```bash
# deterministic smoke run + dump (headless)
$GODOT --headless --path godot -- run scripts/p0_1_smoke.json dump out/p0_1_state.json

# windowed screenshot of the shell (initial camera)
xvfb-run -a -s "-screen 0 1280x720x24" $GODOT --path godot -- shot out/p0_1_shell.png

# scripted run and shot under xvfb
xvfb-run -a -s "-screen 0 1280x720x24" $GODOT --path godot -- \
  run scripts/p0_1_camera.json shot out/p0_1_view.png

# windowed input self-test (synthesized InputEvents through the real chrome)
xvfb-run -a -s "-screen 0 1280x720x24" $GODOT --path godot -- \
  input.selftest out/p0_1_input_selftest.json

# windowed screenshot at a resized window (canvas_items stretch; 1920x1080 xvfb screen)
xvfb-run -a -s "-screen 0 1920x1080x24" $GODOT --path godot -- \
  window.shot 1600x900 out/p0_1_window_1600x900.png

# P0.2 demo network (1 project, 2 arterial arcs, 2 side streets, r1 selected + camera)
# deterministic run + canonical dump (headless)
$GODOT --headless --path godot -- run scripts/p0_2_demo.json dump out/p0_2_state.json

# P0.2 screenshot evidence: demo network with the arterial selected + lane panel open
xvfb-run -a -s "-screen 0 1280x720x24" $GODOT --path godot -- \
  run scripts/p0_2_roads.json shot out/p0_2_roads.png

# render.measure in the demo state (xvfb; builds out/city_18_measure.json = demo + render.measure)
python3 - <<'PY'
import json
demo = json.load(open("scripts/p0_2_demo.json"))
demo.append({"cmd": "render.measure", "frames": 30})
json.dump(demo, open("out/city_18_measure.json", "w"))
PY
xvfb-run -a -s "-screen 0 1280x720x24" $GODOT --path godot -- \
  run out/city_18_measure.json dump out/city_p0_2_measure_state.json

# bench.rebuild in the demo state (xvfb; builds out/city_19_bench.json = demo +
# bench.rebuild; writes the result object to out/city_bench.json as evidence)
python3 - <<'PY'
import json
demo = json.load(open("scripts/p0_2_demo.json"))
demo.append({"cmd": "bench.rebuild", "samples": 30})
json.dump(demo, open("out/city_19_bench.json", "w"))
PY
xvfb-run -a -s "-screen 0 1280x720x24" $GODOT --path godot -- run out/city_19_bench.json
```

### CLI operations

| Op | Argument | Effect |
|---|---|---|
| `run` | `<script.json>` | Reads a JSON array of command objects and dispatches them in order. Stops at the first failure, prints the error to stderr, exits non-zero. Script-file errors are `io_error` (cannot open) or `bad_script` (not a JSON array, step not an object, missing/non-string `cmd`, `args` not an object). |
| `dump` | `<out.json>` | Writes the canonical dump (`SimCore.dump_json` with the current `render_stats`, including the derived `blocks`) to the path (creates/overwrites). |
| `shot` | `<out.png>` | Waits for a rendered frame and writes a 1280×720 PNG (viewport capture after `RenderingServer.frame_post_draw`). Needs a real display — use xvfb, not `--headless`. |
| `window.shot` | `<W>x<H> <out.png>` | Resizes the OS window to W×H (min_size temporarily cleared and restored for windows below 1280×720), waits a fixed deterministic frame count, then captures the real window content via an Xvfb screen grab (window moved to (0,0), cropped to W×H) and writes a W×H PNG for all sizes: under `canvas_items` stretch the 1280×720 logical canvas is scaled uniformly by `min(W/1280, H/720)` and centred; measured window-level letterbox bands are black `#000000` (the root viewport/clear background is `#12161D`). Prints one stdout line: `window.shot: window=<w>x<h> image=<iw>x<ih> canvas_scale=<scale>`. Dispatches no command and changes no state (`last_cmd`, day, camera untouched); bad args / write failure is a normal `_fail(...)` stderr with non-zero exit. Needs a real windowed session (xvfb, not `--headless`) with the xvfb screen at least as large as the window (e.g. `1920x1080`), like `shot`; `shot` itself is unchanged (1280×720). |
| `save` | `<path>` | Dispatches `{"cmd":"save","path":"<path>"}` (relative to repo root). |
| `load` | `<path>` | Dispatches `{"cmd":"load","path":"<path>"}` (relative to repo root). |
| `seed` | `<n>` | Calls `Dispatcher.new_world(n)` (not a core command): resets the simulation to a fresh world with seed `n` — initial state as §6 with `seed` set to `n` (initial date `2026-01-01`, day 0, paused, speed 1, tool `select`, `unlimited` budget, empty roads/projects/parcels/recreations/blocks, `road_preset: "custom"`, `road_draft: null`, `selection: null`) — clears the undo/redo stacks and discards `render_stats`; `last_cmd` resets to `select`. |
| `input.selftest` | `<out.json>` | Windowed-only interactive self-test: synthesizes mouse/keyboard `InputEvent`s, feeds them through `Input.parse_input_event` into the real chrome `_gui_input` / `_input`, checks the input paths, resets state and writes the evidence JSON described in §11. Needs xvfb, not `--headless`. |

`bench.rebuild` and `render.measure` are **not** bare CLI operations: they are commands
dispatched through `run` (or the Dispatcher) — e.g.
`{"cmd":"bench.rebuild","samples":30}` and `{"cmd":"render.measure","frames":30}` — see
§3.4/§5.

Unknown operations, missing arguments and non-integer seed values are CLI failures
(stderr + non-zero exit). `dump`, `shot`, `save`, `load`, `input.selftest`, `run` and
`seed` each consume exactly one argument; `window.shot` consumes two (`<W>x<H>` and
`<out.png>`), and bad/missing arguments for it are a CLI failure.

## 2. Script files

A script is a JSON **array** of command objects executed in order:

```json
[
  {"cmd": "tool.set", "tool": "road"},
  {"cmd": "camera.orbit", "yaw_delta": 10.0, "pitch_delta": -5.0}
]
```

- Command fields are **flat** (`{"cmd":"...", ...args}`); this is the canonical form used
  in `scripts/*.json` and generated gate scripts.
- An empty array is a valid no-op.
- The first failing command stops the whole script: the error is printed to stderr and
  the CLI exits non-zero; commands after the failure are not executed.
- Script-file errors happen before any command runs and are also reported on stderr with a
  non-zero exit: `io_error` if the script file cannot be opened; `bad_script` if the file
  is not a JSON array, a step is not an object, a step has no string `cmd`, or a step's
  `args` is present but not an object.
- `Dispatcher` also accepts a nested `"args": {...}` object and flattens it into the
  command object, but scripts should use the flat form.
- Each command runs through `SimCore.dispatch(cmd_json)`, which returns a canonical reply
  envelope:

```json
{"cmd":"<cmd>","ok":true,"result":<json>}
{"cmd":"<cmd>","error":"<code>","message":"<text>","ok":false}
```

A failed command never changes core state (history is not pushed). The view's
`last_cmd` is updated to the dispatched command name, including rejected commands.

## 3. Commands

Units: lengths/distances/targets in **metres (m)**, angles in **degrees (°)**, timeline
in **days** (integer), speed in **×** (1, 4, 8), frame time and rebuild time in
**milliseconds (ms)**. All numeric camera arguments are JSON numbers; clamps are applied
by `sim-core`.

### 3.1 World, tools, selection

| Command | Arguments | Result (`result`) | Errors / notes |
|---|---|---|---|
| `world.set_seed` | `{"seed": int}` | `{"seed": n}` | `bad_args` if `seed` is missing/not an integer. Recorded in undo history. |
| `tool.set` | `{"tool": "select"\|"road"\|"zone"\|"recreation"\|"parcel"\|"delete"}` | `{"tool": "<tool>"}` | `bad_args` for any other/missing tool. Recorded in undo history. |
| `select.clear` | none | `{"selection": null}` | Always succeeds; clears selection (already null stays null). Recorded in undo history. |
| `select.set` | `{"id": string \| int}` | `{"selection": {"id": "rN", "kind": "road"}}` | Finds a **road** by id and selects it. `bad_args` if `id` is missing or not a string/integer (booleans, floats, null, arrays, objects); an integer never matches any road → `not_found`; a string with no matching road → `not_found`. Failure leaves state unchanged. Recorded in undo history on success. |
| `select.area` | `{"x0": num, "z0": num, "x1": num, "z1": num}` (metres) | `{"ids": ["r1", ...]}` | Sorted ids of roads whose **centreline midpoint** lies in the box `min(x0,x1)..=max(x0,x1)`, `min(z0,z1)..=max(z0,z1)` (inclusive; swapped corners are normalised). Midpoint: polyline midpoint by arc length, arc point at `start_deg + sweep_deg/2`. `bad_args` if any of the four numbers is missing/not a number. Read-only: no state change, **not** recorded in undo history; an empty box/result is `{"ids":[]}` (no longer `not_found`). |
| `camera.focus` | `{"id"?: string \| int}` | `{"camera": {...}}` | With `id`: sets `target_x`/`target_z` to that road's centreline midpoint, keeping `distance`/`yaw`/`pitch`; `not_found` if no road has that id (integers never match); `bad_args` if `id` is present but neither a string nor an integer. Without `id`: focuses the selected road, else `no_selection`. Recorded in undo history on success. |

### 3.2 Camera

All successful camera commands return `{"camera": {distance,pitch,target_x,target_z,yaw}}`
(the updated camera object, same fields as the dump) and are recorded in undo history.

| Command | Arguments | Semantics |
|---|---|---|
| `camera.set` | `{"target_x": num, "target_z": num, "distance": num, "yaw": num, "pitch": num}` — all five required | Sets all five camera fields. `distance` clamped to `[20, 2000]` m; `pitch` clamped to `[5, 89]`°; `yaw` stored as given (must be finite). `bad_args` for missing/non-number/overflowing values. |
| `camera.orbit` | `{"yaw_delta": num, "pitch_delta": num}` — degrees, both required | `yaw += yaw_delta`; `pitch = clamp(pitch + pitch_delta, 5, 89)`. `bad_args` if either is missing/not a number, or `yaw` overflows to non-finite. |
| `camera.pan` | `{"dx": num, "dz": num}` — metres, both required | `target_x += dx`, `target_z += dz`. `bad_args` if missing/non-number/overflow. |
| `camera.zoom` | `{"distance": num}` — absolute distance in metres | Sets distance, clamped to `[20, 2000]` m. `bad_args` if missing/non-number. |
| `camera.focus` | `{"id"?: string \| int}` | P0.2: with `id` focuses that road's centreline midpoint (`not_found` if absent); without `id` focuses the selected road or `no_selection`; returns `{"camera": {...}}`, recorded on success (see §3.1). |

### 3.3 Timeline

| Command | Arguments | Result (`result`) | Errors / notes |
|---|---|---|---|
| `timeline.play` | none | `{"playing": true}` | Sets `playing = true`. Recorded in undo history. |
| `timeline.pause` | none | `{"playing": false}` | Sets `playing = false`. Recorded in undo history. |
| `timeline.speed` | `{"x": 1 \| 4 \| 8}` — integer | `{"speed": x}` | `bad_args` if `x` missing/non-integer; `bad_speed` for any integer other than 1, 4, 8. Recorded in undo history. |
| `timeline.step` | `{"days"?: int >= 1}` — default `1` | `{"day": new_day, "date": "YYYY-MM-DD"}` | Only while paused; if `playing` is true → `timeline_playing`. `days` must be an integer ≥ 1 (default 1) else `bad_args`; adds `days` to `day` and recomputes `date` (overflow → `bad_args`). Recorded in undo history. |
| `timeline.set_day` | `{"day": int >= 0}` | `{"day": day, "date": "YYYY-MM-DD"}` | `bad_args` if missing, not an integer, or negative. Recorded in undo history. |

`date` is derived from `day` with epoch **day 0 = 2026-01-01** (fixed Gregorian epoch
arithmetic; e.g. day 0 → `2026-01-01`, day 31 → `2026-02-01`, day 59 → `2026-03-01`,
day 789 → `2028-02-29`).

### 3.4 History, budget, persistence, measurement

| Command | Arguments | Result (`result`) | Errors / notes |
|---|---|---|---|
| `undo` | none | `{"undone": bool, "undo": n_undo_left, "redo": n_redo_left}` | Pops the undo stack and pushes current state to redo. Empty stack is a successful no-op (`undone: false`). Not itself recorded on the undo stack. |
| `redo` | none | `{"redone": bool, "undo": n_undo_left, "redo": n_redo_left}` | Pops the redo stack and pushes current state to undo. Empty stack is a successful no-op (`redone: false`). |
| `budget.get` | none | `{"mode": "unlimited"}` | Read-only; no state change; never recorded in undo history. Money is informational only and never gates any command (budget stays unlimited). |
| `save` | `{"path"?: string}` — default `out/city.osim` | `{"bytes": N, "path": "<absolute path>"}` | Writes canonical `.osim` (see §8). The Dispatcher resolves a relative path against the repo root, so `result.path` is the **absolute** resolved path. `bad_args` for empty/non-string path; `io_error` on write failure. Not recorded in undo history (history stacks untouched). |
| `load` | `{"path"?: string}` — default `out/city.osim` | `{"path": "<absolute path>"}` | Reads and validates `.osim`, replaces state, clears undo and redo stacks. `result.path` is the **absolute** resolved path (Dispatcher resolves relative paths against the repo root). `bad_args` for empty/non-string path; `io_error` on read failure; `bad_format` for malformed/invalid content; `bad_version` for an unsupported integer version. Not recorded as an undo step. |
| `render.measure` | `{"frames"?: int 1..100000}` — default `30` | `{"frames": N, "draw_calls": int, "primitives": int, "instances": 4096, "frame_p95_ms": number}` (core validates `frames`; the Godot Dispatcher performs the sampling and fills `render_stats` and the reply) | `bad_args` if `frames` is present and not an integer in `1..=100000`. Measurement only, no undo-history entry; see §5. |
| `bench.rebuild` | `{"samples"?: int 1..100000}` — default `30` | `{"samples": N, "mean_ms": num, "p95_ms": num, "max_ms": num, "draw_calls": int}` (core validates `samples` and returns `{"samples":N}`; the Godot Dispatcher samples the geometry rebuild, fills the reply and writes `out/city_bench.json`) | `bad_args` if `samples` is present and not an integer in `1..=100000`. Read-only: no core state/history change, never recorded; rejections do not write the evidence file. P0.2 (D4.4); exact semantics in §5. |
| `project.create` | `{"name"?: string}` — default `"project"`; if given must be a non-empty string | project record `{"forecast":{...},"id":"pN","name":"...","road_ids":[],"state":"draft"}` | P0.2: creates draft project `pN` (next numeric suffix) and returns the record. `bad_args` if `name` is present but not a non-empty string. Recorded in undo history. The P0.1 `not_available_in_p0_1` special case is **removed**; the shell's New project button dispatches `project.create {"name":"draft"}`. Older `project.*` names stay `unknown_cmd` until P0.5. See §3.5. |
| any other command | — | — | Error `unknown_cmd` (e.g. `{"cmd":"nope"}`), no state change. |

Argument validation failures are reported as `bad_args`; malformed command JSON (invalid
JSON, non-object, missing/non-string `cmd`) also returns `bad_args` with `"cmd":""`. All
error replies leave core state unchanged. The error code `unknown_cmd` is used for
unrecognised command names, including future-phase commands (e.g. `project.delete`).

### 3.5 Roads (lane-level road builder), presets, forecast and projects

A road is created from a centreline (polyline or circular arc) and a lane configuration.
Its derived fields — `width_m`, `trees.count`, and `forecast` on roads and projects — are
never stored; they are recomputed from the primary fields (§6). Money is informational:
`cost`/`duration_days` never gate any command and `budget` stays `"unlimited"`.

#### Road commands

Every full-success road result is the full **road record** (11 keys, §6); `road.place`
with a single `point` returns the draft instead. For all `road.*` commands that take
`id`, the id must be a non-empty string (`bad_args` otherwise) and must name an existing
road (`road_not_found` otherwise — project ids are checked with `project_not_found`).

| Command | Arguments | Result (`result`) | Errors / notes |
|---|---|---|---|
| `road.preset` | `{"preset": "street_2"\|"arterial_4"\|"custom"}` | `{"preset": "<preset>"}` | Sets `road_preset` (the default lane config read by `road.place`/`road.finish`). `bad_args` if `preset` missing/not a string; `invalid_preset` for any other string. Recorded. |
| `road.place` | Exactly one of `point: [x,z]` (draft click), `points: [[x,z],...]` (polyline, ≥2), `arc: {center:[x,z], radius, start_deg, sweep_deg}`. Optional on a full place (`points`/`arc`): `level`, `material`, `sidewalk_m`, `reserve_m`, `trees: {enabled?, spacing_m?}`, `lanes: [{id?, dir, type, count},...]`, `project_id`. Units: metres/degrees. | Single `point`: `{"draft":{"points":[[x,z],...]}}` (appends to `road_draft`, creating it if null). `points`/`arc`: full road record. | More than one or none of `point`/`points`/`arc` → `bad_args`. Shape/type errors → `bad_args`. Geometry: <2 points, zero total length, non-finite, `radius <= 0` or `sweep_deg == 0` → `bad_geometry`. Overrides validated in order lanes (`unknown_lane_type`/`invalid_dir`/`invalid_lane_count`/`duplicate_lane_id`/`no_lanes`), `level` (`invalid_level`), `material` (`invalid_material`), `sidewalk_m` 0..=10 (`invalid_sidewalk`), `reserve_m` 0..=20 (`invalid_reserve`), `trees` (`bad_args`), `project_id` (`project_not_found` for an unknown non-empty string, `bad_args` for other non-string/null values). With no `project_id` (or `project_id: null`) the new road attaches to the **newest** project (last in `projects`) if any, else `project_id: null`. A full place validates everything before commit. A `point` click is recorded (undo pops the point); optional fields on a `point` call are ignored. `sweep_deg` may be negative (clockwise). Unknown extra fields are ignored. Recorded. |
| `road.finish` | none | full road record | Commits `road_draft` (needs ≥ 2 points, else `empty_draft`) as a new road using the current `road_preset` defaults with no overrides, attaches to the newest project (if any), clears `road_draft`. Coincident points / zero length → `bad_geometry` (draft preserved). Recorded. |
| `road.cancel` | none | `{"draft": null}` | Discards `road_draft` (no-op if none). Recorded (even when already null). |
| `road.set_lanes` | `{"id", "lanes": [{"id"?, "dir", "type", "count"}, ...]}` plus optional `sidewalk_m`, `trees: {enabled?, spacing_m?}`, `material`, `level`, `reserve_m` | full road record | Full-list replace of `lanes` (order preserved; missing lane `id` → `"<road>-l<position>"` 1-based position in the list; explicit id must be a non-empty string; ids unique within the road, sharing a lane id with another road is allowed). `lanes` required (`bad_args` if missing); empty list → `no_lanes`. Lane errors: `invalid_dir`, `unknown_lane_type`, `invalid_lane_count` (count not an integer 1..=6, including missing/non-number/`1.5`), `duplicate_lane_id`. Optional overrides use the same validation as their setters. Everything is validated **before** any change (atomic); on error the dump is byte-identical and history untouched. Recorded. |
| `road.set_sidewalk` | `{"id", "width_m"?: num 0..=10, "enabled"?: bool, "side"?: "both"}` | full road record | `side` may only be `"both"` (`bad_args` otherwise, including non-string). `width_m` outside 0..=10 → `invalid_sidewalk`; non-number → `bad_args`. `enabled` non-bool → `bad_args`. Semantics: `enabled: false` → sidewalk 0 (wins over `width_m`); else `width_m` given → that width (0 allowed); else `enabled: true` → 2.5 (default width); nothing given (`{"id"}`) is a successful no-op returning the unchanged road (still recorded). Both sides symmetric. Recorded. |
| `road.set_trees` | `{"id", "enabled"?: bool, "spacing_m"?: num > 0}` | full road record | At least one of `enabled`/`spacing_m` required else `bad_args`; `enabled` non-bool or `spacing_m` non-finite/≤ 0 → `bad_args` (spacing is not range-limited). `trees.count` recomputed (`floor(2·length_m/spacing_m)` if enabled else 0). Recorded. |
| `road.set_material` | `{"id", "material": "asphalt"\|"concrete"\|"cobble"\|"gravel"}` | full road record | Missing/non-string → `bad_args`; other string → `invalid_material`. Recorded. |
| `road.set_level` | `{"id", "level": "small"\|"medium"\|"large"}` | full road record | Missing/non-string → `bad_args`; other string → `invalid_level`. Recorded. |
| `road.set_reserve` | `{"id", "reserve_m": num 0..=20}` | full road record | Missing/non-number → `bad_args`; outside 0..=20 → `invalid_reserve`. Both sides symmetric. Recorded. |
| `road.forecast` | `{"id"?: string}` | With `id`: that road's forecast object `{"cost":int,"duration_days":int,"impact":{...}}` (no id wrapper). Without `id`: `{"projects":[{"forecast":{...},"id":"pN"},...],"roads":[{"forecast":{...},"id":"rN"},...]}` in insertion order. | `bad_args` if `id` is present but not a non-empty string; unknown id → `road_not_found`. Read-only: no state change, **not** recorded in history. |
| `road.delete` | `{"id"}` | `{"deleted": "rN"}` | Removes the road, removes its id from its project's `road_ids` (project forecast recomputed), and clears `selection` if the deleted road was selected (selection of another road is kept). Unknown → `road_not_found`. Recorded. |
| `road.select` | `{"id"}` | full road record | Sets `selection` to `{"id":"rN","kind":"road"}`. Unknown → `road_not_found`. Recorded. |

#### Projects (minimal P0.2 records)

| Command | Arguments | Result (`result`) | Errors / notes |
|---|---|---|---|
| `project.create` | `{"name"?: string}` — default `"project"` | project record `{"forecast":...\|"id":"pN"\|"name":...\|"road_ids":[]\|"state":"draft"}` | `bad_args` if `name` is present but not a non-empty string (null/5/""). Creates draft project `pN` (next numeric suffix) with empty forecast (all zeros). Recorded. The shell's New project button sends `{"name":"draft"}`. Also listed in §3.4. |
| `project.list` | none | `{"projects":[<project record>,...]}` in insertion order | Read-only: no state change, not recorded. |
| `project.forecast` | `{"id"?: string}` | With `id`: `{"forecast":{...},"id":"pN"}`. Without `id`: `{"projects":[{"forecast":{...},"id":"pN"},...]}`. | `bad_args` if `id` is present but not a non-empty string (number/null/empty); unknown id → `project_not_found`. Read-only: not recorded. |

A project record has exactly `{forecast, id, name, road_ids, state}`: `id` is `"pN"`,
`name` is a string (default `"project"`), `road_ids` lists attached road ids in
attachment order, `state` is `"draft"`. `road.place` (`project_id` omitted or `null`) and
`road.finish` attach to the newest project (last in `projects`) if any;
an explicit `project_id` must name an existing project else `project_not_found`.
`road.delete` drops the road id from its project; the project forecast is recomputed
whenever a member road changes, is added or removed.

#### Road presets

`road_preset` is a string, default `"custom"`; `road.preset` sets it, and `road.place`
(a full polyline/arc) and `road.finish` read it as the default lane configuration when
their arguments do not override fields. Preset lane ids are generated in list order as
`<road_id>-l1`, `-l2`, ….

| Preset | Level | Lanes (in order) | Sidewalk (`sidewalk_m`) | Trees | Material | Reserve (`reserve_m`) | `width_m` (computed) |
|---|---|---|---|---|---|---|---|
| `street_2` | `small` | fwd `car`×1, bwd `car`×1 | 2.5 m | enabled, spacing 8.0 m | `asphalt` | 3.0 m | 17.5 m |
| `arterial_4` | `large` | fwd `car`×2, fwd `bike`×1, bwd `car`×2, bwd `bike`×1 | 2.5 m | enabled, spacing 8.0 m | `asphalt` | 3.0 m | 27.6 m |
| `custom` (default) | `medium` | fwd `car`×1, bwd `car`×1 | 2.5 m | enabled, spacing 8.0 m | `asphalt` | 3.0 m | 17.5 m |

Deviation (see §12): the design brief listed `custom` as "width 15.0 m", which is
arithmetically inconsistent with its own field list and the width formula
(`2×3.25 + 2×2.5 + 2×3.0 = 17.5 m`, the same as `street_2`). The preset fields are kept
exactly as listed and `width_m` is always computed by the formula, so `custom` is
**17.5 m** (never hardcoded to 15.0).

#### Lane types, widths, cost rates, capacities

`lanes` entries are `{"count": int 1..=6, "dir": "fwd"|"bwd", "id": string, "type": ...}`
in the order given (stable). Missing input lane ids become `<road_id>-l<n>` where `n`
is the 1-based position in the list. Lane ids are unique within one road; an explicit
id equal to another road's lane id is allowed.

| Type | `width_m` | Cost rate (per m per lane) | Per-lane capacity | Notes |
|---|---|---|---|---|
| `car` | 3.25 | 20 | 1800 | |
| `transit` | 3.5 | 30 | 6000 | FigCraft `roads` page shows this single lane type `transit`; there is no alias (any other string is `unknown_lane_type`, §12) |
| `bike` | 1.8 | 6 | 2500 | |
| `pedestrian` | 2.0 | 8 | 3000 | |
| `mixed` | 4.0 | 18 | 2200 | |

#### Levels

| Level | Cost rate (per m) | Build rate (m/day, duration denominator) | `speed_kmh` | Throughput factor |
|---|---|---|---|---|
| `small` | 40 | 15 | 30 | 1.0 |
| `medium` | 55 | 25 | 50 | 1.25 |
| `large` | 75 | 35 | 70 | 1.5 |

#### Materials

| Material | Cost multiplier |
|---|---|
| `asphalt` | 1.0 |
| `concrete` | 1.15 |
| `cobble` | 1.3 |
| `gravel` | 0.85 |

#### Forecast formulas (exact)

For a road with geometry length `length_m` (polyline: Σ segment lengths; arc:
`radius × |sweep_deg| × π / 180`), `level`, `material`, `lanes`, `sidewalk_m`,
`reserve_m`, and `trees = {enabled, spacing_m}`:

- `trees.count = floor(2 × length_m / spacing_m)` when `enabled`, else `0`.
  It is a derived field: recomputed on every serialisation/load.
- `width_m = round3( Σ over lane entries (count × lane_width(type)) + 2×sidewalk_m + 2×reserve_m )`,
  with `round3(x) = round(x × 1000) / 1000` (mm; `-0.0` normalised to `0.0`). Derived.
- `cost = round( length_m × (level_cost_rate + Σ count × lane_cost_rate(type)) × material_mult
  + trees.count × 120 + 2 × sidewalk_m × length_m × 12 + 2 × reserve_m × length_m × 6 )`
  — an integer (abstract currency). Keep the internal float exact; only the final cost is
  rounded to an integer. Informational: never gates any command.
- `duration_days = max(1, ceil(length_m / m_per_day))` — integer (`m_per_day`: small 15,
  medium 25, large 35). Informational.
- `impact` object (9 keys, sorted in canonical JSON) with types:
  - `bike_lanes`, `car_lanes`, `mixed_lanes`, `pedestrian_lanes`, `transit_lanes`:
    integer Σ `count` over lanes of that type (both directions);
  - `sidewalk_m`: number — `round3(2 × length_m)` if `sidewalk_m > 0`, else `0.0`
    (independent of the sidewalk width);
  - `speed_kmh`: integer 30 / 50 / 70 for small / medium / large;
  - `throughput`: integer `round((Σ count × capacity(type)) × level_factor)` with
    capacities car 1800, transit 6000, bike 2500, pedestrian 3000, mixed 2200 and level
    factors small 1.0, medium 1.25, large 1.5;
  - `trees`: integer `trees.count`.
- `forecast = {"cost": int, "duration_days": int, "impact": {...}}` (3 keys). Forecasts are
  derived from the primary fields; on `load` the shape is validated and all values are
  recomputed (§8).

Project forecast (derived from the project's `road_ids` in order):

- `cost` = Σ road `cost`;
- `duration_days` = Σ road `duration_days` (sequential — durations add, they do not run
  in parallel);
- `impact`: per-key integer sums (`bike_lanes`, `car_lanes`, `mixed_lanes`,
  `pedestrian_lanes`, `transit_lanes`, `throughput`, `trees`); `sidewalk_m` = sum of the
  road `impact.sidewalk_m` values rounded with `round3`; `speed_kmh` = max over the
  roads (0 when there are none);
- an empty project has `cost 0`, `duration_days 0`, and the zero impact
  (`sidewalk_m` `0.0`, `speed_kmh` 0, all other keys 0).

#### Validation order and atomicity

Every setter (`road.set_lanes`, `road.set_sidewalk`, `road.set_trees`,
`road.set_material`, `road.set_level`, `road.set_reserve`) validates the road id first
(`bad_args` for a missing/non-string/empty id, then `road_not_found`), then validates
**all** given field arguments and builds the complete new road record on a clone of the
state before committing anything. A failure leaves the canonical dump byte-identical and
the undo history untouched. `road.place` validates the args shape, then geometry, then
lanes, level, material, sidewalk, reserve, trees, project_id; on any error neither the
road list nor `road_draft` changes. `road.set_lanes` applies its optional overrides
(`level`, `material`, `sidewalk_m`, `reserve_m`, `trees`) in the same atomic commit as the
lane list; `trees` may contain either or both subfields (missing subfields keep their
current values). Optional `trees` on a full `road.place` likewise keeps preset values
for missing subfields.

Example road record (input `road.place` with `{"points":[[0,0],[100,0]]}` and the default
`custom` preset, no project):

```json
{"forecast":{"cost":22100,"duration_days":4,"impact":{"bike_lanes":0,"car_lanes":2,"mixed_lanes":0,"pedestrian_lanes":0,"sidewalk_m":200.0,"speed_kmh":50,"throughput":4500,"transit_lanes":0,"trees":25}},"geometry":{"kind":"polyline","points":[[0.0,0.0],[100.0,0.0]]},"id":"r1","lanes":[{"count":1,"dir":"fwd","id":"r1-l1","type":"car"},{"count":1,"dir":"bwd","id":"r1-l2","type":"car"}],"level":"medium","material":"asphalt","project_id":null,"reserve_m":3.0,"sidewalk_m":2.5,"trees":{"count":25,"enabled":true,"spacing_m":8.0},"width_m":17.5}
```

## 4. Undo / redo semantics

- History is a pair of state snapshots (`undo` and `redo` stacks).
- **Recorded (commit pushes previous state to undo, clears redo):**
  - `world.set_seed`, `tool.set`, all camera commands that succeed (`camera.set`,
    `camera.orbit`, `camera.pan`, `camera.zoom`, **`camera.focus`**), `select.clear`,
    `select.set` (on success), and all timeline commands that succeed (`timeline.play`,
    `timeline.pause`, `timeline.speed`, `timeline.step`, `timeline.set_day`);
  - all successful mutating road commands: `road.preset`, `road.place`, `road.finish`,
    `road.cancel`, `road.set_lanes`, `road.set_sidewalk`, `road.set_trees`,
    `road.set_material`, `road.set_level`, `road.set_reserve`, `road.delete`,
    `road.select` (one commit per command);
  - `project.create`.
- `road.place` with a single `point` is a mutating command and is recorded: undo pops
  the last draft point (a second undo removes the draft). `road.cancel` and `road.finish`
  are recorded too (including `road.cancel` when there is no draft: a recorded no-op).
  `road.set_sidewalk {"id"}` with no fields is a recorded no-op commit.
- **Not recorded:** `road.forecast`, `project.list`, `project.forecast`, `budget.get`,
  `select.area`, `bench.rebuild`, `save`, `load`, `render.measure`, failed commands
  (including failed `select.set` / `camera.focus` / road setters / `project.forecast`),
  and `undo`/`redo` themselves.
- `undo` restores the previous snapshot and moves the current one to the redo stack;
  `redo` restores it and moves current back to undo. An empty stack is a successful
  no-op. `load` replaces state and clears both stacks. The CLI `seed <n>` calls
  `Dispatcher.new_world(n)`, which resets the whole core state to a fresh world with seed
  `n` (initial values as in §6 except `seed`: `road_preset: "custom"`, `road_draft: null`,
  `selection: null`, empty roads/projects), clears both stacks and discards
  `render_stats`; a fresh process / `run` with `world.set_seed` leaves other state intact
  and records the seed change in history.
- `save` and `load` do not appear in history; `render_stats` is never part of history.

## 5. Render measurement (`render.measure`) and geometry rebuild benchmark (`bench.rebuild`)

### `render.measure`

- **Dispatcher-level command** implemented in the Godot layer (not in pure `sim-core`):
  `sim-core` validates the arguments (`frames` default `30`, integer in `1..=100000`,
  else `bad_args`) and the Godot Dispatcher does the sampling. The successful reply's
  `result` includes `{"frames": N, "draw_calls": int, "primitives": int, "instances":
  4096, "frame_p95_ms": number}`.
- For `N = frames` consecutive rendered frames:
  - frame duration in ms per frame is measured with `Time.get_ticks_usec()` between
    successive frames;
  - **p95 uses the nearest-rank definition**: sort the N durations ascending, rank =
    `ceil(0.95 * N)` (1-based), take the duration at that rank. (For N=30, rank 29.)
  - after a rendered frame, `draw_calls` and `primitives` are read from
    `RenderingServer.get_rendering_info(RENDERING_INFO_TOTAL_DRAW_CALLS_IN_FRAME)` and
    `RenderingServer.get_rendering_info(RENDERING_INFO_TOTAL_PRIMITIVES_IN_FRAME)`;
  - `instances` is the ground MultiMesh instance count (`64×64 = 4096`).
- Results fill the state's `render_stats`:
  `{"draw_calls": int, "frame_p95_ms": number, "instances": 4096, "primitives": int}`.
- `render.measure` is **not** recorded in undo history, does not affect camera/timeline/
  tools, and is **not** saved in `.osim`.
- **Deterministic dumps:** unless `render.measure` ran in the same process, `dump` emits
  the default `render_stats`: `draw_calls 0`, `frame_p95_ms null`, `instances 0`,
  `primitives 0`. That is what keeps `run` → `dump` byte-identical across runs and what
  the gate's smoke check verifies.
- Under `--headless` the rendering info is 0 and frame timings are meaningless; run
  `render.measure` under xvfb with the real GL renderer.
- In P0.2 the measured frame contains the batched road/block layer (§9); the demo-state
  measurement (`draw_calls <= 50`, `frame_p95_ms <= 400` in the gate) and the real
  measured numbers are recorded in `docs/perf.md` (P0.2 performance section).

### `bench.rebuild`

- **Dispatcher-level command** (D4.4), validated in `sim-core` like `render.measure`:
  `{"samples"?: int 1..100000}` — default `30`; at the `sim-core` boundary a non-integer
  JSON number (e.g. `30.0` / `1.5`), wrong type, or out-of-range value is `bad_args`
  (the Dispatcher's command/script path coerces integral JSON floats to integers for
  `samples`/`frames`/`days` first, as in P0.1). Core returns `{"samples": N}`; the Godot
  Dispatcher does the sampling. Rejections return the core error reply and never write
  the evidence file.
- **Timing definition — per sample:**
  1. `t0 = Time.get_ticks_usec()`;
  2. take a **fresh canonical dump** (`SimCore.dump_json(stats_json())` — includes the
     derived `blocks` and current `render_stats`, bypassing the Dispatcher's cached
     dump) and parse it (`JSON.parse_string`);
  3. rebuild the road/block meshes from that parsed dump through the **same** world
     rebuild path an edit uses: `World.rebuild_from_dump(dump)` (centreline
     discretisation, stroke/block bands, ArrayMesh generation and assignment to the
     single `RoadMesh` MeshInstance3D);
  4. `t1 = Time.get_ticks_usec()`, sample = `(t1 − t0) / 1000.0` ms.
  So every sample pays: dump + derive blocks + JSON parse + road/block geometry rebuild
  + mesh upload. It monkey-patches nothing and does not mutate core state.
- After all samples, **one rendered frame is awaited** (`RenderingServer.frame_post_draw`)
  and `draw_calls` is read from
  `RenderingServer.get_rendering_info(RENDERING_INFO_TOTAL_DRAW_CALLS_IN_FRAME)` — the
  frame's total draw calls with the rebuilt mesh. Under `--headless` the frame wait is
  skipped and `draw_calls` is `0`.
- Statistics over the `N` samples: `p95_ms` uses the **nearest-rank** definition (sort
  ascending, rank = `ceil(0.95 * N)` 1-based, take that sample; for N=30 rank 29);
  `mean_ms` = arithmetic mean; `max_ms` = largest sample. All three are rounded/snapped
  to 0.001 ms. `samples` is the integer `N`.
- Result: `{"samples": N, "mean_ms": num, "p95_ms": num, "max_ms": num, "draw_calls": int}`.
- **Evidence side effect:** after measuring, the Dispatcher writes the exact result
  object to `out/city_bench.json` (repo-root resolved; transient, gitignored). The gate's
  CHECK 19 runs the demo + `bench.rebuild {"samples":30}` under xvfb and requires
  `p95_ms <= 50.0`.
- **Read-only:** `bench.rebuild` changes no core state and adds no undo-history entry
  (it does set `last_cmd` to `bench.rebuild`). Failed calls also leave state unchanged.

## 6. Canonical dump schema (`dump`)

The dump is a single-line canonical JSON object:
- keys are sorted lexicographically at **every** object level (`BTreeMap`/canonical sort,
  never Godot Dictionary order);
- compact separators (no spaces);
- floats **always** carry a decimal point (`240.0`, `0.0`, `55.0`), integers never do;
- `render_stats.frame_p95_ms` is `null` or a JSON number.

P0.2 extends the v1 schema (state `version` stays `1`) with `road_preset`, `road_draft`,
`projects` records, `roads` records, the road selection object and the derived `blocks`.
Top-level keys in sorted order (18 keys) with types and initial values:

| Key | Type | Initial | Notes |
|---|---|---|---|
| `blocks` | array | `[]` | **Derived** from `roads` on every dump; never saved. Block records, §6 "`blocks` records". |
| `budget` | string | `"unlimited"` | Money is informational for P0/P0.2; never gates a command. |
| `camera` | object | `{"distance":240.0,"pitch":55.0,"target_x":0.0,"target_z":0.0,"yaw":35.0}` | Keys sorted: `distance` (m), `pitch` (°), `target_x` (m), `target_z` (m), `yaw` (°). |
| `date` | string | `"2026-01-01"` | `YYYY-MM-DD`, derived from `day`; epoch day 0 = 2026-01-01. |
| `day` | int | `0` | ≥ 0; integer days since epoch. |
| `parcels` | array | `[]` | Empty in P0.2. |
| `playing` | bool | `false` | Timeline play state. |
| `projects` | array | `[]` | Project records in insertion order (§6 "`projects` records"). |
| `recreations` | array | `[]` | Empty in P0.2. |
| `render_stats` | object | `{"draw_calls":0,"frame_p95_ms":null,"instances":0,"primitives":0}` | Keys sorted: `draw_calls` (int), `frame_p95_ms` (number or null), `instances` (int), `primitives` (int). Filled only by `render.measure`. |
| `road_draft` | null/object | `null` | `null` or `{"points":[[x,z],...]}` — the in-progress placement gesture. |
| `road_preset` | string | `"custom"` | `"street_2"`, `"arterial_4"` or `"custom"`. |
| `roads` | array | `[]` | Road records in insertion order of `id` (§6 "Road record"). |
| `seed` | int | `1` | World seed. |
| `selection` | null/object | `null` | `null` or `{"id":"rN","kind":"road"}`. |
| `speed` | int | `1` | `1`, `4` or `8`. |
| `tool` | string | `"select"` | `select`, `road`, `zone`, `recreation`, `parcel`, `delete`. |
| `version` | int | `1` | State format version. |

Exact P0.2 initial dump (ignoring `render_stats` changes after `render.measure`):

```json
{"blocks":[],"budget":"unlimited","camera":{"distance":240.0,"pitch":55.0,"target_x":0.0,"target_z":0.0,"yaw":35.0},"date":"2026-01-01","day":0,"parcels":[],"playing":false,"projects":[],"recreations":[],"render_stats":{"draw_calls":0,"frame_p95_ms":null,"instances":0,"primitives":0},"road_draft":null,"road_preset":"custom","roads":[],"seed":1,"selection":null,"speed":1,"tool":"select","version":1}
```

### Road record

Each `roads` element has exactly **11 keys** (sorted in canonical JSON: `forecast`,
`geometry`, `id`, `lanes`, `level`, `material`, `project_id`, `reserve_m`,
`sidewalk_m`, `trees`, `width_m`):

| Field | Type | Meaning |
|---|---|---|
| `id` | string | `"rN"` (see "Ids and ordering"). Unique among roads. |
| `geometry` | object | Centreline, stored **exactly as given** (no dedupe/rounding), in metres / degrees. |
| `level` | string | `"small"`, `"medium"`, `"large"`. |
| `material` | string | `"asphalt"`, `"concrete"`, `"cobble"`, `"gravel"`. |
| `lanes` | array | `[{count, dir, id, type}, ...]` in the order given (stable); `count` int 1..=6, `dir` `"fwd"`/`"bwd"`, `type` one of the five types, `id` non-empty and unique within the road. |
| `sidewalk_m` | number | Symmetric sidewalk width per side, 0..=10; `0.0` = no sidewalk. |
| `reserve_m` | number | Symmetric reserved strip per side, 0..=20. |
| `trees` | object | `{"count": int, "enabled": bool, "spacing_m": number}`; `spacing_m > 0`; **`count` is derived** = `floor(2·length_m/spacing_m)` when `enabled` else `0` (recomputed). |
| `width_m` | number | **Derived** = `round3(Σ count·lane_width(type) + 2·sidewalk_m + 2·reserve_m)` (recomputed). |
| `project_id` | null/string | `null` or the id `"pN"` of the project that lists this road. |
| `forecast` | object | **Derived** `{"cost": int, "duration_days": int, "impact": {...}}` (recomputed; formula in §3.5). |

`geometry` is one of:

- polyline: `{"kind":"polyline","points":[[x,z],...]}` — `x`,`z` numbers in metres,
  ≥ 2 points, finite, total length > 0; stored exactly as given.
- arc: `{"center":[x,z],"kind":"arc","radius":r,"start_deg":a,"sweep_deg":s}` — angles
  in degrees; `r > 0`, all finite; `sweep_deg ≠ 0`; the centreline is the circular arc
  from `start_deg` counter-clockwise by `sweep_deg` (`x = cx + r·cos θ`, `z = cz + r·sin θ`,
  `θ` from `a` to `a + s`; a negative `sweep_deg` goes clockwise). Stored exactly as
  given (never normalised).

`lanes` entry keys are `count`, `dir`, `id`, `type`.

### `road_preset` and `road_draft`

- `road_preset`: string, one of `"street_2"`, `"arterial_4"`, `"custom"` (default
  `"custom"`). Set by `road.preset`; read by full `road.place` and `road.finish`.
- `road_draft`: `null` when there is no pending placement, else
  `{"points":[[x,z],...]}` with ≥ 1 finite `[x,z]` point pair in metres (the points
  clicked so far). Written by `road.place {"point":...}`, cleared by `road.finish` and
  `road.cancel`. A draft with fewer than 2 points cannot be finished (`empty_draft`).

### `selection`

`null` or `{"id":"rN","kind":"road"}` (exactly 2 keys). A non-null selection always
references an existing road id. Set by `road.select` / `select.set`, cleared by
`select.clear` and by `road.delete` when the deleted road was selected.

### `projects` records

Each `projects` element has exactly **5 keys** (sorted: `forecast`, `id`, `name`,
`road_ids`, `state`):

| Field | Type | Meaning |
|---|---|---|
| `id` | string | `"pN"` (see "Ids and ordering"). Unique among projects. |
| `name` | string | Display name; `"project"` when `project.create` has no `name`. |
| `road_ids` | array of strings | Attached road ids in attachment/placement order; each must name an existing road whose `project_id` equals this project's `id`; a road is listed in at most one project. |
| `state` | string | Always `"draft"` in P0.2 (P0.5 extends). |
| `forecast` | object | **Derived** project forecast (Σ cost, Σ duration_days sequential, per-key impact sums with `sidewalk_m` round3 and `speed_kmh` = max; empty project = zeros; recomputed). |

### `blocks` records (derived)

`blocks` is present in **every dump** and never in state/save/history. Each element is:

| Field | Type | Meaning |
|---|---|---|
| `id` | string | `"bN"` after sorting (`b1`, `b2`, …), assigned fresh per dump. |
| `polygon` | array of `[x,z]` | Outer ring, **counter-clockwise**, simple, **open** (first point not repeated), vertices in metres rounded to `round3` (mm), no duplicate consecutive vertices. |
| `holes` | array of rings | Present **only when non-empty** (key omitted otherwise). Each hole ring is **clockwise**, simple, open, mm-rounded. |
| `area_m2` | number | `round3(shoelace(polygon) − Σ \|shoelace(hole)\|)` (positive). |

Rings are from the block-face computation documented in the "Block faces" section below.

### Ids and ordering

- **Road ids `rN`**: next id = max numeric suffix among the currently existing road ids
  + 1 (or `r1` when there are none). Because deleted ids are no longer present, a deleted
  highest suffix can be reused (e.g. live roads `[r2]` → next is `r3`; live `[r2]` after
  deleting `r3,r4` → next is `r3`).
- **Project ids `pN`**: same rule over existing project ids (`max suffix + 1`, or `p1`).
- **Block ids `bN`**: assigned `b1..bK` after deterministic sorting on every dump (so
  they are recomputed and can change when the network changes).
- `roads` and `projects` arrays are in **insertion order** (placement / creation order);
  deleting an element leaves the relative order of the rest unchanged; `lanes` order is
  the order given; `road_ids` order is attachment order.
- `blocks` are sorted by centroid `(x, z)` rounded to mm (x ascending, then z ascending),
  then by `area_m2` ascending, then by canonical outer ring (vertex count, then
  mm-lexicographic vertices), then hole count, then holes; see "Block faces".

## 7. `view_json` schema

`SimCore.view_json()` returns the small view state read by the chrome every frame. It is
also canonical sorted JSON (compact, sorted keys). The initial view is byte-identical to
P0.1:

```json
{"budget":"unlimited","camera":{"distance":240.0,"pitch":55.0,"target_x":0.0,"target_z":0.0,"yaw":35.0},"counts":{"parcels":0,"projects":0,"recreations":0,"roads":0},"date":"2026-01-01","day":0,"last_cmd":"select","playing":false,"selection":null,"speed":1,"tool":"select"}
```

| Field | Type | Meaning |
|---|---|---|
| `camera` | object | Same five camera fields as the dump. |
| `tool` | string | Current tool. |
| `selection` | null/object | `null` or `{"id":"rN","kind":"road"}` (same object as the dump). |
| `day` | int | Current day. |
| `date` | string | Derived `YYYY-MM-DD`. |
| `speed` | int | `1`, `4` or `8`. |
| `playing` | bool | Timeline play state. |
| `counts` | object | `{parcels, projects, recreations, roads}` integer lengths (`roads` and `projects` count real entries; `parcels`/`recreations` are 0 in P0.2). Keys sorted. |
| `budget` | string | `"unlimited"`. |
| `last_cmd` | string | Name of the most recently dispatched command (initial `"select"`; updated on every dispatch, including rejected commands; malformed command JSON or a missing/non-string `cmd` leaves it unchanged in `sim-core`). The Dispatcher's `view()` overrides it with its own `_last_cmd`, which it sets on every `send()` (and on `measure_render` / `bench_rebuild` / `new_world`). |

## 8. Save format `.osim`

- Default path for both `save` and `load`: `out/city.osim` (relative to the repo root).
- Canonical JSON, sorted keys, compact separators, single line:

```json
{"format":"osim","state":{...},"version":1}
```

- Top-level keys, in sorted order: `format` (string `"osim"`), `state` (object), `version`
  (integer `1`).
- `state` is exactly the dump **without** `render_stats` and **without** the derived
  `blocks`: the **16 keys** `budget`, `camera`, `date`, `day`, `parcels`, `playing`,
  `projects`, `recreations`, `road_draft`, `road_preset`, `roads`, `selection`, `seed`,
  `speed`, `tool`, `version` in sorted order, including its own `"version":1` (P0.1's 14
  keys + `road_preset` + `road_draft`). `render_stats` is never persisted; `blocks` is
  never persisted.
- **Derived fields:** `blocks` is recomputed from `roads` on every dump. On `load` the
  shape of each road/project `forecast`, each road `width_m` and `trees.count` is
  validated, and their **values are recomputed** from the primary fields
  (geometry/lanes/level/material/sidewalk/reserve/trees) — tampered derived values are
  ignored and the load yields the canonical recomputed values. For a save produced by
  `save`, the recomputed values equal the saved ones, so `save → load → dump` is
  byte-identical.
- An empty-world P0.1 save was ~300–400 bytes; the P0.2 demo save size and round-trip
  evidence are recorded in `docs/perf.md` (P0.2 performance section). The requirement is ≤ 100 000 bytes (the P0.2
  demo gate CHECK 16 enforces ≤ 100 000 bytes; the P0.1-style CHECK 6 enforces ≤ 102 400).
- `save` → `load` → `dump` in a new process is **byte-identical** (as long as
  `render.measure` did not run; `load` leaves `render_stats` at defaults zeros/null).
- Validation on `load`:
  - `io_error`: file cannot be read/written (missing file, permission, etc.).
  - `bad_format`: malformed JSON, root not an object, missing/invalid `format`, missing
    `version` or non-integer `version`, unexpected top-level key, missing/invalid
    `state`, state missing/unexpected fields, wrong field types, invalid enum values.
  - `bad_version`: root `version` is an integer other than `1` (e.g. `2`). Non-integer
    versions are `bad_format`.
  - **Strict P0.2 state schema:** `state` must have all 16 keys and no others. A P0.1
    save (missing `road_preset` / `road_draft`) is rejected with `bad_format`.
    `road_preset` must be a valid preset; `road_draft` must be `null` or exactly
    `{"points":[[x,z],...]}` (finite numbers); `road_preset`/`road_draft` wrong types or
    extra keys → `bad_format`. `tool`/`speed`/`budget`/`camera` as in P0.1
    (`budget == "unlimited"`, camera exactly the five numeric fields, speed ∈ {1,4,8}).
  - **Roads:** each element exactly the 11 keys, valid `id` (non-empty, unique across
    roads), valid geometry (polyline ≥ 2 finite points and non-zero length, or arc
    radius > 0 / sweep ≠ 0 / finite, with exact keys), non-empty `lanes` array of entries
    with exactly `{count, dir, id, type}` (`count` integer 1..=6, valid `dir`/`type`,
    non-empty `id` unique **within the road**), valid `level`/`material`, `reserve_m`
    in 0..=20, `sidewalk_m` in 0..=10, `trees` exactly `{count, enabled, spacing_m}`
    (`enabled` bool, `spacing_m > 0`, `count` integer), forecast shape valid (3 keys,
    integer `cost`/`duration_days`, 9 impact keys with the 8 integer keys as integers and
    `sidewalk_m` a number), `width_m` a number, `project_id` null or a non-empty string
    naming an existing project.
  - **Projects:** each element exactly 5 keys; `id` non-empty string unique across
    projects; `name` string; `state` must be `"draft"`; `road_ids` strings; forecast
    shape valid. Every `road_ids` entry must name an existing road; a road may appear in
    at most one project; `road.project_id` and `project.road_ids` must be consistent in
    both directions (`road.project_id == p.id` iff `p.road_ids` contains `road.id`);
    a road listed in a project with `project_id` null (or another project) is
    `bad_format`; a `road.project_id` not listed in that project's `road_ids` is
    `bad_format`.
  - **Selection:** `null` or exactly `{"id": <existing road id>, "kind": "road"}`;
    type/extra/missing keys or an unknown road id → `bad_format`.
  - Failed loads leave the current state, undo/redo history and `last_cmd` untouched
    except that `last_cmd` updates to `load` (the dispatched command name).
- Versioning: P0.1 and P0.2 both use `version 1`; P0.2 extends the v1 schema (state keys
  16). A future format bumps both the top-level `version` and `state.version`; there is
  no migration in P0.2. On successful `load`, the loaded state replaces the current core
  state and both undo/redo stacks are cleared.
- `save` result: `{"bytes": N, "path": "<absolute resolved path>"}`; `load` result:
  `{"path": "<absolute resolved path>"}`. The Dispatcher resolves relative paths against
  the repo root before dispatching, so `result.path` is always absolute. Empty/non-string
  paths are `bad_args`.

## Block faces (P0.2 D2.6, derived `blocks`)

`sim-core/src/blocks.rs` computes the canonical `blocks` array from the canonical `roads`
array on every dump (`blocks_value(roads) -> array`). The algorithm follows the
block-first-parcels model: **blocks are the bounded faces of the road-centreline planar
graph minus the union of the road strokes** — never grid cells, and curved frontages are
preserved.

1. **Centreline graph.**
   - Each road centreline is discretised into a polyline: a polyline is used as given
     (zero-length consecutive points dropped); an arc is sampled with a uniform angular
     step whose chord sagitta is ≤ 0.05 m:
     `seg_deg = 2·acos(1 − 0.05/r)` (argument clamped to `[-1, 1]`), in degrees,
     `n = max(1, ceil(|sweep_deg| / seg_deg))`, points at
     `start_deg + sweep_deg·i/n` for `i = 0..=n` (`x = cx + r·cos θ`, `z = cz + r·sin θ`);
     a negative sweep runs clockwise. Guards: `r > 0`, `|sweep| != 0`, coordinates /
     angles bounded (`MAX_COORD = 1e6`, `MAX_ARC_SEGMENTS = 10000`); malformed road
     entries are skipped and never panic.
   - All centreline segments are split pairwise at intersections (bbox prefilter):
     proper crossings and T-junctions (endpoint touching a segment interior, tolerance
     `2e-6 m`) create a shared vertex; a crossing within `2e-6 m` of an endpoint snaps
     to that endpoint's node key. Collinear/overlapping parallel segments are split only
     at existing endpoints — no new vertices are invented, so collinear overlaps and exact
     duplicate roads are **no-ops** (the block result is unchanged).
   - Vertices are snapped/quantised to **1e-6 m** (`key = round(coord·1e6)` as integer
     pairs) and deduplicated into one node; duplicate undirected edges are collapsed to
     one edge.
2. **Faces.** Half-edge traversal on the undirected graph: at each node the outgoing
   half-edges are sorted by angle `atan2(dz, dx)` ascending (tie-break by target key);
   the next half-edge after arriving along `he` is the edge **immediately before**
   `he`'s twin in that CCW angular order at the arrival node (predecessor rule, which
   traces bounded faces counter-clockwise). Each unvisited half-edge starts a loop;
   immediate-backtrack dead-end spikes are removed; loops with shoelace area ≤ 1e-6 m²
   are dropped; collinear vertices are simplified (perpendicular tolerance 1e-9 m); the
   **bounded faces** are the loops with positive (CCW) shoelace area (the outer face is
   negative and discarded). A dangling/dead-end road produces no bounded face; an open
   **X crossing produces no bounded face** and therefore no block.
   - **Nested / disconnected loops:** a positive loop lying strictly inside another
     positive loop (tested by any vertex strictly inside a larger-area face, e.g. a closed
     ring road inside a block) is marked nested and not used as a boolean seed; only
     top-level bounded faces seed the difference. The enclosing face minus the road
     strokes then yields the island as its own block *and* the enclosing block carries
     the surrounding hole, so blocks stay disjoint and no region is emitted twice.
3. **Road stroke.** Each road's right-of-way is `stroke(centreline, width_m)` — the full
   `width_m` (lanes + sidewalk + reserve) offset by `± width_m/2` from the discretised
   centreline. Construction (`stroke_pieces`): one rectangle per centreline segment;
   **butt interior joints** (interior segment ends are not extended) plus one **join
   wedge** at every interior vertex on the outer side of the turn — a **mitred** quad
   when the miter length is ≤ **4.0 × half-width** (`MITER_LIMIT = 4.0`), else a **bevel
   triangle** — and **square caps at the two open ends** of the centreline (first and
   last segment extended by `width_m/2`). Straight continuations and exact reversals emit
   no wedge; zero/negative width emits no stroke. All pieces are emitted CCW; their
   **union** is computed with `i_overlay 9.5.0`
   (`FloatOverlay::<[f64;2], i64>`, `OverlayRule::Subject`, `FillRule::NonZero`, i64
   integer engine on f64 coordinates).
4. **Blocks.** For each top-level bounded face:
   `difference(face_polygon, union(all road strokes))` via `i_overlay 9.5.0`
   (`OverlayRule::Difference`, `FillRule::NonZero`, i64 engine, f64 coords). Every outer
   ring of every resulting shape with area > 1e-6 m² is **one block**; if a face yields
   several disjoint outer rings they each become a block and ids continue `bN`. For each
   block: outer ring CCW, holes CW, both **open** (first point not repeated);
   vertices rounded to `round3` (mm) after the boolean; duplicate consecutive vertices
   and collinear vertices dropped (perpendicular tolerance 1e-9 m); exact **simple-ring**
   check on integer mm coordinates (all vertices distinct, no two non-adjacent edges
   intersect or touch) — non-simple rings are dropped; rings with |area| ≤ 1e-6 m² are
   dropped; the `holes` key is omitted when empty.
   `area_m2 = round3(shoelace(outer) − Σ |shoelace(holes)|)`; blocks with non-positive
   area are dropped.
5. **Sorting and numbering.** Blocks are sorted by the area-weighted centroid of the
   outer ring `(x, z)` rounded to mm (x ascending, then z ascending), then by `area_m2`
   ascending, then by canonical outer ring (vertex count, then mm-lexicographic
   vertices), then by hole count and holes; ids are then assigned `b1`, `b2`, …
6. **Complexity.** Graph construction splits `S` centreline segments pairwise in `O(S²)`
   (bbox-prefiltered); half-edge traversal sorts outgoing edges per node `O(E log E)`;
   the union/difference is `i_overlay`'s sweep-line boolean; the exact simple-ring check
   is `O(V²)` per ring; nested-face detection is `O(F²·V)` worst case. Everything is
   deterministic (identical dump bytes across runs/calls).

**Measured demo numbers** (the D2.5 demo network: two `arterial_4` arcs of radius 80 m,
`start_deg` −30° / 30°, each `sweep_deg` 60°, plus two `street_2` side streets to the
centre; width 27.6 m / 17.5 m):

- centreline graph: **32 graph segments**, **1 bounded face**, **60 stroke pieces** (32 per-segment rectangles = 15+15+1+1, plus 28 join wedges = 14 interior vertices per 60° arc × 2 arcs; side streets have none);
  arc step `seg_deg = 4.0514°` → **15 segments per 60° arc**;
- blocks: exactly **1 block**, id `b1`, no `holes` key; `area_m2 = 3474.096`, polygon
  shoelace `3474.0963175`; **30 vertices**; **29 curved-frontage vertices** (polar radius
  > 40 m) all within `max |r − 66.2| = 0.023 m` of the inner arc edge radius
  `80 − 27.6/2 = 66.2 m`; minimum radius `10.1037 m` (the side-street half-widths carve
  the apex); no holes; polygon is CCW, open and simple; sample points 0.5 m inside the
  inner arc edge (r = 65.7 m) are inside and 0.5 m outside (r = 66.7 m) are outside at
  0°, 30°, 60° and 75°;
- `blocks_value` cost: ≈ **0.9–2.6 ms** per dump on the demo network in a release build
  — a local CT measurement only, **not** the pve perf number (the gate/perf numbers are
  recorded in `docs/perf.md`, P0.2 performance section).

**What affects blocks:** only the road centrelines (`geometry`) and `width_m` (which is
derived from lanes + sidewalk + reserve). Changing a road's `level`, `material`, tree
settings or forecast (any change that leaves `width_m` unchanged) does **not** change
`blocks`; changing lanes/sidewalk/reserve (hence `width_m`) or the geometry does. The
demo test changes `level` on the arterial arcs and side streets and the blocks stay
byte-identical. Deleting a side street opens the loop → 0 blocks; restoring both closes
it again → the same block (`area_m2 = 3474.096`).

## 9. Godot shell: chrome, controls, keybindings

The project has a 1280×720 logical viewport with `canvas_items` stretch and aspect `keep`,
renderer `gl_compatibility`, vsync off, main scene = shell.
The 3D world is a dark-green ground plane `#1B2A22` built as one `MultiMeshInstance3D`
(64×64 tiles of 50 m = 4096 instances, per-instance colour for a faint checkerboard grid)
plus one batched road/block mesh (`RoadMesh`, below) and an orbit `Camera3D` (fov 60°,
near 0.5, far 10000) whose numbers come only from `sim-core` state pushed every frame.
Chrome is custom-drawn with `_draw()` in a small number of Control nodes and hit-tested
in rectangles (keeps draw calls ≤ 50). Every widget calls the same `Dispatcher`.

### 3D road / block rendering (P0.2)

- `world.gd` keeps **one** `MeshInstance3D` named `RoadMesh` with **one** `ArrayMesh`
  (one non-indexed surface, `Mesh.PRIMITIVE_TRIANGLES`, `ARRAY_VERTEX` +
  `ARRAY_COLOR` — no index buffer) and **one** unshaded vertex-colour
  `StandardMaterial3D` (`albedo_color` white, `vertex_color_use_as_albedo`, cull
  disabled). Its material uses `no_depth_test` and `TRANSPARENCY_ALPHA`, so the layer is
  drawn in the transparent pass **after** the opaque ground and later-emitted bands
  paint over earlier ones (painter's order via tiny y offsets: block fill 0.0, road body
  0.02, sidewalk 0.03, reserve 0.04, lane markings 0.05, road edge 0.06, selected road
  outline 0.08, block outline 0.09, tree dots 0.10).
- When both `roads` and `blocks` are empty the mesh is `null` (nothing drawn, no road
  draw call). Otherwise all roads + blocks + selection are **one mesh / one surface /
  one draw call**.
- Emission order and content:
  1. **Block fills** (`#2F6B4F`) — outer polygon triangulated with Godot's
     `Geometry2D.triangulate_polygon` (convex-fan fallback); block holes are not cut from
     the fill because every hole is a road-stroke region and the road bands paint over
     it.
  2. **Roads**, for each road in `roads` order:
     - full right-of-way body band in the **material colour** (asphalt `#3A4149`,
       concrete `#8E949A`, cobble `#7A6E62`, gravel `#9A8A6A`);
     - **sidewalk strips** `#B8C0C7` on both sides inside the reserve;
     - **reserve strips** `#415751` outermost on both sides;
     - **dashed lane markings** `#E9E9E0`: centre dashes (0.3 m wide) and dashed lane
       separators (0.25 m wide) between lanes per direction, dash 3 m / gap 3 m;
     - grey road-edge bands `#8A9BA8` (0.7 m wide) on both edges;
     - **tree dots** `#58C892` (2.2 m square dots) along both sides every `spacing_m`
       when `trees.enabled`.
  3. **Block outlines**: closed ribbons **1.2 m** wide in accent `#FBB454` around every
     block outer ring (and every hole ring).
  4. **Selected road outline**: closed bands **2.0 m** wide in `#4C9AFF` on both edges of
     the selected road, emitted last so it stays visible where it coincides with the
     block outline.
- Arc centrelines are discretised with the same sagitta ≤ 0.05 m rule; band joins are
  mitred with the miter vector length clamped via `MITRE_MIN_COS = 0.2` (when
  `cos(half-angle) < 0.2` the offset vector is clamped to `m / 0.2`).
- **Rebuild trigger:** `shell.gd` reads `Dispatcher.view()` and
  `Dispatcher.cached_dump()` every frame. The cached dump is recomputed only after a
  dispatch / `new_world` / stats change. It compares
  `JSON.stringify([dump.roads, dump.blocks, dump.selection])` with the previous frame's
  key and calls `world.rebuild_from_dump(dump)` only when that key changes (so camera /
  timeline commands do not rebuild geometry). `bench.rebuild` calls
  `rebuild_from_dump` directly on a fresh dump per sample (§5).

### Window resize

Stretch is `canvas_items` with aspect `keep`: the 1280×720 logical canvas is scaled
uniformly by `min(W/1280, H/720)` and centred in the window. Measured window-level
letterbox bands are black `#000000` (the root viewport/clear background is `#12161D`; the
bands live outside the root viewport texture). The root window requests a minimum size of
1280×720 (`shell.gd` sets `get_window().min_size = Vector2i(1280, 720)`), so smaller
windows are reachable only via programmatic resize (`window.shot` temporarily clears and
restores min_size).

- **1600×900** (16:9): scale 1.25, content fills the window, no bands.
- **1600×1000** (16:10): width-limited scale 1.25, 1600×900 content centred vertically with
  50 px top/bottom black bands.
- **1024×600**: scale 0.8, 1024×576 content centred vertically with 12 px top/bottom black
  bands; the whole layout is visible (Project panel right edge, timeline bar and status line
  not clipped), but this size is reachable only via programmatic resize / min-size hint
  temporarily cleared by `window.shot`.

The map is a fixed 904×568 SubViewport rendered 1:1 and upscaled with the canvas, so a
bigger window costs approximately the same 3D fill. `window.shot` resizes the window,
waits a fixed deterministic frame count and captures the real window via an Xvfb screen
grab (window at (0,0), cropped to W×H), writing a W×H PNG for all sizes (so the resize
cases above are checkable via `window.shot <W>x<H> <out.png>`); it prints
`window.shot: window=<w>x<h> image=<iw>x<ih> canvas_scale=<scale>` and dispatches no
command. The gate exercises these three window sizes with `window.shot` (gate
CHECK 22).

### Layout (1280×720 logical canvas)

- **Top bar** y 0–44: left `open-sim` wordmark (accent `#FBB454`, x=14 baseline centered at
  y=22.5) + muted project label (P0.1 `no project`; in P0.2 it shows the newest project's
  `name` when one exists); centre budget pill 150×20 at (565,12) (fill `#0D3A28`,
  border `#2E9D64`, dot + text `#37D482`) reading `budget: unlimited`; right four dark
  buttons 52×24 at x=1038/1098/1158/1218, y=10: `undo` `redo` `save` `menu`.
- **Left tool rail** x 0–56, y 44–612: six 40×40 buttons at x=8, y = 56 + 48·i
  (56, 104, 152, 200, 248, 296), labels `V` `R` `Z` `P` `E` `X` → tools `select` `road`
  `zone` `recreation` `parcel` `delete`. Active button = fill `#FBB454` with dark text;
  others fill `#12161D` with border `#2C3644`.
- **Right panel** x 960–1280, y 44–612, has three modes (priority order, from the
  current view + dump): **draft** (`road_draft` is non-null → Draft panel, shown even
  when a road is selected), **road** (a road is selected and exists, with no draft live
  → Roads lane panel), **project** (otherwise → the P0.1 Project panel). With no
  selection and no draft the frame is identical to P0.1:
  - **Right Project panel** (project mode): `Project` (16 px), muted `no project open`
    (or `<name> · <state>` when a project exists), wrapped paragraph `A project is the
    unit of change: roads, zones, parcels and recreation all belong to it.`, accent
    button `New project` at (976,144,104,26), divider at y=186, all-caps
    `WHAT YOU CAN DO NOW`, three **two-column** rows (labels at x=976, values at
    x=1096): `camera` / `orbit / pan / zoom`, `tools` / `select only`, `projects` /
    `<count>`, and note box (976,272,288,52) reading `project.create (name) makes a draft
    project and makes it active.` (`New project` dispatches `project.create
    {"name":"draft"}`, which in P0.2 creates draft project `pN` named `draft`; it is no
    longer an error).
  - **Roads lane panel** (road mode; see "Roads lane panel" below): replaces the Project
    panel content when a road is selected and no draft is live (when a draft is live the
    Draft panel takes priority). Selection arrives by `road.select`, `select.set` or a
    select-tool map click.
  - **Draft panel** (draft mode): shown while `road_draft` is non-null, even over a
    selected road; places the lane. Selection is not cleared by drafting; after the draft
    is cancelled or finished the panel shows the Roads lane panel again if a road is
    still selected, else the Project panel.
- **Map viewport** x 56–960, y 44–612 (904×568 SubViewport): the 3D world; centre
  round-cornered 300×64 dark card at (358,296) `no project open` / `project.create (name)
  starts a draft project` (drawn only while `projects` count is 0); bottom-left scale bar
  at x=68 (horizontal bar y=594..595.5 with vertical end caps y=589..600) with 50 m span
  `bar_w = clamp(50·568 / (2·distance·tan(30°)), 20, 120)` px (≈102.5 px at the default
  distance 240 m; derived from the 60° vertical FOV and 568 px map height) and the text
  `50 m` at (68, baseline 609); top-right north marker (triangle at
  (935,50)/(929,62)/(941,62) and `N` centred at x=935, baseline 74).
- **Timeline bar** y 612–692: play/pause button (12,628,72,28) accent, `step +1 day`
  button (92,628,88,28), speed buttons 36×24 at x=192/232/272, y=630 labelled `1×` `4×`
  `8×` (active = accent), date readout at x=330 `Day <day> · <date>`; muted `<n> projects`
  at x=790 (baseline 650); day rail: horizontal line y=646 from x=880, length 388 px for
  days 0..30, ticks at y=642..650, tick labels `0 5 10 15 20 25 30` baseline 662, accent
  current-day marker at the rail day position (bar y=636..654, cap triangle y=630..637).
- **Status line** y 692–720 (fill `#12161D`, 1 px top border `#2C3644`): left (x=12,
  baseline centred at y=706, 11 px)
  `x <target_x> m  z <target_z> m · zoom 1:<distance> · tool: <tool> · <n> roads · <n>
  parcels · <n> projects · day <day> · <paused|playing>` where `<distance>` is
  `int(round(distance))`; right (right-aligned at x=1268, same baseline) `cmd: <last_cmd>`.
  Initial left: `x 0.0 m  z 0.0 m · zoom 1:240 · tool: select · 0 roads · 0 parcels ·
  0 projects · day 0 · paused`, right: `cmd: select`. All values come from `view_json`
  (and counts from `view_json.counts`).

Palette: bg `#12161D`, panels `#1A2029`, border `#2C3644`, text `#E6EDF3`, muted
`#9FB0C0`, accent `#FBB454`, selection `#4C9AFF`, ok `#4CC38A`, map ground `#1B2A22`,
pill bg/border/text `#0D3A28`/`#2E9D64`/`#37D482`, popover backdrop `#05070A` at alpha
0.62. 1 px borders, 4–6 px radii, 10–16 px text; Godot's default font. The 3D
road/block layer additionally uses asphalt `#3A4149`, concrete `#8E949A`, cobble
`#7A6E62`, gravel `#9A8A6A`, sidewalk `#B8C0C7`, reserve `#415751`, lane dash `#E9E9E0`,
tree `#58C892`, road edge `#8A9BA8`, block fill `#2F6B4F` (block outline `#FBB454`,
selected road `#4C9AFF`).

### Roads lane panel (right panel, road mode, P0.2)

Shown when a road selection is active and no draft is live. It occupies the same
right-panel columns
(x = 976, width 288): title `Road <id>` (16 px) at baseline 76, muted
`length <length> m · width <width> m` (11 px) at baseline 96, then sections down the
panel; the bottom action row is fixed at y = 564 so it is always reachable. All lengths
are metres, all widths metres with 2 decimals.

| Control | Layout / label | Dispatched command (args) |
|---|---|---|
| `ROAD LEVEL` buttons | `small` / `medium` / `large`, 88×22, active = current level (accent) | `road.set_level {"id": "<rN>", "level": "small"\|"medium"\|"large"}` |
| Lane row `-` | one row per lane entry in `LANES — FORWARD` and `LANES — BACKWARD`, labelled `<type>  <width>` (or `<type> ×<count>  <total width>` when count > 1), with a 24×17 `-` button | `road.set_lanes {"id": "<rN>", "lanes": <full lane list with that entry's count − 1, or the entry dropped when count == 1>}` |
| `+ add lane` (forward) | 120×18 button under the forward list | `road.set_lanes {"id": "<rN>", "lanes": <existing lane list + {"id":"<rN>-l<max+1>","dir":"fwd","type":"car","count":1}>}` |
| `+ add lane` (backward) | same under the backward list | `road.set_lanes {"id": "<rN>", "lanes": <existing lane list + {"id":"<rN>-l<max+1>","dir":"bwd","type":"car","count":1}>}` |
| `SIDEWALK` on/off | 64×20 button `on` / `off` (active when `sidewalk_m > 0`) | `road.set_sidewalk {"id": "<rN>", "enabled": !currently-on}` |
| `SIDEWALK` width | 112×20 button `width <w> m` when on else `set width`; cycles **2.5 → 4.0 → 6.0 → 2.5** m (next option strictly greater than current, else first; off = 0 → 2.5) | `road.set_sidewalk {"id": "<rN>", "width_m": <next>, "side": "both"}` |
| `TREES` on/off | 64×20 button `on` / `off` (active when `trees.enabled`) | `road.set_trees {"id": "<rN>", "enabled": !currently-on}` |
| `TREES` spacing | 116×20 button `spacing <s> m`; cycles **6.0 → 8.0 → 12.0 → 6.0** m (same next-greater rule) | `road.set_trees {"id": "<rN>", "spacing_m": <next>}` |
| `MATERIAL` cycle | 140×20 button showing the current material; cycles `asphalt → concrete → cobble → gravel → asphalt` | `road.set_material {"id": "<rN>", "material": <next>}` |
| `RESERVE` cycle | 136×20 button `%.1f m`; cycles **0 → 2 → 3 → 5 → 0** m (next option strictly greater than current, else first) | `road.set_reserve {"id": "<rN>", "reserve_m": <next>}` |
| `FORECAST` readout | read-only text lines from the dump: `width <w> m · length <l> m`; `cost <c> · duration <d> days · speed <s> km/h`; `car <n> · bike <n> · transit <n> · ped <n> · mixed <n>`; `throughput <n> · sidewalk <n> m · trees <n>` (heading `FORECAST (informational, never gates)`) | none (read-only) |
| `Delete road` | 104×28 at bottom row y = 564 | `road.delete {"id": "<rN>"}` |
| `Cancel` | 72×28 at (1088, 564) | `road.cancel {}` |
| `Finish` | 96×28 accent at (1168, 564) | `road.finish {}` |

Notes: the new lane id for `+ add lane` is `<rN>-l<max numeric suffix + 1>` where `max` is
taken over the road's existing lane ids with that prefix (skipping ids already in use);
the new `car`×1 lane is appended at the end of the full list. The `-` button copies the
complete lane list (ids preserved) with the clicked entry's count decremented by one (or
the entry removed when its count is 1). The forecast readout is read-only: it is computed
from the dump's `width_m`, geometry length and `forecast` (same formulas as `sim-core`)
and dispatches nothing. Sections below the lanes are omitted when the remaining panel
height would not fit; the bottom action row is always drawn. Road selection arrives via
`road.select` / `select.set` / select-tool map click; the panel replaces the Project
panel content while the selection is active and no draft is live. `Esc` cancels a live
draft first (`road.cancel`, showing the Draft panel while `road_draft` is non-null); with
no draft, `Esc` (or `select.clear`) clears the selection and returns to the Project
panel.

**Draft panel** (draft mode, whenever `road_draft` is non-null; shown even while a road
is selected, taking priority over the Roads lane panel):
title `Placing lane`, `road tool · <n> point(s)`, `length so far <l> m`,
`preset <road_preset>`, wrapped instructions `Left-click the map to add a point. Enter
finishes the road, Esc cancels. A finished road uses the current preset.`, accent button
`Finish (Enter)` at (976, 232, 132, 28) → `road.finish {}`, and button `Cancel` at
(1116, 232, 112, 28) → `road.cancel {}`.

### Visual deviations / shell details

- **Play/pause glyph:** drawn as geometry, not a font character — a right-pointing
  triangle when paused, two vertical bars when playing (7 px wide, dark `#12161D`), plus
  the text label `play` / `pause`.
- **Play/pause & speed labels:** the text is centred next to the glyph; the label is the
  word `play`/`pause` (no `▶`/`‖` unicode characters).
- **Right Project panel** `WHAT YOU CAN DO NOW` rows are **two columns** (label at x=976,
  value at x=1096) rather than a single dash-joined line.
- **Budget popover** (display-only) includes a bottom caption at x=464 (centred on y=351,
  10 px muted): `read-only · budget.get returns mode: "unlimited"`.
- **World ground:** one MultiMeshInstance3D of 64×64 `PlaneMesh` tiles (50 m each, extent
  ±1600 m); material is unshaded, `vertex_color_use_as_albedo`, cull disabled, albedo
  `#1B2A22`; per-instance colour multipliers are `0.94` (even ix+iz) and `1.0` (odd) for
  the faint checkerboard. The camera view is recomputed every frame from `view_json`.
- **Timeline day rail:** line at y=646 (not the bottom of the bar); current-day accent
  marker and ticks as in the layout above.
- **Status line `cmd:`** (`last_cmd`) is updated on **every** dispatch, including rejected
  commands, and is also pushed by `Dispatcher.view()` from `_last_cmd`; it is not part of
  the pure `sim-core` view dump.
- **P0.2 shell additions:** the 3D `RoadMesh` layer (§9 above), the Roads lane panel /
  draft panel in the same right-panel columns, and the road/select map-click behaviour.
  The no-selection, no-draft initial frame is pixel-identical to P0.1 (the Project panel
  and map overlays are unchanged; `New project` now succeeds instead of erroring).

### Clickable controls (all dispatch through `Dispatcher`)

| Control | Dispatched command |
|---|---|
| Tool rail button / key `V R Z P E X` | `tool.set {"tool": "select"\|"road"\|"zone"\|"recreation"\|"parcel"\|"delete"}` |
| Timeline play/pause button / `Space` | `timeline.play` when paused, `timeline.pause` when playing |
| `step +1 day` | `timeline.step {"days": 1}` (fails with `timeline_playing` while playing) |
| `1×` / `4×` / `8×` | `timeline.speed {"x": 1\|4\|8}` |
| Top-bar `undo` / `redo` | `undo` / `redo` |
| Top-bar `save` | `save` (default path `out/city.osim`) |
| Top-bar `menu` | No-op (dispatches nothing; no command/state change) |
| Budget pill | Opens a display-only popover; reads `budget.get` (`{"mode":"unlimited"}`); no state change |
| Popover `Close` | Closes the popover (no command); clicking outside also closes it |
| `New project` (Project panel mode) | `project.create {"name": "draft"}` — creates draft project `pN` named `draft` (no longer `not_available_in_p0_1`) |
| Left click on map, tool `road` | `road.place {"point": [x, z]}` (screen→ground y = 0, integer cm; §Mouse gestures) |
| Left click on map, tool `select` near a road | `road.select {"id": "<rN>"}` (hit test in §Mouse gestures); otherwise no-op |
| Road panel controls | see "Roads lane panel" table (`road.set_level`, `road.set_lanes`, `road.set_sidewalk`, `road.set_trees`, `road.set_material`, `road.set_reserve`, `road.delete`, `road.cancel`, `road.finish`) |
| Draft panel `Finish (Enter)` / `Cancel` | `road.finish {}` / `road.cancel {}` (the Draft panel is shown whenever a draft is live, over a selected road too) |

**Budget popover** (display-only): title `budget: unlimited`; body `Money is off for P0.
Forecasts (cost, duration) are informational and never gate a command.`; divider at
y=242; `NOT IN P0` plus the three bullets (`· no taxes, no loans, no funding programmes`,
`· no cost gating on any command`, `· forecast fields stay on roads and projects (cost,
duration)`); `Close` button (380,338,72,26); bottom caption `read-only · budget.get
returns mode: "unlimited"`. Opening, reading or closing it never changes state; the same
information is readable via `budget.get`. While the popover is open, map drags/wheel and
clicks are swallowed; only `Close` or a click outside closes it (no command).

### Mouse gestures

Each drag motion (and wheel/key event) dispatches a command through the Dispatcher, so
gestures are undoable and visible in `last_cmd`. Drag gestures start only on a button
press inside `MAP_RECT` (56≤x<960, 44≤y<612) while the popover is closed; the drag ends
on button release or when the corresponding button mask is no longer set in
`InputEventMouseMotion.button_mask`. Zero `relative` motion is ignored.

Exact formulas (from `godot/scripts/chrome.gd`):

| Gesture | Command | Formula |
|---|---|---|
| Right-mouse drag | `camera.orbit` | `yaw_delta = rel.x * 0.25`, `pitch_delta = -rel.y * 0.25` degrees (`rel` = motion `relative` in px; dragging down lowers pitch; core clamps pitch to `[5, 89]`) |
| Middle-mouse drag | `camera.pan` | With `yaw_r = deg_to_rad(yaw)`: `right = (cos yaw_r, 0, -sin yaw_r)`, `fwd = (sin yaw_r, 0, cos yaw_r)`, `scale = 0.5 * distance / 240.0` m/px; `dx = -(rel.x * right.x + rel.y * fwd.x) * scale`, `dz = -(rel.x * right.z + rel.y * fwd.z) * scale` (grab-the-world, screen-relative; scales with current distance) |
| Mouse wheel up | `camera.zoom` | `distance = clamp(distance * 0.9, 20, 2000)` (zoom in) |
| Mouse wheel down | `camera.zoom` | `distance = clamp(distance * 1.1, 20, 2000)` (zoom out) |
| Left click on chrome | hit-tested button | dispatches that button's command (see tables above) |
| Left click on map, tool `road` | `road.place {"point": [x, z]}` | Map-local point = click − (56,44); `world.screen_to_ground(local)` casts the camera ray to the ground plane y = 0 → `(x, z)` in metres; coordinates rounded to **integer centimetres** (`round(x*100)/100`, `-0.0` → `0.0`) and sent as `[x, z]`; non-finite / ray-miss clicks are ignored |
| Left click on map, tool `select` near a road | `road.select {"id": "<rN>"}` | Hit test over all roads, score = `min(screen_px / 10, ground_m / max(width_m/2, 2))` where `screen_px` is the pixel distance from the click to the projected discretised centreline (only if all centreline points are visible) and `ground_m` is the ground distance to the discretised centreline; a road is hit when score ≤ 1 and the smallest score wins (`road.select` with that id); if no road is hit the click is a no-op |
| Left click on map, other tools / empty area | — | P0.1 no-op |

Wheel events are only handled when pressed, inside `MAP_RECT`, and the popover is closed.

In P0.2 a left click on the map is a map-object interaction as above: with the `road`
tool it appends a draft point (`road.place {"point":...}`); with the `select` tool it
selects the nearest road under the cursor within the hit thresholds (`road.select`),
otherwise it does nothing (P0.1 behaviour). Other tools remain no-ops on the map.

### Keyboard shortcuts

Key events are handled in `_input`; only pressed (non-echo, except arrow-key repeat is
allowed) `InputEventKey`s are used, and `ctrl`/`alt`/`meta` modified keys are ignored.

| Key | Command |
|---|---|
| `V` / `R` / `Z` / `P` / `E` / `X` | `tool.set` `select` / `road` / `zone` / `recreation` / `parcel` / `delete` |
| `Space` | Toggle play/pause: `timeline.play` if paused, `timeline.pause` if playing |
| `Left` / `Right` / `Up` / `Down` | Screen-relative `camera.pan`: with `right = (cos yaw, -sin yaw)`, `fwd = (-sin yaw, -cos yaw)` as (x, z) vectors and `step = 10.0 * distance / 240.0` m — `Right = +right·step`, `Left = -right·step`, `Up = +fwd·step`, `Down = -fwd·step`; dispatch `camera.pan {"dx": move.x, "dz": move.y}` |
| `+` (also `=` / keypad add / unicode 43 or 61) | Zoom in: `camera.zoom` with `distance = clamp(distance * 0.9, 20, 2000)` |
| `-` (also `_` / keypad subtract / unicode 45 or 95) | Zoom out: `camera.zoom` with `distance = clamp(distance * 1.1, 20, 2000)` |
| `Esc` | `road.cancel` when a draft exists (`road_draft` non-null; selection is not cleared), else `select.clear` (unchanged from P0.1 when there is no draft) |
| `Enter` (also keypad enter) | `road.finish` (P0.2: commits the current `road_draft`; with no/one-point draft it fails with `empty_draft`, no state change) |
| `Home` | Default camera: `camera.set {"target_x":0.0,"target_z":0.0,"distance":240.0,"yaw":35.0,"pitch":55.0}` |

All P0.1 gestures and keys are otherwise unchanged.

### CHECK 7 screenshot equality note

`out/p0_1_shell.png` is the plain `shot` of the initial shell (`last_cmd` is `select`, so
the status line right reads `cmd: select`). `out/p0_1_view.png` is produced after
`scripts/p0_1_camera.json` runs `camera.set` (same initial camera values, but
`last_cmd` changes to `camera.set`, so the status line right reads `cmd: camera.set`).
Decoded pixel comparison: the two PNGs differ in exactly **411 pixels**, bounding box
x 1180..1262, y 702..709 — all inside the status-line right `cmd:` text; the map viewport
(56≤x<960, 44≤y<612) has **0 differing pixels** (same map view). Gate CHECK 7 accepts
byte-identical PNGs, and when bytes differ it decodes both PNGs (stdlib-only PNG/zlib,
RGBA8 type 6 or RGB8 type 2, 1280×720) and requires: 0 map-viewport diffs, every diff
pixel in the status-line right area (y ≥ 692 and x ≥ 1100), and diff count > 0; otherwise
it FAILs with the bbox. The P0.2 demo screenshot `out/p0_2_roads.png` comes from
`scripts/p0_2_roads.json` (demo network, arterial `r1` selected, lane panel open with
car + bike lanes, sidewalk and trees, block outline visible); gate CHECK 21 checks it is
1280×720 and that the map viewport differs from `p0_1_shell.png` (≥ 1000 pixels).

## 10. Error codes summary

| Code | Meaning |
|---|---|
| `bad_args` | Invalid command JSON/shape, missing or wrong-typed argument, out-of-range value (e.g. `frames`, `samples`, `days < 1`, negative `day`, wrong-typed road fields, non-`"both"` `side`, empty explicit lane id, `project_id`/`name` wrong type). |
| `bad_format` | `.osim` save content malformed or schema-invalid (including P0.1 saves missing the P0.2 state keys, bad camera/state/road/project/selection fields, inconsistent road↔project attachments). |
| `bad_speed` | `timeline.speed` integer not in `{1, 4, 8}`. |
| `io_error` | Save/load file read or write failed; also CLI script file cannot be opened. |
| `bad_script` | CLI script file is not a JSON array, a step is not an object, a step lacks a string `cmd`, or its `args` is not an object. |
| `bad_version` | `.osim` integer version other than 1. |
| `bad_geometry` | Road geometry invalid: polyline < 2 points, zero total length, non-finite coordinates; arc `radius <= 0`, `sweep_deg == 0`, or non-finite; `road.finish` with coincident draft points. Failure leaves state (and any draft) unchanged. |
| `duplicate_lane_id` | The same lane id appears twice in one road's lane list (`road.place`/`road.set_lanes`); a lane id equal to another road's lane id is allowed. |
| `empty_draft` | `road.finish` with no `road_draft` or fewer than 2 draft points. |
| `invalid_dir` | A lane's `dir` string is not `"fwd"` or `"bwd"`. |
| `invalid_lane_count` | A lane's `count` is not an integer in `1..=6` (0, 7, 1.5, `"2"`, missing). |
| `invalid_level` | `level` string not `"small"`, `"medium"` or `"large"` (`road.set_level`, `road.place`/`road.set_lanes` override). |
| `invalid_material` | `material` string not `"asphalt"`, `"concrete"`, `"cobble"` or `"gravel"`. |
| `invalid_preset` | `road.preset` preset string not `"street_2"`, `"arterial_4"` or `"custom"`. |
| `invalid_reserve` | `reserve_m` outside `0..=20`. |
| `invalid_sidewalk` | `sidewalk_m` / `road.set_sidewalk.width_m` outside `0..=10`. |
| `no_lanes` | A road's lane list has zero lanes (Σ counts == 0; `lanes: []`). |
| `not_found` | `select.set` / `camera.focus {id}` found no road with that id; integer ids never match. (`select.area` no longer returns `not_found`: it returns `{"ids":[...]}`, possibly empty.) |
| `no_selection` | `camera.focus` without `id` and no road is selected. |
| `project_not_found` | An explicit `project_id` on `road.place` or `project.forecast {id}` names no existing project. |
| `road_not_found` | A `road.*` command's `id` names no existing road (`road.forecast`, setters, `road.delete`, `road.select`). |
| `unknown_lane_type` | A lane's `type` string is not `car`, `transit`, `bike`, `pedestrian` or `mixed` (e.g. `bus`). |
| `timeline_playing` | `timeline.step` attempted while `playing` is true. |
| `unknown_cmd` | Unrecognised command name (e.g. `nope`), including not-yet-implemented `project.*` commands other than `project.create`/`project.list`/`project.forecast` (they stay `unknown_cmd` until P0.5). |
| `not_available_in_p0_1` | **Removed/obsolete in P0.2:** `project.create` now works (`road.finish` / `project.create` succeed as in §3.4/§3.5); the Dispatcher no longer special-cases it. |

## 11. Input self-test (`input.selftest`)

```
xvfb-run -a -s "-screen 0 1280x720x24" $GODOT --path godot -- input.selftest out/p0_1_input_selftest.json
```

- Requires a **windowed** run (xvfb, not `--headless`): it feeds synthesized
  `InputEventMouseButton` / `InputEventMouseMotion` / `InputEventKey` events via Godot's
  real `Input.parse_input_event` path through the chrome's real `_gui_input` / `_input`
  handlers (the same path as real user input), not by calling Dispatcher directly.
- The output path is resolved against the repo root (like `dump`/`shot`). Process exits 0
  on success, non-zero (stderr) on failure.
- Evidence JSON schema (single JSON object):

```json
{
  "ok": true,
  "before": { "...": "Dispatcher.view() dict before the checks" },
  "after": { "...": "Dispatcher.view() dict after all checks and reset" },
  "before_dump": { "...": "canonical dump object before the checks" },
  "after_dump": { "...": "canonical dump object after all checks and reset" },
  "checks": [
    {"name": "rmb_orbit", "pass": true, "expected": {}, "actual": {}}
  ]
}
```

- `ok` is a boolean (true only if every check passed).
- `before` / `after` are view dictionaries (fields as in §7 `view_json`, with `last_cmd`
  including the Dispatcher's tracking); `before_dump` / `after_dump` are canonical dump
  objects (§6) — in P0.2 these carry the P0.2 keys (`blocks`, `road_draft`,
  `road_preset`, plus `projects`, `roads`, `selection`).
- `checks` is a non-empty array of objects `{name, pass, expected, actual}`; `pass` is a
  boolean per check.
- Required check names: `rmb_orbit`, `mmb_pan`, `wheel_zoom`, `tool_keys`,
  `space_play_pause`, `esc_select_clear`, `esc_cancels_draft`, `home_default_camera`.
  Optional bonus checks `arrow_pan` and `plus_minus_zoom` may also be present. (`Esc`
  dispatches `select.clear` only when no draft exists; when a draft exists it dispatches
  `road.cancel`, which is the `esc_cancels_draft` check.)
- State after all checks is reset to: tool `"select"`, `playing: false`, default camera
  `{"target_x": 0.0, "target_z": 0.0, "distance": 240.0, "yaw": 35.0, "pitch": 55.0}`,
  seed `1`, day `0`, and the P0.2 defaults `road_preset: "custom"`, `road_draft: null`,
  `selection: null`, `roads: []`, `projects: []`, `blocks: []` (so `before` and `after`
  views/dumps both show these defaults; the intermediate gesture effects are captured in
  each check's `expected`/`actual`).
- Gate CHECK 9 runs this op under xvfb and validates `ok`, all checks passing, required
  names present, dicts present, and the reset state (tool/playing/camera defaults within
  1e-4, before_dump seed 1/day 0, after_dump camera defaults).

## 12. Deviations from the design brief (P0.2)

1. **`custom` preset width 17.5 m, not 15.0 m.** The design brief listed `custom` as
   level medium, fwd `car`×1 + bwd `car`×1, sidewalk 2.5, trees enabled 8.0, asphalt,
   reserve 3.0 → "width 15.0 m", which is arithmetically inconsistent with its own field
   list and the normative width formula (`2×3.25 + 2×2.5 + 2×3.0 = 17.5 m`, same as
   `street_2`). The preset fields are kept exactly as listed and `width_m` is always
   computed by the formula: `custom` is **17.5 m** (never hardcoded to 15.0).
2. **FigCraft `roads` page shows the single lane type `transit`.** `transit` is the
   single public-transport lane type shown on the FigCraft `roads` page (rebuilt for card
   t_0089fde8); only the five lane types `car`, `transit`, `bike`, `pedestrian`, `mixed`
   exist in the schema (width 3.5 m, cost rate 30/m, capacity 6000); there is no alias
   table and any other type string (`bus`, `truck`, `transport`, including any
   public-transport alias) is `unknown_lane_type`.
3. **Stroke joins and caps.** The road stroke uses mitred interior joins with a **mitre
   limit of 4.0 × half-width** (bevel fallback beyond it) and **square caps at the two
   open centreline ends** (first/last segment extended by `width_m/2`); interior joints
   are butt (not extended). The brief allowed round or mitred joins and required the
   choice to be documented; no round joins are used.
4. **Hole orientation and omission.** Block outer rings are CCW and hole rings are **CW**
   (opposite winding), both open rings; the `holes` key is **omitted** when there are no
   holes (the brief's schema sketch listed `holes` without fixing its winding or
   omission rule; this is the canonical form implemented and tested).
5. **Nested / disconnected loop blocks.** For a loop strictly inside another bounded
   face (e.g. a closed ring road inside a block), the nested loop is not used as a
   separate boolean seed: the enclosing face minus all strokes produces both the island
   block and the enclosing block carrying a hole, so the blocks are disjoint and no
   region is emitted twice. The brief left nested-face handling open beyond the
   "disjoint outer rings continue `bN`" rule; this is the implemented rule (a dead-end /
   dangling road and an open X crossing produce no bounded face and no block).
6. **Extra product decisions** (needed to make the contract total):
   - explicit `project_id` referencing an unknown project → `project_not_found`;
   - result shapes: `road.preset` → `{"preset":...}`; `road.place` point →
     `{"draft":{"points":[...]}}`; full `road.place` / `road.set_*` / `road.finish` /
     `road.select` → the full road record; `road.cancel` → `{"draft":null}`;
     `road.delete` → `{"deleted":"rN"}`; `road.forecast {id}` → the forecast object
     (no id wrapper); `road.forecast` (no id) → `{"projects":[...],"roads":[...]}`;
     `project.create` → project record; `project.list` → `{"projects":[...]}`;
     `project.forecast {id}` → `{"forecast":...,"id":"pN"}`; `project.forecast` (no id) →
     `{"projects":[...]}`; `select.set` → `{"selection":{...}}`;
     `select.area` → `{"ids":[...]}`; `camera.focus` → `{"camera":{...}}`;
     `bench.rebuild` → `{"samples","mean_ms","p95_ms","max_ms","draw_calls"}`;
   - id numbering: next `rN`/`pN` = max numeric suffix among the **existing** ids + 1
     (or 1); a deleted highest suffix can be reused; `bN` is assigned after sorting per
     dump;
   - `road.delete` clears `selection` when the deleted road was selected (otherwise the
     selection is kept) and removes the road from its project;
   - `road.set_sidewalk {"id"}` with no `width_m`/`enabled` is a successful recorded
     no-op returning the unchanged road; `enabled: false` wins over a simultaneous
     `width_m`; `width_m: 0` sets sidewalk 0;
   - `road.place` with a single `point` ignores optional fields (level/lanes/... are
     only read for a full `points`/`arc` place) and a full place never clears or reads
     `road_draft`;
   - `load` shape-validates `forecast`/`width_m`/`trees.count` and **recomputes** them
     from the primary fields (forecasts/width/trees.count are derived, so tampered
     values cannot fake numbers; a save produced by `save` round-trips byte-identically);
   - P0.1 saves (missing `road_preset`/`road_draft`) fail with `bad_format`; `not_found`
     is kept for `select.set`/`camera.focus` road lookups, integer ids never match, and
     `camera.focus` without `id` focuses the selected road else `no_selection`.
7. **`Esc` cancels a live draft.** This supersedes the earlier deviation that kept `Esc`
   = `select.clear`: when `road_draft` is non-null, `Esc` dispatches `road.cancel`
   (matching the FigCraft `roads` wording and the on-screen draft instruction) without
   clearing the selection; with no draft, `Esc` remains `select.clear`. The right panel
   shows the Draft panel whenever `road_draft` is non-null, taking priority over the
   Roads lane panel even while a road is selected.
