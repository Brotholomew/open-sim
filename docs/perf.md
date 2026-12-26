# open-sim — P0.1 performance measurements

## Setup

- **Phase:** P0.1 (playable shell: flat greenfield map, orbit camera, editor chrome, timeline, save/load, agent CLI)
- **Machine:** pve host — 8 cores, 15 GB RAM (jobs run as root through the host queue)
- **Engine:** Godot `4.8.stable.official.6b1d9928d`, renderer `gl_compatibility`
- **Display path:** `xvfb-run -a -s "-screen 0 1280x720x24"` (software GL / llvmpipe; no GPU)
- **Resolution:** 1280×720
- **Vsync:** off (`display/window/vsync/vsync_mode=0` in `project.godot`)
- **Frame timing method:** `render.measure` samples `frames: 30` consecutive rendered frames with
  `Time.get_ticks_usec()`; `frame_p95_ms` is the nearest-rank 95th percentile of those frame
  durations (`rank = ceil(0.95 * N)`, 1-based after sorting ascending). `draw_calls` and
  `primitives` come from `RenderingServer.get_rendering_info` (`RENDERING_INFO_TOTAL_DRAW_CALLS_IN_FRAME`,
  `RENDERING_INFO_TOTAL_PRIMITIVES_IN_FRAME`) after a rendered frame. `instances` is the
  ground MultiMesh instance count (4096 = 64×64 tiles).

Headless runs (`--headless`) report zero RenderingServer info and cannot capture frame
timings — that is expected. All numbers below come from a windowed xvfb run.

## Results

Measured with the P0.1 gate on pve (fill from `out/city_measure_state.json` after the
first gate run):

| Metric | Value |
|---|---|
| draw_calls | TBD (fill from out/city_measure_state.json after first gate run) |
| primitives | TBD (fill from out/city_measure_state.json after first gate run) |
| instances | 4096 (TBD confirm from out/city_measure_state.json after first gate run) |
| frame_p95_ms | TBD (fill from out/city_measure_state.json after first gate run) |
| renderer / GL info | TBD (fill from out/measure.log or a `--verbose` run on pve; expected software GL under xvfb) |
| resolution / vsync | 1280×720 / vsync off |
| frames sampled | 30 (p95 nearest-rank) |

Criterion: `draw_calls <= 50`; `frame_p95_ms` recorded (> 0); `instances == 4096`.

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

The full gate (`bash ci/gate.sh`) performs the same measurement and writes
`out/city_measure_state.json` plus `out/measure.log`. Frame timings are specific to the
shared pve host (load-dependent); re-run the measurement before quoting numbers after a
material rendering or chrome change.
