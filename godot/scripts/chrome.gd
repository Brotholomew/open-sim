extends Control
## Custom-drawn editor chrome: top bar (with budget pill + popover), tool rail,
## right panel (draft panel while a road draft is live, else the Roads lane
## panel while a road is selected, else the Project panel), map overlays
## (empty-state card, 50 m scale bar,
## north marker), timeline bar and status line. Nothing here holds game state:
## every value is read from `view` / `dump` (pushed by shell.gd from
## Dispatcher.view() and Dispatcher.cached_dump()) and every click, drag, wheel
## or key action calls Dispatcher.send().

# --- Palette ---------------------------------------------------------------
const C_BG := Color(0.070588, 0.086275, 0.113725, 1.0)      # #12161D
const C_PANEL := Color(0.101961, 0.125490, 0.160784, 1.0)   # #1A2029
const C_BORDER := Color(0.172549, 0.211765, 0.266667, 1.0)  # #2C3644
const C_TEXT := Color(0.901961, 0.929412, 0.952941, 1.0)    # #E6EDF3
const C_MUTED := Color(0.623529, 0.690196, 0.752941, 1.0)   # #9FB0C0
const C_ACCENT := Color(0.984314, 0.705882, 0.329412, 1.0)  # #FBB454
const C_DARK := Color(0.070588, 0.086275, 0.113725, 1.0)    # #12161D text on accent
const C_SELECTION := Color(0.298039, 0.603922, 1.0, 1.0)    # #4C9AFF (road selection)
const C_OK := Color(0.298039, 0.764706, 0.541176, 1.0)      # #4CC38A (palette)
const C_PILL_BG := Color(0.050980, 0.227451, 0.156863, 1.0)     # #0D3A28
const C_PILL_BORDER := Color(0.180392, 0.615686, 0.392157, 1.0) # #2E9D64
const C_PILL_TEXT := Color(0.215686, 0.831373, 0.509804, 1.0)   # #37D482
const C_TICK := Color(0.623529, 0.690196, 0.752941, 0.65)
const C_BACKDROP := Color(0.019608, 0.027451, 0.039216, 0.62)

# --- Tools, speeds, timeline ticks ----------------------------------------
const TOOL_KEYS: Array = ["V", "R", "Z", "P", "E", "X"]
const TOOLS: Array = ["select", "road", "zone", "recreation", "parcel", "delete"]
const SPEEDS: Array = [1, 4, 8]
const TICK_DAYS: Array = [0, 5, 10, 15, 20, 25, 30]
const DEFAULT_CAMERA := {
	"target_x": 0.0,
	"target_z": 0.0,
	"distance": 240.0,
	"yaw": 35.0,
	"pitch": 55.0,
}

# --- Road panel model constants --------------------------------------------
const PANEL_X0 := 976.0
const PANEL_W := 288.0
const PANEL_BOTTOM := 560.0
const ROAD_LEVELS: Array = ["small", "medium", "large"]
const LANE_WIDTH_BY_TYPE := {
	"car": 3.25,
	"transit": 3.5,
	"bike": 1.8,
	"pedestrian": 2.0,
	"mixed": 4.0,
}
const MATERIALS: Array = ["asphalt", "concrete", "cobble", "gravel"]
const SIDEWALK_WIDTHS: Array = [2.5, 4.0, 6.0]
const TREE_SPACINGS: Array = [6.0, 8.0, 12.0]
const RESERVE_WIDTHS: Array = [0.0, 2.0, 3.0, 5.0]
const ROAD_HIT_PX := 10.0
const ROAD_HIT_MIN_M := 2.0

# --- Fixed layout rectangles (1280x720; also used for hit-testing) ---------
const BUDGET_RECT := Rect2(565.0, 12.0, 150.0, 20.0)
const TOP_UNDO_RECT := Rect2(1038.0, 10.0, 52.0, 24.0)
const TOP_REDO_RECT := Rect2(1098.0, 10.0, 52.0, 24.0)
const TOP_SAVE_RECT := Rect2(1158.0, 10.0, 52.0, 24.0)
const TOP_MENU_RECT := Rect2(1218.0, 10.0, 52.0, 24.0)
const RAIL_X := 8.0
const RAIL_TOP := 56.0
const RAIL_STEP := 48.0
const TOOL_SIZE := 40.0
const NEW_PROJECT_RECT := Rect2(976.0, 144.0, 104.0, 26.0)
const NOTE_RECT := Rect2(976.0, 272.0, 288.0, 52.0)
const MAP_RECT := Rect2(56.0, 44.0, 904.0, 568.0)
const MAP_CARD_RECT := Rect2(358.0, 296.0, 300.0, 64.0)
const TIMELINE_PLAY_RECT := Rect2(12.0, 628.0, 72.0, 28.0)
const TIMELINE_STEP_RECT := Rect2(92.0, 628.0, 88.0, 28.0)
const SPEED_X0 := 192.0
const SPEED_STEP := 40.0
const SPEED_Y := 630.0
const SPEED_W := 36.0
const SPEED_H := 24.0
const RAIL_LINE_X0 := 880.0
const RAIL_LINE_LEN := 388.0
const RAIL_LINE_DAY_MAX := 30.0
const POPOVER_RECT := Rect2(360.0, 150.0, 560.0, 230.0)
const POPOVER_CLOSE_RECT := Rect2(380.0, 338.0, 72.0, 26.0)

var view: Dictionary = {}
## Parsed canonical dump pushed by shell.gd (Dispatcher.cached_dump()); for the
## road panel / draft panel and project name readouts only.
var dump: Dictionary = {}
## World node (world.gd) for screen <-> ground projection; assigned by shell.gd.
var world = null
var _font: Font = null
var _style_cache: Dictionary = {}
var _popover_open: bool = false
var _drag_mode: int = 0   # 0 none, 1 orbit (RMB), 2 pan (MMB)
var _drag_button: int = 0
var _panel_layout: Dictionary = {"fills": [], "texts": [], "controls": []}


func _ready() -> void:
	_font = ThemeDB.fallback_font
	mouse_filter = Control.MOUSE_FILTER_STOP
	focus_mode = Control.FOCUS_NONE


# ===========================================================================
# Input
# ===========================================================================

func _gui_input(event: InputEvent) -> void:
	if event is InputEventMouseButton:
		_handle_mouse_button(event as InputEventMouseButton)
		accept_event()
	elif event is InputEventMouseMotion:
		_handle_mouse_motion(event as InputEventMouseMotion)


func _fresh_view() -> Dictionary:
	return Dispatcher.view()


func _handle_mouse_button(mb: InputEventMouseButton) -> void:
	if mb == null:
		return
	var pos: Vector2 = mb.position
	var button: int = int(mb.button_index)
	if button == MOUSE_BUTTON_LEFT:
		if mb.pressed:
			_handle_left_click(pos)
		return
	if button == MOUSE_BUTTON_RIGHT or button == MOUSE_BUTTON_MIDDLE:
		if mb.pressed:
			if _popover_open:
				return
			if _drag_mode == 0 and MAP_RECT.has_point(pos):
				_drag_mode = 1 if button == MOUSE_BUTTON_RIGHT else 2
				_drag_button = button
		elif button == _drag_button:
			_drag_mode = 0
			_drag_button = 0
		return
	if button == MOUSE_BUTTON_WHEEL_UP or button == MOUSE_BUTTON_WHEEL_DOWN:
		if not mb.pressed:
			return
		if _popover_open or not MAP_RECT.has_point(pos):
			return
		var cam: Dictionary = _camera_from(_fresh_view())
		var dist: float = float(cam.get("distance", 240.0))
		var factor: float = 0.9 if button == MOUSE_BUTTON_WHEEL_UP else 1.1
		var new_dist: float = clampf(dist * factor, 20.0, 2000.0)
		Dispatcher.send("camera.zoom", {"distance": new_dist})


