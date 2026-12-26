# open-sim — P0.1 agent control surface reference

Every UI widget, keyboard shortcut and agent-CLI operation calls the same GDScript
`Dispatcher` (a thin wrapper over the gdext `SimCore` class, which delegates to the pure
Rust `sim-core` crate). There is no game logic in the Godot chrome. This document is the
complete P0.1 contract: CLI operations, script format, every command with arguments,
units, results and errors, undo/redo, render measurement, canonical dump schema,
`view_json`, the `.osim` save format, and the Godot shell controls.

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
  1600x1000). Under `--headless`, Godot's `RenderingServer` reports zero rendering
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
```

### CLI operations

| Op | Argument | Effect |
|---|---|---|
| `run` | `<script.json>` | Reads a JSON array of command objects and dispatches them in order. Stops at the first failure, prints the error to stderr, exits non-zero. Script-file errors are `io_error` (cannot open) or `bad_script` (not a JSON array, step not an object, missing/non-string `cmd`, `args` not an object). |
| `dump` | `<out.json>` | Writes the canonical dump (`SimCore.dump_json` with the current `render_stats`) to the path (creates/overwrites). |
| `shot` | `<out.png>` | Waits for a rendered frame and writes a 1280×720 PNG (viewport capture after `RenderingServer.frame_post_draw`). Needs a real display — use xvfb, not `--headless`. |
| `window.shot` | `<W>x<H> <out.png>` | Resizes the OS window to W×H (min_size temporarily cleared and restored for windows below 1280×720), waits a fixed deterministic frame count, then captures the real window content via an Xvfb screen grab (window moved to (0,0), cropped to W×H) and writes a W×H PNG for all sizes: under `canvas_items` stretch the 1280×720 logical canvas is scaled uniformly by `min(W/1280, H/720)` and centred; measured window-level letterbox bands are black `#000000` (the root viewport/clear background is `#12161D`). Prints one stdout line: `window.shot: window=<w>x<h> image=<iw>x<ih> canvas_scale=<scale>`. Dispatches no command and changes no state (`last_cmd`, day, camera untouched); bad args / write failure is a normal `_fail(...)` stderr with non-zero exit. Needs a real windowed session (xvfb, not `--headless`) with the xvfb screen at least as large as the window (e.g. `1920x1080`), like `shot`; `shot` itself is unchanged (1280×720). |
| `save` | `<path>` | Dispatches `{"cmd":"save","path":"<path>"}` (relative to repo root). |
| `load` | `<path>` | Dispatches `{"cmd":"load","path":"<path>"}` (relative to repo root). |
| `seed` | `<n>` | Calls `Dispatcher.new_world(n)` (not a core command): resets the simulation to a fresh world with seed `n` — initial date `2026-01-01`, day 0, paused, speed 1, tool `select`, `unlimited` budget, empty arrays — clears the undo/redo stacks and discards `render_stats`; `last_cmd` resets to `select`. |
| `input.selftest` | `<out.json>` | Windowed-only interactive self-test: synthesizes mouse/keyboard `InputEvent`s, feeds them through `Input.parse_input_event` into the real chrome `_gui_input` / `_input`, checks the input paths, resets state and writes the evidence JSON described in §11. Needs xvfb, not `--headless`. |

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
in **days** (integer), speed in **×** (1, 4, 8), frame time in **milliseconds (ms)**.
All numeric camera arguments are JSON numbers; clamps are applied by `sim-core`.

### 3.1 World, tools, selection

| Command | Arguments | Result (`result`) | Errors / notes |
|---|---|---|---|
| `world.set_seed` | `{"seed": int}` | `{"seed": n}` | `bad_args` if `seed` is missing/not an integer. Recorded in undo history. |
| `tool.set` | `{"tool": "select"\|"road"\|"zone"\|"recreation"\|"parcel"\|"delete"}` | `{"tool": "<tool>"}` | `bad_args` for any other/missing tool. Recorded in undo history. |
| `select.clear` | none | `{"selection": null}` | Always succeeds; clears selection (already null stays null). Recorded in undo history. |
| `select.set` | `{"id": string \| int}` | — | `bad_args` if `id` missing/not string-or-integer; otherwise always error `not_found` (P0.1 has no selectable objects). No state change. |
| `select.area` | `{"x0": num, "z0": num, "x1": num, "z1": num}` (metres) | — | `bad_args` if any of the four numbers is missing/not a number; otherwise always error `not_found` (no objects in area). No state change. |
| `camera.focus` | `{"id"?: string \| int}` | — | `bad_args` if `id` is present but neither a string nor an integer; otherwise always error `no_selection` (nothing selectable in P0.1). No state change. |

