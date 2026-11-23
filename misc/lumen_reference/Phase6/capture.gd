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
var sub_vp: SubViewport = null
var sub_readback: READBACK = null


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
	return mat


func add_box(pos: Vector3, size: Vector3, mat: Material, rot_deg: Vector3 = Vector3.ZERO, layers: int = 1) -> MeshInstance3D:
	var mi := MeshInstance3D.new()
	var box := BoxMesh.new()
	box.size = size
	mi.mesh = box
	mi.material_override = mat
	mi.position = pos
	mi.rotation_degrees = rot_deg
	mi.layers = layers
	add_child(mi)
	return mi


func add_sphere(pos: Vector3, radius: float, mat: Material, rot_deg: Vector3 = Vector3.ZERO, layers: int = 1) -> MeshInstance3D:
	var mi := MeshInstance3D.new()
	var sph := SphereMesh.new()
	sph.radius = radius
	sph.height = radius * 2.0
	sph.radial_segments = 48
	sph.rings = 24
	mi.mesh = sph
	mi.material_override = mat
	mi.position = pos
	mi.rotation_degrees = rot_deg
	mi.layers = layers
	add_child(mi)
	return mi


func make_emissive(col: Color, intensity: float) -> StandardMaterial3D:
	var m := StandardMaterial3D.new()
	m.albedo_color = col
	m.emission_enabled = true
	m.emission = col
	m.emission_intensity = intensity
	m.roughness = 0.5
	return m


