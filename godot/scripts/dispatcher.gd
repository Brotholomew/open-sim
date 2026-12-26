extends Node
## Autoload `Dispatcher`: the single command gateway used by the chrome, the
## keyboard/mouse controls and the agent CLI. Every command (including rejected
## ones) goes through `send()` -> SimCore.dispatch(). `render.measure` and
## `bench.rebuild` are sampled here (see `measure_render`, `bench_rebuild`) and
## the render stats feed `dump_json()`.

const DEFAULT_SAVE_PATH: String = "out/city.osim"
const BENCH_EVIDENCE_PATH: String = "out/city_bench.json"
const BENCH_DEFAULT_SAMPLES: int = 30

var _core = null
var _last_cmd: String = "select"
var _render_stats: Dictionary = {}
var _has_stats: bool = false
var _instance_count: int = 4096
var _repo_root: String = ""
var _world = null
var _scratch_world = null

# Cached canonical dump: recomputed only after a dispatch / new_world / stats
# change (invalidate_dump()). The parsed dictionary shares the same cache.
var _dump_cache: String = ""
var _dump_cache_valid: bool = false
var _dump_parsed: Dictionary = {}
var _dump_parsed_valid: bool = false


func _ready() -> void:
	_ensure_core()
	_ensure_repo_root()


func _ensure_core() -> void:
	if _core == null:
		_core = SimCore.new()


func _ensure_repo_root() -> String:
	if _repo_root != "":
		return _repo_root
	var res_dir: String = ProjectSettings.globalize_path("res://").simplify_path()
	while res_dir.length() > 1 and res_dir.ends_with("/"):
		res_dir = res_dir.substr(0, res_dir.length() - 1)
	var parent: String = res_dir.get_base_dir()
	if parent == "":
		_repo_root = res_dir
	else:
		_repo_root = parent
	return _repo_root


## Resolve a path against the repo root (parent of godot/). Absolute paths are
## returned unchanged. An empty path resolves to the default save path.
func resolve_path(path: String = "") -> String:
	var p: String = path
	if p == "":
		p = DEFAULT_SAVE_PATH
	if p.begins_with("/"):
		return p
	return _ensure_repo_root().path_join(p).simplify_path()


# Godot's JSON parser may hand back an integral number as float; integer-typed
# command fields are coerced back to int so SimCore's integer validation sees a
# JSON integer (e.g. script `"days": 1`). Non-integral floats are left alone.
func _coerce_int_field(obj: Dictionary, key: String) -> void:
	if not obj.has(key):
		return
	var v = obj[key]
	if typeof(v) == TYPE_FLOAT:
		var fv: float = v
		if is_finite(fv) and fv == floor(fv):
			obj[key] = int(fv)


# Godot's JSON parser can hand back an integral number as float (e.g. a lane
# entry `"count": 2` arrives as 2.0), and JSON.stringify would re-emit `2.0`,
# which serde_json reads as a float - SimCore then rejects `invalid_lane_count`
# before checking anything else. Coerce every integral float `count` inside a
# top-level `lanes` array argument (road.set_lanes, road.place) back to int.
# Non-integral floats (1.5), strings ("2"), bools and NaN/INF are left
# untouched so SimCore still rejects them with invalid_lane_count. The caller's
# lane dictionaries are never mutated (changed entries are copied).
func _coerce_lane_counts(obj: Dictionary) -> void:
	var lanes_val = obj.get("lanes", null)
	if typeof(lanes_val) != TYPE_ARRAY:
		return
	var lanes: Array = lanes_val
	var out: Array = []
	var changed: bool = false
	for entry in lanes:
		if typeof(entry) != TYPE_DICTIONARY:
			out.append(entry)
			continue
		var lane: Dictionary = entry
		if lane.has("count"):
			var v = lane["count"]
			if typeof(v) == TYPE_FLOAT:
				var fv: float = v
				if is_finite(fv) and fv == floor(fv):
					var coerced: Dictionary = lane.duplicate()
					coerced["count"] = int(fv)
					out.append(coerced)
					changed = true
					continue
		out.append(lane)
	if changed:
		obj["lanes"] = out


