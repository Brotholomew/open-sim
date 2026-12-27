# open-sim — P0.1 build & run guide

Everything needed to rebuild and run the P0.1 shell on pve from a clean shell.
The repo root is `/srv/shared/workspaces/open-sim`; all commands below run from
there unless noted.

## Pinned toolchain

| Tool | Version / path |
|---|---|
| Godot | `4.8.stable.official.6b1d9928d` at `/srv/shared/workspaces/sim-research/spikes/engine-stack/tools/Godot_v4.8-stable_linux.x86_64` |
| Rust | `rustc 1.101.0` / cargo, provided by `/srv/shared/workspaces/sim-research/toolchain/cargo/bin` with `RUSTUP_HOME=/srv/shared/workspaces/sim-research/toolchain/rustup` |
| Rust `Cargo.toml` | workspace at repo root, members `sim-core` and `sim-gdext` |
| gdext | `godot = { version = "0.5", features = ["api-custom-json"] }` (resolves to `0.5.6`; `godot-core`/`godot-macros`/`godot-ffi`/`godot-bindings` 0.5.6, `gdextension-api` 0.5.2). gdext 0.5.6 has **no** `api-4-8` feature; bindings are generated from the Godot 4.8 API JSON (see below). |
| Godot extension | `godot/addons/sim_core/sim_core.gdextension`: `entry_symbol = "gdext_rust_init"`, `compatibility_minimum = "4.2"`, `reloadable = false`, linux release/debug → `res://addons/sim_core/bin/libsim_gdext.so` |
| Renderer | `gl_compatibility`, logical viewport 1280×720 with `canvas_items` stretch + aspect keep (uniform scale, letterbox bands black `#000000`), window min size 1280×720, vsync off, main scene = shell |

`CARGO_HOME` is deliberately repo-local (`$ROOT/.cargo-home`, gitignored) so builds
never write root-owned cache files into the shared sim-research toolchain. Crates are
already cached in the shared registry; the network is available on pve if something is
missing.

## Environment exports

```bash
cd /srv/shared/workspaces/open-sim
export RUSTUP_HOME=/srv/shared/workspaces/sim-research/toolchain/rustup
export PATH=/srv/shared/workspaces/sim-research/toolchain/cargo/bin:$PATH
export CARGO_HOME="$PWD/.cargo-home"
export GODOT=/srv/shared/workspaces/sim-research/spikes/engine-stack/tools/Godot_v4.8-stable_linux.x86_64
export GODOT_SILENCE_ROOT_WARNING=1
mkdir -p "$CARGO_HOME"
```

`GODOT_SILENCE_ROOT_WARNING=1` is required because pve host jobs run as root; it silences
the harmless "Started the engine as `root`/superuser" warning so logs stay clean.

Sanity check the pins:

```bash
$GODOT --version      # -> 4.8.stable.official.6b1d9928d
rustc --version       # -> rustc 1.101.0 (...)
cargo --version
```

`ci/build.sh` and `ci/gate.sh` derive the same values from the environment with these
defaults, so they can be run without exporting anything.

## Build (clean checkout → runnable)

`build/`, `target/`, `.cargo-home/` and the staged `.so` are gitignored. The build
needs the **Godot 4.8 extension API JSON**:

- gdext 0.5.6 has no `api-4-8` feature (its highest built-in feature is `api-4-7`).
- `sim-gdext/Cargo.toml` therefore uses `godot = { version = "0.5", features =
  ["api-custom-json"] }`.
- The API JSON is generated from the pinned engine:
  `"$GODOT" --headless --dump-extension-api` writes `extension_api.json` (~7.1 MB) in the
  current directory (here `build/`, gitignored).
- The path is passed to the build through the environment variable
  `GODOT4_GDEXTENSION_JSON=<absolute path to build/extension_api.json>`.
