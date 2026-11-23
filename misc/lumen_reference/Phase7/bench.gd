extends Node3D

var config: Dictionary
var output_dir := ""
var camera := Camera3D.new()
var env := Environment.new()
var dynamic_nodes: Array[MeshInstance3D] = []


func add_box(pos: Vector3, size: Vector3, col: Color, rough: float = 0.75, metal: float = 0.0, emit_col: Color = Color.BLACK, emit_energy: float = 0.0) -> MeshInstance3D:
	var mi := MeshInstance3D.new()
	var box := BoxMesh.new()
	box.size = size
	mi.mesh = box
	var mat := StandardMaterial3D.new()
	mat.albedo_color = col
	mat.roughness = rough
	mat.metallic = metal
	if emit_energy > 0.0:
		mat.emission_enabled = true
		mat.emission = emit_col
		mat.emission_intensity = emit_energy
	mi.material_override = mat
	mi.position = pos
	add_child(mi)
	return mi


func build_scene() -> void:
	env.background_mode = Environment.BG_COLOR
	env.background_color = Color(0.02, 0.03, 0.05)
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color(0.18, 0.24, 0.34)
	env.ambient_light_energy = 0.8
	env.reflected_light_source = Environment.REFLECTION_SOURCE_DISABLED
	env.sdfgi_enabled = false
	env.ssr_enabled = false

	env.lumen_gi_enabled = bool(config.get("lumen_gi_enabled", true))
	env.lumen_reflection_enabled = bool(config.get("lumen_reflection_enabled", true))
	env.lumen_tracing_mode = int(config.get("lumen_tracing_mode", Environment.LUMEN_TRACING_HARDWARE))
	env.lumen_quality = int(config.get("lumen_quality", Environment.LUMEN_QUALITY_HIGH))
	env.lumen_reflection_lighting_mode = int(config.get("lumen_reflection_lighting_mode", Environment.LUMEN_LIGHTING_SURFACE_CACHE))
	env.lumen_reflection_max_bounces = int(config.get("lumen_reflection_max_bounces", 2))
	env.lumen_screen_traces_enabled = bool(config.get("lumen_screen_traces_enabled", true))

	var world := WorldEnvironment.new()
	world.environment = env
	var cam_attr := CameraAttributesPhysical.new()
	cam_attr.exposure_sensitivity = 100.0
	cam_attr.exposure_aperture = 11.0
	cam_attr.exposure_shutter_speed = 125.0
	world.camera_attributes = cam_attr
	add_child(world)

	add_child(camera)
	camera.fov = 60.0
	camera.near = 0.05
	camera.far = 500.0
	camera.position = Vector3(0.0, 1.8, 5.2)
	camera.look_at(Vector3(0.0, 1.4, -3.5), Vector3.UP)
	camera.current = true

	# Rich multi-room architectural benchmark scene (matte walls, red/blue color bleed walls, glossy mirrors, emitters, columns, lights).
	add_box(Vector3(0, -0.1, 0), Vector3(16, 0.2, 16), Color(0.45, 0.45, 0.45), 0.72)
	add_box(Vector3(0, 3.6, -3.5), Vector3(14, 0.2, 4.0), Color(0.65, 0.65, 0.65), 0.85)
	add_box(Vector3(0, 3.6, 2.2), Vector3(14, 0.2, 4.0), Color(0.65, 0.65, 0.65), 0.85)
	add_box(Vector3(0, 1.8, -5.0), Vector3(14, 3.6, 0.25), Color(0.75, 0.75, 0.75), 0.82)
	add_box(Vector3(-4.5, 1.8, 0.0), Vector3(0.25, 3.6, 10.0), Color(0.82, 0.06, 0.04), 0.80)
	add_box(Vector3(4.5, 1.8, 0.0), Vector3(0.25, 3.6, 10.0), Color(0.06, 0.20, 0.82), 0.80)
	# Glossy mirror panel + satin/rough metal spheres
	add_box(Vector3(0, 1.5, -4.75), Vector3(4.2, 2.4, 0.1), Color(0.92, 0.92, 0.92), 0.02, 1.0)
	# Bright offscreen emitter behind camera + onscreen accent emitter (calibrated in physical nits for ISO100 f/11 1/125s)
	add_box(Vector3(-1.8, 1.8, 6.8), Vector3(2.8, 2.2, 0.2), Color(1.0, 0.45, 0.1), 0.5, 0.0, Color(1.0, 0.45, 0.1), 55000.0)
	add_box(Vector3(2.2, 2.8, -2.0), Vector3(1.6, 0.15, 1.6), Color(0.2, 0.9, 1.0), 0.4, 0.0, Color(0.2, 0.9, 1.0), 45000.0)

	var roughs := [0.04, 0.22, 0.48, 0.78]
	for i in range(4):
		var mi := MeshInstance3D.new()
		var sph := SphereMesh.new()
		sph.radius = 0.55
		sph.height = 1.1
		mi.mesh = sph
		var mat := StandardMaterial3D.new()
		mat.albedo_color = Color(0.85, 0.85, 0.85)
		mat.metallic = 1.0
		mat.roughness = roughs[i]
		mi.material_override = mat
		mi.position = Vector3(-2.4 + i * 1.6, 0.65, -1.8)
		add_child(mi)

	var sun := DirectionalLight3D.new()
	sun.shadow_enabled = true
	sun.light_intensity_lux = 100000.0
	sun.look_at_from_position(Vector3(4, 6, 4), Vector3(0, 0, -2), Vector3.UP)
	add_child(sun)

	var omni := OmniLight3D.new()
	omni.shadow_enabled = true
	omni.omni_range = 16.0
	omni.light_intensity_lumens = 45000.0
	omni.position = Vector3(-2.2, 2.5, 0.5)
	add_child(omni)


