extends Node3D
## The 3D map: one 64x64 tile ground rendered as a single MultiMeshInstance3D
## (4096 instances, per-instance colour for a faint checkerboard grid), ONE
## batched road/block layer (a single vertex-coloured ArrayMesh = at most 1
## draw call; its mesh is null while there are no roads and no blocks) and an
## orbit Camera3D whose transform is recomputed from sim-core camera state every
## frame. The rig never stores camera numbers of its own.
##
## The road/block layer is built only from the canonical dump (roads, blocks,
## selection). `rebuild_from_dump()` is the single rebuild path used both by
## the shell (on every dump change) and by `bench.rebuild`.

const TILE_GRID: int = 64
const TILE_SIZE: float = 50.0
const HALF_EXTENT: float = 1600.0
const INSTANCE_TOTAL: int = TILE_GRID * TILE_GRID
# #1B2A22 map ground, used as material albedo (converted by the renderer to the
# active colour space). Instance colours are near-white multipliers so the
# subtle 0.94/1.0 checkerboard stays faint in both linear and sRGB pipelines.
const GROUND_COLOR: Color = Color(0.105882, 0.164706, 0.133333, 1.0)
const TILE_SHADE: Color = Color(0.94, 0.94, 0.94, 1.0)
const TILE_LIGHT: Color = Color(1.0, 1.0, 1.0, 1.0)

# --- Road / block layer palette (vertex colours, one unshaded material) -----
const C_BLOCK_FILL: Color = Color(0.184314, 0.419608, 0.309804, 1.0)    # #2F6B4F
const C_BLOCK_OUTLINE: Color = Color(0.984314, 0.705882, 0.329412, 1.0) # #FBB454 accent
const C_ASPHALT: Color = Color(0.227451, 0.254902, 0.286275, 1.0)       # #3A4149
const C_MATERIALS: Dictionary = {
	"asphalt": Color(0.227451, 0.254902, 0.286275, 1.0),  # #3A4149
	"concrete": Color(0.556863, 0.580392, 0.603922, 1.0), # #8E949A
	"cobble": Color(0.478431, 0.431373, 0.384314, 1.0),   # #7A6E62
	"gravel": Color(0.603922, 0.541176, 0.415686, 1.0),   # #9A8A6A
}
const C_SIDEWALK: Color = Color(0.721569, 0.752941, 0.780392, 1.0)      # #B8C0C7
const C_RESERVE: Color = Color(0.254902, 0.341176, 0.317647, 1.0)       # #415751
const C_LANE_DASH: Color = Color(0.913725, 0.913725, 0.878431, 1.0)     # #E9E9E0
const C_TREE: Color = Color(0.345098, 0.784314, 0.572549, 1.0)          # #58C892
const C_ROAD_EDGE: Color = Color(0.541176, 0.607843, 0.658824, 1.0)     # #8A9BA8
const C_SELECTED: Color = Color(0.298039, 0.603922, 1.0, 1.0)           # #4C9AFF

const LANE_WIDTHS: Dictionary = {
	"car": 3.25,
	"transit": 3.5,
	"bike": 1.8,
	"pedestrian": 2.0,
	"mixed": 4.0,
}
# Arc discretisation: chord sagitta <= 0.05 m (same rule as sim-core).
const CURVE_SAGITTA: float = 0.05
# Mitred joins: clamp the mitre at cos(half angle) < 0.2 (~22.6 deg turn).
const MITRE_MIN_COS: float = 0.2
const BLOCK_OUTLINE_M: float = 1.2
const ROAD_EDGE_M: float = 0.7
const SELECTED_EDGE_M: float = 2.0
const DASH_LEN_M: float = 3.0
const DASH_GAP_M: float = 3.0
const CENTRE_DASH_M: float = 0.3
const LANE_DASH_M: float = 0.25
const TREE_DOT_M: float = 2.2
# Painter's-order heights (the layer material disables depth testing so the
# order in which bands are emitted decides what covers what - no z-fighting).
const Y_BLOCK: float = 0.0
const Y_BODY: float = 0.02
const Y_SIDEWALK: float = 0.03
const Y_RESERVE: float = 0.04
const Y_MARKING: float = 0.05
const Y_EDGE: float = 0.06
const Y_SELECTED: float = 0.08
const Y_BLOCK_OUTLINE: float = 0.09
const Y_TREE: float = 0.10