func pose(p: Dictionary) -> void:
	camera.position = vector(p.position)
	camera.look_at(vector(p.target), Vector3.UP)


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
	env.lumen_final_gather_method = int(config.get("lumen_final_gather_method", Environment.LUMEN_GATHER_SCREEN_PROBE))
	env.lumen_gi_energy = float(config.get("lumen_gi_energy", 1.0))
	env.lumen_sky_light_enabled = bool(config.get("lumen_sky_light_enabled", true))
	env.lumen_short_range_ao_enabled = bool(config.get("lumen_short_range_ao_enabled", true))
	env.lumen_screen_traces_enabled = bool(config.get("lumen_screen_traces_enabled", false))
	env.lumen_radiosity_enabled = bool(config.get("lumen_radiosity_enabled", true))
	env.lumen_radiance_cache_enabled = bool(config.get("lumen_radiance_cache_enabled", true))
	env.lumen_far_field_enabled = bool(config.get("lumen_far_field_enabled", true))
	env.lumen_heightfield_enabled = bool(config.get("lumen_heightfield_enabled", true))

	if bool(config.get("volumetric_fog_enabled", false)):
		env.volumetric_fog_enabled = true
		env.volumetric_fog_density = float(config.get("volumetric_fog_density", 0.14))
		env.volumetric_fog_albedo = Color(1.0, 1.0, 1.0)
		env.volumetric_fog_emission = Color.BLACK
		env.volumetric_fog_emission_energy = 0.0
		env.volumetric_fog_gi_inject = float(config.get("volumetric_fog_gi_inject", 2.5))
		env.volumetric_fog_length = 32.0
		env.volumetric_fog_temporal_reprojection_enabled = false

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
	camera.cull_mask = int(config.get("camera_cull_mask", 0x7FFFF)) # layers 1..19 visible; layer 20 (bit 19) hidden from raster!
	camera.current = true

	var dark := make_material(suite.materials["dark"])
	var chalk := make_material(suite.materials["chalk"])
	var mode: String = config.get("mode", "suite")

	if mode == "foliage_backface":
		# Backlit thin leaf plane at z=-2.5 facing +Z; bright green-yellow emitter behind it at z=-4.0!
		add_box(Vector3(0, -0.1, 0), Vector3(12, 0.2, 12), dark)
		add_box(Vector3(0, 1.5, -4.0), Vector3(4.0, 3.0, 0.2), make_emissive(Color(1.0, 0.9, 0.2), 20.0))
		var leaf_mat := StandardMaterial3D.new()
		leaf_mat.albedo_color = Color(0.25, 0.72, 0.18)
		leaf_mat.roughness = 0.65
		leaf_mat.cull_mode = BaseMaterial3D.CULL_DISABLED
		if bool(config.get("backlight_on", true)):
			leaf_mat.backlight_enabled = true
			leaf_mat.backlight = Color(0.9, 1.0, 0.6)
		add_box(Vector3(0, 1.5, -2.2), Vector3(2.8, 2.2, 0.06), leaf_mat)
		camera.position = Vector3(0, 1.5, 0.8)
		camera.look_at(Vector3(0, 1.5, -2.2), Vector3.UP)
		return

	if mode == "sss_skin":
		add_box(Vector3(0, -0.1, 0), Vector3(12, 0.2, 12), dark)
		add_box(Vector3(0, 1.5, -4.2), Vector3(4.5, 3.2, 0.2), make_emissive(Color(1.0, 0.7, 0.4), 18.0))
		var skin_mat := StandardMaterial3D.new()
		skin_mat.albedo_color = Color(0.75, 0.42, 0.32)
		skin_mat.roughness = 0.55
		if bool(config.get("sss_on", true)):
			skin_mat.subsurf_scatter_enabled = true
			skin_mat.subsurf_scatter_strength = 0.9
			skin_mat.subsurf_scatter_skin_mode = true
		add_sphere(Vector3(0, 1.5, -2.0), 1.0, skin_mat)
		camera.position = Vector3(0, 1.5, 1.0)
		camera.look_at(Vector3(0, 1.5, -2.0), Vector3.UP)
		return

	if mode == "clearcoat_layered":
		# Rough red-brown plate at z=-3 reflecting a bright offscreen cyan stripe behind camera at z=+3!
		add_box(Vector3(0, -0.1, 0), Vector3(12, 0.2, 12), dark)
		add_box(Vector3(0, 1.5, 3.0), Vector3(0.6, 2.6, 0.2), make_emissive(Color(0.1, 0.95, 1.0), 16.0))
		var mat := StandardMaterial3D.new()
		mat.albedo_color = Color(0.45, 0.12, 0.08)
		mat.roughness = 0.78
		mat.metallic = 0.2
		if bool(config.get("clearcoat_on", true)):
			mat.clearcoat_enabled = true
			mat.clearcoat = 1.0
			mat.clearcoat_roughness = 0.03
		if bool(config.get("aniso_on", false)):
			mat.anisotropy_enabled = true
			mat.anisotropy = 0.85
		add_box(Vector3(0, 1.5, -2.8), Vector3(3.6, 2.6, 0.15), mat)
		camera.position = Vector3(0, 1.5, 0.4)
		camera.look_at(Vector3(0, 1.5, -2.8), Vector3.UP)
		return

	if mode == "anisotropic_rotation":
		# Brushed metallic plate at z=-2.5 reflecting a compact bright dot at z=+2.5!
		# Rotating the mesh 90 deg around Z rotates its UV tangent by 90 deg -> reflection streak switches between horizontal and vertical!
		add_box(Vector3(0, -0.1, 0), Vector3(12, 0.2, 12), dark)
		add_box(Vector3(0, 1.5, 2.5), Vector3(0.45, 0.45, 0.2), make_emissive(Color(1.0, 0.85, 0.35), 28.0))
		var mat := StandardMaterial3D.new()
		mat.albedo_color = Color(0.88, 0.75, 0.55)
		mat.metallic = 1.0
		mat.roughness = 0.42
		mat.anisotropy_enabled = true
		mat.anisotropy = 0.92
		var rot_z := float(config.get("tangent_rot_deg", 0.0))
		add_box(Vector3(0, 1.5, -2.5), Vector3(3.2, 3.2, 0.15), mat, Vector3(0, 0, rot_z))
		camera.position = Vector3(0, 1.5, 0.3)
		camera.look_at(Vector3(0, 1.5, -2.5), Vector3.UP)
		return

	if mode == "hair_groom_voxels":
		# White receiver wall at z=-3, bright emitter at z=+2.2.
		# Dense cluster of thin hair/groom ribbons on Visual Layer 19 (bit 18) between them at z=+0.2!
		add_box(Vector3(0, -0.1, 0), Vector3(12, 0.2, 12), dark)
		add_box(Vector3(0, 1.5, -3.0), Vector3(4.0, 3.0, 0.2), chalk)
		add_box(Vector3(0, 1.5, 2.2), Vector3(3.0, 2.4, 0.2), make_emissive(Color(1.0, 0.85, 0.65), 16.0))
		if bool(config.get("hair_on", true)):
			var hair_mat := StandardMaterial3D.new()
			hair_mat.albedo_color = Color(0.08, 0.04, 0.02)
			hair_mat.roughness = 0.65
			var st := SurfaceTool.new()
			st.begin(Mesh.PRIMITIVE_TRIANGLES)
			for ix in range(-12, 13):
				var x := ix * 0.12
				for iy in range(-6, 7):
					var y := 1.5 + iy * 0.18
					var v0 := Vector3(x - 0.03, y - 0.08, 0.0)
					var v1 := Vector3(x + 0.03, y - 0.08, 0.0)
					var v2 := Vector3(x + 0.03, y + 0.08, 0.02)
					var v3 := Vector3(x - 0.03, y + 0.08, 0.02)
					st.add_vertex(v0); st.add_vertex(v1); st.add_vertex(v2)
					st.add_vertex(v0); st.add_vertex(v2); st.add_vertex(v3)
			var mesh := st.commit()
			var mi := MeshInstance3D.new()
			mi.mesh = mesh
			mi.material_override = hair_mat
			mi.position = Vector3(0.0, 0.0, 0.35)
			mi.layers = (1 << 18) # Visual Layer 19 -> Hair/Groom Voxel Density Grid!
			add_child(mi)
		camera.position = Vector3(0, 1.5, -0.8)
		camera.look_at(Vector3(0, 1.5, -3.0), Vector3.UP)
		return

	if mode == "front_layer_glass_water":
		# Dark room with offscreen bright amber emitter above/behind camera.
		# Left half: transparent glass pane facing camera. Right half: horizontal transparent water surface!
		add_box(Vector3(0, -0.1, 0), Vector3(14, 0.2, 14), dark)
		add_box(Vector3(0, 2.0, -5.0), Vector3(10, 4.0, 0.2), dark)
		# Offscreen bright amber panel behind camera (reflected by glass) & overhead-forward (reflected by grazing water)
		add_box(Vector3(-1.2, 1.6, 3.0), Vector3(3.2, 2.6, 0.2), make_emissive(Color(1.0, 0.45, 0.05), 18.0))
		add_box(Vector3(2.2, 2.8, -5.8), Vector3(5.0, 0.2, 6.0), make_emissive(Color(0.1, 0.85, 1.0), 18.0))
		var glass_mat := StandardMaterial3D.new()
		glass_mat.albedo_color = Color(0.85, 0.95, 0.98, 0.18)
		glass_mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
		glass_mat.roughness = 0.03
		add_box(Vector3(-1.2, 1.5, -2.5), Vector3(2.0, 2.2, 0.05), glass_mat)

		var water_mat := StandardMaterial3D.new()
		water_mat.albedo_color = Color(0.04, 0.18, 0.22, 0.72)
		water_mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
		water_mat.roughness = 0.05
		add_box(Vector3(1.2, 0.7, -2.4), Vector3(2.2, 0.05, 2.4), water_mat)

		camera.position = Vector3(0.0, 2.0, 1.0)
		camera.look_at(Vector3(0.0, 1.1, -2.5), Vector3.UP)
		return

	if mode == "volumetric_fog_gi":
		# Closed dark corridor with NO direct lights — ONLY an offscreen red emissive wall to the left!
		# Volumetric fog fills the air; with Lumen GI ON, translucency_volume injects red indirect scatter into fog!
		add_box(Vector3(0, -0.1, 0), Vector3(12, 0.2, 16), dark)
		add_box(Vector3(0, 2.0, -8.0), Vector3(12, 4.5, 0.2), dark)
		add_box(Vector3(-2.8, 1.8, -3.5), Vector3(0.2, 3.6, 6.0), make_emissive(Color(1.0, 0.08, 0.04), 22.0))
		camera.position = Vector3(0.8, 1.5, 2.0)
		camera.look_at(Vector3(1.2, 1.5, -8.0), Vector3.UP)
		return

	if mode == "heightfield_terrain":
		# Bright sloped terrain on Visual Layer 18 (bit 17 -> Heightfield grid!) lit by bright sun or emissive earth,
		# illuminating an overhanging white ceiling directly above it (in forced Software mode with screen_traces=false)!
		var terrain_mat := StandardMaterial3D.new()
		terrain_mat.albedo_color = Color(0.85, 0.55, 0.25)
		terrain_mat.emission_enabled = true
		terrain_mat.emission = Color(0.95, 0.65, 0.25)
		terrain_mat.emission_intensity = 8.0
		terrain_mat.roughness = 0.85
		var st := SurfaceTool.new()
		st.begin(Mesh.PRIMITIVE_TRIANGLES)
		var grid := 12
		var span := 16.0
		for iz in range(grid):
			for ix in range(grid):
				var x0 := -span * 0.5 + span * float(ix) / grid
				var x1 := -span * 0.5 + span * float(ix + 1) / grid
				var z0 := -span * 0.5 + span * float(iz) / grid
				var z1 := -span * 0.5 + span * float(iz + 1) / grid
				var h00 := 0.5 * sin(x0 * 0.4) * cos(z0 * 0.4)
				var h10 := 0.5 * sin(x1 * 0.4) * cos(z0 * 0.4)
				var h11 := 0.5 * sin(x1 * 0.4) * cos(z1 * 0.4)
				var h01 := 0.5 * sin(x0 * 0.4) * cos(z1 * 0.4)
				var p00 := Vector3(x0, h00, z0)
				var p10 := Vector3(x1, h10, z0)
				var p11 := Vector3(x1, h11, z1)
				var p01 := Vector3(x0, h01, z1)
				st.set_normal(Vector3.UP); st.add_vertex(p00)
				st.set_normal(Vector3.UP); st.add_vertex(p10)
				st.set_normal(Vector3.UP); st.add_vertex(p11)
				st.set_normal(Vector3.UP); st.add_vertex(p00)
				st.set_normal(Vector3.UP); st.add_vertex(p11)
				st.set_normal(Vector3.UP); st.add_vertex(p01)
		var tmesh := st.commit()
		var tmi := MeshInstance3D.new()
		tmi.mesh = tmesh
		tmi.material_override = terrain_mat
		tmi.layers = (1 << 17) | 1 # Layer 18 triggers Heightfield!
		add_child(tmi)

		# Overhanging white receiver ceiling facing -Y (directly receiving upward bounce from terrain heightfield!)
		add_box(Vector3(0, 3.2, -2.5), Vector3(5.0, 0.2, 5.0), chalk)
		camera.position = Vector3(0.0, 1.4, 1.8)
		camera.look_at(Vector3(0.0, 3.1, -2.5), Vector3.UP)
		return

	if mode == "far_field_proxy":
		# Near-field mirror sphere at (0, 1.5, -2.5).
		# Hidden-from-raster Far-Field Proxy ONLY on Visual Layer 20 (1 << 19) at z = +245m (247.5m away from mirror)!
		# Camera cull_mask = 1 -> proxy is 100% invisible to rasterization, ONLY in Far-Field TLAS (mask 0x04)!
		var mirror := make_material(suite.materials["mirror"])
		add_box(Vector3(0, -0.1, 0), Vector3(10, 0.2, 10), dark)
		add_box(Vector3(0, 1.5, -2.5), Vector3(3.0, 2.4, 0.15), mirror)
		var far_mat := make_emissive(Color(1.0, 0.35, 0.1), 14.0)
		add_box(Vector3(0, 1.5, 245.0), Vector3(120.0, 90.0, 4.0), far_mat, Vector3.ZERO, (1 << 19))
		camera.position = Vector3(0.0, 1.5, 0.8)
		camera.look_at(Vector3(0.0, 1.5, -2.5), Vector3.UP)
		return

	if mode == "teleport_convergence":
		# Room A at z=0 with red wall, Room B at z=-300 with blue wall.
		add_box(Vector3(0, -0.1, 0), Vector3(12, 0.2, 12), dark)
		add_box(Vector3(0, 1.5, -3.0), Vector3(4.5, 3.0, 0.2), chalk)
		add_box(Vector3(0, 1.5, 2.5), Vector3(3.5, 2.6, 0.2), make_emissive(Color(1.0, 0.08, 0.05), 14.0))
		# Far room B at z = -300
		add_box(Vector3(0, -0.1, -300), Vector3(12, 0.2, 12), dark)
		add_box(Vector3(0, 1.5, -303.0), Vector3(4.5, 3.0, 0.2), chalk)
		add_box(Vector3(0, 1.5, -297.5), Vector3(3.5, 2.6, 0.2), make_emissive(Color(0.05, 0.2, 1.0), 14.0))
		camera.position = Vector3(0.0, 1.5, -0.5)
		camera.look_at(Vector3(0.0, 1.5, -3.0), Vector3.UP)
		return

	if mode == "multi_view":
		# Main viewport looks at red-lit white wall; secondary SubViewport looks at blue-lit white wall;
		# active ReflectionProbe runs simultaneously (excluded from Lumen via view-family check)!
		add_box(Vector3(0, -0.1, 0), Vector3(30, 0.2, 16), dark)
		# Red bay at x = -6
		add_box(Vector3(-6, 1.5, -3.0), Vector3(4.0, 3.0, 0.2), chalk)
		add_box(Vector3(-6, 1.5, 2.0), Vector3(3.2, 2.5, 0.2), make_emissive(Color(1.0, 0.05, 0.05), 14.0))
		# Blue bay at x = +6
		add_box(Vector3(6, 1.5, -3.0), Vector3(4.0, 3.0, 0.2), chalk)
		add_box(Vector3(6, 1.5, 2.0), Vector3(3.2, 2.5, 0.2), make_emissive(Color(0.05, 0.15, 1.0), 14.0))
		# Active ReflectionProbe (verifies clean view-family exclusion & coexistence!)
		var probe := ReflectionProbe.new()
		probe.position = Vector3(0, 1.5, 0)
		probe.size = Vector3(20, 8, 16)
		probe.update_mode = ReflectionProbe.UPDATE_ALWAYS
		add_child(probe)

		camera.position = Vector3(-6.0, 1.5, -0.5)
		camera.look_at(Vector3(-6.0, 1.5, -3.0), Vector3.UP)

		# Secondary SubViewport with independent camera & compositor readback!
		sub_vp = SubViewport.new()
		sub_vp.size = Vector2i(192, 108)
		sub_vp.render_target_update_mode = SubViewport.UPDATE_ALWAYS
		sub_vp.world_3d = get_viewport().world_3d
		add_child(sub_vp)
		var cam2 := Camera3D.new()
		cam2.fov = 60.0
		cam2.near = 0.05
		cam2.far = 500.0
		cam2.environment = env
		sub_readback = READBACK.new()
		sub_readback.effect_callback_type = CompositorEffect.EFFECT_CALLBACK_TYPE_POST_TRANSPARENT
		sub_readback.requested = [["diffuse_indirect", "lumen_gi", "diffuse_indirect"]]
		var comp2 := Compositor.new()
		comp2.compositor_effects = [sub_readback]
		cam2.compositor = comp2
		sub_vp.add_child(cam2)
		cam2.position = Vector3(6.0, 1.5, -0.5)
		cam2.look_at(Vector3(6.0, 1.5, -3.0), Vector3.UP)
		cam2.current = true
		return

	# Standard Phase 1 suite scene (e.g. emissive_room for Gather Method comparison)
	pose(scenario.camera)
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
	if config.get("mode", "suite") == "teleport_convergence":
		if frame == 1:
			camera.position = Vector3(0.0, 1.5, -300.5)
			camera.look_at(Vector3(0.0, 1.5, -303.0), Vector3.UP)
		elif frame == 24:
			camera.position = Vector3(0.0, 1.5, -0.5)
			camera.look_at(Vector3(0.0, 1.5, -3.0), Vector3.UP)
		return


