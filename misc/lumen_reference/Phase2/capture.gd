extends Node3D

const Readback = preload("res://readback.gd")
const SETTING = "rendering/renderer/lumen/deferred_enabled"

var effect := Readback.new()
var camera := Camera3D.new()
var opaque: MeshInstance3D
var glass_node: MeshInstance3D
var blocker: MeshInstance3D
var remote: MeshInstance3D
var remote_mat := StandardMaterial3D.new()
var sun := DirectionalLight3D.new()
var lamp := OmniLight3D.new()
var subject_centers := {}


func material(albedo: Color, roughness: float, metallic: float = 0.0) -> StandardMaterial3D:
	var mat := StandardMaterial3D.new()
	mat.albedo_color = albedo.linear_to_srgb()
	mat.roughness = roughness
	mat.metallic = metallic
	return mat


func box(label: String, pos: Vector3, size: Vector3, mat: Material) -> MeshInstance3D:
	var node := MeshInstance3D.new()
	node.name = label
	var mesh := BoxMesh.new()
	mesh.size = size
	node.mesh = mesh
	node.material_override = mat
	node.position = pos
	add_child(node)
	subject_centers[label] = camera.unproject_position(pos + Vector3(0, 0, size.z / 2))
	return node


func setup() -> void:
	var env := Environment.new()
	env.background_mode = Environment.BG_COLOR
	env.background_color = Color.BLACK
	env.ambient_light_source = Environment.AMBIENT_SOURCE_DISABLED
	env.reflected_light_source = Environment.REFLECTION_SOURCE_DISABLED
	var world := WorldEnvironment.new()
	world.environment = env
	var compositor := Compositor.new()
	effect.effect_callback_type = CompositorEffect.EFFECT_CALLBACK_TYPE_POST_TRANSPARENT
	compositor.compositor_effects = [effect]
	world.compositor = compositor
	add_child(world)
	camera.position = Vector3(0, 0, 6)
	camera.fov = 43.0
	add_child(camera)
	camera.current = true
	var standard := material(Color(0.68, 0.20, 0.06), 0.37, 0.18)
	opaque = box("opaque", Vector3(-1.60, 0.50, 0), Vector3(1.2, 1.0, 0.55), standard)
	var emissive := material(Color(0.08, 0.11, 0.22), 0.78)
	emissive.emission_enabled = true
	emissive.emission = Color(0.10, 0.03, 0.75).linear_to_srgb()
	box("emissive", Vector3(0, 0.50, 0), Vector3(1.0, 1.0, 0.55), emissive)
	var shader := Shader.new()
	shader.code = """
shader_type spatial;
void fragment() { ALBEDO = vec3(0.1,0.75,0.05); ROUGHNESS = 0.6; }
void light() { DIFFUSE_LIGHT += vec3(0.02,0.75,0.01)*LIGHT_COLOR*ATTENUATION; }
"""
	var custom := ShaderMaterial.new()
	custom.shader = shader
	box("custom", Vector3(1.6, 0.5, 0), Vector3(1.0, 1.0, 0.55), custom)
	box("behind", Vector3(-1.60, 0.5, -0.6), Vector3(0.45, 0.50, 0.16), custom)
	box("front", Vector3(-1.91, 0.5, 0.48), Vector3(0.25, 0.50, 0.10), custom)
	box("back", Vector3(0, -0.9, -0.5), Vector3(1.5, 0.85, 0.35), material(Color(0.55,0.1,0.1),0.65))
	var glass := material(Color(0.04,0.1,0.7), 0.1)
	glass.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	glass.albedo_color.a = 0.5
	glass_node = box("glass", Vector3(0, -0.9, 0.00), Vector3(1.1, 0.7, 0.1), glass)
	var water_shader := Shader.new()
	water_shader.code = """
shader_type spatial;
uniform sampler2D scene_color : hint_screen_texture, repeat_disable, filter_nearest;
void fragment() {
	vec3 refracted = textureLod(scene_color, SCREEN_UV + 0.008 * sin(UV.yx * 13.0), 0.0).rgb;
	ALBEDO = vec3(0.015, 0.3, 0.45);
	ROUGHNESS = 0.12;
	EMISSION = refracted * 0.3;
	ALPHA = 0.75;
}
"""
	var water := ShaderMaterial.new()
	water.shader = water_shader
	box("water", Vector3(-1.6, -0.9, 0), Vector3(1, 0.7, 0.1), water)
	var strand_shader := Shader.new()
	strand_shader.code = """
shader_type spatial;
void fragment() {
	ALBEDO = vec3(0.5, 0.22, 0.03);
	ROUGHNESS = 0.5;
	ANISOTROPY = 0.8;
	ANISOTROPY_FLOW = vec2(0.0, 1.0);
	ALPHA = smoothstep(0.04, 0.16, abs(cos(UV.x * 18.849556)));
	ALPHA_SCISSOR_THRESHOLD = 0.5;
}
"""
	var hair := ShaderMaterial.new()
	hair.shader = strand_shader
	box("hair", Vector3(1.6, -0.9, 0), Vector3(1, 0.7, 0.1), hair)
	remote_mat = material(Color(0.02, 0.85, 0.65), 0.61)
	remote = box("remote", Vector3(7.0,0,0), Vector3(1.0,1.3,0.8), remote_mat)
	sun.light_energy = 1.2
	sun.rotation_degrees = Vector3(-18, 25, 0)
	add_child(sun)
	blocker = box("shadow_blocker", opaque.position + Vector3(0,0,0.275) + sun.global_basis.z * 1.2,
			Vector3(0.8,0.75,0.5), material(Color.WHITE,0.8))
	blocker.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_SHADOWS_ONLY
	blocker.visible = false
	lamp.position = Vector3(0.0, 0.8, 2.5)
	lamp.light_energy = 2.0
	lamp.light_color = Color(0.85, 0.65, 0.50)
	lamp.omni_range = 7.0
	add_child(lamp)


