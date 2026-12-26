extends Node
## Main scene root. Builds the 3D map SubViewport, the custom-drawn chrome and
## the agent CLI node in code, then pushes sim-core camera state and the cached
## canonical dump to the world (rebuilding the batched road/block mesh only
## when roads, blocks or the selection change) and sim-core view state to the
## chrome every frame.

const WorldScript = preload("res://scripts/world.gd")
const ChromeScript = preload("res://scripts/chrome.gd")
const AgentCliScript = preload("res://scripts/agent_cli.gd")

var _world = null
var _chrome = null
var _last_geom_key: String = ""


func _ready() -> void:
	var win = get_window()
	if win != null:
		win.min_size = Vector2i(1280, 720)
	var container := SubViewportContainer.new()
	container.name = "MapContainer"
	container.position = Vector2(56.0, 44.0)
	container.size = Vector2(904.0, 568.0)
	container.stretch = true
	container.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(container)

	var sv := SubViewport.new()
	sv.name = "MapViewport"
	sv.own_world_3d = true
	sv.size = Vector2i(904, 568)
	sv.render_target_update_mode = SubViewport.UPDATE_ALWAYS
	sv.handle_input_locally = false
	sv.gui_disable_input = true
	container.add_child(sv)

	_world = WorldScript.new()
	_world.name = "World"
	sv.add_child(_world)
	Dispatcher.set_world(_world)

	_chrome = ChromeScript.new()
	_chrome.name = "Chrome"
	_chrome.position = Vector2.ZERO
	_chrome.size = Vector2(1280.0, 720.0)
	_chrome.mouse_filter = Control.MOUSE_FILTER_STOP
	_chrome.world = _world
	add_child(_chrome)

	Dispatcher.set_instance_count(_world.instance_count())

	var cli = AgentCliScript.new()
	cli.name = "AgentCli"
	add_child(cli)


func _process(_delta: float) -> void:
	var v: Dictionary = Dispatcher.view()
	var cam: Dictionary = {}
	var cam_val = v.get("camera", null)
	if typeof(cam_val) == TYPE_DICTIONARY:
		cam = cam_val
	# Cached canonical dump: recomputed by the Dispatcher only when a command
	# (or new_world / render.measure) changed the state.
	var dump_now: Dictionary = Dispatcher.cached_dump()
	if _world != null:
		_world.apply_camera(cam)
		Dispatcher.set_instance_count(_world.instance_count())
		# Rebuild the batched road/block mesh only when roads, blocks or the
		# selection changed (camera / timeline commands also change the dump).
		var geom_key: String = JSON.stringify([
			dump_now.get("roads", null),
			dump_now.get("blocks", null),
			dump_now.get("selection", null),
		])
		if geom_key != _last_geom_key:
			_last_geom_key = geom_key
			_world.rebuild_from_dump(dump_now)
	if _chrome != null:
		_chrome.view = v
		_chrome.dump = dump_now
		_chrome.queue_redraw()