func _handle_left_click(pos: Vector2) -> void:
	if _popover_open:
		# Display-only popover: Close or a click outside closes it; nothing is
		# dispatched and clicks inside the card do not fall through.
		if POPOVER_CLOSE_RECT.has_point(pos) or not POPOVER_RECT.has_point(pos):
			_popover_open = false
			queue_redraw()
		return
	if TOP_UNDO_RECT.has_point(pos):
		Dispatcher.send("undo", {})
		return
	if TOP_REDO_RECT.has_point(pos):
		Dispatcher.send("redo", {})
		return
	if TOP_SAVE_RECT.has_point(pos):
		Dispatcher.send("save", {})
		return
	if TOP_MENU_RECT.has_point(pos):
		# Documented no-op: the menu button dispatches nothing.
		return
	if BUDGET_RECT.has_point(pos):
		Dispatcher.send("budget.get", {})
		_popover_open = true
		queue_redraw()
		return
	for i in range(TOOLS.size()):
		if _tool_rect(i).has_point(pos):
			Dispatcher.send("tool.set", {"tool": TOOLS[i]})
			return
	# Right panel: draft / road panel controls first (they live in the same
	# columns the Project panel uses; draft wins over road), then the Project
	# panel's New project (only when _panel_mode is "project").
	var lv: Dictionary = _fresh_view()
	var ld: Dictionary = Dispatcher.cached_dump()
	var panel: Dictionary = _layout_panel(lv, ld)
	var controls: Array = panel.get("controls", [])
	for c in controls:
		var item: Dictionary = c
		var rect: Rect2 = item.get("rect", Rect2())
		if rect.has_point(pos):
			var cmd_name: String = str(item.get("cmd", ""))
			var args_val = item.get("args", {})
			var cargs: Dictionary = args_val if typeof(args_val) == TYPE_DICTIONARY else {}
			if cmd_name != "":
				Dispatcher.send(cmd_name, cargs)
			return
	if _panel_mode(lv, ld) == "project" and NEW_PROJECT_RECT.has_point(pos):
		Dispatcher.send("project.create", {"name": "draft"})
		return
	if TIMELINE_PLAY_RECT.has_point(pos):
		if bool(lv.get("playing", false)):
			Dispatcher.send("timeline.pause", {})
		else:
			Dispatcher.send("timeline.play", {})
		return
	if TIMELINE_STEP_RECT.has_point(pos):
		Dispatcher.send("timeline.step", {"days": 1})
		return
	for i in range(SPEEDS.size()):
		if _speed_rect(i).has_point(pos):
			Dispatcher.send("timeline.speed", {"x": SPEEDS[i]})
			return
	# Map clicks: road tool places a point, select tool selects the road under
	# the cursor; every other tool / empty area is the P0.1 no-op.
	if MAP_RECT.has_point(pos):
		_handle_map_left_click(pos, lv, ld)


func _handle_map_left_click(chrome_pos: Vector2, v: Dictionary, dump_now: Dictionary) -> void:
	var tool_name: String = str(v.get("tool", "select"))
	if tool_name == "road":
		if world == null:
			return
		var local: Vector2 = chrome_pos - MAP_RECT.position
		var ground: Vector2 = world.screen_to_ground(local)
		if not (is_finite(ground.x) and is_finite(ground.y)):
			return
		# Integer centimetres.
		var gx: float = round(ground.x * 100.0) / 100.0
		var gz: float = round(ground.y * 100.0) / 100.0
		if gx == 0.0:
			gx = 0.0
		if gz == 0.0:
			gz = 0.0
		Dispatcher.send("road.place", {"point": [gx, gz]})
		return
	if tool_name == "select":
		var hit_id: String = _road_hit_test(chrome_pos, dump_now)
		if hit_id != "":
			Dispatcher.send("road.select", {"id": hit_id})
		return


# Nearest road under a map click: the best of screen-space distance to the
# projected centreline polyline (<= ROAD_HIT_PX px) and ground distance to the
# centreline (<= max(width_m / 2, ROAD_HIT_MIN_M) m), normalised to 1.0.
func _road_hit_test(chrome_pos: Vector2, dump_now: Dictionary) -> String:
	if world == null:
		return ""
	var roads: Array = _array_or_empty(dump_now.get("roads", null))
	if roads.is_empty():
		return ""
	var local: Vector2 = chrome_pos - MAP_RECT.position
	var ground: Vector2 = world.screen_to_ground(local)
	var have_ground: bool = is_finite(ground.x) and is_finite(ground.y)
	var best_id: String = ""
	var best_score: float = INF
	for r in roads:
		if typeof(r) != TYPE_DICTIONARY:
			continue
		var road: Dictionary = r
		var rid: String = str(road.get("id", ""))
		var g: Dictionary = _dict_or_empty(road.get("geometry", null))
		if rid == "" or g.is_empty():
			continue
		var pts: PackedVector2Array = world.centreline_points(g)
		if pts.size() < 2:
			continue
		var width_m: float = _num(road.get("width_m", 0.0))
		var ground_tol: float = maxf(width_m * 0.5, ROAD_HIT_MIN_M)
		var score: float = INF
		if have_ground:
			score = _dist_to_polyline_2d(ground, pts) / ground_tol
		var screen_pts := PackedVector2Array()
		var all_visible: bool = true
		for p in pts:
			var sp: Vector2 = world.ground_to_screen(p)
			if not (is_finite(sp.x) and is_finite(sp.y)):
				all_visible = false
				break
			screen_pts.append(sp + MAP_RECT.position)
		if all_visible and screen_pts.size() >= 2:
			var sd: float = _dist_to_polyline_2d(chrome_pos, screen_pts)
			score = minf(score, sd / ROAD_HIT_PX)
		if score <= 1.0 and score < best_score:
			best_score = score
			best_id = rid
	return best_id


func _dist_to_polyline_2d(p: Vector2, pts: PackedVector2Array) -> float:
	var best: float = INF
	for i in range(pts.size() - 1):
		var d: float = _dist_point_segment_2d(p, pts[i], pts[i + 1])
		if d < best:
			best = d
	return best


func _dist_point_segment_2d(p: Vector2, a: Vector2, b: Vector2) -> float:
	var ab: Vector2 = b - a
	var l2: float = ab.length_squared()
	if l2 <= 1e-12:
		return p.distance_to(a)
	var t: float = clampf((p - a).dot(ab) / l2, 0.0, 1.0)
	return p.distance_to(a + ab * t)