## Dispatch one command. `args` are flattened into the command object next to
## "cmd" ({"cmd": cmd, ...args}). Returns the parsed reply dictionary:
## {"ok": true, "cmd": ..., "result": ...} or
## {"ok": false, "cmd": ..., "error": ..., "message": ...}.
func send(cmd: String, args: Dictionary = {}) -> Dictionary:
	_last_cmd = cmd
	_ensure_core()
	var obj: Dictionary = {}
	for key in args.keys():
		obj[key] = args[key]
	obj["cmd"] = cmd
	if cmd == "save" or cmd == "load":
		if not obj.has("path"):
			obj["path"] = resolve_path("")
		elif typeof(obj["path"]) == TYPE_STRING:
			var raw_path: String = obj["path"]
			# An explicit empty path is left untouched so SimCore rejects it.
			if raw_path != "":
				obj["path"] = resolve_path(raw_path)
	match cmd:
		"world.set_seed":
			_coerce_int_field(obj, "seed")
		"timeline.step":
			_coerce_int_field(obj, "days")
		"timeline.set_day":
			_coerce_int_field(obj, "day")
		"timeline.speed":
			_coerce_int_field(obj, "x")
		"render.measure":
			_coerce_int_field(obj, "frames")
		"bench.rebuild":
			_coerce_int_field(obj, "samples")
	# Lane counts in a `lanes` array argument (road.set_lanes / road.place)
	# must reach SimCore as JSON integers (see _coerce_lane_counts).
	_coerce_lane_counts(obj)
	# `render.measure` / `bench.rebuild` passed through send() only ask SimCore
	# to validate the arguments and update last_cmd; the sampling is done by
	# measure_render() / bench_rebuild().
	var raw: String = str(_core.dispatch(JSON.stringify(obj)))
	invalidate_dump()
	var parsed = JSON.parse_string(raw)
	if typeof(parsed) != TYPE_DICTIONARY:
		return {
			"ok": false,
			"cmd": cmd,
			"error": "bad_reply",
			"message": "SimCore.dispatch returned an unparseable reply",
		}
	var reply: Dictionary = parsed
	return reply


## Measure rendered frames and update render_stats. Coroutine: await it.
## 1. SimCore validates {"cmd":"render.measure","frames":N} (updates last_cmd).
## 2. N consecutive rendered frames are timed between Time.get_ticks_usec()
##    calls surrounding `await RenderingServer.frame_post_draw`.
## 3. After the last sampled frame, draw calls / primitives are read from
##    RenderingServer.get_rendering_info().
## 4. p95 = nearest-rank (sort ascending, rank = ceil(0.95 * N), 1-based),
##    rounded to 3 decimals. instances = ground MultiMesh instance count.
func measure_render(frames: int = 30) -> Dictionary:
	_ensure_core()
	_last_cmd = "render.measure"
	var req: Dictionary = {"cmd": "render.measure", "frames": frames}
	var raw: String = str(_core.dispatch(JSON.stringify(req)))
	var parsed = JSON.parse_string(raw)
	if typeof(parsed) != TYPE_DICTIONARY:
		return {
			"ok": false,
			"cmd": "render.measure",
			"error": "bad_reply",
			"message": "SimCore.dispatch returned an unparseable reply",
		}
	var check_reply: Dictionary = parsed
	if not bool(check_reply.get("ok", false)):
		return check_reply

	var count: int = frames
	if count < 1:
		count = 1
	var samples: Array = []
	for _frame in range(count):
		var t0: int = Time.get_ticks_usec()
		await RenderingServer.frame_post_draw
		var t1: int = Time.get_ticks_usec()
		samples.append(float(t1 - t0) / 1000.0)

	var draw_calls: int = int(RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_DRAW_CALLS_IN_FRAME))
	var primitives: int = int(RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_PRIMITIVES_IN_FRAME))
	samples.sort()
	var rank: int = int(ceil(0.95 * float(count)))
	if rank < 1:
		rank = 1
	if rank > samples.size():
		rank = samples.size()
	var p95: float = snappedf(float(samples[rank - 1]), 0.001)
	var instances: int = _instance_count
	if instances <= 0:
		instances = 4096
	_render_stats = {
		"draw_calls": draw_calls,
		"primitives": primitives,
		"instances": instances,
		"frame_p95_ms": p95,
	}
	_has_stats = true
	invalidate_dump()
	return {
		"ok": true,
		"cmd": "render.measure",
		"result": {
			"frames": frames,
			"draw_calls": draw_calls,
			"primitives": primitives,
			"instances": instances,
			"frame_p95_ms": p95,
		},
	}