func _ready() -> void:
	var args := OS.get_cmdline_user_args()
	suite = JSON.parse_string(FileAccess.get_file_as_string(args[0]))
	config = JSON.parse_string(FileAccess.get_file_as_string(args[1]))
	output_dir = args[2]
	if config.get("mode", "suite") == "suite":
		var scene_id: String = config.get("scene", "emissive_room")
		for item: Dictionary in suite.scenes:
			if item.id == scene_id:
				scenario = item
	seed(int(suite.settings.seed))
	set_up()

	var warmup: int = int(config.get("warmup_frames", 24))
	var captures: Array = config.get("capture_frames", [0])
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
			if sub_readback != null:
				sub_readback.completed = {}
				sub_readback.destinations = {
					"final": output_dir.path_join(tag + "_sub_final.raw"),
					"diffuse_indirect": output_dir.path_join(tag + "_sub_diffuse_indirect.raw"),
				}
		await RenderingServer.frame_post_draw
		if not readback.error.is_empty():
			push_error("Readback error: " + readback.error)
			get_tree().quit(4)
			return
		if capture_set.has(frame):
			var rec := readback.completed.duplicate(true)
			if sub_readback != null:
				rec["sub"] = sub_readback.completed.duplicate(true)
			frame_records["f%03d" % frame] = rec

	readback.release()
	if sub_readback != null:
		sub_readback.release()
	var meta := {"mode": config.get("mode", "suite"), "frames": frame_records}
	var out := FileAccess.open(output_dir.path_join("run.json"), FileAccess.WRITE)
	out.store_string(JSON.stringify(meta, "\t"))
	out.close()
	get_tree().quit(0)