func _handle_mouse_motion(mm: InputEventMouseMotion) -> void:
	if mm == null or _drag_mode == 0:
		return
	var mask: int = int(mm.button_mask)
	if _drag_mode == 1 and (mask & MOUSE_BUTTON_MASK_RIGHT) == 0:
		_drag_mode = 0
		_drag_button = 0
		return
	if _drag_mode == 2 and (mask & MOUSE_BUTTON_MASK_MIDDLE) == 0:
		_drag_mode = 0
		_drag_button = 0
		return
	var rel: Vector2 = mm.relative
	if rel.x == 0.0 and rel.y == 0.0:
		return
	if _drag_mode == 1:
		# RMB orbit: 0.25 degrees per pixel; dragging down lowers pitch.
		Dispatcher.send("camera.orbit", {
			"yaw_delta": rel.x * 0.25,
			"pitch_delta": -rel.y * 0.25,
		})
		accept_event()
	elif _drag_mode == 2:
		# MMB pan, screen-relative, grab-the-world sign:
		#   right = (cos yaw, 0, -sin yaw), forward = (sin yaw, 0, cos yaw)
		#   scale = 0.5 * distance / 240 metres per pixel
		#   dx = -(rel.x * right.x + rel.y * forward.x) * scale
		#   dz = -(rel.x * right.z + rel.y * forward.z) * scale
		var cam: Dictionary = _camera_from(_fresh_view())
		var yaw: float = float(cam.get("yaw", 35.0))
		var distance: float = float(cam.get("distance", 240.0))
		var yaw_r: float = deg_to_rad(yaw)
		var right := Vector3(cos(yaw_r), 0.0, -sin(yaw_r))
		var fwd := Vector3(sin(yaw_r), 0.0, cos(yaw_r))
		var scale_m: float = 0.5 * distance / 240.0
		var dx_world: float = -(rel.x * right.x + rel.y * fwd.x) * scale_m
		var dz_world: float = -(rel.x * right.z + rel.y * fwd.z) * scale_m
		Dispatcher.send("camera.pan", {"dx": dx_world, "dz": dz_world})
		accept_event()


func _input(event: InputEvent) -> void:
	if not (event is InputEventKey):
		return
	var ev: InputEventKey = event as InputEventKey
	if ev == null or not ev.pressed:
		return
	if ev.ctrl_pressed or ev.alt_pressed or ev.meta_pressed:
		return
	var key: int = int(ev.keycode)
	var pkey: int = int(ev.physical_keycode)
	var is_arrow: bool = key == KEY_UP or key == KEY_DOWN or key == KEY_LEFT or key == KEY_RIGHT
	if ev.echo and not is_arrow:
		return

	var tool_name: String = _tool_from_key(key)
	if tool_name != "":
		Dispatcher.send("tool.set", {"tool": tool_name})
		return

	if key == KEY_SPACE:
		var v: Dictionary = _fresh_view()
		if bool(v.get("playing", false)):
			Dispatcher.send("timeline.pause", {})
		else:
			Dispatcher.send("timeline.play", {})
		return

	if is_arrow:
		_handle_arrow_pan(key)
		return

	var zoom_in: bool = key == KEY_EQUAL or pkey == KEY_EQUAL or key == KEY_KP_ADD or pkey == KEY_KP_ADD or ev.unicode == 43 or ev.unicode == 61
	var zoom_out: bool = key == KEY_MINUS or pkey == KEY_MINUS or key == KEY_KP_SUBTRACT or pkey == KEY_KP_SUBTRACT or ev.unicode == 45 or ev.unicode == 95
	if zoom_in or zoom_out:
		var cam: Dictionary = _camera_from(_fresh_view())
		var dist: float = float(cam.get("distance", 240.0))
		var factor: float = 0.9 if zoom_in else 1.1
		var new_dist: float = clampf(dist * factor, 20.0, 2000.0)
		Dispatcher.send("camera.zoom", {"distance": new_dist})
		return

	if key == KEY_ESCAPE or pkey == KEY_ESCAPE:
		var dump_now: Dictionary = Dispatcher.cached_dump()
		if typeof(dump_now.get("road_draft", null)) == TYPE_DICTIONARY:
			Dispatcher.send("road.cancel", {})
		else:
			Dispatcher.send("select.clear", {})
		return

	if key == KEY_ENTER or pkey == KEY_ENTER or key == KEY_KP_ENTER or pkey == KEY_KP_ENTER:
		Dispatcher.send("road.finish", {})
		return

	if key == KEY_HOME or pkey == KEY_HOME:
		Dispatcher.send("camera.set", {
			"target_x": 0.0,
			"target_z": 0.0,
			"distance": 240.0,
			"yaw": 35.0,
			"pitch": 55.0,
		})


func _tool_from_key(key: int) -> String:
	match key:
		KEY_V:
			return "select"
		KEY_R:
			return "road"
		KEY_Z:
			return "zone"
		KEY_P:
			return "recreation"
		KEY_E:
			return "parcel"
		KEY_X:
			return "delete"
		_:
			return ""


func _handle_arrow_pan(key: int) -> void:
	# Screen-relative pan: step = 10 m * distance / 240;
	#   right = (cos yaw, -sin yaw), forward-into-screen = (-sin yaw, -cos yaw)
	# as (x, z) ground vectors. Up = forward, Down = back, Right = right, Left = left.
	var cam: Dictionary = _camera_from(_fresh_view())
	var yaw: float = float(cam.get("yaw", 35.0))
	var distance: float = float(cam.get("distance", 240.0))
	var yaw_r: float = deg_to_rad(yaw)
	var right_v := Vector2(cos(yaw_r), -sin(yaw_r))
	var fwd_v := Vector2(-sin(yaw_r), -cos(yaw_r))
	var step: float = 10.0 * distance / 240.0
	var move := Vector2.ZERO
	if key == KEY_UP:
		move = fwd_v * step
	elif key == KEY_DOWN:
		move = -fwd_v * step
	elif key == KEY_RIGHT:
		move = right_v * step
	elif key == KEY_LEFT:
		move = -right_v * step
	else:
		return
	Dispatcher.send("camera.pan", {"dx": move.x, "dz": move.y})


# ===========================================================================
# Drawing helpers
# ===========================================================================

func _tool_rect(i: int) -> Rect2:
	return Rect2(RAIL_X, RAIL_TOP + RAIL_STEP * float(i), TOOL_SIZE, TOOL_SIZE)


func _speed_rect(i: int) -> Rect2:
	return Rect2(SPEED_X0 + SPEED_STEP * float(i), SPEED_Y, SPEED_W, SPEED_H)


func _fill_rect(rect: Rect2, color: Color) -> void:
	draw_rect(rect, color, true)


func _rrect(rect: Rect2, fill: Color, border: Color, border_w: int, radius: int) -> void:
	var key: String = "%s|%s|%d|%d" % [fill.to_html(), border.to_html(), border_w, radius]
	var cached = _style_cache.get(key, null)
	if cached == null:
		var created := StyleBoxFlat.new()
		created.bg_color = fill
		created.border_color = border
		created.set_border_width_all(border_w)
		created.set_corner_radius_all(radius)
		created.anti_aliasing = true
		_style_cache[key] = created
		cached = created
	var box: StyleBox = cached
	draw_style_box(box, rect)


func _text_w(text: String, font_size: int) -> float:
	if _font == null:
		return 0.0
	return _font.get_string_size(text, HORIZONTAL_ALIGNMENT_LEFT, -1.0, font_size).x


func _baseline_centered(center_y: float, font_size: int) -> float:
	if _font == null:
		return center_y + float(font_size) * 0.35
	var asc: float = _font.get_ascent(font_size)
	var desc: float = _font.get_descent(font_size)
	return center_y + (asc - desc) * 0.5


