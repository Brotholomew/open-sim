extends Control
## Custom-drawn editor chrome: top bar (with budget pill + popover), tool rail,
## Project panel, map overlays (empty-state card, 50 m scale bar, north marker),
## timeline bar and status line. Nothing here holds game state: every value is
## read from `view` (pushed by shell.gd from Dispatcher.view()) and every click,
## drag, wheel or key action calls Dispatcher.send().

# --- Palette ---------------------------------------------------------------
const C_BG := Color(0.070588, 0.086275, 0.113725, 1.0)      # #12161D
const C_PANEL := Color(0.101961, 0.125490, 0.160784, 1.0)   # #1A2029
const C_BORDER := Color(0.172549, 0.211765, 0.266667, 1.0)  # #2C3644
const C_TEXT := Color(0.901961, 0.929412, 0.952941, 1.0)    # #E6EDF3
const C_MUTED := Color(0.623529, 0.690196, 0.752941, 1.0)   # #9FB0C0
const C_ACCENT := Color(0.984314, 0.705882, 0.329412, 1.0)  # #FBB454
const C_DARK := Color(0.070588, 0.086275, 0.113725, 1.0)    # #12161D text on accent
const C_SELECTION := Color(0.298039, 0.603922, 1.0, 1.0)    # #4C9AFF (reserved; no selection in P0.1)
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
var _font: Font = null
var _style_cache: Dictionary = {}
var _popover_open: bool = false
var _drag_mode: int = 0   # 0 none, 1 orbit (RMB), 2 pan (MMB)
var _drag_button: int = 0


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
		# Documented no-op: the menu button dispatches nothing in P0.1.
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
	if NEW_PROJECT_RECT.has_point(pos):
		Dispatcher.send("project.create", {"name": "draft"})
		return
	if TIMELINE_PLAY_RECT.has_point(pos):
		var v: Dictionary = _fresh_view()
		if bool(v.get("playing", false)):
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
		Dispatcher.send("select.clear", {})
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


# ===========================================================================
# View accessors (always tolerant of missing/odd keys)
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


# ===========================================================================
# Drawing (single custom-drawn canvas, grouped by primitive kind so the 2D
# renderer can batch rects, rounded boxes, polygons and text runs)
# ===========================================================================

func _draw() -> void:
	if _font == null:
		_font = ThemeDB.fallback_font
	if _font == null:
		return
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

	# Right Project panel + divider under the New project button.
	_fill_rect(Rect2(960.0, 44.0, 320.0, 568.0), C_PANEL)
	_fill_rect(Rect2(960.0, 44.0, 1.0, 568.0), C_BORDER)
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

	# Right panel button + note box.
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

	# ---- Top bar ----
	_label("open-sim", 14.0, _baseline_centered(22.5, 15), 15, C_ACCENT)
	var no_project_x: float = maxf(84.0, 14.0 + _text_w("open-sim", 15) + 8.0)
	_label("no project", no_project_x, _baseline_centered(22.0, 11), 11, C_MUTED)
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

	# ---- Right Project panel ----
	_label("Project", 976.0, 76.0, 16, C_TEXT)
	_label("no project open", 976.0, 96.0, 12, C_MUTED)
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
