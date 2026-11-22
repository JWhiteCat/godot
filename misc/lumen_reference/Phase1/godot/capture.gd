extends Node3D

const READBACK = preload("res://readback.gd")

var suite: Dictionary
var scenario: Dictionary
var profile := ""
var directory := ""
var camera := Camera3D.new()
var objects := {}
var lamps := {}
var opaque := READBACK.new()
var beauty := READBACK.new()


func vector(values: Array) -> Vector3:
	return Vector3(values[0], values[1], values[2])


func srgb(values: Array) -> Color:
	return Color(values[0], values[1], values[2]).linear_to_srgb()


func material(m: Dictionary) -> StandardMaterial3D:
	var mat := StandardMaterial3D.new()
	mat.albedo_color = srgb(m.color)
	mat.roughness = m.roughness
	mat.metallic = m.metallic
	var peak: float = m.emission.max()
	if peak > 0:
		mat.emission_enabled = true
		mat.emission = srgb([m.emission[0] / peak, m.emission[1] / peak, m.emission[2] / peak])
		mat.emission_intensity = peak
	match m.model:
		"glass", "water":
			mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
			var tint := mat.albedo_color
			tint.a = 0.18 if m.model == "glass" else 0.72
			mat.albedo_color = tint
		"foliage":
			mat.cull_mode = BaseMaterial3D.CULL_DISABLED
			mat.backlight_enabled = true
			mat.backlight = mat.albedo_color
		"clearcoat":
			mat.clearcoat_enabled = true
			mat.clearcoat = 1
			mat.clearcoat_roughness = 0.1
		"anisotropic":
			mat.anisotropy_enabled = true
			mat.anisotropy = 0.7
		"skin":
			mat.subsurf_scatter_enabled = true
			mat.subsurf_scatter_strength = 0.5
			mat.subsurf_scatter_skin_mode = true
	return mat


func pose(p: Dictionary) -> void:
	camera.position = vector(p.position)
	camera.look_at(vector(p.target), Vector3.UP)


func light_intensity(light: Light3D, intensity: float) -> void:
	light.set_param(Light3D.PARAM_INTENSITY, 0.0 if profile == "unlit" else intensity)


func set_up() -> void:
	var full := profile == "full"
	var environment := Environment.new()
	environment.background_mode = Environment.BG_COLOR
	environment.background_color = Color.BLACK
	environment.ambient_light_source = Environment.AMBIENT_SOURCE_DISABLED
	environment.reflected_light_source = Environment.REFLECTION_SOURCE_DISABLED
	environment.sdfgi_enabled = full
	environment.sdfgi_read_sky_light = false
	environment.sdfgi_min_cell_size = 0.2
	environment.ssr_enabled = full
	environment.volumetric_fog_enabled = full and scenario.id == "glass_water_fog"
	environment.volumetric_fog_density = 0.02
	var world := WorldEnvironment.new()
	world.environment = environment
	var compositor := Compositor.new()
	opaque.effect_callback_type = CompositorEffect.EFFECT_CALLBACK_TYPE_POST_OPAQUE
	opaque.needs_separate_specular = true
	opaque.needs_normal_roughness = true
	opaque.layers = 5 if full else 2
	beauty.effect_callback_type = CompositorEffect.EFFECT_CALLBACK_TYPE_POST_TRANSPARENT
	beauty.layers = 1
	compositor.compositor_effects = [opaque, beauty]
	world.compositor = compositor
	add_child(world)
	add_child(camera)
	camera.fov = suite.settings.vertical_fov_deg
	camera.keep_aspect = Camera3D.KEEP_HEIGHT
	camera.near = 0.05
	camera.far = 2000
	opaque.clip_planes = Vector2(camera.near, camera.far)
	beauty.clip_planes = opaque.clip_planes
	pose(scenario.camera)
	camera.current = true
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
		node.material_override = material(suite.materials[object.material])
		node.position = vector(object.position)
		node.gi_mode = GeometryInstance3D.GI_MODE_STATIC
		add_child(node)
		objects[object.id] = node
	for source: Dictionary in scenario.lights:
		var light: Light3D
		if source.type == "point":
			var omni := OmniLight3D.new()
			omni.omni_range = 30
			omni.omni_attenuation = 2
			light = omni
		else:
			light = DirectionalLight3D.new()
		light.shadow_enabled = true
		light.light_color = srgb(source.color)
		light.light_bake_mode = Light3D.BAKE_DYNAMIC
		add_child(light)
		light.position = vector(source.position)
		if source.type == "directional":
			light.look_at(vector(source.target), Vector3.UP)
		light_intensity(light, source.intensity)
		lamps[source.id] = light