## Register the 3D world that `bench.rebuild` rebuilds (shell.gd calls this).
func set_world(w) -> void:
	_world = w


## Drop the cached canonical dump; the next dump_json()/cached_dump() recomputes.
func invalidate_dump() -> void:
	_dump_cache_valid = false
	_dump_parsed_valid = false
	_dump_parsed = {}


func _compute_dump() -> String:
	_ensure_core()
	return str(_core.dump_json(stats_json()))


## Canonical dump string (includes derived `blocks` and render_stats), cached
## until the next dispatch / new_world / render.measure.
func dump_json() -> String:
	if not _dump_cache_valid:
		_dump_cache = _compute_dump()
		_dump_cache_valid = true
		_dump_parsed_valid = false
	return _dump_cache


## Parsed canonical dump (same cache as dump_json()). Callers must treat the
## returned dictionary as read-only.
func cached_dump() -> Dictionary:
	var text: String = dump_json()
	if not _dump_parsed_valid:
		var parsed = JSON.parse_string(text)
		if typeof(parsed) == TYPE_DICTIONARY:
			_dump_parsed = parsed
		else:
			_dump_parsed = {}
		_dump_parsed_valid = true
	return _dump_parsed


# Fresh dump (bypasses the cache) plus parse; refreshes the cache. Used by
# bench.rebuild so every sample pays the full dump + parse + rebuild cost.
func _fresh_dump_dict() -> Dictionary:
	_dump_cache = _compute_dump()
	_dump_cache_valid = true
	var parsed = JSON.parse_string(_dump_cache)
	if typeof(parsed) == TYPE_DICTIONARY:
		_dump_parsed = parsed
	else:
		_dump_parsed = {}
	_dump_parsed_valid = true
	return _dump_parsed


func _bench_world():
	if _world != null:
		return _world
	if _scratch_world == null:
		_scratch_world = load("res://scripts/world.gd").new()
		_scratch_world.name = "BenchWorld"
	return _scratch_world


func _write_bench_evidence(result: Dictionary) -> bool:
	var path: String = resolve_path(BENCH_EVIDENCE_PATH)
	var parent: String = path.get_base_dir()
	if parent != "" and not DirAccess.dir_exists_absolute(parent):
		DirAccess.make_dir_recursive_absolute(parent)
	var f: FileAccess = FileAccess.open(path, FileAccess.WRITE)
	if f == null:
		return false
	f.store_string(JSON.stringify(result))
	var werr: int = int(f.get_error())
	f.close()
	return werr == OK