var _multimesh: MultiMesh = null
var _camera: Camera3D = null
var _roads_mi: MeshInstance3D = null
var _road_mat: StandardMaterial3D = null
# Per-rebuild vertex / colour accumulation buffers (non-indexed triangles).
var _bv: PackedVector3Array = PackedVector3Array()
var _bc: PackedColorArray = PackedColorArray()


func _ready() -> void:
	_build_ground()
	_build_road_layers()
	_build_camera()


func _build_ground() -> void:
	var plane := PlaneMesh.new()
	plane.size = Vector2(TILE_SIZE, TILE_SIZE)

	var mat := StandardMaterial3D.new()
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mat.albedo_color = GROUND_COLOR
	mat.vertex_color_use_as_albedo = true
	mat.cull_mode = BaseMaterial3D.CULL_DISABLED
	plane.material = mat

	var mm := MultiMesh.new()
	mm.transform_format = MultiMesh.TRANSFORM_3D
	mm.use_colors = true
	mm.mesh = plane
	mm.instance_count = INSTANCE_TOTAL
	for iz in range(TILE_GRID):
		for ix in range(TILE_GRID):
			var idx: int = iz * TILE_GRID + ix
			var px: float = -HALF_EXTENT + TILE_SIZE * 0.5 + float(ix) * TILE_SIZE
			var pz: float = -HALF_EXTENT + TILE_SIZE * 0.5 + float(iz) * TILE_SIZE
			mm.set_instance_transform(idx, Transform3D(Basis.IDENTITY, Vector3(px, 0.0, pz)))
			if (ix + iz) % 2 == 0:
				mm.set_instance_color(idx, TILE_SHADE)
			else:
				mm.set_instance_color(idx, TILE_LIGHT)
	_multimesh = mm

	var mmi := MultiMeshInstance3D.new()
	mmi.name = "Ground"
	mmi.multimesh = mm
	add_child(mmi)


func _build_road_layers() -> void:
	if _roads_mi != null:
		return
	_road_mat = StandardMaterial3D.new()
	_road_mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	_road_mat.albedo_color = Color(1.0, 1.0, 1.0, 1.0)
	_road_mat.vertex_color_use_as_albedo = true
	_road_mat.cull_mode = BaseMaterial3D.CULL_DISABLED
	# Layering is painter's order (see Y_* constants): the layer is drawn in
	# the transparent pass (after the opaque ground) with depth testing off, so
	# it always paints over the ground and later bands cover earlier ones.
	_road_mat.no_depth_test = true
	_road_mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	_roads_mi = MeshInstance3D.new()
	_roads_mi.name = "RoadMesh"
	_roads_mi.mesh = null
	_roads_mi.material_override = _road_mat
	add_child(_roads_mi)


func _build_camera() -> void:
	_camera = Camera3D.new()
	_camera.name = "OrbitCamera"
	_camera.fov = 60.0
	_camera.near = 0.5
	_camera.far = 10000.0
	add_child(_camera)
	_camera.current = true
	apply_camera({
		"target_x": 0.0,
		"target_z": 0.0,
		"distance": 240.0,
		"yaw": 35.0,
		"pitch": 55.0,
	})


func instance_count() -> int:
	if _multimesh == null:
		return INSTANCE_TOTAL
	return _multimesh.instance_count


func apply_camera(cam: Dictionary) -> void:
	if _camera == null:
		return
	var target_x: float = float(cam.get("target_x", 0.0))
	var target_z: float = float(cam.get("target_z", 0.0))
	var distance: float = float(cam.get("distance", 240.0))
	var yaw: float = float(cam.get("yaw", 35.0))
	var pitch: float = float(cam.get("pitch", 55.0))
	var target := Vector3(target_x, 0.0, target_z)
	var yaw_r: float = deg_to_rad(yaw)
	var pitch_r: float = deg_to_rad(pitch)
	var offset := Vector3(
		distance * cos(pitch_r) * sin(yaw_r),
		distance * sin(pitch_r),
		distance * cos(pitch_r) * cos(yaw_r)
	)
	var pos: Vector3 = target + offset
	_camera.look_at_from_position(pos, target, Vector3.UP)