### 3.2 Camera

All successful camera commands return `{"camera": {distance,pitch,target_x,target_z,yaw}}`
(the updated camera object, same fields as the dump) and are recorded in undo history.

| Command | Arguments | Semantics |
|---|---|---|
| `camera.set` | `{"target_x": num, "target_z": num, "distance": num, "yaw": num, "pitch": num}` — all five required | Sets all five camera fields. `distance` clamped to `[20, 2000]` m; `pitch` clamped to `[5, 89]`°; `yaw` stored as given (must be finite). `bad_args` for missing/non-number/overflowing values. |
| `camera.orbit` | `{"yaw_delta": num, "pitch_delta": num}` — degrees, both required | `yaw += yaw_delta`; `pitch = clamp(pitch + pitch_delta, 5, 89)`. `bad_args` if either is missing/not a number, or `yaw` overflows to non-finite. |
| `camera.pan` | `{"dx": num, "dz": num}` — metres, both required | `target_x += dx`, `target_z += dz`. `bad_args` if missing/non-number/overflow. |
| `camera.zoom` | `{"distance": num}` — absolute distance in metres | Sets distance, clamped to `[20, 2000]` m. `bad_args` if missing/non-number. |
| `camera.focus` | `{"id"?: string \| int}` | Always error `no_selection` (see above). |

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
| `budget.get` | none | `{"mode": "unlimited"}` | Read-only; no state change; never recorded in undo history. |
| `save` | `{"path"?: string}` — default `out/city.osim` | `{"bytes": N, "path": "<absolute path>"}` | Writes canonical `.osim` (see §6). The Dispatcher resolves a relative path against the repo root, so `result.path` is the **absolute** resolved path (e.g. `/srv/shared/workspaces/open-sim/out/city.osim`). `bad_args` for empty/non-string path; `io_error` on write failure. Not recorded in undo history (history stacks untouched). |
| `load` | `{"path"?: string}` — default `out/city.osim` | `{"path": "<absolute path>"}` | Reads and validates `.osim`, replaces state, clears undo and redo stacks. `result.path` is the **absolute** resolved path (Dispatcher resolves relative paths against the repo root). `bad_args` for empty/non-string path; `io_error` on read failure; `bad_format` for malformed/invalid content; `bad_version` for an unsupported integer version. Not recorded as an undo step. |
| `render.measure` | `{"frames"?: int 1..100000}` — default `30` | `{"frames": N, "draw_calls": int, "primitives": int, "instances": 4096, "frame_p95_ms": number}` (core validates `frames`; the Godot Dispatcher performs the sampling and fills `render_stats` and the reply) | `bad_args` if `frames` is present and not an integer in `1..=100000`. Measurement only, no undo-history entry; see §5. |
| `project.create` | `{"name"?: string}` | — | **Not available in P0.1**: the Dispatcher returns `{"ok":false,"cmd":"project.create","error":"not_available_in_p0_1","message":...}` and does not change state (the `last_cmd` view field still becomes `project.create`). Used by the New project button. |
| any other command | — | — | Error `unknown_cmd` (e.g. `{"cmd":"nope"}`), no state change. |

Argument validation failures are reported as `bad_args`; malformed command JSON (invalid
JSON, non-object, missing/non-string `cmd`) also returns `bad_args` with `"cmd":""`. All
error replies leave core state unchanged. The error code `unknown_cmd` is used for
unrecognised command names, including future-phase commands other than the
`project.create` special case.

## 4. Undo / redo semantics

- History is a pair of state snapshots (`undo` and `redo` stacks).
- **Recorded (commit pushes previous state to undo, clears redo):** successful
  `world.set_seed`, `tool.set`, all camera commands that succeed (`camera.set`,
  `camera.orbit`, `camera.pan`, `camera.zoom`), `select.clear`, and all timeline commands
  that succeed (`timeline.play`, `timeline.pause`, `timeline.speed`, `timeline.step`,
  `timeline.set_day`).
- **Not recorded:** `budget.get`, `save`, `load`, `render.measure`, failed commands
  (including `camera.focus`, `select.set`, `select.area`, `project.create`, unknown
  commands), and `undo`/`redo` themselves.
