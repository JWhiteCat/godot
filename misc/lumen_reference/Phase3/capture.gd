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
var skeleton: Skeleton3D = null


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
			mat.clearcoat = 1.0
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


func make_skinned_wall() -> MeshInstance3D:
	skeleton = Skeleton3D.new()
	skeleton.add_bone("root")
	skeleton.set_bone_rest(0, Transform3D.IDENTITY)
	add_child(skeleton)

	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)
	var hw := 1.4
	var hh := 1.4
	var pts := [
		Vector3(-hw, -hh, 0.0), Vector3(hw, -hh, 0.0), Vector3(hw, hh, 0.0),
		Vector3(-hw, -hh, 0.0), Vector3(hw, hh, 0.0), Vector3(-hw, hh, 0.0),
	]
	for p in pts:
		st.set_normal(Vector3(0, 0, 1))
		st.set_bones(PackedInt32Array([0, 0, 0, 0]))
		st.set_weights(PackedFloat32Array([1.0, 0.0, 0.0, 0.0]))
		st.add_vertex(p)
	var mesh := st.commit()

	var mi := MeshInstance3D.new()
	mi.mesh = mesh
	var mat := StandardMaterial3D.new()
	mat.albedo_color = Color(0.05, 0.05, 0.05)
	mat.roughness = 0.9
	mat.cull_mode = BaseMaterial3D.CULL_DISABLED
	mi.material_override = mat
	mi.position = Vector3(0.0, 1.5, -1.6)
	skeleton.add_child(mi)
	mi.skeleton = NodePath("..")
	return mi


func set_up() -> void:
	env.background_mode = Environment.BG_COLOR
	env.background_color = Color.BLACK
	env.ambient_light_source = Environment.AMBIENT_SOURCE_DISABLED
	env.reflected_light_source = Environment.REFLECTION_SOURCE_DISABLED
	env.sdfgi_enabled = false
	env.ssr_enabled = false

	env.lumen_gi_enabled = bool(config.get("lumen_gi_enabled", true))
	env.lumen_reflection_enabled = bool(config.get("lumen_reflection_enabled", false))
	env.lumen_tracing_mode = int(config.get("lumen_tracing_mode", Environment.LUMEN_TRACING_HARDWARE))
	env.lumen_quality = int(config.get("lumen_quality", Environment.LUMEN_QUALITY_HIGH))
	env.lumen_gi_energy = float(config.get("lumen_gi_energy", 1.0))
	env.lumen_sky_light_enabled = bool(config.get("lumen_sky_light_enabled", true))
	env.lumen_short_range_ao_enabled = bool(config.get("lumen_short_range_ao_enabled", true))
	env.lumen_screen_traces_enabled = bool(config.get("lumen_screen_traces_enabled", true))
	env.lumen_radiosity_enabled = bool(config.get("lumen_radiosity_enabled", true))
	env.lumen_radiance_cache_enabled = bool(config.get("lumen_radiance_cache_enabled", true))

	if config.get("sky_ambient_test", false):
		env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
		env.ambient_light_color = Color(0.18, 0.25, 0.32).linear_to_srgb()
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
	pose(scenario.camera)
	camera.current = true

	if config.get("skinned_test", false):
		# Simple test room: white back wall + bright red emitter behind camera + skinned occluder in middle.
		var back := MeshInstance3D.new()
		var back_box := BoxMesh.new()
		back_box.size = Vector3(8, 4, 0.2)
		back.mesh = back_box
		back.position = Vector3(0, 1.5, -3.5)
		back.material_override = make_material(suite.materials["chalk"])
		add_child(back)

		var floor_mi := MeshInstance3D.new()
		var floor_box := BoxMesh.new()
		floor_box.size = Vector3(10, 0.2, 12)
		floor_mi.mesh = floor_box
		floor_mi.position = Vector3(0, -0.1, 0)
		floor_mi.material_override = make_material(suite.materials["floor"])
		add_child(floor_mi)

		var emit_mi := MeshInstance3D.new()
		var emit_box := BoxMesh.new()
		emit_box.size = Vector3(3.0, 2.5, 0.2)
		emit_mi.mesh = emit_box
		emit_mi.position = Vector3(0.0, 1.5, 0.5)
		emit_mi.material_override = make_material(suite.materials["emitter"])
		add_child(emit_mi)

		make_skinned_wall()
		camera.position = Vector3(0.0, 1.5, -0.2)
		camera.look_at(Vector3(0.0, 1.5, -3.5), Vector3.UP)
		return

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
		if config.get("hide_emitter", false) and object.id == "emissive_panel":
			node.visible = false
		add_child(node)
		objects[object.id] = node

	for source: Dictionary in scenario.lights:
		if config.get("disable_lights", false):
			continue
		var light: Light3D
		if source.type == "point":
			var omni := OmniLight3D.new()
			omni.omni_range = 30.0
			omni.omni_attenuation = 2.0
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
		light.set_param(Light3D.PARAM_INTENSITY, float(source.intensity))
		lamps[source.id] = light


func apply_keys(frame: int) -> void:
	if config.get("skinned_test", false):
		if frame == 16 and skeleton != null:
			# Move the bone 4.5m to the right so the deformed skinned mesh clears the emitter-to-wall path!
			skeleton.set_bone_pose_position(0, Vector3(4.5, 0.0, 0.0))
		return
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
			if lamps.has(id):
				lamps[id].set_param(Light3D.PARAM_INTENSITY, float(key.lights[id].intensity))


func _ready() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() != 3:
		push_error("Expected suite.json, config.json, and output directory")
		get_tree().quit(2)
		return
	suite = JSON.parse_string(FileAccess.get_file_as_string(args[0]))
	config = JSON.parse_string(FileAccess.get_file_as_string(args[1]))
	output_dir = args[2]
	var scene_id: String = config.get("scene", "red_wall_door")
	for item: Dictionary in suite.scenes:
		if item.id == scene_id:
			scenario = item
	if scenario.is_empty():
		push_error("Unknown scene: " + scene_id)
		get_tree().quit(2)
		return

	seed(int(suite.settings.seed))
	set_up()

	var warmup: int = int(config.get("warmup_frames", suite.settings.warmup_frames))
	var captures: Array = config.get("capture_frames", suite.settings.capture_frames)
	var capture_set := {}
	var last_frame := 0
	for f in captures:
		var fi := int(f)
		capture_set[fi] = true
		last_frame = maxi(last_frame, fi)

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
			push_error("Readback error at frame %d: %s" % [frame, readback.error])
			get_tree().quit(4)
			return
		if capture_set.has(frame):
			frame_records["f%03d" % frame] = readback.completed.duplicate(true)

	readback.release()
	var meta := {
		"scene": scene_id,
		"adapter": RenderingServer.get_video_adapter_name(),
		"driver": RenderingServer.get_current_rendering_driver_name(),
		"method": RenderingServer.get_current_rendering_method(),
		"version": Engine.get_version_info(),
		"frames": frame_records,
	}
	var out := FileAccess.open(output_dir.path_join("run.json"), FileAccess.WRITE)
	out.store_string(JSON.stringify(meta, "\t"))
	out.close()
	get_tree().quit(0)