# ===========================================================================
# Screen <-> ground helpers (map-local SubViewport pixels, 904x568)
# ===========================================================================

## Cast the orbit camera's ray through a pixel of the map viewport and
## intersect the y = 0 ground plane. Returns (x, z) in metres, or
## Vector2(INF, INF) when the ray does not hit the ground.
func screen_to_ground(local_pos: Vector2) -> Vector2:
	if _camera == null:
		return Vector2(INF, INF)
	var origin: Vector3 = _camera.project_ray_origin(local_pos)
	var dir: Vector3 = _camera.project_ray_normal(local_pos)
	if absf(dir.y) < 1e-9:
		return Vector2(INF, INF)
	var t: float = -origin.y / dir.y
	if not is_finite(t) or t <= 0.0:
		return Vector2(INF, INF)
	var hit: Vector3 = origin + dir * t
	return Vector2(hit.x, hit.z)


## Project a ground point (x, z) in metres to map-local viewport pixels.
## Returns Vector2(INF, INF) when the point is behind the camera.
func ground_to_screen(ground: Vector2) -> Vector2:
	if _camera == null:
		return Vector2(INF, INF)
	var wp := Vector3(ground.x, 0.0, ground.y)
	if _camera.is_position_behind(wp):
		return Vector2(INF, INF)
	var sp: Vector2 = _camera.unproject_position(wp)
	if not (is_finite(sp.x) and is_finite(sp.y)):
		return Vector2(INF, INF)
	return sp


# ===========================================================================
# Road / block mesh rebuild
# ===========================================================================

## Rebuild the single batched road/block mesh from a canonical dump.
## Empty roads + empty blocks -> mesh is null (nothing drawn, 0 draw calls).
func rebuild_from_dump(dump: Dictionary) -> void:
	_build_road_layers()
	var mesh: ArrayMesh = _build_road_mesh(dump)
	if _roads_mi != null:
		_roads_mi.mesh = mesh


func _build_road_mesh(dump: Dictionary) -> ArrayMesh:
	_bv = PackedVector3Array()
	_bc = PackedColorArray()
	var selected_id: String = _selected_road_id(dump)
	var blocks: Array = _array_or_empty(dump.get("blocks", null))
	var roads: Array = _array_or_empty(dump.get("roads", null))
	# Painter's order: block fills -> road bands/markings/edges/trees -> block
	# outlines (visible over the road stroke edge) -> selected road outline
	# (on top of the block outline where they coincide).
	for b in blocks:
		if typeof(b) == TYPE_DICTIONARY:
			_emit_block(b)
	for r in roads:
		if typeof(r) == TYPE_DICTIONARY:
			_emit_road(r)
	for b in blocks:
		if typeof(b) == TYPE_DICTIONARY:
			_emit_block_outline(b)
	if selected_id != "":
		for r in roads:
			if typeof(r) == TYPE_DICTIONARY:
				var road: Dictionary = r
				if str(road.get("id", "")) == selected_id:
					_emit_road_selected(road)
	if _bv.is_empty():
		return null
	var arrays: Array = []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = _bv
	arrays[Mesh.ARRAY_COLOR] = _bc
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	return mesh


func _selected_road_id(dump: Dictionary) -> String:
	var sel = dump.get("selection", null)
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


# --- Blocks -----------------------------------------------------------------

func _emit_block(block: Dictionary) -> void:
	var ring: PackedVector2Array = _ring_from(block.get("polygon", null))
	if ring.size() < 3:
		return
	# Blocks are CCW; normalise anyway, then ear-clip with Godot's triangulator
	# (convex fan fallback if the triangulator rejects the ring).
	if _signed_area(ring) < 0.0:
		ring.reverse()
	var tris: PackedInt32Array = Geometry2D.triangulate_polygon(ring)
	if tris.is_empty():
		tris = _fan_triangulate(ring)
	for i in range(0, tris.size() - 2, 3):
		var ia: int = tris[i]
		var ib: int = tris[i + 1]
		var ic: int = tris[i + 2]
		if ia < 0 or ib < 0 or ic < 0 or ia >= ring.size() or ib >= ring.size() or ic >= ring.size():
			continue
		_emit_tri_xz(ring[ia], ring[ib], ring[ic], Y_BLOCK, C_BLOCK_FILL)
	# Holes are not cut: every block hole is a road-stroke region inside the
	# face and the road right-of-way bands are painted over the block fill.