func _label(text: String, x: float, baseline_y: float, font_size: int, color: Color) -> void:
	if _font == null:
		return
	draw_string(_font, Vector2(x, baseline_y), text, HORIZONTAL_ALIGNMENT_LEFT, -1.0, font_size, color)


func _label_centered_x(text: String, center_x: float, baseline_y: float, font_size: int, color: Color) -> void:
	var tw: float = _text_w(text, font_size)
	_label(text, center_x - tw * 0.5, baseline_y, font_size, color)


func _label_right(text: String, right_x: float, baseline_y: float, font_size: int, color: Color) -> void:
	var tw: float = _text_w(text, font_size)
	_label(text, right_x - tw, baseline_y, font_size, color)


func _label_center_rect(text: String, rect: Rect2, font_size: int, color: Color) -> void:
	var tw: float = _text_w(text, font_size)
	var tx: float = rect.position.x + (rect.size.x - tw) * 0.5
	var by: float = _baseline_centered(rect.position.y + rect.size.y * 0.5, font_size)
	_label(text, tx, by, font_size, color)


func _draw_wrapped(text: String, x: float, first_baseline: float, max_width: float, font_size: int, color: Color, line_height: float) -> void:
	if _font == null:
		return
	var words: PackedStringArray = text.split(" ", false)
	var line: String = ""
	var y: float = first_baseline
	for word in words:
		var candidate: String = word if line == "" else line + " " + word
		if line != "" and _text_w(candidate, font_size) > max_width:
			_label(line, x, y, font_size, color)
			y += line_height
			line = word
		else:
			line = candidate
	if line != "":
		_label(line, x, y, font_size, color)


func _wrap_lines(text: String, max_width: float, font_size: int) -> PackedStringArray:
	var lines := PackedStringArray()
	var words: PackedStringArray = text.split(" ", false)
	var line: String = ""
	for word in words:
		var candidate: String = word if line == "" else line + " " + word
		if line != "" and _text_w(candidate, font_size) > max_width:
			lines.append(line)
			line = word
		else:
			line = candidate
	if line != "":
		lines.append(line)
	return lines


# ===========================================================================
# View / dump accessors (always tolerant of missing/odd keys)
# ===========================================================================

func _camera_from(v: Dictionary) -> Dictionary:
	var c = v.get("camera", null)
	if typeof(c) == TYPE_DICTIONARY:
		var d: Dictionary = c
		return d
	return DEFAULT_CAMERA


func _camera() -> Dictionary:
	return _camera_from(view)


func _counts() -> Dictionary:
	var c = view.get("counts", null)
	if typeof(c) == TYPE_DICTIONARY:
		var d: Dictionary = c
		return d
	return {"roads": 0, "parcels": 0, "recreations": 0, "projects": 0}


func _budget_text() -> String:
	return "budget: %s" % str(view.get("budget", "unlimited"))


func _budget_content_start() -> float:
	# 7 px dot + 5 px gap + text, centred in the 150 px pill.
	var tw: float = _text_w(_budget_text(), 11)
	var total: float = 12.0 + tw
	return BUDGET_RECT.position.x + (BUDGET_RECT.size.x - total) * 0.5


func _play_label() -> String:
	return "pause" if bool(view.get("playing", false)) else "play"


func _play_icon_x() -> float:
	# 7 px icon + 5 px gap + text, centred in the 72 px button.
	var tw: float = _text_w(_play_label(), 12)
	var total: float = 12.0 + tw
	return TIMELINE_PLAY_RECT.position.x + (TIMELINE_PLAY_RECT.size.x - total) * 0.5


func _day_marker_x() -> float:
	var day_int: int = int(view.get("day", 0))
	var clamped: float = clampf(float(day_int), 0.0, RAIL_LINE_DAY_MAX)
	return RAIL_LINE_X0 + RAIL_LINE_LEN * clamped / RAIL_LINE_DAY_MAX


func _num(v, fallback: float = 0.0) -> float:
	if typeof(v) == TYPE_INT or typeof(v) == TYPE_FLOAT:
		var f: float = float(v)
		if is_finite(f):
			return f
	return fallback


func _dict_or_empty(v) -> Dictionary:
	if typeof(v) == TYPE_DICTIONARY:
		return v
	return {}


func _array_or_empty(v) -> Array:
	if typeof(v) == TYPE_ARRAY:
		return v
	return []


func _vec2_from(v) -> Vector2:
	if typeof(v) == TYPE_ARRAY:
		var a: Array = v
		if a.size() >= 2:
			return Vector2(_num(a[0]), _num(a[1]))
	return Vector2.ZERO


# ===========================================================================
# Road panel model (read-only views over the dump)
# ===========================================================================

# Priority: draft > road > project.
# "draft"   -> road_draft is a non-null dictionary (even when a road is
#              selected): placing-lane panel with Finish/Cancel.
# "road"    -> no live draft, and the selected road id exists in the dump:
#              Roads lane panel replaces Project.
# "project" -> P0.1 Project panel (pixel-identical to P0.1 when empty).
func _panel_mode(v: Dictionary, dump_now: Dictionary) -> String:
	if typeof(dump_now.get("road_draft", null)) == TYPE_DICTIONARY:
		return "draft"
	var rid: String = _selected_road_id(v)
	if rid != "" and not _road_by_id(dump_now, rid).is_empty():
		return "road"
	return "project"


# Accepts both {"id":"r1","kind":"road"} and a full road record (with "id").
func _selected_road_id(v: Dictionary) -> String:
	var sel = v.get("selection", null)
	if typeof(sel) != TYPE_DICTIONARY:
		return ""
	var d: Dictionary = sel
	var idv = d.get("id", null)
	if typeof(idv) != TYPE_STRING or str(idv) == "":
		return ""
	var kind = d.get("kind", "")
	if typeof(kind) == TYPE_STRING and str(kind) != "" and str(kind) != "road":
		return ""
	return str(idv)


func _road_by_id(dump_now: Dictionary, road_id: String) -> Dictionary:
	if road_id == "":
		return {}
	var roads: Array = _array_or_empty(dump_now.get("roads", null))
	for r in roads:
		if typeof(r) == TYPE_DICTIONARY:
			var road: Dictionary = r
			if str(road.get("id", "")) == road_id:
				return road
	return {}


func _newest_project(dump_now: Dictionary) -> Dictionary:
	var projects: Array = _array_or_empty(dump_now.get("projects", null))
	if projects.is_empty():
		return {}
	return _dict_or_empty(projects[projects.size() - 1])


func _draft_points(dump_now: Dictionary) -> Array:
	var draft: Dictionary = _dict_or_empty(dump_now.get("road_draft", null))
	return _array_or_empty(draft.get("points", null))


func _lane_width(lane_type: String) -> float:
	return float(LANE_WIDTH_BY_TYPE.get(lane_type, 3.25))


func _points_length(points: Array) -> float:
	var total: float = 0.0
	var prev := Vector2.ZERO
	var have_prev: bool = false
	for p in points:
		var cur: Vector2 = _vec2_from(p)
		if have_prev:
			total += prev.distance_to(cur)
		prev = cur
		have_prev = true
	return total


# Same formulas as sim-core/sim-core road.forecast: polyline length or
# r * |sweep| * pi / 180 for an arc (the forecast record itself has no length).
func _road_length(road: Dictionary) -> float:
	var g: Dictionary = _dict_or_empty(road.get("geometry", null))
	var kind: String = str(g.get("kind", ""))
	if kind == "arc":
		return _num(g.get("radius", 0.0)) * absf(_num(g.get("sweep_deg", 0.0))) * PI / 180.0
	if kind == "polyline":
		return _points_length(_array_or_empty(g.get("points", null)))
	return 0.0


