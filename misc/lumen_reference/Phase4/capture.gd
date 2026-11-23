extends Node3D

const READBACK = preload("res://readback.gd")

var suite: Dictionary
var config: Dictionary
var scenario: Dictionary
var output_dir := ""
var camera := Camera3D.new()
var env := Environment.new()
var objects := {}
var lamps := {}
var readback := READBACK.new()


func vector(values: Array) -> Vector3:
	return Vector3(values[0], values[1], values[2])


func srgb(values: Array) -> Color:
	return Color(values[0], values[1], values[2]).linear_to_srgb()


func make_material(m: Dictionary) -> StandardMaterial3D:
	var mat := StandardMaterial3D.new()
	mat.albedo_color = srgb(m.color)
	mat.roughness = m.roughness
	mat.metallic = m.metallic
	var peak: float = m.emission.max()
	if peak > 0:
		mat.emission_enabled = true
		mat.emission = srgb([m.emission[0] / peak, m.emission[1] / peak, m.emission[2] / peak])
		mat.emission_intensity = peak
	if m.model in ["glass", "water"]:
		mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
		var tint := mat.albedo_color
		tint.a = 0.18 if m.model == "glass" else 0.72
		mat.albedo_color = tint
	return mat


func add_box(pos: Vector3, size: Vector3, mat: Material, rot_deg: Vector3 = Vector3.ZERO) -> MeshInstance3D:
	var mi := MeshInstance3D.new()
	var box := BoxMesh.new()
	box.size = size
	mi.mesh = box
	mi.material_override = mat
	mi.position = pos
	mi.rotation_degrees = rot_deg
	add_child(mi)
	return mi


func set_up() -> void:
	env.background_mode = Environment.BG_COLOR
	env.background_color = Color.BLACK
	env.ambient_light_source = Environment.AMBIENT_SOURCE_DISABLED
	env.reflected_light_source = Environment.REFLECTION_SOURCE_DISABLED
	env.sdfgi_enabled = false
	env.ssr_enabled = false

	env.lumen_gi_enabled = bool(config.get("lumen_gi_enabled", true))
	env.lumen_reflection_enabled = bool(config.get("lumen_reflection_enabled", true))
	env.lumen_tracing_mode = int(config.get("lumen_tracing_mode", Environment.LUMEN_TRACING_HARDWARE))
	env.lumen_quality = int(config.get("lumen_quality", Environment.LUMEN_QUALITY_HIGH))
	env.lumen_screen_traces_enabled = bool(config.get("lumen_screen_traces_enabled", false))
	env.lumen_reflection_lighting_mode = int(config.get("lumen_reflection_lighting_mode", Environment.LUMEN_LIGHTING_SURFACE_CACHE))
	env.lumen_reflection_max_bounces = int(config.get("lumen_reflection_max_bounces", 1))
	env.lumen_refraction_max_bounces = int(config.get("lumen_refraction_max_bounces", 0))

	if config.get("baked_ambient", false):
		env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
		env.ambient_light_color = Color(0.15, 0.18, 0.22).linear_to_srgb()
		env.ambient_light_energy = 1.0

	var world := WorldEnvironment.new()
	world.environment = env
	var compositor := Compositor.new()
	readback.effect_callback_type = CompositorEffect.EFFECT_CALLBACK_TYPE_POST_TRANSPARENT
	readback.requested = config.get("textures", [])
	compositor.compositor_effects = [readback]
	world.compositor = compositor
	add_child(world)

	add_child(camera)
	camera.fov = suite.settings.vertical_fov_deg
	camera.keep_aspect = Camera3D.KEEP_HEIGHT
	camera.near = 0.05
	camera.far = 2000.0
	camera.current = true

	var mode: String = config.get("mode", "reflection_steps")
	if mode == "double_mirror":
		# Camera looks straight at rear mirror (z=-3, normal +Z).
		# Angled side mirror at (-0.1, 1.5, 1.5) angled 45 deg around Y reflects +Z rays toward +X (right)!
		# Bright cyan emitter at (+3.5, 1.5, 1.5) is ONLY visible via 2nd bounce (rear mirror -> side mirror -> emitter)!
		var mirror_mat := make_material(suite.materials["mirror"])
		var emit_mat := StandardMaterial3D.new()
		emit_mat.albedo_color = Color(0.1, 0.9, 1.0)
		emit_mat.emission_enabled = true
		emit_mat.emission = Color(0.1, 0.9, 1.0)
		emit_mat.emission_intensity = 14.0
		var dark_mat := make_material(suite.materials["dark"])

		add_box(Vector3(0, -0.1, 0), Vector3(12, 0.2, 12), dark_mat)
		# Primary mirror directly in front of camera.
		add_box(Vector3(0, 1.5, -3.0), Vector3(4.5, 2.8, 0.1), mirror_mat)
		# Secondary mirror behind camera, tilted -45 deg around Y so +Z rays from primary mirror bounce cleanly to +X!
		add_box(Vector3(0, 1.5, 3.0), Vector3(4.5, 2.8, 0.1), mirror_mat, Vector3(0, -45, 0))
		# Emitter to the right (+X) behind the camera, hidden behind a dark baffle so primary mirror cannot see it directly.
		add_box(Vector3(4.2, 1.5, 3.0), Vector3(0.2, 2.8, 3.2), emit_mat)
		camera.position = Vector3(0.0, 1.5, 0.6)
		camera.look_at(Vector3(0.0, 1.5, -3.0), Vector3.UP)
		return

	if mode == "glass_refraction":
		# Mirror in front of camera (z=-3) looks back (+Z) through two tilted glass panes toward an offscreen bright emitter (z=+5)!
		var mirror_mat := make_material(suite.materials["mirror"])
		var glass_mat := make_material(suite.materials["glass"])
		var emit_mat := StandardMaterial3D.new()
		emit_mat.albedo_color = Color(1.0, 0.4, 0.1)
		emit_mat.emission_enabled = true
		emit_mat.emission = Color(1.0, 0.4, 0.1)
		emit_mat.emission_intensity = 15.0
		var dark_mat := make_material(suite.materials["dark"])

		add_box(Vector3(0, -0.1, 0), Vector3(12, 0.2, 14), dark_mat)
		add_box(Vector3(0, 1.5, -3.0), Vector3(4.5, 2.8, 0.1), mirror_mat)
		# Offscreen bright target behind camera.
		add_box(Vector3(0, 1.5, 5.2), Vector3(3.0, 2.4, 0.2), emit_mat)
		if config.get("include_glass", true):
			add_box(Vector3(0, 1.5, 1.8), Vector3(3.6, 2.6, 0.08), glass_mat, Vector3(0, 18, 0))
			add_box(Vector3(0, 1.5, 3.2), Vector3(3.6, 2.6, 0.08), glass_mat, Vector3(0, -18, 0))
		camera.position = Vector3(0.0, 1.5, 0.3)
		camera.look_at(Vector3(0.0, 1.5, -3.0), Vector3.UP)
		return

	# Default: Phase 1 reflection_steps scene!
	camera.position = vector(scenario.camera.position)
	camera.look_at(vector(scenario.camera.target), Vector3.UP)
	for object: Dictionary in scenario.objects:
		var node := MeshInstance3D.new()
		if object.shape == "box":
			var box := BoxMesh.new()
			box.size = vector(object.size)
			node.mesh = box
		else:
			var sphere := SphereMesh.new()
			sphere.radius = 0.5
			sphere.height = 1.0
			sphere.radial_segments = 32
			sphere.rings = 16
			node.mesh = sphere
			node.scale = vector(object.size)
		node.material_override = make_material(suite.materials[object.material])
		node.position = vector(object.position)
		add_child(node)
		objects[object.id] = node

	for source: Dictionary in scenario.lights:
		var omni := OmniLight3D.new()
		omni.omni_range = 30.0
		omni.omni_attenuation = 2.0
		omni.shadow_enabled = true
		omni.light_color = srgb(source.color)
		omni.light_bake_mode = Light3D.BAKE_DYNAMIC
		add_child(omni)
		omni.position = vector(source.position)
		omni.set_param(Light3D.PARAM_INTENSITY, float(source.intensity))
		lamps[source.id] = omni