func _emit_block_outline(block: Dictionary) -> void:
	var ring: PackedVector2Array = _ring_from(block.get("polygon", null))
	if ring.size() >= 3:
		_emit_closed_band(ring, BLOCK_OUTLINE_M, Y_BLOCK_OUTLINE, C_BLOCK_OUTLINE)
	var holes: Array = _array_or_empty(block.get("holes", null))
	for h in holes:
		var hr: PackedVector2Array = _ring_from(h)
		if hr.size() >= 3:
			_emit_closed_band(hr, BLOCK_OUTLINE_M, Y_BLOCK_OUTLINE, C_BLOCK_OUTLINE)


func _ring_from(val) -> PackedVector2Array:
	var out := PackedVector2Array()
	if typeof(val) != TYPE_ARRAY:
		return out
	for p in (val as Array):
		out.append(_vec2(p))
	return _dedupe(out, true)


func _fan_triangulate(ring: PackedVector2Array) -> PackedInt32Array:
	var tris := PackedInt32Array()
	for i in range(1, ring.size() - 1):
		tris.append(0)
		tris.append(i)
		tris.append(i + 1)
	return tris


func _signed_area(ring: PackedVector2Array) -> float:
	var n: int = ring.size()
	if n < 3:
		return 0.0
	var acc: float = 0.0
	for i in range(n):
		var a: Vector2 = ring[i]
		var b: Vector2 = ring[(i + 1) % n]
		acc += a.x * b.y - b.x * a.y
	return acc * 0.5


# --- Roads ------------------------------------------------------------------

func _emit_road(road: Dictionary) -> void:
	var g_val = road.get("geometry", null)
	if typeof(g_val) != TYPE_DICTIONARY:
		return
	var pts: PackedVector2Array = centreline_points(g_val)
	if pts.size() < 2:
		return
	var width_m: float = _num(road.get("width_m", 0.0))
	if width_m <= 0.0:
		width_m = 2.0
	var half: float = width_m * 0.5
	var sidewalk: float = clampf(_num(road.get("sidewalk_m", 0.0)), 0.0, half)
	var reserve: float = clampf(_num(road.get("reserve_m", 0.0)), 0.0, maxf(half - sidewalk, 0.0))
	var mat: String = str(road.get("material", "asphalt"))
	var body_col: Color = C_MATERIALS.get(mat, C_ASPHALT)
	# 1. Full right-of-way body in the material colour.
	_emit_band(pts, -half, half, Y_BODY, body_col)
	# 2. Sidewalk strips inside the reserve; reserve strips outermost.
	if sidewalk > 0.0:
		var r_in: float = -half + reserve
		var r_out: float = r_in + sidewalk
		_emit_band(pts, r_in, r_out, Y_SIDEWALK, C_SIDEWALK)
		_emit_band(pts, -r_out, -r_in, Y_SIDEWALK, C_SIDEWALK)
	if reserve > 0.0:
		_emit_band(pts, -half, -half + reserve, Y_RESERVE, C_RESERVE)
		_emit_band(pts, half - reserve, half, Y_RESERVE, C_RESERVE)
	# 3. Lane markings: centre dashes + dashed separators between lanes.
	var inner_half: float = maxf(half - sidewalk - reserve, 0.0)
	_emit_dashed(pts, 0.0, Y_MARKING, CENTRE_DASH_M, DASH_LEN_M, DASH_GAP_M, C_LANE_DASH)
	var lanes: Array = _array_or_empty(road.get("lanes", null))
	for d in _lane_boundaries(lanes, "fwd"):
		if float(d) <= inner_half + 1e-6:
			_emit_dashed(pts, float(d), Y_MARKING, LANE_DASH_M, DASH_LEN_M, DASH_GAP_M, C_LANE_DASH)
	for d in _lane_boundaries(lanes, "bwd"):
		if float(d) <= inner_half + 1e-6:
			_emit_dashed(pts, -float(d), Y_MARKING, LANE_DASH_M, DASH_LEN_M, DASH_GAP_M, C_LANE_DASH)
	# 4. Road edge outlines (grey, both edges).
	_emit_band(pts, half - ROAD_EDGE_M * 0.5, half + ROAD_EDGE_M * 0.5, Y_EDGE, C_ROAD_EDGE)
	_emit_band(pts, -half - ROAD_EDGE_M * 0.5, -half + ROAD_EDGE_M * 0.5, Y_EDGE, C_ROAD_EDGE)
	# 5. Street trees (small dots) along both sides at spacing_m.
	var trees_val = road.get("trees", null)
	if typeof(trees_val) == TYPE_DICTIONARY:
		var tr: Dictionary = trees_val
		var spacing: float = _num(tr.get("spacing_m", 8.0), 8.0)
		if bool(tr.get("enabled", false)) and spacing > 0.01:
			var tree_off: float = (half - reserve - sidewalk * 0.5) if sidewalk > 0.0 else (half + 1.0)
			_emit_trees(pts, tree_off, spacing, C_TREE)
			_emit_trees(pts, -tree_off, spacing, C_TREE)