func _cycle_float(options: Array, current: float) -> float:
	for opt in options:
		if float(opt) > current + 1e-6:
			return float(opt)
	return float(options[0])


func _cycle_str(options: Array, current: String) -> String:
	for i in range(options.size()):
		if str(options[i]) == current:
			return str(options[(i + 1) % options.size()])
	return str(options[0])


# Copies the full lane list, removing one lane from entry `index` (count - 1,
# or the entry itself when count == 1). `index` < 0 copies without changes.
func _lanes_remove_one(lanes: Array, index: int) -> Array:
	var out: Array = []
	for i in range(lanes.size()):
		if typeof(lanes[i]) != TYPE_DICTIONARY:
			continue
		var lane: Dictionary = lanes[i]
		var entry: Dictionary = {
			"dir": str(lane.get("dir", "fwd")),
			"type": str(lane.get("type", "car")),
			"count": int(_num(lane.get("count", 1), 1.0)),
		}
		var lid: String = str(lane.get("id", ""))
		if lid != "":
			entry["id"] = lid
		if i == index:
			if int(entry["count"]) <= 1:
				continue
			entry["count"] = int(entry["count"]) - 1
		out.append(entry)
	return out


# Unique per-road lane id "<road>-l<n>" (max existing numeric suffix + 1).
func _next_lane_id(road_id: String, lanes: Array) -> String:
	var used: Dictionary = {}
	var prefix: String = road_id + "-l"
	var max_n: int = 0
	for e in lanes:
		if typeof(e) != TYPE_DICTIONARY:
			continue
		var lane: Dictionary = e
		var lid: String = str(lane.get("id", ""))
		if lid == "":
			continue
		used[lid] = true
		if lid.begins_with(prefix):
			var suffix: String = lid.substr(prefix.length())
			if suffix.is_valid_int() and int(suffix) > max_n:
				max_n = int(suffix)
	var n: int = max_n + 1
	while used.has(prefix + str(n)):
		n += 1
	return prefix + str(n)


# ===========================================================================
# Panel layout -> primitive lists (plain fills + texts) + click controls
# ===========================================================================

func _layout_panel(v: Dictionary, dump_now: Dictionary) -> Dictionary:
	var out: Dictionary = {"fills": [], "texts": [], "controls": []}
	var mode: String = _panel_mode(v, dump_now)
	if mode == "road":
		var road: Dictionary = _road_by_id(dump_now, _selected_road_id(v))
		if not road.is_empty():
			_layout_road_panel(out, road)
	elif mode == "draft":
		_layout_draft_panel(out, dump_now)
	return out


func _add_fill(out: Dictionary, rect: Rect2, color: Color) -> void:
	var fills: Array = out["fills"]
	fills.append({"rect": rect, "color": color})


func _add_text(out: Dictionary, text: String, x: float, baseline_y: float, font_size: int, color: Color) -> void:
	var texts: Array = out["texts"]
	texts.append({"text": text, "x": x, "y": baseline_y, "size": font_size, "color": color})


# Flat button drawn with plain rect fills only (batches with the other rects):
# 1 px border rect + inset fill rect (accent when active), centred label, and
# a hit descriptor carrying the command it dispatches.
func _add_button(out: Dictionary, rect: Rect2, label: String, cmd_name: String, args: Dictionary, active: bool = false, font_size: int = 11) -> void:
	if active:
		_add_fill(out, rect, C_ACCENT)
	else:
		_add_fill(out, rect, C_BORDER)
		_add_fill(out, rect.grow(-1.0), C_BG)
	var tw: float = _text_w(label, font_size)
	var tx: float = rect.position.x + (rect.size.x - tw) * 0.5
	var by: float = _baseline_centered(rect.position.y + rect.size.y * 0.5, font_size)
	_add_text(out, label, tx, by, font_size, C_DARK if active else C_TEXT)
	var controls: Array = out["controls"]
	controls.append({"rect": rect, "cmd": cmd_name, "args": args})


