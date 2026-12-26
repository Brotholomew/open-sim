extends Node3D
## The 3D map: one 64x64 tile ground rendered as a single MultiMeshInstance3D
## (4096 instances, per-instance colour for a faint checkerboard grid) plus an
## orbit Camera3D whose transform is recomputed from sim-core camera state every
## frame. The rig never stores camera numbers of its own.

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

var _multimesh: MultiMesh = null
var _camera: Camera3D = null


func _ready() -> void:
	_build_ground()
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
