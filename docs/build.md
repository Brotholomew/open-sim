# open-sim — P0.1 build & run guide

Everything needed to rebuild and run the P0.1 shell on this host from a clean shell.
The repo root is `/srv/shared/workspaces/open-sim`; all commands below run from there
unless noted.

## Pinned toolchain

| Tool | Version / path |
|---|---|
| Godot | `4.8.stable.official.6b1d9928d` at `/srv/shared/workspaces/sim-research/spikes/engine-stack/tools/Godot_v4.8-stable_linux.x86_64` |
| Rust | `rustc 1.101.0` / cargo, provided by `/srv/shared/workspaces/sim-research/toolchain/cargo/bin` with `RUSTUP_HOME=/srv/shared/workspaces/sim-research/toolchain/rustup` |
| Rust `Cargo.toml` | workspace at repo root, members `sim-core` and `sim-gdext` |
| gdext | `godot = "0.5"` (resolves to `0.5.6`; `godot-core`/`godot-macros`/`godot-ffi`/`godot-bindings` 0.5.6, `gdextension-api` 0.5.2) |
| Godot extension | `godot/addons/sim_core/sim_core.gdextension`, `compatibility_minimum = "4.2"`, `entry_symbol = "gdext_rust_init"`, linux release/debug → `res://addons/sim_core/bin/libsim_gdext.so` |
| Renderer | `gl_compatibility`, viewport 1280×720, vsync off, main scene = shell |

`CARGO_HOME` is deliberately repo-local (`$PWD/.cargo-home`, gitignored) so builds never
write root-owned cache files into the shared sim-research toolchain. Crates are already
cached in the shared registry; the network is available on pve if something is missing.

## Environment exports

```bash
cd /srv/shared/workspaces/open-sim
export RUSTUP_HOME=/srv/shared/workspaces/sim-research/toolchain/rustup
export PATH=/srv/shared/workspaces/sim-research/toolchain/cargo/bin:$PATH
export CARGO_HOME="$PWD/.cargo-home"
export GODOT=/srv/shared/workspaces/sim-research/spikes/engine-stack/tools/Godot_v4.8-stable_linux.x86_64
mkdir -p "$CARGO_HOME"
```

Sanity check the pins:

```bash
$GODOT --version      # -> 4.8.stable.official.6b1d9928d
rustc --version       # -> rustc 1.101.0 (...)
cargo --version
```

`ci/gate.sh` derives the same values from the environment with these defaults, so it can
be run without exporting anything.

## Build (clean checkout → runnable)

`target/` and the staged `.so` are gitignored; from a clean checkout:

```bash
cargo build --release -p sim-gdext
mkdir -p godot/addons/sim_core/bin
cp target/release/libsim_gdext.so godot/addons/sim_core/bin/libsim_gdext.so
```

The Godot project imports this `.so` from `res://addons/sim_core/bin/libsim_gdext.so`
and registers the `SimCore` class (`RefCounted`). Import the project once (this creates
`godot/.godot/`, also gitignored):

```bash
mkdir -p out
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

Camera-script view (must be byte-identical to the plain shot above):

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

Headless runs report 0 rendering info on purpose; only the xvfb-windowed runs produce
draw calls, primitives and frame timings.

## Validation gate

`ci/gate.sh` builds/stages `libsim_gdext.so` when missing or stale, runs `cargo test -p
sim-core`, imports the Godot project, runs the smoke script twice, checks the state
schema, unknown-command rejection, `timeline.step`, save/load round-trip, PNG dimensions
and camera-view sha256 equality, `render.measure` thresholds, and scans all Godot logs
for `ERROR` / `SCRIPT ERROR`. It exits 0 only if every check passes and prints
`GATE: PASS` / `GATE: FAIL`.

```bash
bash ci/gate.sh
```

### Host queue rule (CT vs pve)

The agent container (CT 108, 3.2 GB cgroup) must **never** run the gdext build or Godot /
xvfb: the OOM killer takes down the gateway and other agents. Only light commands
(file edits, git, `cargo test -p sim-core`, `python3`, `sha256sum`) may run in the CT.

Run builds, Godot, xvfb and the full gate through the pve host queue instead:

```bash
hostjob run --label "sim-dev: P0.1 gate" --ttl 20m \
  --cwd /srv/shared/workspaces/open-sim \
  -- bash -lc 'bash ci/gate.sh; rc=$?; chown -R 1000:1000 /srv/shared/workspaces/open-sim; exit $rc'
```

Replace `bash ci/gate.sh` with the build/import/shot command you need (e.g.
`cargo build --release -p sim-gdext`). Use `--ttl 20m` (25m for the full gate if needed).
Jobs run as **root** on pve, so every job that writes into the repo must end with
`; rc=$?; chown -R 1000:1000 /srv/shared/workspaces/open-sim; exit $rc` to keep the tree
owned by uid/gid 1000. The queue is FIFO fleet-wide — never queue two host jobs at once.

## Repo layout

```
sim-core/       pure Rust crate: state model, cmd dispatch, canonical dump, save format, tests
sim-gdext/      Rust cdylib crate: gdext 0.5.6, depends on sim-core, exposes class SimCore
godot/          Godot 4.8 project: project.godot, scripts/ (shell, chrome, dispatcher, agent_cli), scenes
                addons/sim_core/sim_core.gdextension + bin/libsim_gdext.so (built, gitignored)
scripts/        p0_1_smoke.json (deterministic CLI smoke), p0_1_camera.json (initial camera view)
ci/             gate.sh — the single validation gate
docs/           build.md (this file), agent-control.md, perf.md
out/            runtime evidence (see below)
.cargo-home/    repo-local Cargo home (gitignored)
```

## Evidence

Generated by the gate / manual runs (the named evidence files are kept; transient city
scripts, dumps and saves are gitignored):

- `out/p0_1_state.json` — canonical dump after `scripts/p0_1_smoke.json` (criterion 3).
- `out/p0_1_shell.png` — 1280×720 windowed screenshot of the shell at the initial camera.
- `out/p0_1_view.png` — screenshot after `scripts/p0_1_camera.json` (sha256 equal to shell).
- `out/city_measure_state.json` — dump carrying the `render.measure` numbers for `docs/perf.md`.
- `out/*.log` — Godot logs from every gate run (`import.log`, `run1.log`, `run2.log`,
  `unknown.log`, `step.log`, `save.log`, `load.log`, `shot.log`, `view.log`,
  `measure.log`; plus `test.log`/`build.log` for cargo). Every Godot log must be free of
  `ERROR` / `SCRIPT ERROR` lines.
- `out/city.osim` and `out/city_*.json` — transient save/load/check artifacts (gitignored).

QA evidence lives under `out/qa/**` and is owned by QA.

## gdext 0.5.6 + Godot 4.8 compatibility note

Known fact: gdext 0.5.6's maximum API feature is `api-4-7` (there is no `api-4-8`), and
the extension declares `compatibility_minimum = "4.2"` in
`godot/addons/sim_core/sim_core.gdextension`. The pinned engine is Godot
`4.8.stable.official.6b1d9928d`.

<!-- COORDINATOR FILL: record the actual outcome of loading the gdext 0.5.6 extension in
Godot 4.8 (whether `api-4-7` + `compatibility_minimum = "4.2"` loaded as-is, or which
options/features had to be changed and the exact log message). Replace the TBD line below
after the first pve run. -->
Outcome on the pinned toolchain: **TBD** (coordinator fills after first pve run).