func _layout_road_panel(out: Dictionary, road: Dictionary) -> void:
	var road_id: String = str(road.get("id", ""))
	var x0: float = PANEL_X0
	var forecast: Dictionary = _dict_or_empty(road.get("forecast", null))
	var impact: Dictionary = _dict_or_empty(forecast.get("impact", null))
	var length_m: float = _road_length(road)
	var width_m: float = _num(road.get("width_m", 0.0))
	_add_text(out, "Road %s" % road_id, x0, 76.0, 16, C_TEXT)
	_add_text(out, "length %.1f m · width %.2f m" % [length_m, width_m], x0, 96.0, 11, C_MUTED)
	var y: float = 106.0

	# ROAD LEVEL
	_add_text(out, "ROAD LEVEL", x0, y + 8.0, 10, C_MUTED)
	y += 13.0
	var cur_level: String = str(road.get("level", "medium"))
	var lv_w: float = 88.0
	for i in range(ROAD_LEVELS.size()):
		var lv: String = str(ROAD_LEVELS[i])
		var r := Rect2(x0 + (lv_w + 12.0) * float(i), y, lv_w, 22.0)
		_add_button(out, r, lv, "road.set_level", {"id": road_id, "level": lv}, lv == cur_level)
	y += 22.0 + 7.0

	# LANES — FORWARD / LANES — BACKWARD
	var lanes: Array = _array_or_empty(road.get("lanes", null))
	y = _layout_lane_dir(out, road_id, lanes, "fwd", "LANES — FORWARD", y)
	y = _layout_lane_dir(out, road_id, lanes, "bwd", "LANES — BACKWARD", y)

	# SIDEWALK (on/off toggle + width cycle)
	if y <= PANEL_BOTTOM - 24.0:
		var sidewalk_m: float = _num(road.get("sidewalk_m", 0.0))
		var sw_on: bool = sidewalk_m > 0.0
		_add_text(out, "SIDEWALK", x0, y + 8.0, 10, C_MUTED)
		y += 13.0
		_add_button(out, Rect2(x0, y, 64.0, 20.0), "on" if sw_on else "off", "road.set_sidewalk", {"id": road_id, "enabled": not sw_on}, sw_on)
		var next_sw: float = _cycle_float(SIDEWALK_WIDTHS, sidewalk_m if sw_on else 0.0)
		var sw_label: String = ("width %.1f m" % sidewalk_m) if sw_on else "set width"
		_add_button(out, Rect2(x0 + 72.0, y, 112.0, 20.0), sw_label, "road.set_sidewalk", {"id": road_id, "width_m": next_sw, "side": "both"}, false)
		y += 26.0

	# TREES (on/off toggle + spacing cycle)
	if y <= PANEL_BOTTOM - 24.0:
		var trees: Dictionary = _dict_or_empty(road.get("trees", null))
		var tr_on: bool = bool(trees.get("enabled", false))
		var tr_sp: float = _num(trees.get("spacing_m", 8.0), 8.0)
		_add_text(out, "TREES", x0, y + 8.0, 10, C_MUTED)
		y += 13.0
		_add_button(out, Rect2(x0, y, 64.0, 20.0), "on" if tr_on else "off", "road.set_trees", {"id": road_id, "enabled": not tr_on}, tr_on)
		var next_sp: float = _cycle_float(TREE_SPACINGS, tr_sp)
		_add_button(out, Rect2(x0 + 72.0, y, 116.0, 20.0), "spacing %.1f m" % tr_sp, "road.set_trees", {"id": road_id, "spacing_m": next_sp}, false)
		y += 26.0

	# MATERIAL / RESERVE cycles
	if y <= PANEL_BOTTOM - 26.0:
		var mat: String = str(road.get("material", "asphalt"))
		var reserve_m: float = _num(road.get("reserve_m", 0.0))
		_add_text(out, "MATERIAL", x0, y + 8.0, 10, C_MUTED)
		_add_text(out, "RESERVE", x0 + 152.0, y + 8.0, 10, C_MUTED)
		y += 13.0
		_add_button(out, Rect2(x0, y, 140.0, 20.0), mat, "road.set_material", {"id": road_id, "material": _cycle_str(MATERIALS, mat)}, false)
		_add_button(out, Rect2(x0 + 152.0, y, 136.0, 20.0), "%.1f m" % reserve_m, "road.set_reserve", {"id": road_id, "reserve_m": _cycle_float(RESERVE_WIDTHS, reserve_m)}, false)
		y += 27.0

	# FORECAST readout (informational; all values come from the dump)
	if y <= PANEL_BOTTOM - 74.0:
		_add_text(out, "FORECAST (informational, never gates)", x0, y + 8.0, 10, C_MUTED)
		y += 20.0
		var cost_i: int = int(round(_num(forecast.get("cost", 0.0))))
		var dur_i: int = int(round(_num(forecast.get("duration_days", 0.0))))
		var speed_i: int = int(round(_num(impact.get("speed_kmh", 0.0))))
		var thr_i: int = int(round(_num(impact.get("throughput", 0.0))))
		var trees_i: int = int(round(_num(impact.get("trees", 0.0))))
		var sw_impact: float = _num(impact.get("sidewalk_m", 0.0))
		var car_i: int = int(round(_num(impact.get("car_lanes", 0.0))))
		var bike_i: int = int(round(_num(impact.get("bike_lanes", 0.0))))
		var transit_i: int = int(round(_num(impact.get("transit_lanes", 0.0))))
		var ped_i: int = int(round(_num(impact.get("pedestrian_lanes", 0.0))))
		var mixed_i: int = int(round(_num(impact.get("mixed_lanes", 0.0))))
		_add_text(out, "width %.2f m · length %.1f m" % [width_m, length_m], x0, y, 11, C_TEXT)
		y += 14.0
		_add_text(out, "cost %d · duration %d days · speed %d km/h" % [cost_i, dur_i, speed_i], x0, y, 11, C_TEXT)
		y += 14.0
		_add_text(out, "car %d · bike %d · transit %d · ped %d · mixed %d" % [car_i, bike_i, transit_i, ped_i, mixed_i], x0, y, 11, C_TEXT)
		y += 14.0
		_add_text(out, "throughput %d · sidewalk %.1f m · trees %d" % [thr_i, sw_impact, trees_i], x0, y, 11, C_TEXT)

	# Bottom actions (fixed row so they are always reachable).
	var by: float = 564.0
	_add_button(out, Rect2(x0, by, 104.0, 28.0), "Delete road", "road.delete", {"id": road_id}, false, 11)
	_add_button(out, Rect2(x0 + 112.0, by, 72.0, 28.0), "Cancel", "road.cancel", {}, false, 11)
	_add_button(out, Rect2(x0 + 192.0, by, 96.0, 28.0), "Finish", "road.finish", {}, true, 11)


func _layout_lane_dir(out: Dictionary, road_id: String, lanes: Array, dir: String, title: String, start_y: float) -> float:
	var x0: float = PANEL_X0
	var w: float = PANEL_W
	var y: float = start_y
	_add_text(out, title, x0, y + 8.0, 10, C_MUTED)
	y += 13.0
	var row_h: float = 19.0
	for i in range(lanes.size()):
		if typeof(lanes[i]) != TYPE_DICTIONARY:
			continue
		var lane: Dictionary = lanes[i]
		if str(lane.get("dir", "")) != dir:
			continue
		if y + row_h > PANEL_BOTTOM:
			break
		var ltype: String = str(lane.get("type", "car"))
		var count: int = int(_num(lane.get("count", 1), 1.0))
		if count < 1:
			count = 1
		var lw: float = _lane_width(ltype)
		var label: String = ""
		if count <= 1:
			label = "%s  %.2f" % [ltype, lw]
		else:
			label = "%s ×%d  %.2f" % [ltype, count, lw * float(count)]
		_add_text(out, label, x0 + 6.0, _baseline_centered(y + row_h * 0.5, 11), 11, C_TEXT)
		# Remove one lane from this entry (count - 1, or drop the entry).
		_add_button(out, Rect2(x0 + w - 28.0, y + 1.0, 24.0, row_h - 2.0), "-", "road.set_lanes", {"id": road_id, "lanes": _lanes_remove_one(lanes, i)}, false, 11)
		y += row_h
	if y + 20.0 <= PANEL_BOTTOM:
		# Add one new car lane at the end of the list in this direction.
		var added: Array = _lanes_remove_one(lanes, -1)
		added.append({"id": _next_lane_id(road_id, lanes), "dir": dir, "type": "car", "count": 1})
		_add_button(out, Rect2(x0, y + 1.0, 120.0, 18.0), "+ add lane", "road.set_lanes", {"id": road_id, "lanes": added}, false, 11)
		y += 24.0
	return y


func _layout_draft_panel(out: Dictionary, dump_now: Dictionary) -> void:
	var x0: float = PANEL_X0
	var pts: Array = _draft_points(dump_now)
	var n: int = pts.size()
	_add_text(out, "Placing lane", x0, 76.0, 16, C_TEXT)
	_add_text(out, "road tool · %d point%s" % [n, "" if n == 1 else "s"], x0, 96.0, 11, C_MUTED)
	_add_text(out, "length so far %.1f m" % _points_length(pts), x0, 116.0, 11, C_TEXT)
	_add_text(out, "preset %s" % str(dump_now.get("road_preset", "custom")), x0, 134.0, 11, C_MUTED)
	var lines: PackedStringArray = _wrap_lines(
		"Left-click the map to add a point. Enter finishes the road, Esc cancels. A finished road uses the current preset.",
		PANEL_W, 11
	)
	var ly: float = 158.0
	for line in lines:
		_add_text(out, str(line), x0, ly, 11, C_MUTED)
		ly += 15.0
	_add_button(out, Rect2(x0, 232.0, 132.0, 28.0), "Finish (Enter)", "road.finish", {}, true, 11)
	_add_button(out, Rect2(x0 + 140.0, 232.0, 112.0, 28.0), "Cancel", "road.cancel", {}, false, 11)


# ===========================================================================
# Drawing (single custom-drawn canvas, grouped by primitive kind so the 2D
# renderer can batch rects, rounded boxes, polygons and text runs)
# ===========================================================================

func _draw() -> void:
	if _font == null:
		_font = ThemeDB.fallback_font
	if _font == null:
		return
	_panel_layout = _layout_panel(view, dump)
	_draw_plain_fills()
	_draw_rounded()
	_draw_icons()
	_draw_texts()
	if _popover_open:
		_draw_popover()