- When the API JSON changes (sha256 differs from `build/.api_json.sha256`), clean the
  gdext crates (`cargo clean -p godot-bindings -p godot-core -p godot -p sim-gdext`) so
  the bindings are regenerated.

### One-shot: `bash ci/build.sh`

```bash
bash ci/build.sh
```

It works from a clean checkout (no `build/`, no `target/`, no `.so`, no `.cargo-home/`)
and:

1. `mkdir -p build "$CARGO_HOME"`.
2. Regenerates `build/extension_api.json` with
   `(cd build && "$GODOT" --headless --dump-extension-api > dump_api.log 2>&1)`.
3. Verifies the JSON exists and its header has `version_major == 4`, `version_minor == 8`
   (exits non-zero otherwise).
4. Computes the sha256 and compares it to `build/.api_json.sha256`; if the JSON changed or
   `target/release/libsim_gdext.so` / the staged `.so` is missing, runs
   `cargo clean -p godot-bindings -p godot-core -p godot -p sim-gdext` (errors ignored).
5. Exports `GODOT4_GDEXTENSION_JSON="$ROOT/build/extension_api.json"` and runs
   `cargo build --release -p sim-gdext` (log: `build/cargo_build.log`; on failure it prints
   the log tail and exits 1).
6. Writes the sha stamp `build/.api_json.sha256`.
7. Copies `target/release/libsim_gdext.so` →
   `godot/addons/sim_core/bin/libsim_gdext.so`.

It prints the API header version, build/stage OK lines and the staged `.so` size.
`ci/build.sh` exports `CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-1}"` before `cargo build`, so
cold `sim-gdext` builds default to 1 parallel rustc job. Export `CARGO_BUILD_JOBS` to
override it when there is headroom (the clean-checkout gate was verified with
`CARGO_BUILD_JOBS=1` under pve memory pressure). The expanded commands below export the
same default.
**`ci/build.sh` does not touch `godot/.godot/`** — the extension-list seed for the first
import is done by `ci/gate.sh` PREP (see the workaround below).

### Expanded commands (verbatim equivalent)

```bash
cd /srv/shared/workspaces/open-sim
mkdir -p build "$CARGO_HOME"

# 1. Generate and validate the Godot 4.8 API JSON
( cd build && "$GODOT" --headless --dump-extension-api > dump_api.log 2>&1 )
[ -s build/extension_api.json ]
python3 - <<'PY'
import json, sys
d = json.load(open("build/extension_api.json"))
h = d["header"]
assert h["version_major"] == 4 and h["version_minor"] == 8, h
print("API header:", h.get("version_full_name"))
PY

# 2. Clean bindings when the JSON changed / build output is missing
cargo clean -p godot-bindings -p godot-core -p godot -p sim-gdext   # only if needed

# 3. Build against the 4.8 API JSON
# Default to 1 parallel rustc job to fit the shared pve host's memory budget even
# when other services are resident; override with CARGO_BUILD_JOBS if you have headroom.
export CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-1}"
export GODOT4_GDEXTENSION_JSON="$PWD/build/extension_api.json"
cargo build --release -p sim-gdext
sha256sum build/extension_api.json | awk '{print $1}' > build/.api_json.sha256

# 4. Stage the shared library
mkdir -p godot/addons/sim_core/bin
cp target/release/libsim_gdext.so godot/addons/sim_core/bin/libsim_gdext.so
```

At runtime the extension prints:
`Initialize godot-rust (API v4.8.stable.official, runtime v4.8.stable.official, safeguards balanced)`.

## Godot 4.8 fresh `--import` abort and the `extension_list.cfg` seed

### Symptom

On a clean checkout (no `godot/.godot/`), running

```bash
$GODOT --headless --path godot --import
```

finishes the filesystem scan/import steps and then **aborts the process with exit code
134** as soon as the GDExtension registers a class. It is not a script error and does not
depend on the API JSON version.

### What was tried (pve diagnostics)

