extends Node
## Agent CLI: handles arguments after `--`, processed left to right, then quits.
##   input.selftest <out.json> | run <script.json> | dump <out.json> |
##   shot <out.png> | window.shot <W>x<H> <out.png> | save <path> | load <path> | seed <n>
## With no user args it does nothing so the interactive shell stays up.
## On failure it prints a plain message to stderr and quits with code 1 without
## processing further arguments.

func _ready() -> void:
	var args: PackedStringArray = OS.get_cmdline_user_args()
	if args.is_empty():
		return
	await _process_args(args)


func _fail(message: String) -> void:
	printerr("open-sim: " + message)
	get_tree().quit(1)


func _ensure_parent_dir(abs_path: String, op: String) -> bool:
	var parent: String = abs_path.get_base_dir()
	if parent == "":
		return true
	if DirAccess.dir_exists_absolute(parent):
		return true
	var derr: int = int(DirAccess.make_dir_recursive_absolute(parent))
	if derr != OK:
		_fail("%s: cannot create directory %s (error %d)" % [op, parent, derr])
		return false
	return true


func _process_args(args: PackedStringArray) -> void:
	var i: int = 0
	while i < args.size():
		var op: String = args[i]
		i += 1
		match op:
			"input.selftest":
				if i >= args.size():
					_fail("input.selftest: missing output path")
					return
				var selftest_path: String = str(Dispatcher.resolve_path(args[i]))
				i += 1
				if not _ensure_parent_dir(selftest_path, "input.selftest"):
					return
				var st: Dictionary = await _run_input_selftest(selftest_path)
				if not bool(st.get("write_ok", false)):
					return
				var failed_names: PackedStringArray = st.get("failed", PackedStringArray())
				if failed_names.size() > 0:
					_fail("input.selftest failed: %s" % ", ".join(failed_names))
					return
			"run":
				if i >= args.size():
					_fail("run: missing script path")
					return
				var script_path: String = args[i]
				i += 1
				var result: Dictionary = await Dispatcher.run_script_file(script_path)
				if not bool(result.get("ok", false)):
					var cmd_name: String = str(result.get("cmd", ""))
					var err_code: String = str(result.get("error", "error"))
					var msg: String = str(result.get("message", "command failed"))
					if cmd_name != "":
						_fail("script failed at %s: %s: %s" % [cmd_name, err_code, msg])
					else:
						_fail("script failed: %s: %s" % [err_code, msg])
					return
			"dump":
				if i >= args.size():
					_fail("dump: missing output path")
					return
				var out_path: String = str(Dispatcher.resolve_path(args[i]))
				i += 1
				if not _ensure_parent_dir(out_path, "dump"):
					return
				var text: String = str(Dispatcher.dump_json())
				var f: FileAccess = FileAccess.open(out_path, FileAccess.WRITE)
				if f == null:
					_fail("dump: cannot write %s (error %d)" % [out_path, FileAccess.get_open_error()])
					return
				f.store_string(text)
				var werr: int = int(f.get_error())
				f.close()
				if werr != OK:
					_fail("dump: write failed for %s (error %d)" % [out_path, werr])
					return
			"shot":
				if i >= args.size():
					_fail("shot: missing output path")
					return
				var png_path: String = str(Dispatcher.resolve_path(args[i]))
				i += 1
				if not _ensure_parent_dir(png_path, "shot"):
					return
				# Fixed wait sequence (deterministic frame count every time):
				# one process frame so the shell pushes view state to the chrome,
				# then two post-draw waits so the captured frame is fully drawn.
				await get_tree().process_frame
				await RenderingServer.frame_post_draw
				await RenderingServer.frame_post_draw
				var vp: Viewport = get_viewport()
				if vp == null:
					_fail("shot: no viewport")
					return
				var tex: ViewportTexture = vp.get_texture()
				if tex == null:
					_fail("shot: viewport texture unavailable")
					return
				var img: Image = tex.get_image()
				if img == null:
					_fail("shot: viewport image unavailable")
					return
				var img_w: int = img.get_width()
				var img_h: int = img.get_height()
				if img_w != 1280 or img_h != 720:
					_fail("shot: unexpected viewport size %dx%d" % [img_w, img_h])
					return
				var serr: int = int(img.save_png(png_path))
				if serr != OK:
					_fail("shot: cannot write %s (error %d)" % [png_path, serr])
					return
			"window.shot":
				if i >= args.size():
					_fail("window.shot: missing size and output path (usage: window.shot <W>x<H> <out.png>)")
					return
				if i + 1 >= args.size():
					_fail("window.shot: missing output path (usage: window.shot <W>x<H> <out.png>)")
					return
				var size_text: String = args[i]
				var wshot_arg: String = args[i + 1]
				i += 2
				var size_parts: PackedStringArray = size_text.split("x")
				if size_parts.size() != 2 or not size_parts[0].is_valid_int() or not size_parts[1].is_valid_int():
					_fail("window.shot: invalid size '%s' (expected <W>x<H>)" % size_text)
					return
				var wshot_w: int = int(size_parts[0])
				var wshot_h: int = int(size_parts[1])
				if wshot_w <= 0 or wshot_h <= 0:
					_fail("window.shot: size must be positive: '%s'" % size_text)
					return
				var wshot_path: String = str(Dispatcher.resolve_path(wshot_arg))
				if not _ensure_parent_dir(wshot_path, "window.shot"):
					return
				var wshot_win_node: Window = get_window()
				if wshot_win_node == null:
					_fail("window.shot: no window")
					return
				var wshot_cleared_min: bool = false
				if wshot_w < 1280 or wshot_h < 720:
					wshot_win_node.min_size = Vector2i(0, 0)
					wshot_cleared_min = true
				wshot_win_node.size = Vector2i(wshot_w, wshot_h)
				DisplayServer.window_set_size(Vector2i(wshot_w, wshot_h))
				var wshot_orig_pos: Vector2i = DisplayServer.window_get_position()
				DisplayServer.window_set_position(Vector2i(0, 0))
				# Fixed deterministic wait: let the Window/OS resize land and the frame redraw.
				await get_tree().process_frame
				await get_tree().process_frame
				await get_tree().process_frame
				await get_tree().process_frame
				await get_tree().process_frame
				await get_tree().process_frame
				await get_tree().process_frame
				await get_tree().process_frame
				await RenderingServer.frame_post_draw
				await RenderingServer.frame_post_draw
				# Fixed deterministic wait again for the moved window to be redrawn at (0,0).
				await get_tree().process_frame
				await get_tree().process_frame
				await get_tree().process_frame
				await get_tree().process_frame
				await RenderingServer.frame_post_draw
				await RenderingServer.frame_post_draw
				var wshot_win: Vector2i = DisplayServer.window_get_size()
				var wshot_pos: Vector2i = DisplayServer.window_get_position()
				var wshot_screen: Image = DisplayServer.screen_get_image(0)
				if wshot_screen == null:
					if wshot_cleared_min:
						wshot_win_node.min_size = Vector2i(1280, 720)
					DisplayServer.window_set_position(wshot_orig_pos)
					_fail("window.shot: screen capture unavailable")
					return
				var wshot_sw: int = wshot_screen.get_width()
				var wshot_sh: int = wshot_screen.get_height()
				if wshot_pos.x < 0 or wshot_pos.y < 0 or wshot_pos.x + wshot_win.x > wshot_sw or wshot_pos.y + wshot_win.y > wshot_sh:
					if wshot_cleared_min:
						wshot_win_node.min_size = Vector2i(1280, 720)
					DisplayServer.window_set_position(wshot_orig_pos)
					_fail("window.shot: window %dx%d at %d,%d does not fit on screen %dx%d (use a larger xvfb screen)" % [wshot_win.x, wshot_win.y, wshot_pos.x, wshot_pos.y, wshot_sw, wshot_sh])
					return
				var wshot_img: Image = wshot_screen.get_region(Rect2i(wshot_pos.x, wshot_pos.y, wshot_win.x, wshot_win.y))
				if wshot_img == null:
					if wshot_cleared_min:
						wshot_win_node.min_size = Vector2i(1280, 720)
					DisplayServer.window_set_position(wshot_orig_pos)
					_fail("window.shot: screen crop unavailable")
					return
				var wshot_iw: int = wshot_img.get_width()
				var wshot_ih: int = wshot_img.get_height()
				if wshot_iw <= 0 or wshot_ih <= 0:
					if wshot_cleared_min:
						wshot_win_node.min_size = Vector2i(1280, 720)
					DisplayServer.window_set_position(wshot_orig_pos)
					_fail("window.shot: empty screen capture %dx%d" % [wshot_iw, wshot_ih])
					return
				if wshot_iw != wshot_win.x or wshot_ih != wshot_win.y:
					if wshot_cleared_min:
						wshot_win_node.min_size = Vector2i(1280, 720)
					DisplayServer.window_set_position(wshot_orig_pos)
					_fail("window.shot: captured image %dx%d does not match window %dx%d" % [wshot_iw, wshot_ih, wshot_win.x, wshot_win.y])
					return
				var wshot_serr: int = int(wshot_img.save_png(wshot_path))
				if wshot_serr != OK:
					if wshot_cleared_min:
						wshot_win_node.min_size = Vector2i(1280, 720)
					DisplayServer.window_set_position(wshot_orig_pos)
					_fail("window.shot: cannot write %s (error %d)" % [wshot_path, wshot_serr])
					return
				var wshot_scale: float = min(float(wshot_win.x) / 1280.0, float(wshot_win.y) / 720.0)
				print("window.shot: window=%dx%d image=%dx%d canvas_scale=%s" % [wshot_win.x, wshot_win.y, wshot_iw, wshot_ih, str(wshot_scale)])
				if wshot_cleared_min:
					wshot_win_node.min_size = Vector2i(1280, 720)
				DisplayServer.window_set_position(wshot_orig_pos)
			"save":
				if i >= args.size():
					_fail("save: missing file path")
					return
				var save_path: String = args[i]
				i += 1
				var sres: Dictionary = Dispatcher.save_to(save_path)
				if not bool(sres.get("ok", false)):
					_fail("save failed: %s: %s" % [str(sres.get("error", "error")), str(sres.get("message", "save failed"))])
					return
			"load":
				if i >= args.size():
					_fail("load: missing file path")
					return
				var load_path: String = args[i]
				i += 1
				var lres: Dictionary = Dispatcher.load_from(load_path)
				if not bool(lres.get("ok", false)):
					_fail("load failed: %s: %s" % [str(lres.get("error", "error")), str(lres.get("message", "load failed"))])
					return
			"seed":
				if i >= args.size():
					_fail("seed: missing seed value")
					return
				var seed_text: String = args[i]
				i += 1
				if not seed_text.is_valid_int():
					_fail("seed: invalid integer '%s'" % seed_text)
					return
				Dispatcher.new_world(int(seed_text))
			_:
				_fail("unknown op: %s" % op)
				return
	get_tree().quit(0)


