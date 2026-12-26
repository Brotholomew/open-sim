# open-sim — P0.1 performance measurements

## Setup

- **Phase:** P0.1 (playable shell: flat greenfield map, orbit camera, editor chrome, timeline, save/load, agent CLI)
- **Machine:** **pve host** — 8 cores, 15 GB RAM (jobs run as root through the host queue; **not** CT 108, which has a 3.2 GB cgroup and never runs builds/Godot/xvfb)
- **Engine:** Godot `4.8.stable.official.6b1d9928d`, renderer `gl_compatibility`, gdext `sim_core` built from the Godot 4.8 API JSON (`Initialize godot-rust (API v4.8.stable.official, runtime v4.8.stable.official, safeguards balanced)`)
- **Display path:** `xvfb-run -a -s "-screen 0 1280x720x24"` (software GL / llvmpipe; no GPU)
- **OpenGL info (from `out/measure.log`):**
  `OpenGL API 4.5 (Core Profile) Mesa 25.0.7-2+deb13u1 - Compatibility - Using Device: Mesa - llvmpipe (LLVM 19.1.7, 256 bits)`
- **Resolution:** 1280×720
- **Vsync:** off (`display/window/vsync/vsync_mode=0` in `project.godot`). Under xvfb/llvmpipe the driver logs
  `WARNING: Could not set V-Sync mode, as changing V-Sync mode is not supported by the graphics driver.` — harmless, and allowed by the gate's log scan (which only rejects `ERROR` / `SCRIPT ERROR`).
- **Frame timing method:** `render.measure` samples `frames: 30` consecutive rendered frames with
  `Time.get_ticks_usec()` around `await RenderingServer.frame_post_draw`; `frame_p95_ms` is the
  nearest-rank 95th percentile of those frame durations (`rank = ceil(0.95 * N)`, 1-based after
  sorting ascending; for N=30 rank 29), snapped to 0.001 ms. `draw_calls` and `primitives` come from
  `RenderingServer.get_rendering_info` (`RENDERING_INFO_TOTAL_DRAW_CALLS_IN_FRAME`,
  `RENDERING_INFO_TOTAL_PRIMITIVES_IN_FRAME`) after a rendered frame. `instances` is the ground
  MultiMesh instance count (4096 = 64×64 tiles).

Interactive (windowed under xvfb) vs headless: headless runs (`--headless`) report **0** draw
calls / 0 primitives from `RenderingServer` and cannot time rendered frames — that is expected
(and what makes the headless smoke dump deterministic). All numbers below come from a windowed
xvfb run. The `input.selftest` check is also windowed (xvfb) for the same reason: it feeds real
`InputEvent`s into the windowed chrome.

## Results

Primary numbers below are from the **final clean-checkout gate run** on the **pve host**
(xvfb/llvmpipe) — a pristine `git archive` copy of the committed tree in `/tmp`, fresh
`build/` and API JSON, seeded `extension_list.cfg` — written to `out/city_measure_state.json`:

| Metric | Value |
|---|---|
| draw_calls | 47 |
| primitives | 14629 |
| instances | 4096 |
| frame_p95_ms | 21.81 |
| renderer / GL info | `OpenGL API 4.5 (Core Profile) Mesa 25.0.7-2+deb13u1 - Compatibility - Using Device: Mesa - llvmpipe (LLVM 19.1.7, 256 bits)` |
| resolution / vsync | 1280×720 / vsync off (driver warning harmless) |
| frames sampled | 30 (p95 nearest-rank) |

Criterion: `draw_calls <= 50`; `frame_p95_ms` recorded (> 0); `instances == 4096`
(`primitives >= 0`).

Same clean-checkout gate run, other reported values: import `rc=0`, time 3.984 s; smoke CLI
0.468 s / 0.486 s with equal output sha `e7894ee5...`.

Notes:

- `frame_p95_ms` is specific to the shared pve host and llvmpipe software rendering; expect
  run-to-run variance with host load. Across pve gate/measurement runs we observed
  `frame_p95_ms` in the range **18.958–24.72 ms** (24.72 first gate, 18.958 repo gate,
  23.107 first clean attempt run in the repo, 21.81 final clean-checkout gate), while
  `draw_calls`/`primitives`/`instances` stayed stable at 47/14629/4096. Re-run the
  measurement before quoting numbers after a material rendering or chrome change.
- These four headline numbers (`draw_calls`, `primitives`, `instances`, `frame_p95_ms`) are the
  values from the final clean-checkout gate run on pve (xvfb/llvmpipe).

## Exact re-measure command

From the repo root on pve (through `hostjob`, never in the CT):

```bash
printf '%s\n' '[{"cmd":"render.measure","frames":30}]' > out/city_measure.json
xvfb-run -a -s "-screen 0 1280x720x24" \
  "$GODOT" --path godot -- run out/city_measure.json dump out/city_measure_state.json
python3 - <<'PY'
import json
s = json.load(open("out/city_measure_state.json"))
print(json.dumps(s["render_stats"], indent=2, sort_keys=True))
PY
```

Wrap the commands in the pve host queue, remembering the ownership suffix for this CT:

```bash
hostjob run --label "sim-dev: P0.1 measure" --ttl 20m \
  --cwd /srv/shared/workspaces/open-sim \
  -- bash -lc 'printf "%s\n" "[{\"cmd\":\"render.measure\",\"frames\":30}]" > out/city_measure.json; xvfb-run -a -s "-screen 0 1280x720x24" "$GODOT" --path godot -- run out/city_measure.json dump out/city_measure_state.json; rc=$?; chown -R 101000:101000 /srv/shared/workspaces/open-sim; exit $rc'
```

The full gate (`bash ci/gate.sh`) performs the same measurement and writes
`out/city_measure_state.json` plus `out/measure.log`.