func apply_keys(frame: int) -> void:
	if config.get("mode", "reflection_steps") != "reflection_steps":
		return
	for key: Dictionary in scenario.keyframes:
		if int(key.frame) != frame:
			continue
		if key.has("camera"):
			camera.position = vector(key.camera.position)
			camera.look_at(vector(key.camera.target), Vector3.UP)
		for id in key.get("objects", {}):
			var state: Dictionary = key.objects[id]
			if state.has("position"):
				objects[id].position = vector(state.position)


func _ready() -> void:
	var args := OS.get_cmdline_user_args()
	suite = JSON.parse_string(FileAccess.get_file_as_string(args[0]))
	config = JSON.parse_string(FileAccess.get_file_as_string(args[1]))
	output_dir = args[2]
	for item: Dictionary in suite.scenes:
		if item.id == "reflection_steps":
			scenario = item
	seed(int(suite.settings.seed))
	set_up()

	var warmup: int = int(config.get("warmup_frames", 24))
	var captures: Array = config.get("capture_frames", [0, 1, 32])
	var capture_set := {}
	var last_frame := 0
	for f in captures:
		capture_set[int(f)] = true
		last_frame = maxi(last_frame, int(f))

	var frame_records := {}
	for frame in range(-warmup, last_frame + 1):
		await get_tree().process_frame
		apply_keys(frame)
		if capture_set.has(frame):
			var tag := "f%03d" % frame
			var targets := {"final": output_dir.path_join(tag + "_final.raw")}
			for entry in readback.requested:
				targets[entry[0]] = output_dir.path_join(tag + "_" + entry[0] + ".raw")
			readback.completed = {}
			readback.destinations = targets
		await RenderingServer.frame_post_draw
		if not readback.error.is_empty():
			push_error("Readback error: " + readback.error)
			get_tree().quit(4)
			return
		if capture_set.has(frame):
			frame_records["f%03d" % frame] = readback.completed.duplicate(true)

	readback.release()
	var meta := {
		"adapter": RenderingServer.get_video_adapter_name(),
		"driver": RenderingServer.get_current_rendering_driver_name(),
		"method": RenderingServer.get_current_rendering_method(),
		"frames": frame_records,
	}
	var out := FileAccess.open(output_dir.path_join("run.json"), FileAccess.WRITE)
	out.store_string(JSON.stringify(meta, "\t"))
	out.close()
	get_tree().quit(0)