## Measure the road/block geometry rebuild N times on the current state.
## Coroutine: await it. Read-only: no core state or undo/redo history change.
## 1. SimCore validates {"cmd":"bench.rebuild","samples":N} (updates last_cmd;
##    default 30, integer 1..=100000 else bad_args). Rejections return the core
##    error reply and never write the evidence file.
## 2. Each sample is timed with Time.get_ticks_usec() from t0 = start of taking
##    a fresh canonical dump (SimCore.dump_json with render_stats; includes the
##    derived `blocks`) through JSON.parse_string and
##    World.rebuild_from_dump() (the same rebuild an edit triggers: ArrayMesh
##    generation + assignment to the RoadMesh MeshInstance3D), t1 = after that.
## 3. After the samples, one rendered frame is awaited (skipped under
##    --headless, where draw_calls is 0) and the frame's total draw calls are
##    read from RenderingServer.RENDERING_INFO_TOTAL_DRAW_CALLS_IN_FRAME.
## 4. p95 = nearest-rank (sort ascending, rank = ceil(0.95 * N), 1-based);
##    mean/p95/max rounded with snappedf(x, 0.001).
## 5. Result {"samples","mean_ms","p95_ms","max_ms","draw_calls"} is returned
##    in the reply and written as canonical JSON to out/city_bench.json.
func bench_rebuild(samples: int = BENCH_DEFAULT_SAMPLES) -> Dictionary:
	_ensure_core()
	_last_cmd = "bench.rebuild"
	var req: Dictionary = {"cmd": "bench.rebuild", "samples": samples}
	var raw: String = str(_core.dispatch(JSON.stringify(req)))
	var parsed = JSON.parse_string(raw)
	if typeof(parsed) != TYPE_DICTIONARY:
		return {
			"ok": false,
			"cmd": "bench.rebuild",
			"error": "bad_reply",
			"message": "SimCore.dispatch returned an unparseable reply",
		}
	var check_reply: Dictionary = parsed
	if not bool(check_reply.get("ok", false)):
		return check_reply
	invalidate_dump()
	var count: int = samples
	var res_val = check_reply.get("result", null)
	if typeof(res_val) == TYPE_DICTIONARY:
		var rd: Dictionary = res_val
		if typeof(rd.get("samples", null)) == TYPE_INT:
			count = int(rd["samples"])
	if count < 1:
		count = 1

	var world = _bench_world()
	var times: Array = []
	for _sample in range(count):
		var t0: int = Time.get_ticks_usec()
		var dump_dict: Dictionary = _fresh_dump_dict()
		world.rebuild_from_dump(dump_dict)
		var t1: int = Time.get_ticks_usec()
		times.append(float(t1 - t0) / 1000.0)

	var draw_calls: int = 0
	if DisplayServer.get_name() != "headless":
		await RenderingServer.frame_post_draw
		draw_calls = int(RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_TOTAL_DRAW_CALLS_IN_FRAME))

	times.sort()
	var total: float = 0.0
	for t in times:
		total += float(t)
	var mean_ms: float = snappedf(total / float(count), 0.001)
	var max_ms: float = snappedf(float(times[times.size() - 1]), 0.001)
	var rank: int = int(ceil(0.95 * float(count)))
	if rank < 1:
		rank = 1
	if rank > times.size():
		rank = times.size()
	var p95_ms: float = snappedf(float(times[rank - 1]), 0.001)
	var result: Dictionary = {
		"samples": count,
		"mean_ms": mean_ms,
		"p95_ms": p95_ms,
		"max_ms": max_ms,
		"draw_calls": draw_calls,
	}
	_write_bench_evidence(result)
	return {
		"ok": true,
		"cmd": "bench.rebuild",
		"result": result,
	}


## Reset to a fresh world with the given seed; render stats are discarded.
func new_world(seed_value: int) -> void:
	_ensure_core()
	_core.new_world(seed_value)
	_has_stats = false
	_render_stats = {}
	_last_cmd = "select"
	invalidate_dump()


## The ground MultiMesh instance count, reported by the shell every frame.
func set_instance_count(n: int) -> void:
	_instance_count = n


func stats_json() -> String:
	if not _has_stats:
		return ""
	return JSON.stringify(_render_stats)


func _fallback_view() -> Dictionary:
	return {
		"camera": {
			"distance": 240.0,
			"pitch": 55.0,
			"target_x": 0.0,
			"target_z": 0.0,
			"yaw": 35.0,
		},
		"tool": "select",
		"selection": null,
		"day": 0,
		"date": "2026-01-01",
		"speed": 1,
		"playing": false,
		"counts": {"roads": 0, "parcels": 0, "recreations": 0, "projects": 0},
		"budget": "unlimited",
		"last_cmd": "select",
	}


func view() -> Dictionary:
	_ensure_core()
	var parsed = JSON.parse_string(str(_core.view_json()))
	var v: Dictionary = {}
	if typeof(parsed) == TYPE_DICTIONARY:
		v = parsed
	else:
		v = _fallback_view()
	v["last_cmd"] = _last_cmd
	return v


func save_to(path: String) -> Dictionary:
	return send("save", {"path": path})


func load_from(path: String) -> Dictionary:
	return send("load", {"path": path})