# Wider selection-coloured outline on both edges of the selected road; emitted
# last so it stays visible where block outlines coincide with the road edge.
func _emit_road_selected(road: Dictionary) -> void:
	var g_val = road.get("geometry", null)
	if typeof(g_val) != TYPE_DICTIONARY:
		return
	var pts: PackedVector2Array = centreline_points(g_val)
	if pts.size() < 2:
		return
	var width_m: float = _num(road.get("width_m", 0.0))
	if width_m <= 0.0:
		width_m = 2.0
	var half: float = width_m * 0.5
	_emit_band(pts, half - SELECTED_EDGE_M * 0.5, half + SELECTED_EDGE_M * 0.5, Y_SELECTED, C_SELECTED)
	_emit_band(pts, -half - SELECTED_EDGE_M * 0.5, -half + SELECTED_EDGE_M * 0.5, Y_SELECTED, C_SELECTED)


# Lane separator offsets (positive metres from the centreline) for one
# direction: cumulative lane widths after every lane except the last one.
func _lane_boundaries(lanes: Array, dir: String) -> Array:
	var widths: Array = []
	for e in lanes:
		if typeof(e) != TYPE_DICTIONARY:
			continue
		var lane: Dictionary = e
		if str(lane.get("dir", "")) != dir:
			continue
		var count: int = int(_num(lane.get("count", 1), 1.0))
		if count < 1:
			count = 1
		var lw: float = float(LANE_WIDTHS.get(str(lane.get("type", "car")), 3.25))
		for _k in range(count):
			widths.append(lw)
	var out: Array = []
	var acc: float = 0.0
	for i in range(widths.size()):
		acc += float(widths[i])
		if i < widths.size() - 1:
			out.append(acc)
	return out


## Discretise a road geometry (polyline as given; arc with chord sagitta
## <= CURVE_SAGITTA) to a centreline polyline in (x, z) metres.
func centreline_points(geometry: Dictionary) -> PackedVector2Array:
	var out := PackedVector2Array()
	var kind: String = str(geometry.get("kind", ""))
	if kind == "polyline":
		var pts_val = geometry.get("points", null)
		if typeof(pts_val) != TYPE_ARRAY:
			return out
		for p in (pts_val as Array):
			out.append(_vec2(p))
		return _dedupe(out, false)
	if kind == "arc":
		var center: Vector2 = _vec2(geometry.get("center", null))
		var r: float = _num(geometry.get("radius", 0.0))
		var start_deg: float = _num(geometry.get("start_deg", 0.0))
		var sweep_deg: float = _num(geometry.get("sweep_deg", 0.0))
		if not is_finite(r) or not is_finite(sweep_deg) or r <= 0.0 or sweep_deg == 0.0:
			return out
		var seg_deg: float = 360.0
		if r > CURVE_SAGITTA:
			seg_deg = rad_to_deg(2.0 * acos(clampf(1.0 - CURVE_SAGITTA / r, -1.0, 1.0)))
		if seg_deg <= 0.0:
			seg_deg = 360.0
		var n: int = maxi(1, int(ceil(absf(sweep_deg) / seg_deg)))
		for i in range(n + 1):
			var a: float = deg_to_rad(start_deg + sweep_deg * float(i) / float(n))
			out.append(Vector2(center.x + r * cos(a), center.y + r * sin(a)))
		return out
	return out