func _near(a: float, b: float, tol: float = 1e-3) -> bool:
	return absf(a - b) <= tol


func _camera_from_view(v: Dictionary) -> Dictionary:
	var c = v.get("camera", null)
	if typeof(c) == TYPE_DICTIONARY:
		return c
	return {}


func _mouse_button_event(pos: Vector2, button: int, pressed: bool, mask: int = 0) -> InputEventMouseButton:
	var ev := InputEventMouseButton.new()
	ev.position = pos
	ev.global_position = pos
	ev.button_index = button
	ev.pressed = pressed
	ev.button_mask = mask
	return ev


func _mouse_motion_event(pos: Vector2, rel: Vector2, mask: int) -> InputEventMouseMotion:
	var ev := InputEventMouseMotion.new()
	ev.position = pos
	ev.global_position = pos
	ev.relative = rel
	ev.button_mask = mask
	return ev


func _key_event(key: int, pressed: bool, unicode: int = 0) -> InputEventKey:
	var ev := InputEventKey.new()
	ev.pressed = pressed
	ev.keycode = key
	ev.physical_keycode = key
	ev.echo = false
	if unicode != 0:
		ev.unicode = unicode
	return ev


func _inject(ev: InputEvent) -> void:
	Input.parse_input_event(ev)
	await get_tree().process_frame
	await get_tree().process_frame