func apply_keys(frame: int) -> void:
	for key: Dictionary in scenario.keyframes:
		if int(key.frame) != frame:
			continue
		if key.has("camera"):
			pose(key.camera)
		for id in key.get("objects", {}):
			var state: Dictionary = key.objects[id]
			var object: MeshInstance3D = objects[id]
			if state.has("position"):
				object.position = vector(state.position)
			if state.has("visible"):
				object.visible = state.visible
		for id in key.get("lights", {}):
			light_intensity(lamps[id], key.lights[id].intensity)


func _ready() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() != 4:
		push_error("Expected suite, scene id, full/control/unlit profile and output directory")
		get_tree().quit(2)
		return
	suite = JSON.parse_string(FileAccess.get_file_as_string(args[0]))
	for item: Dictionary in suite.scenes:
		if item.id == args[1]:
			scenario = item
	profile = args[2]
	directory = args[3]
	if scenario.is_empty() or profile not in ["full", "control", "unlit"]:
		get_tree().quit(2)
		return
	seed(int(suite.settings.seed))
	var adapter := RenderingServer.get_video_adapter_name()
	var driver := RenderingServer.get_current_rendering_driver_name()
	var method := RenderingServer.get_current_rendering_method()
	var size := get_viewport().get_window().size
	if driver != "vulkan" or method != "forward_plus" or size != Vector2i(suite.settings.width, suite.settings.height):
		push_error("Incorrect driver, method or output size: %s %s %s" % [driver, method, size])
		get_tree().quit(3)
		return
	set_up()
	var captures := PackedInt32Array(suite.settings.capture_frames)
	var first_frame := -int(suite.settings.warmup_frames)
	var last_frame := captures[captures.size() - 1]
	var recorded := 0
	for frame in range(first_frame, last_frame + 1):
		await get_tree().process_frame
		apply_keys(frame)
		if frame in captures:
			var prefix := directory.path_join("f%03d" % frame)
			opaque.output_file = prefix + "-opaque.f32"
			if profile == "full":
				beauty.output_file = prefix + "-final.f32"
		await RenderingServer.frame_post_draw
		if not opaque.failure.is_empty() or not beauty.failure.is_empty() or not opaque.output_file.is_empty() or not beauty.output_file.is_empty():
			push_error("Capture failed at frame %d: %s %s" % [frame, opaque.failure, beauty.failure])
			get_tree().quit(4)
			return
		if frame in captures:
			recorded += 1
	if recorded != captures.size():
		push_error("Rendered %d of %d requested frames" % [recorded, captures.size()])
		get_tree().quit(4)
		return
	opaque.release()
	beauty.release()
	var metadata := {"scene": scenario.id, "profile": profile, "adapter": adapter, "driver": driver,
		"method": method, "version": Engine.get_version_info(), "width": size.x, "height": size.y,
		"capture_frames": captures, "warmup_frames": -first_frame, "fps": suite.settings.fps,
		"seed": suite.settings.seed, "clip_metres": [camera.near, camera.far]}
	var out := FileAccess.open(directory.path_join("run.json"), FileAccess.WRITE)
	out.store_string(JSON.stringify(metadata, "\t"))
	out.close()
	get_tree().quit()