- Reproduced with minimal 1-class extensions and with the real `sim_core` extension, using
  extension API bindings generated for Godot **4.6, 4.7 and 4.8**.
- An empty extension that registers **no classes** exits 0.
- Setting `compatibility_minimum` to 4.7 or 4.8, `reloadable = true` or `false`, adding an
  editor library key, and exposing classes as `Object` / `no_init` all still aborted with
  rc=134.
- So this is an engine-side fresh-import abort in Godot
  `4.8.stable.official.6b1d9928d` when an extension registers a class, independent of how
  the extension is built.

### Workaround

Seed `godot/.godot/extension_list.cfg` **before** the first import with exactly one line:

```
res://addons/sim_core/sim_core.gdextension
```

With that file present, a single `$GODOT --headless --path godot --import` exits **0**.
(As an alternative, running `--import` a second time exits 0, because the first run has
already populated `.godot/`.)

Where this happens:

- `ci/build.sh` does **not** touch `godot/.godot/`.
- `ci/gate.sh` PREP, after running `ci/build.sh`, creates the seed file if missing
  (`mkdir -p godot/.godot` and the one line above) and prints an explanatory note.
  CHECK 2 then runs the single timed `--import` and expects rc=0 in ≤ 5.000 s.
- Manual clean-checkout instructions must include the seed line before the first import:

```bash
# after bash ci/build.sh (which does not touch godot/.godot/)
mkdir -p out godot/.godot
if [ ! -f godot/.godot/extension_list.cfg ]; then
  printf '%s\n' 'res://addons/sim_core/sim_core.gdextension' > godot/.godot/extension_list.cfg
fi
$GODOT --headless --path godot --import
```

## Run

All agent-CLI arguments are passed after `--` and processed left to right. Relative paths
resolve against the **repo root** (the parent of `godot/`), not the current directory.
See `docs/agent-control.md` for the full command and CLI reference.

Headless script run + dump:

```bash
$GODOT --headless --path godot -- run scripts/p0_1_smoke.json dump out/p0_1_state.json
```

Windowed screenshot under a virtual X server (`shot` needs a real renderer; do not run it
with `--headless`):

```bash
xvfb-run -a -s "-screen 0 1280x720x24" $GODOT --path godot -- shot out/p0_1_shell.png
```

`window.shot <W>x<H> <out.png>` grabs the real window content via an Xvfb screen crop
(canvas_items stretch: uniform scale, centred; measured letterbox bands are black
`#000000`, while `#12161D` is the viewport clear background); use an xvfb screen at least
as large as the requested window (1920x1080 covers 1600x1000):

```bash
xvfb-run -a -s "-screen 0 1920x1080x24" $GODOT --path godot -- \
  window.shot 1600x900 out/p0_1_window_1600x900.png
```

Camera-script view (same map view as the plain shot; the only pixel difference is the
status-line right `cmd:` text — see `docs/agent-control.md` and `ci/gate.sh` CHECK 7):

```bash
xvfb-run -a -s "-screen 0 1280x720x24" $GODOT --path godot -- \
  run scripts/p0_1_camera.json shot out/p0_1_view.png
```

Render frame measurement (`render.measure` must run under a real renderer / xvfb):

```bash
printf '%s\n' '[{"cmd":"render.measure","frames":30}]' > out/city_measure.json
xvfb-run -a -s "-screen 0 1280x720x24" $GODOT --path godot -- \
  run out/city_measure.json dump out/city_measure_state.json
```