func _ready() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() != 2:
		get_tree().quit(2)
		return
	var out := args[0]
	var cfg: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(args[1]))
	effect.requested = cfg.textures
	setup()
	var poses := {}
	for key: String in subject_centers:
		var center: Vector2 = subject_centers[key]
		poses[key] = [center.x,center.y]
	var result := {
		"version": Engine.get_version_info(), "adapter": RenderingServer.get_video_adapter_name(),
		"driver": RenderingServer.get_current_rendering_driver_name(),
		"method": RenderingServer.get_current_rendering_method(),
		"setting": ProjectSettings.get_setting(SETTING, false), "screen_centers": poses, "frames": {}
	}
	var states := ["initial", "sun_only", "shadowed", "lamp_only", "lighting_off", "glass_hidden",
			"remote_moved", "material_changed", "removed", "restored", "in_motion"]
	if result.setting:
		states.append_array(["native_motion", "layer_masked", "layer_matched"])
	for sample: String in states:
		match sample:
			"sun_only":
				lamp.visible = false
			"shadowed":
				blocker.visible = true
				sun.shadow_enabled = true
			"lamp_only":
				sun.visible = false
				blocker.visible = false
				sun.shadow_enabled = false
				lamp.visible = true
			"lighting_off":
				sun.visible = false
				lamp.visible = false
			"glass_hidden":
				sun.visible = true
				lamp.visible = true
				glass_node.visible = false
			"remote_moved":
				glass_node.visible = true
				remote.position = Vector3(-7.0,0,0)
			"material_changed":
				remote_mat.albedo_color = Color(0.8, 0.02, 0.78).linear_to_srgb()
			"removed":
				remote.queue_free()
			"restored":
				remote = box("replacement",Vector3(7.0,0,0),Vector3(1.0,1.3,0.8),
						material(Color(0.02,0.85,0.65),0.61))
			"native_motion":
				effect.needs_motion_vectors = true
			"layer_masked":
				effect.needs_motion_vectors = false
				sun.light_cull_mask = 2
				lamp.light_cull_mask = 2
			"layer_matched":
				opaque.layers = 2
		for i in range(int(cfg.warmup)):
			await RenderingServer.frame_post_draw
		if sample == "in_motion":
			opaque.position.x += 0.16
		elif sample == "native_motion":
			opaque.position.x -= 0.16
		var requests := {"final": out.path_join(sample + "-final.raw"), "depth": out.path_join(sample + "-depth.raw")}
		if sample == "native_motion":
			requests["native_velocity"] = out.path_join(sample + "-native_velocity.raw")
		for entry: Array in cfg.textures:
			var light_probe: bool = sample == "lighting_off" and entry[0] in ["cards_owners","cards_direct_diffuse"]
			if entry[0].begins_with("cards_") and not light_probe and sample not in ["initial","remote_moved","material_changed","removed","restored"]:
				continue
			requests[entry[0]] = out.path_join(sample + "-" + entry[0] + ".raw")
		effect.completed = {}
		effect.destinations = requests
		await RenderingServer.frame_post_draw
		if not effect.error.is_empty() or not effect.destinations.is_empty():
			push_error("Capture failed: " + effect.error)
			get_tree().quit(3)
			return
		result.frames[sample] = effect.completed
		if result.setting and sample in ["initial", "removed"]:
			for debug: String in ["ALBEDO", "DIRECT_LIGHT", "SURFACE_CACHE"]:
				if sample == "removed" and debug != "SURFACE_CACHE":
					continue
				var constant := "DEBUG_DRAW_LUMEN_" + debug
				if not ClassDB.class_has_integer_constant("Viewport", constant):
					push_error("Missing Viewport." + constant)
					get_tree().quit(5)
					return
				get_viewport().debug_draw = ClassDB.class_get_integer_constant("Viewport",constant)
				for i in 3:
					await RenderingServer.frame_post_draw
				var image := get_viewport().get_texture().get_image()
				if image.is_empty() or image.save_png(out.path_join(sample+"-debug-"+debug+".png")) != OK:
					push_error("Debug view readback failed: " + debug)
					get_tree().quit(5)
					return
			get_viewport().debug_draw = Viewport.DEBUG_DRAW_DISABLED
	effect.release()
	var file := FileAccess.open(out.path_join("run.json"), FileAccess.WRITE)
	file.store_string(JSON.stringify(result,"\t"))
	file.close()
	get_tree().quit()