# --- Geometry emission helpers ---------------------------------------------

func _emit_tri_xz(a: Vector2, b: Vector2, c: Vector2, y: float, col: Color) -> void:
	_bv.append(Vector3(a.x, y, a.y))
	_bv.append(Vector3(b.x, y, b.y))
	_bv.append(Vector3(c.x, y, c.y))
	_bc.append(col)
	_bc.append(col)
	_bc.append(col)


func _emit_quad_xz(a: Vector2, b: Vector2, c: Vector2, d: Vector2, y: float, col: Color) -> void:
	# Quad a-b-c-d split into two triangles (winding is irrelevant: cull off).
	_bv.append(Vector3(a.x, y, a.y))
	_bv.append(Vector3(b.x, y, b.y))
	_bv.append(Vector3(c.x, y, c.y))
	_bv.append(Vector3(a.x, y, a.y))
	_bv.append(Vector3(c.x, y, c.y))
	_bv.append(Vector3(d.x, y, d.y))
	for _k in range(6):
		_bc.append(col)


# Offset a polyline (x, z) by signed distance d (positive = left normal
# (-t.z, t.x)); interior joins are mitred and clamped by MITRE_MIN_COS.
func _offset_polyline(pts: PackedVector2Array, d: float, closed: bool = false) -> PackedVector2Array:
	var n: int = pts.size()
	var out := PackedVector2Array()
	if n == 0:
		return out
	if n == 1:
		out.append(pts[0])
		return out
	var seg_n: Array = []
	var seg_count: int = n if closed else n - 1
	for i in range(seg_count):
		var a: Vector2 = pts[i]
		var b: Vector2 = pts[(i + 1) % n]
		var t: Vector2 = b - a
		if t.length_squared() < 1e-14:
			seg_n.append(Vector2.ZERO)
		else:
			t = t.normalized()
			seg_n.append(Vector2(-t.y, t.x))
	for i in range(n):
		var m: Vector2
		if closed:
			m = _mitre(seg_n[(i + n - 1) % n], seg_n[i])
		elif i == 0:
			m = seg_n[0]
		elif i == n - 1:
			m = seg_n[n - 2]
		else:
			m = _mitre(seg_n[i - 1], seg_n[i])
		out.append(pts[i] + m * d)
	return out


func _mitre(n1: Vector2, n2: Vector2) -> Vector2:
	if n1.length_squared() < 0.25:
		return n2
	if n2.length_squared() < 0.25:
		return n1
	var s: Vector2 = n1 + n2
	var sl: float = s.length()
	if sl < 1e-6:
		return n1
	var m: Vector2 = s / sl
	var cos_half: float = m.dot(n1)
	if cos_half < MITRE_MIN_COS:
		return m * (1.0 / MITRE_MIN_COS)
	return m / cos_half


# Quad strip between two offset curves (same point count) of an open polyline.
func _emit_ribbon(left: PackedVector2Array, right: PackedVector2Array, y: float, col: Color) -> void:
	var n: int = mini(left.size(), right.size())
	for i in range(n - 1):
		_emit_quad_xz(left[i], right[i], right[i + 1], left[i + 1], y, col)


# Band between signed centreline offsets d0 and d1 (metres, open polyline).
func _emit_band(pts: PackedVector2Array, d0: float, d1: float, y: float, col: Color) -> void:
	if absf(d1 - d0) < 1e-6:
		return
	var left: PackedVector2Array = _offset_polyline(pts, d0)
	var right: PackedVector2Array = _offset_polyline(pts, d1)
	_emit_ribbon(left, right, y, col)