- `undo` restores the previous snapshot and moves the current one to the redo stack;
  `redo` restores it and moves current back to undo. An empty stack is a successful
  no-op. `load` replaces state and clears both stacks. The CLI `seed <n>` calls
  `Dispatcher.new_world(n)`, which resets the whole core state to a fresh world with seed
  `n` (initial values as in §6 except `seed`), clears both stacks and discards
  `render_stats`; a fresh process / `run` with `world.set_seed` leaves other state intact
  and records the seed change in history.
- `save` and `load` do not appear in history; `render_stats` is never part of history.

## 5. Render measurement (`render.measure`)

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

## 6. Canonical dump schema (`dump`)

The dump is a single-line canonical JSON object:
- keys are sorted lexicographically at **every** object level (`BTreeMap`/canonical sort,
  never Godot Dictionary order);
- compact separators (no spaces);
- floats **always** carry a decimal point (`240.0`, `0.0`, `55.0`), integers never do;
- `render_stats.frame_p95_ms` is `null` or a JSON number.

Top-level keys in sorted order with types and initial values:

| Key | Type | Initial | Notes |
|---|---|---|---|
| `budget` | string | `"unlimited"` | Money is off for P0; never gates a command. |
| `camera` | object | `{"distance":240.0,"pitch":55.0,"target_x":0.0,"target_z":0.0,"yaw":35.0}` | Keys sorted: `distance` (m), `pitch` (°), `target_x` (m), `target_z` (m), `yaw` (°). |
| `date` | string | `"2026-01-01"` | `YYYY-MM-DD`, derived from `day`; epoch day 0 = 2026-01-01. |
| `day` | int | `0` | ≥ 0; integer days since epoch. |
| `parcels` | array | `[]` | Empty in P0.1. |
| `playing` | bool | `false` | Timeline play state. |
| `projects` | array | `[]` | Empty in P0.1. |
| `recreations` | array | `[]` | Empty in P0.1. |
| `render_stats` | object | `{"draw_calls":0,"frame_p95_ms":null,"instances":0,"primitives":0}` | Keys sorted: `draw_calls` (int), `frame_p95_ms` (number or null), `instances` (int), `primitives` (int). Filled only by `render.measure`. |
| `roads` | array | `[]` | Empty in P0.1. |
| `selection` | null | `null` | Nothing selectable in P0.1. |
| `seed` | int | `1` | World seed. |
| `speed` | int | `1` | `1`, `4` or `8`. |
| `tool` | string | `"select"` | `select`, `road`, `zone`, `recreation`, `parcel`, `delete`. |
| `version` | int | `1` | State format version. |

Example initial dump (ignoring `render_stats` changes):

```json
{"budget":"unlimited","camera":{"distance":240.0,"pitch":55.0,"target_x":0.0,"target_z":0.0,"yaw":35.0},"date":"2026-01-01","day":0,"parcels":[],"playing":false,"projects":[],"recreations":[],"render_stats":{"draw_calls":0,"frame_p95_ms":null,"instances":0,"primitives":0},"roads":[],"selection":null,"seed":1,"speed":1,"tool":"select","version":1}
```

## 7. `view_json` schema

`SimCore.view_json()` returns the small view state read by the chrome every frame. It is
also canonical sorted JSON (compact, sorted keys):

```json
{"budget":"unlimited","camera":{"distance":240.0,"pitch":55.0,"target_x":0.0,"target_z":0.0,"yaw":35.0},"counts":{"parcels":0,"projects":0,"recreations":0,"roads":0},"date":"2026-01-01","day":0,"last_cmd":"select","playing":false,"selection":null,"speed":1,"tool":"select"}
```

| Field | Type | Meaning |
|---|---|---|
| `camera` | object | Same five camera fields as the dump. |
| `tool` | string | Current tool. |
| `selection` | null | Always null in P0.1. |
| `day` | int | Current day. |
| `date` | string | Derived `YYYY-MM-DD`. |
| `speed` | int | `1`, `4` or `8`. |
| `playing` | bool | Timeline play state. |
| `counts` | object | `{roads, parcels, recreations, projects}` integer lengths (all 0 in P0.1). Keys sorted. |
| `budget` | string | `"unlimited"`. |
| `last_cmd` | string | Name of the most recently dispatched command (initial `"select"`; updated on every dispatch, including rejected commands). |

## 8. Save format `.osim`

- Default path for both `save` and `load`: `out/city.osim` (relative to the repo root).
- Canonical JSON, sorted keys, compact separators, single line:

```json
{"format":"osim","state":{...},"version":1}
```