func _draw_plain_fills() -> void:
	# Map overlays: 50 m scale bar, bottom-left inside the map.
	var cam: Dictionary = _camera()
	var distance: float = maxf(float(cam.get("distance", 240.0)), 1.0)
	# World height visible at target distance d with 60 deg vertical FOV:
	# 2 * d * tan(30 deg); 568 px tall -> 50 m spans 50*568/(2*d*tan(30)).
	var bar_w: float = clampf(50.0 * 568.0 / (2.0 * distance * tan(deg_to_rad(30.0))), 20.0, 120.0)
	_fill_rect(Rect2(68.0, 594.0, bar_w, 1.5), C_MUTED)
	_fill_rect(Rect2(68.0, 589.0, 1.5, 11.0), C_MUTED)
	_fill_rect(Rect2(68.0 + bar_w - 1.5, 589.0, 1.5, 11.0), C_MUTED)

	# Top bar.
	_fill_rect(Rect2(0.0, 0.0, 1280.0, 44.0), C_PANEL)
	_fill_rect(Rect2(0.0, 43.0, 1280.0, 1.0), C_BORDER)

	# Left tool rail.
	_fill_rect(Rect2(0.0, 44.0, 56.0, 568.0), C_PANEL)
	_fill_rect(Rect2(55.0, 44.0, 1.0, 568.0), C_BORDER)

	# Right panel + divider under the New project button (Project mode only).
	_fill_rect(Rect2(960.0, 44.0, 320.0, 568.0), C_PANEL)
	_fill_rect(Rect2(960.0, 44.0, 1.0, 568.0), C_BORDER)
	if _panel_mode(view, dump) == "project":
		_fill_rect(Rect2(976.0, 186.0, 288.0, 1.0), C_BORDER)

	# Timeline bar + day rail + ticks + accent current-day marker.
	_fill_rect(Rect2(0.0, 612.0, 1280.0, 80.0), C_PANEL)
	_fill_rect(Rect2(0.0, 612.0, 1280.0, 1.0), C_BORDER)
	_fill_rect(Rect2(RAIL_LINE_X0, 646.0, RAIL_LINE_LEN, 1.0), C_BORDER)
	for d in TICK_DAYS:
		var tick_x: float = RAIL_LINE_X0 + RAIL_LINE_LEN * float(d) / RAIL_LINE_DAY_MAX
		_fill_rect(Rect2(tick_x, 642.0, 1.0, 8.0), C_TICK)
	var marker_x: float = _day_marker_x()
	_fill_rect(Rect2(marker_x - 1.0, 636.0, 2.0, 18.0), C_ACCENT)

	# Status line.
	_fill_rect(Rect2(0.0, 692.0, 1280.0, 28.0), C_BG)
	_fill_rect(Rect2(0.0, 692.0, 1280.0, 1.0), C_BORDER)

	# Road / draft panel controls (plain rect fills, batched with the above).
	var fills: Array = _panel_layout.get("fills", [])
	for f in fills:
		var item: Dictionary = f
		_fill_rect(item.get("rect", Rect2()), item.get("color", C_PANEL))


func _draw_rounded() -> void:
	# Top bar buttons + budget pill.
	_rrect(BUDGET_RECT, C_PILL_BG, C_PILL_BORDER, 1, 10)
	_rrect(TOP_UNDO_RECT, C_PANEL, C_BORDER, 1, 4)
	_rrect(TOP_REDO_RECT, C_PANEL, C_BORDER, 1, 4)
	_rrect(TOP_SAVE_RECT, C_PANEL, C_BORDER, 1, 4)
	_rrect(TOP_MENU_RECT, C_PANEL, C_BORDER, 1, 4)

	# Tool rail buttons (active tool is accent-filled).
	var tool_name: String = str(view.get("tool", "select"))
	for i in range(TOOLS.size()):
		var r: Rect2 = _tool_rect(i)
		if str(TOOLS[i]) == tool_name:
			_rrect(r, C_ACCENT, C_ACCENT, 0, 4)
		else:
			_rrect(r, C_BG, C_BORDER, 1, 4)

	# Right panel button + note box (Project panel mode only).
	if _panel_mode(view, dump) == "project":
		_rrect(NEW_PROJECT_RECT, C_ACCENT, C_ACCENT, 0, 4)
		_rrect(NOTE_RECT, C_BG, C_BORDER, 1, 4)

	# Map empty-state card (shown while there are no projects).
	var counts: Dictionary = _counts()
	if int(counts.get("projects", 0)) == 0:
		_rrect(MAP_CARD_RECT, C_BG, C_BORDER, 1, 6)

	# Timeline buttons (active speed is accent-filled).
	_rrect(TIMELINE_PLAY_RECT, C_ACCENT, C_ACCENT, 0, 4)
	_rrect(TIMELINE_STEP_RECT, C_BG, C_BORDER, 1, 4)
	var speed_val: int = int(view.get("speed", 1))
	for i in range(SPEEDS.size()):
		var sr: Rect2 = _speed_rect(i)
		if int(SPEEDS[i]) == speed_val:
			_rrect(sr, C_ACCENT, C_ACCENT, 0, 4)
		else:
			_rrect(sr, C_BG, C_BORDER, 1, 4)


func _draw_icons() -> void:
	# Budget pill dot.
	var dot_x: float = _budget_content_start() + 3.5
	draw_circle(Vector2(dot_x, 22.0), 3.5, C_PILL_TEXT, true, -1.0, true)

	# Play / pause glyph drawn as geometry (font-independent).
	var ix: float = _play_icon_x()
	var cy: float = 642.0
	if bool(view.get("playing", false)):
		_fill_rect(Rect2(ix, cy - 4.5, 2.5, 9.0), C_DARK)
		_fill_rect(Rect2(ix + 4.5, cy - 4.5, 2.5, 9.0), C_DARK)
	else:
		draw_colored_polygon(PackedVector2Array([
			Vector2(ix, cy - 4.5),
			Vector2(ix, cy + 4.5),
			Vector2(ix + 7.0, cy),
		]), C_DARK)

	# North marker arrow (top-right inside the map).
	draw_colored_polygon(PackedVector2Array([
		Vector2(935.0, 50.0),
		Vector2(929.0, 62.0),
		Vector2(941.0, 62.0),
	]), C_MUTED)

	# Timeline current-day marker cap.
	var mx: float = _day_marker_x()
	draw_colored_polygon(PackedVector2Array([
		Vector2(mx - 4.5, 630.0),
		Vector2(mx + 4.5, 630.0),
		Vector2(mx, 637.0),
	]), C_ACCENT)