# Closed ribbon of constant width centred on a ring (loop joins wrap around).
func _emit_closed_band(ring: PackedVector2Array, width: float, y: float, col: Color) -> void:
	var n: int = ring.size()
	if n < 3:
		return
	var outer: PackedVector2Array = _offset_polyline(ring, width * 0.5, true)
	var inner: PackedVector2Array = _offset_polyline(ring, -width * 0.5, true)
	for i in range(n):
		var j: int = (i + 1) % n
		_emit_quad_xz(outer[i], inner[i], inner[j], outer[j], y, col)


# Dashed line of the given width along the centreline offset d.
func _emit_dashed(pts: PackedVector2Array, d: float, y: float, width: float, dash: float, gap: float, col: Color) -> void:
	var curve: PackedVector2Array = _offset_polyline(pts, d)
	if curve.size() < 2:
		return
	var period: float = dash + gap
	if period <= 1e-6:
		return
	var carry: float = 0.0
	var hw: float = width * 0.5
	for i in range(curve.size() - 1):
		var a: Vector2 = curve[i]
		var b: Vector2 = curve[i + 1]
		var seg: Vector2 = b - a
		var seg_len: float = seg.length()
		if seg_len < 1e-9:
			continue
		var dir: Vector2 = seg / seg_len
		var nrm := Vector2(-dir.y, dir.x)
		var s: float = 0.0
		while s < seg_len - 1e-9:
			var phase: float = fposmod(carry + s, period)
			var in_dash: bool = phase < dash
			var remain: float = (dash - phase) if in_dash else (period - phase)
			if remain < 1e-6:
				remain = 1e-6
			var step: float = minf(seg_len - s, remain)
			if in_dash:
				var p0: Vector2 = a + dir * s
				var p1: Vector2 = a + dir * (s + step)
				_emit_quad_xz(p0 - nrm * hw, p0 + nrm * hw, p1 + nrm * hw, p1 - nrm * hw, y, col)
			s += step
		carry = fposmod(carry + seg_len, period)


# Small tree dots along an offset curve every `spacing` metres.
func _emit_trees(pts: PackedVector2Array, d: float, spacing: float, col: Color) -> void:
	var curve: PackedVector2Array = _offset_polyline(pts, d)
	if curve.size() < 2:
		return
	var next_s: float = spacing * 0.5
	var acc: float = 0.0
	var hs: float = TREE_DOT_M * 0.5
	for i in range(curve.size() - 1):
		var a: Vector2 = curve[i]
		var b: Vector2 = curve[i + 1]
		var seg_len: float = a.distance_to(b)
		if seg_len < 1e-9:
			continue
		while next_s <= acc + seg_len:
			var t: float = (next_s - acc) / seg_len
			var c: Vector2 = a.lerp(b, t)
			_emit_quad_xz(c + Vector2(-hs, -hs), c + Vector2(hs, -hs), c + Vector2(hs, hs), c + Vector2(-hs, hs), Y_TREE, col)
			next_s += spacing
		acc += seg_len


# --- Small value helpers ----------------------------------------------------

func _num(v, fallback: float = 0.0) -> float:
	if typeof(v) == TYPE_INT or typeof(v) == TYPE_FLOAT:
		var f: float = float(v)
		if is_finite(f):
			return f
	return fallback


func _vec2(v) -> Vector2:
	if typeof(v) == TYPE_ARRAY:
		var a: Array = v
		if a.size() >= 2:
			return Vector2(_num(a[0]), _num(a[1]))
	return Vector2.ZERO


func _array_or_empty(v) -> Array:
	if typeof(v) == TYPE_ARRAY:
		return v
	return []


func _dedupe(pts: PackedVector2Array, closed: bool) -> PackedVector2Array:
	var out := PackedVector2Array()
	for p in pts:
		if out.size() > 0 and out[out.size() - 1].distance_squared_to(p) < 1e-18:
			continue
		out.append(p)
	if closed and out.size() > 1 and out[0].distance_squared_to(out[out.size() - 1]) < 1e-18:
		out.remove_at(out.size() - 1)
	return out