- Top-level keys, in sorted order: `format` (string `"osim"`), `state` (object), `version`
  (integer `1`).
- `state` is exactly the dump **without** `render_stats`: the 14 keys
  `budget`, `camera`, `date`, `day`, `parcels`, `playing`, `projects`, `recreations`,
  `roads`, `selection`, `seed`, `speed`, `tool`, `version` in sorted order, including its
  own `"version":1`. `render_stats` is never persisted.
- An empty-world save is ~300–400 bytes; the requirement is ≤ 100 000 bytes (the gate
  enforces ≤ 102 400 bytes).
- `save` → `load` → `dump` in a new process is **byte-identical** (as long as
  `render.measure` did not run; `load` leaves `render_stats` at defaults zeros/null).
- Validation on `load`:
  - `io_error`: file cannot be read/written (missing file, permission, etc.).
  - `bad_format`: malformed JSON, root not an object, missing/invalid `format`, missing
    `version` or non-integer `version`, unexpected top-level key, missing/invalid
    `state`, state missing/unexpected fields, wrong field types, invalid enum values
    (tool/speed/budget/selection/camera), etc.
  - `bad_version`: root `version` is an integer other than `1` (e.g. `2`). Non-integer
    versions are `bad_format`.
- Versioning: P0.1 supports only `version 1`. A future format bumps both the top-level
  `version` and `state.version`; there is no migration in P0.1. On successful `load`, the
  loaded state replaces the current core state and both undo/redo stacks are cleared.
- `save` result: `{"bytes": N, "path": "<absolute resolved path>"}`; `load` result:
  `{"path": "<absolute resolved path>"}`. The Dispatcher resolves relative paths against
  the repo root before dispatching, so `result.path` is always absolute. Empty/non-string
  paths are `bad_args`.

## 9. Godot shell: chrome, controls, keybindings

The project has a 1280×720 logical viewport with `canvas_items` stretch and aspect `keep`,
renderer `gl_compatibility`, vsync off, main scene = shell.
The 3D world is a dark-green ground plane `#1B2A22` built as one `MultiMeshInstance3D`
(64×64 tiles of 50 m = 4096 instances, per-instance colour for a faint checkerboard grid)
and an orbit `Camera3D` (fov 60°, near 0.5, far 10000) whose numbers come only from
`sim-core` state pushed every frame. Chrome is custom-drawn with `_draw()` in a small
number of Control nodes and hit-tested in rectangles (keeps draw calls ≤ 50). Every widget
calls the same `Dispatcher`.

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
command. The gate exercises these three window sizes with `window.shot`.

### Layout (1280×720 logical canvas)

- **Top bar** y 0–44: left `open-sim` wordmark (accent `#FBB454`, x=14 baseline centered at
  y=22.5) + muted `no project`; centre budget pill 150×20 at (565,12) (fill `#0D3A28`,
  border `#2E9D64`, dot + text `#37D482`) reading `budget: unlimited`; right four dark
  buttons 52×24 at x=1038/1098/1158/1218, y=10: `undo` `redo` `save` `menu`.
- **Left tool rail** x 0–56, y 44–612: six 40×40 buttons at x=8, y = 56 + 48·i
  (56, 104, 152, 200, 248, 296), labels `V` `R` `Z` `P` `E` `X` → tools `select` `road`
  `zone` `recreation` `parcel` `delete`. Active button = fill `#FBB454` with dark text;
  others fill `#12161D` with border `#2C3644`.
- **Right Project panel** x 960–1280, y 44–612: `Project` (16 px), muted `no project
  open`, wrapped paragraph `A project is the unit of change: roads, zones, parcels and
  recreation all belong to it.`, accent button `New project` at (976,144,104,26), divider
  at y=186, all-caps `WHAT YOU CAN DO NOW`, three **two-column** rows (labels at x=976,
  values at x=1096): `camera` / `orbit / pan / zoom`, `tools` / `select only`, `projects`
  / `0`, and note box (976,272,288,52) reading `project.create (name) makes a draft
  project and makes it active.` (`New project` dispatches `project.create`, which returns
  error `not_available_in_p0_1` and changes nothing).
- **Map viewport** x 56–960, y 44–612 (904×568 SubViewport): the 3D world; centre
  round-cornered 300×64 dark card at (358,296) `no project open` / `project.create (name)
  starts a draft project`; bottom-left scale bar at x=68 (horizontal bar y=594..595.5 with
  vertical end caps y=589..600) with 50 m span
  `bar_w = clamp(50·568 / (2·distance·tan(30°)), 20, 120)` px (≈102.5 px at the default
  distance 240 m; derived from the 60° vertical FOV and 568 px map height)
  and the text `50 m` at (68, baseline 609); top-right north marker (triangle at
  (935,50)/(929,62)/(941,62) and `N` centred at x=935, baseline 74).