Input self-test (windowed too: it feeds synthesized `InputEvent`s through the real
`Input.parse_input_event` path into the chrome's `_gui_input` / `_input`):

```bash
xvfb-run -a -s "-screen 0 1280x720x24" $GODOT --path godot -- \
  input.selftest out/p0_1_input_selftest.json
```

Headless runs report 0 rendering info on purpose; only the xvfb-windowed runs produce
draw calls, primitives and frame timings.

## Validation gate

`ci/gate.sh` runs every P0.1 check and exits 0 only when all pass (`GATE: PASS` /
`GATE: FAIL`):

- **PREP** — always runs `bash ci/build.sh` (generate 4.8 API JSON, build, stage `.so`),
  then seeds `godot/.godot/extension_list.cfg` if missing (fresh-import workaround).
- **CHECK 1** — `cargo test -p sim-core`.
- **CHECK 2** — single timed `$GODOT --headless --path godot --import` plus two headless
  smoke runs (`scripts/p0_1_smoke.json`); rc=0, equal dump sha256, each ≤ 5.000 s.
- **CHECK 3** — canonical smoke dump schema (sorted keys, initial values, default
  `render_stats`).
- **CHECK 4** — unknown command rejected non-zero with non-empty stderr and unchanged
  state (dump before → run → dump after).
- **CHECK 5** — `timeline.step` advances day by exactly 1 and date follows the
  2026-01-01 epoch.
- **CHECK 6** — save/load byte-identical round-trip and `.osim` schema/size.
- **CHECK 7** — both windowed PNGs are 1280×720; `p0_1_shell.png` vs `p0_1_view.png`
  bytes match, or a stdlib-only PNG pixel diff proves the only differences are in the
  status-line right `cmd:` text area (y ≥ 692, x ≥ 1100) with 0 map-viewport diffs.
- **CHECK 8** — `render.measure` under xvfb: `draw_calls` int in (0, 50], `primitives`
  int ≥ 0, `frame_p95_ms` recorded number > 0, `instances == 4096`.
- **CHECK 9** — `input.selftest` under xvfb: evidence `ok == true`, all checks pass,
  required check names present (`rmb_orbit`, `mmb_pan`, `wheel_zoom`, `tool_keys`,
  `space_play_pause`, `esc_select_clear`, `esc_cancels_draft`, `home_default_camera`),
  before/after views and dumps present and reset to select/paused/default camera/seed
  1/day 0.
- **CHECK 10 (criterion 9)** — every Godot log produced (`import.log`, `run1.log`,
  `run2.log`, `unknown.log`, `step.log`, `save.log`, `load.log`, `shot.log`, `view.log`,
  `measure.log`, `input_selftest.log`) is free of `ERROR` / `SCRIPT ERROR` lines
  (harmless `WARNING` lines are allowed).

```bash
bash ci/gate.sh
```

### Host queue rule (CT vs pve)

The agent container (CT 108, 3.2 GB cgroup) must **never** run the gdext build, cargo
builds beyond `cargo test -p sim-core`, Godot / xvfb, or the gate: the OOM killer takes
down the gateway and other agents. Only light commands (file edits, git, `cargo test -p
sim-core`, `python3`, `sha256sum`, `bash -n`) may run in the CT.

Run builds, Godot, xvfb and the full gate through the pve host queue instead:

```bash
hostjob run --label "sim-dev: P0.1 gate" --ttl 20m \
  --cwd /srv/shared/workspaces/open-sim \
  -- bash -lc 'bash ci/gate.sh; rc=$?; chown -R 101000:101000 /srv/shared/workspaces/open-sim; exit $rc'
```

Replace `bash ci/gate.sh` with `bash ci/build.sh` or the build/import/shot command you
need. Use `--ttl 20m` (25m for the full gate if needed). Jobs run as **root** on pve.

**Ownership suffix:** the task convention suffix is
`...; rc=$?; chown -R 1000:1000 /srv/shared/workspaces/open-sim; exit $rc`, but on this
CT a literal host `chown -R 1000:1000` **breaks** the tree: CT uid/gid 1000 maps to pve
host uid/gid **101000**, so host-side uid 1000 shows up in the CT as
`nobody:nogroup` and is not writable by the agent. On pve jobs for this workspace always
use `chown -R 101000:101000 /srv/shared/workspaces/open-sim` (after capturing `$?`),
after the command completes.

The queue is FIFO fleet-wide — never queue two host jobs at once.

## Repo layout

```
sim-core/       pure Rust crate: state model, cmd dispatch, canonical dump, save format, tests
sim-gdext/      Rust cdylib crate: gdext 0.5.6 + api-custom-json, depends on sim-core, exposes SimCore
godot/          Godot 4.8 project: project.godot, scripts/ (shell, chrome, dispatcher, agent_cli), scenes
                addons/sim_core/sim_core.gdextension + bin/libsim_gdext.so (built, gitignored)
scripts/        p0_1_smoke.json (deterministic CLI smoke), p0_1_camera.json (initial camera view)
ci/             build.sh (API JSON + gdext build + stage), gate.sh (single validation gate)
docs/           build.md (this file), agent-control.md, perf.md
out/            runtime evidence (see below)
build/          generated extension_api.json + build logs (gitignored)
target/         cargo build output (gitignored)
.cargo-home/    repo-local Cargo home (gitignored)
```

## Evidence

Generated by the gate / manual runs. Kept/committed:

- `out/p0_1_state.json` — canonical dump after `scripts/p0_1_smoke.json` (criterion 3).
- `out/p0_1_shell.png` — 1280×720 windowed screenshot of the shell at the initial camera.
- `out/p0_1_input_selftest.json` — `input.selftest` evidence (criterion 8).
- `godot/**/*.gd.uid` and `godot/addons/sim_core/sim_core.gdextension.uid` — Godot 4.8
  script/extension UID sidecar files; committed.

Transient (gitignored, not committed):

- `out/p0_1_view.png` — screenshot after `scripts/p0_1_camera.json`; map identical to
  `p0_1_shell.png`, differs only in the status-line `cmd:` text.
- `out/city.osim`, `out/city_*.json`, `out/city_*.txt` — transient save/load/check
  artifacts (including `out/city_measure_state.json`).
- `out/*.log` — Godot and cargo logs from every gate run (`import.log`, `run1.log`,
  `run2.log`, `unknown.log`, `step.log`, `save.log`, `load.log`, `shot.log`, `view.log`,
  `measure.log`, `input_selftest.log`, plus `test.log`/`build.log`). Every Godot log must
  be free of `ERROR` / `SCRIPT ERROR` lines.
- `build/`, `target/`, `.cargo-home/`, `godot/.godot/`,
  `godot/addons/sim_core/bin/`, `*.so`.

A clean gate run leaves no other untracked files besides `out/p0_1_state.json`,
`out/p0_1_shell.png` and `out/p0_1_input_selftest.json` (plus the committed `.uid`
sidecars).

QA evidence lives under `out/qa/**` and is owned by QA.

## gdext 0.5.6 + Godot 4.8 compatibility outcome

- gdext 0.5.6 has no `api-4-8` feature (highest built-in is `api-4-7`).
- Building with the default API v4.6 / v4.7 bindings and loading into Godot
  `4.8.stable.official.6b1d9928d` **aborted** (process abort; fresh `--import` rc=134,
  no usable session).
- `sim-gdext/Cargo.toml` now uses `features = ["api-custom-json"]`; bindings are generated
  from the Godot 4.8 API JSON (`$GODOT --headless --dump-extension-api`, ~7.1 MB,
  gitignored under `build/`, exported via `GODOT4_GDEXTENSION_JSON`). The extension loads
  and prints:
  `Initialize godot-rust (API v4.8.stable.official, runtime v4.8.stable.official, safeguards balanced)`.
- The fresh-`--import` rc=134 abort **persists** even with the correct 4.8 API JSON (it
  happens whenever an extension registers a class); it is worked around by seeding
  `godot/.godot/extension_list.cfg` before the first import (see above). A second
  `--import` also exits 0.
- Same engine/Rust/gdext stack and same repository configuration; no model or config
  change is required.