# Reads and validates a script file. Returns {"ok": true, "steps": Array} where
# every step is a flat {"cmd": String, ...args} dictionary, or
# {"ok": false, "cmd": ..., "error": ..., "message": ...}.
func _read_script(path: String) -> Dictionary:
	var abs_path: String = resolve_path(path)
	var f: FileAccess = FileAccess.open(abs_path, FileAccess.READ)
	if f == null:
		return {
			"ok": false,
			"cmd": "",
			"error": "io_error",
			"message": "cannot open script %s (error %d)" % [abs_path, FileAccess.get_open_error()],
		}
	var text: String = f.get_as_text()
	f.close()
	var parsed = JSON.parse_string(text)
	if typeof(parsed) != TYPE_ARRAY:
		return {
			"ok": false,
			"cmd": "",
			"error": "bad_script",
			"message": "script %s must be a JSON array" % abs_path,
		}
	var raw_steps: Array = parsed
	var steps: Array = []
	for idx in range(raw_steps.size()):
		var raw = raw_steps[idx]
		if typeof(raw) != TYPE_DICTIONARY:
			return {
				"ok": false,
				"cmd": "",
				"error": "bad_script",
				"message": "script step %d must be an object" % idx,
			}
		var item: Dictionary = raw
		var cmd_val = item.get("cmd", null)
		if typeof(cmd_val) != TYPE_STRING:
			return {
				"ok": false,
				"cmd": "",
				"error": "bad_script",
				"message": "script step %d needs a string \"cmd\"" % idx,
			}
		var cmd_name: String = cmd_val
		var step: Dictionary = {}
		step["cmd"] = cmd_name
		# Optional nested "args" object is flattened first; flat fields win.
		var nested = item.get("args", null)
		if nested != null:
			if typeof(nested) != TYPE_DICTIONARY:
				return {
					"ok": false,
					"cmd": cmd_name,
					"error": "bad_script",
					"message": "script step %d \"args\" must be an object" % idx,
				}
			var nested_dict: Dictionary = nested
			for k in nested_dict.keys():
				if k == "cmd":
					continue
				step[k] = nested_dict[k]
		for k in item.keys():
			if k == "cmd" or k == "args":
				continue
			step[k] = item[k]
		steps.append(step)
	return {"ok": true, "steps": steps}


## Parse and validate a script file, returning its flat command objects.
## Returns [] if the file cannot be parsed/validated (use run_script_file for
## the detailed error envelope).
func parse_script(path: String) -> Array:
	var res: Dictionary = _read_script(path)
	if not bool(res.get("ok", false)):
		return []
	var steps: Array = res.get("steps", [])
	return steps


# Extract an integer script argument (JSON int or integral finite float).
# Returns {"ok": true, "value": int} or {"ok": false} for any other type.
func _script_int_arg(args: Dictionary, key: String, default_value: int) -> Dictionary:
	var val = args.get(key, default_value)
	if typeof(val) == TYPE_INT:
		return {"ok": true, "value": int(val)}
	if typeof(val) == TYPE_FLOAT:
		var fv: float = val
		if is_finite(fv) and fv == floor(fv):
			return {"ok": true, "value": int(fv)}
	return {"ok": false}


## Run a script file (coroutine: may await measure_render / bench_rebuild).
## Returns {"ok": true} or {"ok": false, "cmd": ..., "error": ..., "message": ...};
## the first failing command stops the run.
func run_script_file(path: String) -> Dictionary:
	var res: Dictionary = _read_script(path)
	if not bool(res.get("ok", false)):
		return res
	var steps: Array = res.get("steps", [])
	for raw_step in steps:
		var step: Dictionary = raw_step
		var cmd_name: String = str(step.get("cmd", ""))
		var args: Dictionary = {}
		for k in step.keys():
			if k == "cmd":
				continue
			args[k] = step[k]
		var reply: Dictionary
		if cmd_name == "render.measure":
			var frames_arg: Dictionary = _script_int_arg(args, "frames", 30)
			if not bool(frames_arg.get("ok", false)):
				_last_cmd = "render.measure"
				return {
					"ok": false,
					"cmd": "render.measure",
					"error": "bad_args",
					"message": "frames must be an integer in 1..=100000",
				}
			reply = await measure_render(int(frames_arg.get("value", 30)))
		elif cmd_name == "bench.rebuild":
			var samples_arg: Dictionary = _script_int_arg(args, "samples", BENCH_DEFAULT_SAMPLES)
			if not bool(samples_arg.get("ok", false)):
				_last_cmd = "bench.rebuild"
				return {
					"ok": false,
					"cmd": "bench.rebuild",
					"error": "bad_args",
					"message": "samples must be an integer in 1..=100000",
				}
			reply = await bench_rebuild(int(samples_arg.get("value", BENCH_DEFAULT_SAMPLES)))
		else:
			reply = send(cmd_name, args)
		if not bool(reply.get("ok", false)):
			return {
				"ok": false,
				"cmd": str(reply.get("cmd", cmd_name)),
				"error": str(reply.get("error", "error")),
				"message": str(reply.get("message", "command failed")),
			}
	return {"ok": true}
