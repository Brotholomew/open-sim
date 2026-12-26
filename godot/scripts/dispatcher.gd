extends Node
## Autoload `Dispatcher`: the single command gateway used by the chrome, the
## keyboard/mouse controls and the agent CLI. Every command (including rejected
## ones) goes through `send()` -> SimCore.dispatch(). `render.measure` is
## sampled here (see `measure_render`) and its stats feed `dump_json()`.

const DEFAULT_SAVE_PATH: String = "out/city.osim"

var _core = null
var _last_cmd: String = "select"
var _render_stats: Dictionary = {}
var _has_stats: bool = false
var _instance_count: int = 4096
var _repo_root: String = ""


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


## Dispatch one command. `args` are flattened into the command object next to
## "cmd" ({"cmd": cmd, ...args}). Returns the parsed reply dictionary:
## {"ok": true, "cmd": ..., "result": ...} or
## {"ok": false, "cmd": ..., "error": ..., "message": ...}.
func send(cmd: String, args: Dictionary = {}) -> Dictionary:
	_last_cmd = cmd
	if cmd == "project.create":
		return {
			"ok": false,
			"cmd": "project.create",
			"error": "not_available_in_p0_1",
			"message": "project.create is not available in P0.1 (no projects can be created yet)",
		}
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
	# `render.measure` passed through send() only asks SimCore to validate the
	# arguments and update last_cmd; frame sampling is done by measure_render().
	var raw: String = str(_core.dispatch(JSON.stringify(obj)))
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


## Reset to a fresh world with the given seed; render stats are discarded.
func new_world(seed_value: int) -> void:
	_ensure_core()
	_core.new_world(seed_value)
	_has_stats = false
	_render_stats = {}
	_last_cmd = "select"


## The ground MultiMesh instance count, reported by the shell every frame.
func set_instance_count(n: int) -> void:
	_instance_count = n


func stats_json() -> String:
	if not _has_stats:
		return ""
	return JSON.stringify(_render_stats)


func dump_json() -> String:
	_ensure_core()
	return str(_core.dump_json(stats_json()))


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


## Run a script file (coroutine: may await measure_render). Returns {"ok": true}
## or {"ok": false, "cmd": ..., "error": ..., "message": ...}; the first
## failing command stops the run.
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
			var frames_val = args.get("frames", 30)
			var frames: int = 30
			var frames_ok: bool = true
			if typeof(frames_val) == TYPE_INT:
				frames = int(frames_val)
			elif typeof(frames_val) == TYPE_FLOAT:
				var ff: float = frames_val
				if is_finite(ff) and ff == floor(ff):
					frames = int(ff)
				else:
					frames_ok = false
			else:
				frames_ok = false
			if not frames_ok:
				_last_cmd = "render.measure"
				return {
					"ok": false,
					"cmd": "render.measure",
					"error": "bad_args",
					"message": "frames must be an integer in 1..=100000",
				}
			reply = await measure_render(frames)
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