- **Timeline bar** y 612–692: play/pause button (12,628,72,28) accent, `step +1 day`
  button (92,628,88,28), speed buttons 36×24 at x=192/232/272, y=630 labelled `1×` `4×`
  `8×` (active = accent), date readout at x=330 `Day <day> · <date>`; muted `0 projects`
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
0.62. 1 px borders, 4–6 px radii, 10–16 px text; Godot's default font.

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

### Clickable controls (all dispatch through `Dispatcher`)

| Control | Dispatched command |
|---|---|
| Tool rail button / key `V R Z P E X` | `tool.set {"tool": "select"|"road"|"zone"|"recreation"|"parcel"|"delete"}` |
| Timeline play/pause button / `Space` | `timeline.play` when paused, `timeline.pause` when playing |
| `step +1 day` | `timeline.step {"days": 1}` (fails with `timeline_playing` while playing) |
| `1×` / `4×` / `8×` | `timeline.speed {"x": 1|4|8}` |
| Top-bar `undo` / `redo` | `undo` / `redo` |
| Top-bar `save` | `save` (default path `out/city.osim`) |
| Top-bar `menu` | No-op (dispatches nothing; no command/state change) |
| Budget pill | Opens a display-only popover; reads `budget.get` (`{"mode":"unlimited"}`); no state change |
| Popover `Close` | Closes the popover (no command); clicking outside also closes it |
| `New project` | `project.create` → Dispatcher error `not_available_in_p0_1`; no state change |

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
| Left click on chrome | hit-tested button | dispatches that button's command (see table above) |

Wheel events are only handled when pressed, inside `MAP_RECT`, and the popover is closed.

There is no left-click map-object selection in P0.1 (nothing selectable; `camera.focus`,
`select.set`, `select.area` error accordingly).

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
| `Esc` | `select.clear` |
| `Home` | Default camera: `camera.set {"target_x":0.0,"target_z":0.0,"distance":240.0,"yaw":35.0,"pitch":55.0}` |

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
it FAILs with the bbox.

## 10. Error codes summary

| Code | Meaning |
|---|---|
| `bad_args` | Invalid command JSON/shape, missing or wrong-typed argument, out-of-range value (e.g. `frames`, `days < 1`, negative `day`). |
| `bad_format` | `.osim` save content malformed or schema-invalid (also used by save loader for bad camera/state fields). |
| `bad_speed` | `timeline.speed` integer not in `{1, 4, 8}`. |
| `io_error` | Save/load file read or write failed; also CLI script file cannot be opened. |
| `bad_script` | CLI script file is not a JSON array, a step is not an object, a step lacks a string `cmd`, or its `args` is not an object. |
| `bad_version` | `.osim` integer version other than 1. |
| `not_found` | `select.set` / `select.area` found nothing (always in P0.1). |
| `no_selection` | `camera.focus` with nothing selectable (always in P0.1). |
| `timeline_playing` | `timeline.step` attempted while `playing` is true. |
| `unknown_cmd` | Unrecognised command name (e.g. `nope`). |
| `not_available_in_p0_1` | `project.create` (special-cased by the Dispatcher; New project button). |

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
  objects (§6).
- `checks` is a non-empty array of objects `{name, pass, expected, actual}`; `pass` is a
  boolean per check.
- Required check names: `rmb_orbit`, `mmb_pan`, `wheel_zoom`, `tool_keys`,
  `space_play_pause`, `esc_select_clear`, `home_default_camera`. Optional bonus checks
  `arrow_pan` and `plus_minus_zoom` may also be present.
- State after all checks is reset to: tool `"select"`, `playing: false`, default camera
  `{"target_x": 0.0, "target_z": 0.0, "distance": 240.0, "yaw": 35.0, "pitch": 55.0}`,
  seed `1`, day `0` (so `before` and `after` views/dumps both show these defaults; the
  intermediate gesture effects are captured in each check's `expected`/`actual`).
- Gate CHECK 9 runs this op under xvfb and validates `ok`, all checks passing, required
  names present, dicts present, and the reset state (tool/playing/camera defaults within
  1e-4, before_dump seed 1/day 0, after_dump camera defaults).