func _draw_texts() -> void:
	var counts: Dictionary = _counts()
	var cam: Dictionary = _camera()
	var is_playing: bool = bool(view.get("playing", false))
	var tool_name: String = str(view.get("tool", "select"))
	var speed_val: int = int(view.get("speed", 1))
	var day_int: int = int(view.get("day", 0))
	var date_str: String = str(view.get("date", "2026-01-01"))
	var projects_n: int = int(counts.get("projects", 0))
	var proj: Dictionary = _newest_project(dump)
	var panel_mode: String = _panel_mode(view, dump)

	# ---- Top bar ----
	_label("open-sim", 14.0, _baseline_centered(22.5, 15), 15, C_ACCENT)
	var no_project_x: float = maxf(84.0, 14.0 + _text_w("open-sim", 15) + 8.0)
	if proj.is_empty():
		_label("no project", no_project_x, _baseline_centered(22.0, 11), 11, C_MUTED)
	else:
		_label(str(proj.get("name", "project")), no_project_x, _baseline_centered(22.0, 11), 11, C_MUTED)
	_label(_budget_text(), _budget_content_start() + 12.0, _baseline_centered(22.0, 11), 11, C_PILL_TEXT)
	_label_center_rect("undo", TOP_UNDO_RECT, 11, C_TEXT)
	_label_center_rect("redo", TOP_REDO_RECT, 11, C_TEXT)
	_label_center_rect("save", TOP_SAVE_RECT, 11, C_TEXT)
	_label_center_rect("menu", TOP_MENU_RECT, 11, C_TEXT)

	# ---- Left tool rail ----
	for i in range(TOOLS.size()):
		var r: Rect2 = _tool_rect(i)
		var col: Color = C_DARK if str(TOOLS[i]) == tool_name else C_TEXT
		_label_center_rect(str(TOOL_KEYS[i]), r, 12, col)

	# ---- Right panel: Project (P0.1) or Road / draft panel ----
	if panel_mode == "project":
		_label("Project", 976.0, 76.0, 16, C_TEXT)
		if proj.is_empty():
			_label("no project open", 976.0, 96.0, 12, C_MUTED)
		else:
			_label("%s · %s" % [str(proj.get("name", "project")), str(proj.get("state", "draft"))], 976.0, 96.0, 12, C_MUTED)
		_draw_wrapped(
			"A project is the unit of change: roads, zones, parcels and recreation all belong to it.",
			976.0, 116.0, 288.0, 11, C_MUTED, 16.0
		)
		_label_center_rect("New project", NEW_PROJECT_RECT, 12, C_DARK)
		_label("WHAT YOU CAN DO NOW", 976.0, 204.0, 10, C_MUTED)
		_label("camera", 976.0, 222.0, 12, C_MUTED)
		_label("orbit / pan / zoom", 1096.0, 222.0, 12, C_TEXT)
		_label("tools", 976.0, 240.0, 12, C_MUTED)
		_label("select only", 1096.0, 240.0, 12, C_TEXT)
		_label("projects", 976.0, 258.0, 12, C_MUTED)
		_label(str(projects_n), 1096.0, 258.0, 12, C_TEXT)
		_draw_wrapped(
			"project.create (name) makes a draft project and makes it active.",
			986.0, 294.0, 268.0, 11, C_MUTED, 15.0
		)
	# ---- Map overlays ----
	if projects_n == 0:
		_label_centered_x("no project open", 508.0, 320.0, 13, C_TEXT)
		_label_centered_x("project.create (name) starts a draft project", 508.0, 339.0, 11, C_MUTED)
	_label("50 m", 68.0, 609.0, 10, C_MUTED)
	_label_centered_x("N", 935.0, 74.0, 11, C_TEXT)

	# ---- Timeline bar ----
	_label(_play_label(), _play_icon_x() + 12.0, _baseline_centered(642.0, 12), 12, C_DARK)
	_label_center_rect("step +1 day", TIMELINE_STEP_RECT, 11, C_TEXT)
	for i in range(SPEEDS.size()):
		var sr: Rect2 = _speed_rect(i)
		var scol: Color = C_DARK if int(SPEEDS[i]) == speed_val else C_TEXT
		_label_center_rect("%d×" % int(SPEEDS[i]), sr, 11, scol)
	_label("Day %d · %s" % [day_int, date_str], 330.0, _baseline_centered(642.0, 12), 12, C_TEXT)
	_label("%d projects" % projects_n, 790.0, 650.0, 11, C_MUTED)
	for d in TICK_DAYS:
		var tick_x: float = RAIL_LINE_X0 + RAIL_LINE_LEN * float(d) / RAIL_LINE_DAY_MAX
		_label_centered_x(str(int(d)), tick_x, 662.0, 9, C_MUTED)

	# ---- Status line ----
	var tgt_x: float = float(cam.get("target_x", 0.0))
	var tgt_z: float = float(cam.get("target_z", 0.0))
	var zoom_int: int = int(round(float(cam.get("distance", 240.0))))
	var roads_n: int = int(counts.get("roads", 0))
	var parcels_n: int = int(counts.get("parcels", 0))
	var play_word: String = "playing" if is_playing else "paused"
	var status_left: String = "x %.1f m  z %.1f m · zoom 1:%d · tool: %s · %d roads · %d parcels · %d projects · day %d · %s" % [
		tgt_x, tgt_z, zoom_int, tool_name, roads_n, parcels_n, projects_n, day_int, play_word,
	]
	var status_base: float = _baseline_centered(706.0, 11)
	_label(status_left, 12.0, status_base, 11, C_MUTED)
	var last_cmd: String = str(view.get("last_cmd", "select"))
	_label_right("cmd: %s" % last_cmd, 1268.0, status_base, 11, C_MUTED)

	# ---- Road / draft panel texts (grouped by font size, see _draw_panel_texts) ----
	_draw_panel_texts()


# Draws the road / draft panel strings grouped by font size so every size is a
# single contiguous draw_string run (the canvas renderer batches text by font
# atlas; alternating sizes between strings would break the batch each switch).
# Size 11 goes first because it merges with the status-line run drawn above.
func _draw_panel_texts() -> void:
	var texts: Array = _panel_layout.get("texts", [])
	if texts.is_empty():
		return
	var sizes: Array = []
	for t in texts:
		var td: Dictionary = t
		var sz: int = int(td.get("size", 11))
		if not sizes.has(sz):
			sizes.append(sz)
	sizes.sort()
	var idx: int = sizes.find(11)
	if idx > 0:
		sizes.remove_at(idx)
		sizes.push_front(11)
	for want in sizes:
		for t in texts:
			var item: Dictionary = t
			if int(item.get("size", 11)) == int(want):
				_label(str(item.get("text", "")), float(item.get("x", 0.0)), float(item.get("y", 0.0)), int(want), item.get("color", C_TEXT))


func _draw_popover() -> void:
	# Display-only budget popover drawn over everything; never changes state.
	_fill_rect(Rect2(0.0, 0.0, 1280.0, 720.0), C_BACKDROP)
	_rrect(POPOVER_RECT, C_PANEL, C_BORDER, 1, 6)
	_fill_rect(Rect2(380.0, 242.0, 520.0, 1.0), C_BORDER)
	_rrect(POPOVER_CLOSE_RECT, C_ACCENT, C_ACCENT, 0, 4)

	_label(_budget_text(), 380.0, 184.0, 16, C_TEXT)
	_draw_wrapped(
		"Money is off for P0. Forecasts (cost, duration) are informational and never gate a command.",
		380.0, 206.0, 520.0, 12, C_MUTED, 17.0
	)
	_label("NOT IN P0", 380.0, 260.0, 10, C_MUTED)
	_label("· no taxes, no loans, no funding programmes", 380.0, 278.0, 11, C_MUTED)
	_label("· no cost gating on any command", 380.0, 294.0, 11, C_MUTED)
	_label("· forecast fields stay on roads and projects (cost, duration)", 380.0, 310.0, 11, C_MUTED)
	_label_center_rect("Close", POPOVER_CLOSE_RECT, 12, C_DARK)
	_label("read-only · budget.get returns mode: \"unlimited\"", 464.0, _baseline_centered(351.0, 10), 10, C_MUTED)