func _write_evidence(out_path: String, data: Dictionary) -> bool:
	var text: String = JSON.stringify(data, "  ") + "\n"
	var f: FileAccess = FileAccess.open(out_path, FileAccess.WRITE)
	if f == null:
		_fail("input.selftest: cannot write %s (error %d)" % [out_path, FileAccess.get_open_error()])
		return false
	f.store_string(text)
	var werr: int = int(f.get_error())
	f.close()
	if werr != OK:
		_fail("input.selftest: write failed for %s (error %d)" % [out_path, werr])
		return false
	return true


func _run_input_selftest(out_path: String) -> Dictionary:
	Dispatcher.new_world(1)
	await get_tree().process_frame
	await get_tree().process_frame
	Dispatcher.view()
	var before: Dictionary = Dispatcher.view()
	var before_dump = JSON.parse_string(Dispatcher.dump_json())
	var checks: Array = []
	var map_pos := Vector2(500.0, 300.0)

	# 1. RMB orbit: drag right 40 px and down 20 px -> yaw +10, pitch -5.
	await _inject(_mouse_button_event(map_pos, MOUSE_BUTTON_RIGHT, true, MOUSE_BUTTON_MASK_RIGHT))
	await _inject(_mouse_motion_event(Vector2(540.0, 320.0), Vector2(40.0, 20.0), MOUSE_BUTTON_MASK_RIGHT))
	await _inject(_mouse_button_event(Vector2(540.0, 320.0), MOUSE_BUTTON_RIGHT, false, 0))
	var cam1: Dictionary = _camera_from_view(Dispatcher.view())
	var orbit_yaw: float = float(cam1.get("yaw", 0.0))
	var orbit_pitch: float = float(cam1.get("pitch", 0.0))
	var orbit_tx: float = float(cam1.get("target_x", 0.0))
	var orbit_tz: float = float(cam1.get("target_z", 0.0))
	var orbit_dist: float = float(cam1.get("distance", 0.0))
	var orbit_ok: bool = _near(orbit_yaw, 45.0) and _near(orbit_pitch, 50.0) and _near(orbit_tx, 0.0) and _near(orbit_tz, 0.0) and _near(orbit_dist, 240.0)
	checks.append({
		"name": "rmb_orbit",
		"pass": orbit_ok,
		"expected": {"yaw": 45.0, "pitch": 50.0},
		"actual": {"yaw": orbit_yaw, "pitch": orbit_pitch},
	})

	# 2. MMB pan: same formula as chrome.gd with the current camera.
	var prev_tx: float = float(cam1.get("target_x", 0.0))
	var prev_tz: float = float(cam1.get("target_z", 0.0))
	var pan_yaw: float = float(cam1.get("yaw", 35.0))
	var pan_dist: float = float(cam1.get("distance", 240.0))
	var pan_yaw_r: float = deg_to_rad(pan_yaw)
	var right := Vector3(cos(pan_yaw_r), 0.0, -sin(pan_yaw_r))
	var fwd := Vector3(sin(pan_yaw_r), 0.0, cos(pan_yaw_r))
	var scale_m: float = 0.5 * pan_dist / 240.0
	var rel_pan := Vector2(30.0, -15.0)
	var dx_world: float = -(rel_pan.x * right.x + rel_pan.y * fwd.x) * scale_m
	var dz_world: float = -(rel_pan.x * right.z + rel_pan.y * fwd.z) * scale_m
	var exp_pan_x: float = prev_tx + dx_world
	var exp_pan_z: float = prev_tz + dz_world
	await _inject(_mouse_button_event(map_pos, MOUSE_BUTTON_MIDDLE, true, MOUSE_BUTTON_MASK_MIDDLE))
	await _inject(_mouse_motion_event(Vector2(530.0, 285.0), rel_pan, MOUSE_BUTTON_MASK_MIDDLE))
	await _inject(_mouse_button_event(Vector2(530.0, 285.0), MOUSE_BUTTON_MIDDLE, false, 0))
	var cam2: Dictionary = _camera_from_view(Dispatcher.view())
	var pan_tx: float = float(cam2.get("target_x", 0.0))
	var pan_tz: float = float(cam2.get("target_z", 0.0))
	var pan_moved: bool = exp_pan_x != prev_tx or exp_pan_z != prev_tz
	var pan_ok: bool = pan_moved and _near(pan_tx, exp_pan_x) and _near(pan_tz, exp_pan_z)
	checks.append({
		"name": "mmb_pan",
		"pass": pan_ok,
		"expected": {"target_x": exp_pan_x, "target_z": exp_pan_z},
		"actual": {"target_x": pan_tx, "target_z": pan_tz},
	})

	# 3. Wheel up zoom: distance * 0.9.
	await _inject(_mouse_button_event(map_pos, MOUSE_BUTTON_WHEEL_UP, true, 0))
	await _inject(_mouse_button_event(map_pos, MOUSE_BUTTON_WHEEL_UP, false, 0))
	var cam3: Dictionary = _camera_from_view(Dispatcher.view())
	var zoom_dist: float = float(cam3.get("distance", 0.0))
	var exp_zoom: float = 240.0 * 0.9
	var zoom_ok: bool = _near(zoom_dist, exp_zoom)
	checks.append({
		"name": "wheel_zoom",
		"pass": zoom_ok,
		"expected": {"distance": exp_zoom},
		"actual": {"distance": zoom_dist},
	})

	# 4. Tool hotkeys: R, Z, P, E, X, V.
	var tool_seq: Array = [
		[KEY_R, "road"],
		[KEY_Z, "zone"],
		[KEY_P, "recreation"],
		[KEY_E, "parcel"],
		[KEY_X, "delete"],
		[KEY_V, "select"],
	]
	var observed_tools: Array = []
	var expected_tools: Array = []
	var tools_ok: bool = true
	for pair in tool_seq:
		var tool_key: int = int(pair[0])
		var want_tool: String = str(pair[1])
		expected_tools.append(want_tool)
		await _inject(_key_event(tool_key, true))
		await _inject(_key_event(tool_key, false))
		var observed_tool: String = str(Dispatcher.view().get("tool", ""))
		observed_tools.append(observed_tool)
		if observed_tool != want_tool:
			tools_ok = false
	checks.append({
		"name": "tool_keys",
		"pass": tools_ok,
		"expected": expected_tools,
		"actual": observed_tools,
	})

	# 5. Space toggles playing.
	await _inject(_key_event(KEY_SPACE, true))
	await _inject(_key_event(KEY_SPACE, false))
	var play_first: bool = bool(Dispatcher.view().get("playing", false))
	await _inject(_key_event(KEY_SPACE, true))
	await _inject(_key_event(KEY_SPACE, false))
	var play_second: bool = bool(Dispatcher.view().get("playing", false))
	var space_ok: bool = play_first and not play_second
	checks.append({
		"name": "space_play_pause",
		"pass": space_ok,
		"expected": {"after_first": true, "after_second": false},
		"actual": {"after_first": play_first, "after_second": play_second},
	})

	# 6. Escape with no draft clears selection via select.clear.
	await _inject(_key_event(KEY_ESCAPE, true))
	await _inject(_key_event(KEY_ESCAPE, false))
	var v_esc: Dictionary = Dispatcher.view()
	var esc_cmd: String = str(v_esc.get("last_cmd", ""))
	var esc_sel = v_esc.get("selection", null)
	var esc_ok: bool = esc_cmd == "select.clear" and esc_sel == null
	checks.append({
		"name": "esc_select_clear",
		"pass": esc_ok,
		"expected": {"last_cmd": "select.clear", "selection": null},
		"actual": {"last_cmd": esc_cmd, "selection": esc_sel},
	})

	# 6b. Escape with a live road draft cancels it via road.cancel.
	var draft_a: Dictionary = Dispatcher.send("road.place", {"point": [10.0, 10.0]})
	var draft_b: Dictionary = Dispatcher.send("road.place", {"point": [20.0, 10.0]})
	var draft_ok: bool = bool(draft_a.get("ok", false)) and bool(draft_b.get("ok", false))
	await _inject(_key_event(KEY_ESCAPE, true))
	await _inject(_key_event(KEY_ESCAPE, false))
	var v_ed: Dictionary = Dispatcher.view()
	var d_ed: Dictionary = Dispatcher.cached_dump()
	var ed_cmd: String = str(v_ed.get("last_cmd", ""))
	var ed_draft = d_ed.get("road_draft", null)
	var esc_draft_ok: bool = draft_ok and ed_cmd == "road.cancel" and ed_draft == null
	checks.append({
		"name": "esc_cancels_draft",
		"pass": esc_draft_ok,
		"expected": {"last_cmd": "road.cancel", "road_draft": null},
		"actual": {"last_cmd": ed_cmd, "road_draft": ed_draft},
	})

	# Bonus: Up arrow pan with the current camera (chrome formula).
	var cam_arrow_prev: Dictionary = _camera_from_view(Dispatcher.view())
	var arrow_yaw: float = float(cam_arrow_prev.get("yaw", 35.0))
	var arrow_dist: float = float(cam_arrow_prev.get("distance", 240.0))
	var arrow_yaw_r: float = deg_to_rad(arrow_yaw)
	var arrow_fwd := Vector2(-sin(arrow_yaw_r), -cos(arrow_yaw_r))
	var arrow_step: float = 10.0 * arrow_dist / 240.0
	var arrow_move: Vector2 = arrow_fwd * arrow_step
	var exp_arrow_x: float = float(cam_arrow_prev.get("target_x", 0.0)) + arrow_move.x
	var exp_arrow_z: float = float(cam_arrow_prev.get("target_z", 0.0)) + arrow_move.y
	await _inject(_key_event(KEY_UP, true))
	await _inject(_key_event(KEY_UP, false))
	var cam_arrow: Dictionary = _camera_from_view(Dispatcher.view())
	var arrow_x: float = float(cam_arrow.get("target_x", 0.0))
	var arrow_z: float = float(cam_arrow.get("target_z", 0.0))
	var arrow_ok: bool = _near(arrow_x, exp_arrow_x) and _near(arrow_z, exp_arrow_z)
	checks.append({
		"name": "arrow_pan",
		"pass": arrow_ok,
		"expected": {"target_x": exp_arrow_x, "target_z": exp_arrow_z},
		"actual": {"target_x": arrow_x, "target_z": arrow_z},
	})

	# Bonus: Equal / Minus zoom.
	var dist_prev_pm: float = float(_camera_from_view(Dispatcher.view()).get("distance", 240.0))
	var exp_plus: float = clampf(dist_prev_pm * 0.9, 20.0, 2000.0)
	await _inject(_key_event(KEY_EQUAL, true, 61))
	await _inject(_key_event(KEY_EQUAL, false, 61))
	var dist_plus: float = float(_camera_from_view(Dispatcher.view()).get("distance", 0.0))
	var exp_minus: float = clampf(exp_plus * 1.1, 20.0, 2000.0)
	await _inject(_key_event(KEY_MINUS, true, 45))
	await _inject(_key_event(KEY_MINUS, false, 45))
	var dist_minus: float = float(_camera_from_view(Dispatcher.view()).get("distance", 0.0))
	var pm_ok: bool = _near(dist_plus, exp_plus) and _near(dist_minus, exp_minus)
	checks.append({
		"name": "plus_minus_zoom",
		"pass": pm_ok,
		"expected": {"after_plus": exp_plus, "after_minus": exp_minus},
		"actual": {"after_plus": dist_plus, "after_minus": dist_minus},
	})

	# 7. Home resets the camera to defaults and sets last_cmd camera.set.
	await _inject(_key_event(KEY_HOME, true))
	await _inject(_key_event(KEY_HOME, false))
	var v_home: Dictionary = Dispatcher.view()
	var cam_home: Dictionary = _camera_from_view(v_home)
	var exp_home := {
		"target_x": 0.0,
		"target_z": 0.0,
		"distance": 240.0,
		"yaw": 35.0,
		"pitch": 55.0,
	}
	var act_home := {
		"target_x": float(cam_home.get("target_x", 0.0)),
		"target_z": float(cam_home.get("target_z", 0.0)),
		"distance": float(cam_home.get("distance", 0.0)),
		"yaw": float(cam_home.get("yaw", 0.0)),
		"pitch": float(cam_home.get("pitch", 0.0)),
	}
	var home_cam_ok: bool = _near(float(act_home["target_x"]), 0.0, 1e-4) and _near(float(act_home["target_z"]), 0.0, 1e-4) and _near(float(act_home["distance"]), 240.0, 1e-4) and _near(float(act_home["yaw"]), 35.0, 1e-4) and _near(float(act_home["pitch"]), 55.0, 1e-4)
	var home_ok: bool = home_cam_ok and str(v_home.get("last_cmd", "")) == "camera.set"
	checks.append({
		"name": "home_default_camera",
		"pass": home_ok,
		"expected": exp_home,
		"actual": act_home,
	})

	var after: Dictionary = Dispatcher.view()
	var after_dump = JSON.parse_string(Dispatcher.dump_json())
	var failed: PackedStringArray = PackedStringArray()
	for c in checks:
		var item: Dictionary = c
		if not bool(item.get("pass", false)):
			failed.append(str(item.get("name", "unknown")))
	var evidence: Dictionary = {
		"ok": failed.is_empty(),
		"before": before,
		"after": after,
		"before_dump": before_dump,
		"after_dump": after_dump,
		"checks": checks,
	}
	if not _write_evidence(out_path, evidence):
		return {"write_ok": false, "failed": failed}
	return {"write_ok": true, "failed": failed}