func read_gpu_timestamps() -> Dictionary:
	var rd := RenderingServer.get_rendering_device()
	var count := rd.get_captured_timestamps_count()
	if count < 2:
		return {}
	var stages := {}
	var prev_name := rd.get_captured_timestamp_name(0)
	var prev_t := rd.get_captured_timestamp_gpu_time(0)
	var total_start := prev_t
	var total_end := prev_t
	for i in range(1, count):
		var cur_name := rd.get_captured_timestamp_name(i)
		var t := rd.get_captured_timestamp_gpu_time(i)
		var dt_ms := float(t - prev_t) / 1000000.0
		if dt_ms >= 0.0 and dt_ms < 500.0:
			stages[prev_name] = float(stages.get(prev_name, 0.0)) + dt_ms
		prev_name = cur_name
		prev_t = t
		total_end = t
	stages["__total_gpu_ms__"] = float(total_end - total_start) / 1000000.0
	return stages


func _ready() -> void:
	var args := OS.get_cmdline_user_args()
	config = JSON.parse_string(FileAccess.get_file_as_string(args[0]))
	output_dir = args[1]
	build_scene()

	var vp := get_viewport()
	RenderingServer.viewport_set_measure_render_time(vp.get_viewport_rid(), true)

	var mode: String = config.get("mode", "perf")
	var result := {"mode": mode, "adapter": RenderingServer.get_video_adapter_name(), "resolution": [vp.size.x, vp.size.y]}

	if mode == "debug_views":
		for _w in range(20):
			await get_tree().process_frame
		var views := [
			["albedo", Viewport.DEBUG_DRAW_LUMEN_ALBEDO],
			["direct_light", Viewport.DEBUG_DRAW_LUMEN_DIRECT_LIGHT],
			["surface_cache", Viewport.DEBUG_DRAW_LUMEN_SURFACE_CACHE],
			["diffuse_indirect", Viewport.DEBUG_DRAW_LUMEN_DIFFUSE_INDIRECT],
			["reflections", Viewport.DEBUG_DRAW_LUMEN_REFLECTIONS],
			["short_range_ao", Viewport.DEBUG_DRAW_LUMEN_SHORT_RANGE_AO],
			["radiance_cache", Viewport.DEBUG_DRAW_LUMEN_RADIANCE_CACHE],
			["hit_source", Viewport.DEBUG_DRAW_LUMEN_HIT_SOURCE],
			["distance_field", Viewport.DEBUG_DRAW_LUMEN_DISTANCE_FIELD],
		]
		var view_stats := {}
		for entry in views:
			var vname: String = entry[0]
			vp.debug_draw = entry[1]
			for _f in range(4):
				await get_tree().process_frame
			await RenderingServer.frame_post_draw
			var img := vp.get_texture().get_image()
			img.save_png(output_dir.path_join("debug_" + vname + ".png"))
			var sum_l := 0.0
			var non_zero := 0
			var total_s := 0
			for y in range(0, img.get_height(), 4):
				for x in range(0, img.get_width(), 4):
					var c := img.get_pixel(x, y)
					var l := c.r * 0.2126 + c.g * 0.7152 + c.b * 0.0722
					sum_l += l
					if l > 0.004:
						non_zero += 1
					total_s += 1
			view_stats[vname] = {"mean_luma": sum_l / max(total_s, 1), "non_zero_ratio": float(non_zero) / max(total_s, 1)}
		vp.debug_draw = Viewport.DEBUG_DRAW_DISABLED
		result["views"] = view_stats

	elif mode == "reclaim":
		for _w in range(25):
			await get_tree().process_frame
		var vram_on := int(RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_VIDEO_MEM_USED))
		env.lumen_gi_enabled = false
		env.lumen_reflection_enabled = false
		for _w in range(15):
			await get_tree().process_frame
		var vram_off := int(RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_VIDEO_MEM_USED))
		env.lumen_gi_enabled = true
		env.lumen_reflection_enabled = true
		for _w in range(15):
			await get_tree().process_frame
		var vram_re_on := int(RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_VIDEO_MEM_USED))
		result["vram_on_mib"] = float(vram_on) / (1024.0 * 1024.0)
		result["vram_off_mib"] = float(vram_off) / (1024.0 * 1024.0)
		result["vram_re_on_mib"] = float(vram_re_on) / (1024.0 * 1024.0)
		result["reclaimed_mib"] = float(vram_on - vram_off) / (1024.0 * 1024.0)

	elif mode == "soak":
		var total_frames := int(config.get("soak_frames", 600))
		var vram_samples := {}
		var gpu_samples := []
		for f in range(total_frames):
			var ang := float(f) * 0.03
			camera.position = Vector3(sin(ang) * 2.5, 1.7 + 0.25 * sin(ang * 2.0), 4.8 + cos(ang) * 1.2)
			camera.look_at(Vector3(0.0, 1.4, -3.5), Vector3.UP)
			# Dynamic object spawn/free churn every 15 frames!
			if f % 15 == 0:
				for n in dynamic_nodes:
					n.queue_free()
				dynamic_nodes.clear()
				for k in range(3):
					var px := -2.5 + float((f + k * 7) % 11) * 0.5
					var pz := -2.5 + float((f + k * 3) % 7) * 0.5
					var col := Color.from_hsv(float((f * 13 + k * 41) % 360) / 360.0, 0.75, 0.85)
					dynamic_nodes.append(add_box(Vector3(px, 0.6, pz), Vector3(0.6, 1.2, 0.6), col, 0.5))
			await get_tree().process_frame
			if f in [120, 240, 360, 480, total_frames - 1]:
				vram_samples["f%03d" % f] = float(RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_VIDEO_MEM_USED)) / (1024.0 * 1024.0)
			if f >= 60:
				gpu_samples.append(RenderingServer.viewport_get_measured_render_time_gpu(vp.get_viewport_rid()))
		result["total_frames"] = total_frames
		result["vram_mib_by_frame"] = vram_samples
		result["gpu_ms_samples"] = gpu_samples

	else: # "perf" 1080p benchmark
		var warmup := int(config.get("warmup_frames", 30))
		var samples := int(config.get("sample_frames", 60))
		for _w in range(warmup):
			await get_tree().process_frame
		var gpu_times := []
		var cpu_times := []
		var stage_accum := {}
		var stage_counts := {}
		var peak_vram := 0
		for _s in range(samples):
			await get_tree().process_frame
			await RenderingServer.frame_post_draw
			gpu_times.append(RenderingServer.viewport_get_measured_render_time_gpu(vp.get_viewport_rid()))
			cpu_times.append(RenderingServer.viewport_get_measured_render_time_cpu(vp.get_viewport_rid()))
			var vram := int(RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_VIDEO_MEM_USED))
			peak_vram = maxi(peak_vram, vram)
			var st := read_gpu_timestamps()
			for k in st.keys():
				stage_accum[k] = float(stage_accum.get(k, 0.0)) + float(st[k])
				stage_counts[k] = int(stage_counts.get(k, 0)) + 1
		var stage_means := {}
		for k in stage_accum.keys():
			stage_means[k] = float(stage_accum[k]) / max(int(stage_counts[k]), 1)
		result["gpu_ms_samples"] = gpu_times
		result["cpu_ms_samples"] = cpu_times
		result["peak_vram_mib"] = float(peak_vram) / (1024.0 * 1024.0)
		result["stage_means_ms"] = stage_means

	var out_f := FileAccess.open(output_dir.path_join("result.json"), FileAccess.WRITE)
	out_f.store_string(JSON.stringify(result, "\t"))
	out_f.close()
	get_tree().quit(0)
