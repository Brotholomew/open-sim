extends Node
## Agent CLI: handles arguments after `--`, processed left to right, then quits.
##   run <script.json> | dump <out.json> | shot <out.png> |
##   save <path> | load <path> | seed <n>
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
