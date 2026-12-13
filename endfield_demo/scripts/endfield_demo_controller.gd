extends Node3D

const EndFieldRDCCharacterLoader = preload("res://scripts/rdc_character_loader.gd")
const TERRAIN_SHADER = preload("res://shaders/world/endfield_terrain.gdshader")
const WATER_SHADER = preload("res://shaders/world/endfield_water.gdshader")
const GRASS_SHADER = preload("res://shaders/world/endfield_foliage_grass.gdshader")
const LEAF_SHADER = preload("res://shaders/world/endfield_foliage_leaf.gdshader")
const SKY_SHADER = preload("res://shaders/world/endfield_sky.gdshader")
const RAIN_STREAKS_SHADER = preload("res://shaders/world/endfield_rain_streaks.gdshader")
const CLOTH_SHADER = preload("res://shaders/character/endfield_character_cloth.gdshader")
const HAIR_SHADER = preload("res://shaders/character/endfield_character_hair.gdshader")
const SKIN_SHADER = preload("res://shaders/character/endfield_character_skin.gdshader")

enum DemoSceneMode {
	STUDIO_SHOWCASE = 0,
	OPENWORLD_SQUAD = 1,
	MATERIAL_LAB = 2,
}

var world_env: WorldEnvironment
var sun_light: DirectionalLight3D
var camera: Camera3D
var hud_label: Label
var hud_panel: PanelContainer
var status_bar: Label

var scene_mode: int = DemoSceneMode.STUDIO_SHOWCASE
var rain_enabled: bool = false
var studio_matcap_mode: bool = true
var outlines_enabled: bool = true
var semitrans_bangs_enabled: bool = true
var rotate_light: bool = false
var endfield_tonemap: bool = true
var light_yaw: float = 0.12
var light_pitch: float = -0.56
var cam_preset: int = 0
var pass_breakdown_step: int = 0 # 0 = Full render, 1..6 = step-by-step character pass progression

var studio_root: Node3D
var openworld_root: Node3D
var material_lab_root: Node3D
var rain_mesh: MeshInstance3D
var orbit_fire_light: OmniLight3D
var sky_mat: ShaderMaterial

var studio_char: Dictionary = {}
var squad_chars: Array[Dictionary] = []
var squad_positions: Array[Vector3] = [
	Vector3(0.0, 0.0, 0.0),
	Vector3(-1.45, 0.0, -0.85),
	Vector3(1.55, 0.0, -0.75),
	Vector3(-0.35, 0.0, -2.1),
]
var squad_tints: Array[Color] = [
	Color(1.0, 1.0, 1.0),
	Color(0.82, 0.92, 1.05),
	Color(1.05, 0.92, 0.80),
	Color(0.95, 0.85, 1.05),
]

var _studio_matcap_tex: Texture2D
var _flying: bool = false
var _cam_yaw: float = 0.0
var _cam_pitch: float = -0.1
var _time_acc: float = 0.0
var _auto_verify_dir: String = ""
var _rdc_match_out: String = ""
var _auto_verify_stage: int = -1
var _auto_verify_wait: int = 0

func _ready() -> void:
	_parse_cli_args()
	_setup_environment()
	_setup_camera_and_lights()
	_build_studio_scene()
	_build_openworld_scene()
	_build_material_lab_scene()
	_build_hud()
	_switch_scene_mode(DemoSceneMode.STUDIO_SHOWCASE)
	if not _rdc_match_out.is_empty():
		_apply_exact_rdc_camera_and_light()
		hud_panel.visible = false
		_auto_verify_stage = 999
		_auto_verify_wait = 16
	elif not _auto_verify_dir.is_empty():
		DirAccess.make_dir_recursive_absolute(_auto_verify_dir)
		_auto_verify_stage = 0
		_auto_verify_wait = 18

func _parse_cli_args() -> void:
	var args := OS.get_cmdline_user_args()
	if args.is_empty():
		args = OS.get_cmdline_args()
	for i in range(args.size()):
		if args[i] == "--auto-verify" and i + 1 < args.size():
			_auto_verify_dir = args[i + 1]
		elif args[i] == "--rdc-match" and i + 1 < args.size():
			_rdc_match_out = args[i + 1]

func _apply_exact_rdc_camera_and_light() -> void:
	# Exact camera transform & 20 deg FOV extracted from frame2697.rdc cb0[4..9]
	# Includes exact (-0.0020, +0.0014) principal-point offset matching frame2697_thumb.png's (cx=2, cy=1) crop from 1368x768
	camera.fov = 20.0
	var bx := Vector3(0.999664, 0.0, 0.025912).normalized()
	var by := Vector3(-0.001783, 0.997628, 0.068806).normalized()
	var bz := Vector3(-0.025850, -0.068829, 0.997293).normalized()
	camera.global_transform = Transform3D(Basis(bx, by, bz), Vector3(-0.163667, 1.054226, 3.849789))
	# Exact Studio character override light direction from frame2697.rdc cb0[164] = (0.1689, 0.5299, 0.8311)
	# (cb0[161].w == 1.0 overrides cb3[0] in Studio showcase! Unity L -> Godot -L = (+0.1689, -0.5299, -0.8311))
	var ldir := Vector3(0.1689, -0.5299, -0.8311).normalized()
	sun_light.global_transform = Transform3D(Basis.looking_at(ldir, Vector3.UP), Vector3(0, 6, 0))
	sun_light.light_color = Color(1.0, 0.99, 0.99)
	sun_light.light_energy = 1.54
	_submit_endfield_frame_data()

func _get_extract_dir() -> String:
	return ProjectSettings.globalize_path("res://rdc_extracted/frame2697")

func _setup_environment() -> void:
	world_env = WorldEnvironment.new()
	var env := Environment.new()
	env.background_mode = Environment.BG_SKY

	var sky := Sky.new()
	sky_mat = ShaderMaterial.new()
	sky_mat.shader = SKY_SHADER
	sky.sky_material = sky_mat
	env.sky = sky

	env.ambient_light_source = Environment.AMBIENT_SOURCE_SKY
	env.ambient_light_energy = 0.85

	# Tonemap + Tight UberPost Glow + EndField Studio Filmic Color Grading Curve
	# (Matches frame2697.rdc UberPost gentle shadow toe & soft anime highlight roll-off without double-lifting blacks)
	env.tonemap_mode = Environment.TONE_MAPPER_ENDFIELD
	env.tonemap_exposure = 1.06
	env.adjustment_enabled = true
	env.adjustment_brightness = 1.02
	env.adjustment_contrast = 0.96
	env.adjustment_saturation = 1.08
	var cc_grad := Gradient.new()
	cc_grad.offsets = PackedFloat32Array([0.0, 0.16, 0.48, 0.80, 1.0])
	cc_grad.colors = PackedColorArray([
		Color(0.022, 0.015, 0.022, 1.0),
		Color(0.165, 0.150, 0.162, 1.0),
		Color(0.495, 0.480, 0.488, 1.0),
		Color(0.805, 0.798, 0.800, 1.0),
		Color(0.990, 0.988, 0.990, 1.0),
	])
	var cc_tex := GradientTexture1D.new()
	cc_tex.gradient = cc_grad
	cc_tex.width = 256
	env.adjustment_color_correction = cc_tex
	env.glow_enabled = true
	env.glow_intensity = 0.16
	env.glow_strength = 0.72
	env.glow_bloom = 0.02
	env.glow_hdr_threshold = 1.35
	env.glow_hdr_luminance_cap = 4.2
	env.set_glow_level(0, 1.0)
	env.set_glow_level(1, 0.65)
	env.set_glow_level(2, 0.25)
	env.set_glow_level(3, 0.0)
	env.set_glow_level(4, 0.0)
	env.set_glow_level(5, 0.0)
	env.set_glow_level(6, 0.0)

	# Lumen GI + Reflections
	env.lumen_gi_enabled = true
	env.lumen_reflection_enabled = true
	env.lumen_gi_energy = 1.0
	env.lumen_quality = Environment.LUMEN_QUALITY_HIGH

	# EndField HGRP Pipeline
	env.endfield_enabled = true
	env.endfield_gi_mode = Environment.ENDFIELD_GI_STUDIO_MATCAP
	env.endfield_gi_sat_clamp = 0.45
	env.endfield_char_shadow_pcss_radius = 0.0035
	env.endfield_char_shadow_bias = 0.00075
	env.endfield_capsule_shadow_intensity = 0.85
	env.endfield_highlight_sat_protect = 1.0
	env.endfield_sharpen_strength = 0.15

	_studio_matcap_tex = EndFieldRDCCharacterLoader.load_studio_matcap(_get_extract_dir())
	if _studio_matcap_tex:
		env.endfield_studio_matcap = _studio_matcap_tex

	world_env.environment = env
	add_child(world_env)

func _setup_camera_and_lights() -> void:
	camera = Camera3D.new()
	camera.fov = 38.0
	camera.near = 0.05
	camera.far = 300.0
	add_child(camera)

	sun_light = DirectionalLight3D.new()
	sun_light.light_energy = 1.25
	sun_light.light_color = Color(1.0, 0.98, 0.96)
	sun_light.shadow_enabled = true
	sun_light.directional_shadow_mode = DirectionalLight3D.SHADOW_PARALLEL_4_SPLITS
	sun_light.directional_shadow_max_distance = 65.0
	add_child(sun_light)
	_apply_sun_angles()

	orbit_fire_light = OmniLight3D.new()
	orbit_fire_light.light_color = Color(1.0, 0.36, 0.10)
	orbit_fire_light.light_energy = 4.5
	orbit_fire_light.omni_range = 7.5
	orbit_fire_light.shadow_enabled = true
	orbit_fire_light.visible = false
	add_child(orbit_fire_light)

	# World-space rain streak cylinder attached to camera
	rain_mesh = MeshInstance3D.new()
	var cyl := CylinderMesh.new()
	cyl.top_radius = 4.5
	cyl.bottom_radius = 4.5
	cyl.height = 9.0
	cyl.cap_top = false
	cyl.cap_bottom = false
	rain_mesh.mesh = cyl
	var rmat := ShaderMaterial.new()
	rmat.shader = RAIN_STREAKS_SHADER
	rain_mesh.material_override = rmat
	rain_mesh.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	rain_mesh.visible = false
	add_child(rain_mesh)

func _build_studio_scene() -> void:
	studio_root = Node3D.new()
	studio_root.name = "StudioShowcase"
	add_child(studio_root)

	# EndField white-grey photography studio floor & curved backdrop (frame2697.rdc)
	var floor_mi := MeshInstance3D.new()
	var plane := PlaneMesh.new()
	plane.size = Vector2(28, 28)
	floor_mi.mesh = plane
	var fmat := StandardMaterial3D.new()
	fmat.albedo_color = Color(0.46, 0.48, 0.51)
	fmat.roughness = 0.62
	fmat.metallic = 0.04
	floor_mi.material_override = fmat
	studio_root.add_child(floor_mi)

	# Subtle studio grid lines & yellow EndField graphic accent wall
	var back_wall := MeshInstance3D.new()
	var wall_mesh := BoxMesh.new()
	wall_mesh.size = Vector3(24.0, 10.0, 0.3)
	back_wall.mesh = wall_mesh
	back_wall.position = Vector3(0.0, 5.0, -4.5)
	var wmat := StandardMaterial3D.new()
	wmat.albedo_color = Color(0.46, 0.48, 0.51)
	wmat.roughness = 0.78
	back_wall.material_override = wmat
	studio_root.add_child(back_wall)

	var yellow_stripe := MeshInstance3D.new()
	var stripe_mesh := BoxMesh.new()
	stripe_mesh.size = Vector3(1.1, 10.0, 0.34)
	yellow_stripe.mesh = stripe_mesh
	yellow_stripe.position = Vector3(2.3, 5.0, -4.45)
	var ymat := StandardMaterial3D.new()
	ymat.albedo_color = Color(0.95, 0.88, 0.08)
	ymat.emission_enabled = true
	ymat.emission = Color(0.95, 0.88, 0.08)
	ymat.emission_energy_multiplier = 0.10
	yellow_stripe.material_override = ymat
	studio_root.add_child(yellow_stripe)

	# Load Laevatain (frame2697.rdc) in slot 0 facing +Z toward studio camera
	studio_char = EndFieldRDCCharacterLoader.build_character(_get_extract_dir(), 0, Color.WHITE)
	var char_root: Node3D = studio_char["root"]
	char_root.rotation.y = PI
	studio_root.add_child(char_root)

	# Exact frame2697.rdc cb3[54..56]: Cool-white back-right-skirt Studio spot rim light
	# Placed slightly behind right hip (z=-0.18) so it catches ONLY the grazing outer right black skirt & ribbon rim!
	var skirt_rim_spot := SpotLight3D.new()
	skirt_rim_spot.name = "StudioSkirtRimSpot_cb3_54"
	skirt_rim_spot.position = Vector3(1.15, 1.24, -0.18)
	skirt_rim_spot.look_at_from_position(Vector3(1.15, 1.24, -0.18), Vector3(0.24, 0.92, -0.02), Vector3.UP)
	skirt_rim_spot.light_color = Color(0.86, 0.96, 1.0)
	skirt_rim_spot.light_energy = 6.4
	skirt_rim_spot.spot_range = 1.90
	skirt_rim_spot.spot_attenuation = 1.20
	skirt_rim_spot.spot_angle = 22.0
	skirt_rim_spot.spot_angle_attenuation = 1.45
	skirt_rim_spot.shadow_enabled = true
	skirt_rim_spot.shadow_bias = 0.015
	studio_root.add_child(skirt_rim_spot)

func _build_openworld_scene() -> void:
	openworld_root = Node3D.new()
	openworld_root.name = "OpenWorldSquad"
	openworld_root.visible = false
	add_child(openworld_root)

	# 1. Talos-II Terrain (Layer 1 | Layer 18 for Lumen Heightfield)
	var terrain_mi := MeshInstance3D.new()
	var tmesh := PlaneMesh.new()
	tmesh.size = Vector2(70.0, 70.0)
	tmesh.subdivide_width = 80
	tmesh.subdivide_depth = 80
	terrain_mi.mesh = tmesh
	terrain_mi.layers = 1 | (1 << 17)
	var tmat := ShaderMaterial.new()
	tmat.shader = TERRAIN_SHADER
	terrain_mi.material_override = tmat
	openworld_root.add_child(terrain_mi)

	# 2. Single-Layer Reflective Water Basin
	var water_mi := MeshInstance3D.new()
	var wmesh := PlaneMesh.new()
	wmesh.size = Vector2(18.0, 14.0)
	wmesh.subdivide_width = 48
	wmesh.subdivide_depth = 48
	water_mi.mesh = wmesh
	water_mi.position = Vector3(0.0, 0.04, 5.8)
	var wmat := ShaderMaterial.new()
	wmat.shader = WATER_SHADER
	water_mi.material_override = wmat
	openworld_root.add_child(water_mi)

	# 3. Talos-II Industrial Outpost Pillars & Basalt Monoliths (for Lumen GI bounce & shadow occlusion)
	var rock_mat := StandardMaterial3D.new()
	rock_mat.albedo_color = Color(0.26, 0.17, 0.14)
	rock_mat.roughness = 0.82
	var monolith_defs := [
		[Vector3(-7.5, 2.8, -9.0), Vector3(3.2, 6.2, 2.8), Vector3(0.08, 0.4, -0.12)],
		[Vector3(8.5, 3.6, -11.5), Vector3(4.0, 8.0, 3.5), Vector3(-0.06, -0.35, 0.1)],
		[Vector3(-1.5, 4.2, -16.0), Vector3(9.0, 9.5, 3.0), Vector3(0.04, 0.12, 0.0)],
		[Vector3(4.5, 1.2, -3.8), Vector3(1.4, 2.4, 1.4), Vector3(0.0, 0.25, 0.0)],
	]
	for md in monolith_defs:
		var mi := MeshInstance3D.new()
		var bm := BoxMesh.new()
		bm.size = md[1]
		mi.mesh = bm
		mi.position = md[0]
		mi.rotation = md[2]
		mi.material_override = rock_mat
		openworld_root.add_child(mi)

	# Glowing Industrial Beacon Panel (drives vivid red-orange Lumen GI bounce!)
	var beacon := MeshInstance3D.new()
	var bmesh := BoxMesh.new()
	bmesh.size = Vector3(2.8, 3.2, 0.25)
	beacon.mesh = bmesh
	beacon.position = Vector3(-4.2, 1.8, -3.5)
	beacon.rotation = Vector3(0.0, 0.52, 0.0)
	var bmat := StandardMaterial3D.new()
	bmat.albedo_color = Color(0.95, 0.28, 0.10)
	bmat.emission_enabled = true
	bmat.emission = Color(1.0, 0.34, 0.10)
	bmat.emission_energy_multiplier = 2.0
	beacon.material_override = bmat
	openworld_root.add_child(beacon)

	# 4. Interactive Stylized Grass Field (MultiMesh of tapered 3-blade tufts)
	var grass_mm := MultiMeshInstance3D.new()
	var mm := MultiMesh.new()
	mm.transform_format = MultiMesh.TRANSFORM_3D
	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)
	for b_idx in range(3):
		var ang := float(b_idx) * (TAU / 3.0) + 0.3
		var ca := cos(ang)
		var sa := sin(ang)
		var ox := ca * 0.04
		var oz := sa * 0.04
		var hw := 0.032
		var h := 0.38 + float(b_idx) * 0.06
		var lean := 0.09
		var tx := -sa
		var tz := ca
		var p0 := Vector3(ox - tx * hw, 0.0, oz - tz * hw)
		var p1 := Vector3(ox + tx * hw, 0.0, oz + tz * hw)
		var p2 := Vector3(ox - tx * (hw * 0.55) + ca * (lean * 0.35), h * 0.52, oz - tz * (hw * 0.55) + sa * (lean * 0.35))
		var p3 := Vector3(ox + tx * (hw * 0.55) + ca * (lean * 0.35), h * 0.52, oz + tz * (hw * 0.55) + sa * (lean * 0.35))
		var p4 := Vector3(ox + ca * lean, h, oz + sa * lean)
		st.set_normal(Vector3.UP)
		st.set_uv(Vector2(0.0, 1.0)); st.add_vertex(p0)
		st.set_uv(Vector2(1.0, 1.0)); st.add_vertex(p1)
		st.set_uv(Vector2(0.0, 0.45)); st.add_vertex(p2)
		st.set_uv(Vector2(1.0, 1.0)); st.add_vertex(p1)
		st.set_uv(Vector2(1.0, 0.45)); st.add_vertex(p3)
		st.set_uv(Vector2(0.0, 0.45)); st.add_vertex(p2)
		st.set_uv(Vector2(0.0, 0.45)); st.add_vertex(p2)
		st.set_uv(Vector2(1.0, 0.45)); st.add_vertex(p3)
		st.set_uv(Vector2(0.5, 0.0)); st.add_vertex(p4)
	mm.mesh = st.commit()
	mm.instance_count = 420
	var rng := RandomNumberGenerator.new()
	rng.seed = 2697
	for i in range(420):
		var gx := rng.randf_range(-8.5, 8.5)
		var gz := rng.randf_range(-5.5, 1.2)
		var sc := rng.randf_range(0.7, 1.35)
		var b := Basis(Vector3.UP, rng.randf_range(0.0, TAU)).scaled(Vector3(sc, sc, sc))
		mm.set_instance_transform(i, Transform3D(b, Vector3(gx, 0.0, gz)))
	grass_mm.multimesh = mm
	var gmat := ShaderMaterial.new()
	gmat.shader = GRASS_SHADER
	grass_mm.material_override = gmat
	openworld_root.add_child(grass_mm)

	# 5. Stylized Trees with Clustered Canopy Normals (HGRP_Foliage_Leaf)
	var trunk_mat := StandardMaterial3D.new()
	trunk_mat.albedo_color = Color(0.22, 0.16, 0.12)
	trunk_mat.roughness = 0.9
	var leaf_mat := ShaderMaterial.new()
	leaf_mat.shader = LEAF_SHADER
	for tx in [-5.5, 6.2]:
		var tree := Node3D.new()
		tree.position = Vector3(tx, 0.0, -5.2)
		var trunk := MeshInstance3D.new()
		var cm := CylinderMesh.new()
		cm.top_radius = 0.14
		cm.bottom_radius = 0.24
		cm.height = 2.6
		trunk.mesh = cm
		trunk.position = Vector3(0.0, 1.3, 0.0)
		trunk.material_override = trunk_mat
		tree.add_child(trunk)
		var canopy := MeshInstance3D.new()
		var sm := SphereMesh.new()
		sm.radius = 1.45
		sm.height = 2.2
		canopy.mesh = sm
		canopy.position = Vector3(0.0, 3.0, 0.0)
		canopy.material_override = leaf_mat
		tree.add_child(canopy)
		openworld_root.add_child(tree)

	# 6. 4-Person Active Squad (Slots 0..3 -> 4-slice 1024x1024x4 shadow array + 40 capsules!)
	squad_chars.clear()
	for s in range(4):
		var c := EndFieldRDCCharacterLoader.build_character(_get_extract_dir(), s, squad_tints[s])
		var cr: Node3D = c["root"]
		cr.position = squad_positions[s]
		cr.rotation.y = PI + (0.18 if s == 1 else (-0.22 if s == 2 else 0.0))
		openworld_root.add_child(cr)
		squad_chars.append(c)

func _build_material_lab_scene() -> void:
	material_lab_root = Node3D.new()
	material_lab_root.name = "MaterialLab"
	material_lab_root.visible = false
	add_child(material_lab_root)

	var floor_mi := MeshInstance3D.new()
	var pm := PlaneMesh.new()
	pm.size = Vector2(24, 16)
	floor_mi.mesh = pm
	var fmat := StandardMaterial3D.new()
	fmat.albedo_color = Color(0.18, 0.19, 0.22)
	fmat.roughness = 0.35
	floor_mi.material_override = fmat
	material_lab_root.add_child(floor_mi)

	var lab_specs := [
		["Iridescent Film", Color(0.85, 0.88, 0.95), {"metallic_val": 0.15, "smoothness": 0.92, "spec_ramp_iridescent_mode": true}],
		["Pantyhose Nylon", Color(0.12, 0.10, 0.14), {"enable_pantyhose": true, "pantyhose_spec_int": 0.95, "smoothness": 0.65}],
		["Clearcoat Armor", Color(0.68, 0.10, 0.18), {"metallic_val": 0.65, "smoothness": 0.72, "enable_clearcoat": true, "clearcoat_smoothness": 0.96}],
		["Originium Erosion", Color(0.32, 0.34, 0.38), {"enable_erosion": true, "erosion_amount": 0.75, "smoothness": 0.78}],
		["VFX Fresnel Over", Color(0.16, 0.16, 0.20), {"enable_character_vfx": true, "vfx_intensity": 2.2, "smoothness": 0.6}],
		["Wet Rain Coat", Color(0.28, 0.22, 0.34), {"rain_effect_intensity": 1.0, "smoothness": 0.5}],
	]
	for i in range(lab_specs.size()):
		var spec = lab_specs[i]
		var mi := MeshInstance3D.new()
		var sm := SphereMesh.new()
		sm.radius = 0.45
		sm.height = 0.9
		mi.mesh = sm
		mi.position = Vector3((i - 2.5) * 1.25, 0.85, 0.0)
		mi.layers = 1 | (1 << 12)
		var mat := ShaderMaterial.new()
		mat.shader = CLOTH_SHADER
		mat.set_shader_parameter("base_color", spec[1])
		var params: Dictionary = spec[2]
		for k in params.keys():
			mat.set_shader_parameter(k, params[k])
		mi.material_override = mat
		material_lab_root.add_child(mi)

	# Dual-lobe Kajiya-Kay Hair Test Sphere
	var hair_mi := MeshInstance3D.new()
	var hsm := SphereMesh.new()
	hsm.radius = 0.52
	hsm.height = 1.04
	hair_mi.mesh = hsm
	hair_mi.position = Vector3(0.0, 2.05, -0.5)
	hair_mi.layers = 1 | (1 << 12)
	var hmat := ShaderMaterial.new()
	hmat.shader = HAIR_SHADER
	hmat.set_shader_parameter("base_color", Color(0.82, 0.14, 0.20))
	hmat.set_shader_parameter("anisotropy_intensity", 1.5)
	hair_mi.material_override = hmat
	material_lab_root.add_child(hair_mi)

func _build_hud() -> void:
	var canvas := CanvasLayer.new()
	add_child(canvas)

	hud_panel = PanelContainer.new()
	hud_panel.position = Vector2(16, 16)
	var sb := StyleBoxFlat.new()
	sb.bg_color = Color(0.06, 0.07, 0.09, 0.78)
	sb.corner_radius_top_left = 8
	sb.corner_radius_top_right = 8
	sb.corner_radius_bottom_left = 8
	sb.corner_radius_bottom_right = 8
	sb.content_margin_left = 14
	sb.content_margin_right = 14
	sb.content_margin_top = 10
	sb.content_margin_bottom = 10
	hud_panel.add_theme_stylebox_override("panel", sb)
	canvas.add_child(hud_panel)

	hud_label = Label.new()
	hud_label.add_theme_font_size_override("font_size", 14)
	hud_panel.add_child(hud_label)

func _switch_scene_mode(mode: int) -> void:
	scene_mode = mode
	studio_root.visible = (mode == DemoSceneMode.STUDIO_SHOWCASE)
	openworld_root.visible = (mode == DemoSceneMode.OPENWORLD_SQUAD)
	material_lab_root.visible = (mode == DemoSceneMode.MATERIAL_LAB)
	orbit_fire_light.visible = (mode == DemoSceneMode.OPENWORLD_SQUAD)

	var env := world_env.environment
	if mode == DemoSceneMode.STUDIO_SHOWCASE:
		studio_matcap_mode = true
		env.background_mode = Environment.BG_COLOR
		env.background_color = Color(0.76, 0.78, 0.80)
		env.endfield_gi_mode = Environment.ENDFIELD_GI_STUDIO_MATCAP
		sun_light.light_energy = 1.55
		light_yaw = 0.08
		light_pitch = -0.68
		_set_camera_preset(0)
	elif mode == DemoSceneMode.OPENWORLD_SQUAD:
		studio_matcap_mode = false
		env.background_mode = Environment.BG_SKY
		env.endfield_gi_mode = Environment.ENDFIELD_GI_SCENE
		sun_light.light_energy = 2.2
		light_yaw = 0.75
		light_pitch = -0.45
		_set_camera_preset(2)
	else:
		studio_matcap_mode = false
		env.background_mode = Environment.BG_SKY
		env.endfield_gi_mode = Environment.ENDFIELD_GI_SCENE
		sun_light.light_energy = 1.9
		_set_camera_preset(4)

	_apply_sun_angles()
	_apply_weather_state()
	_submit_endfield_frame_data()
	_update_hud()

func _set_camera_preset(idx: int) -> void:
	cam_preset = idx % 5
	match cam_preset:
		0: # Studio Full Body (matching frame2697.rdc)
			camera.position = Vector3(0.05, 1.02, 2.85)
			camera.look_at(Vector3(0.0, 0.92, 0.0), Vector3.UP)
			camera.fov = 36.0
		1: # Face Close-Up (Draw-Over-Hair, Face SDF, Eye Parallax, Outline FOV check)
			camera.position = Vector3(0.02, 1.56, 0.72)
			camera.look_at(Vector3(0.0, 1.54, 0.0), Vector3.UP)
			camera.fov = 32.0
		2: # Open-World 4-Person Squad Overview (matching frame16851.rdc)
			camera.position = Vector3(0.3, 2.05, 4.6)
			camera.look_at(Vector3(0.0, 0.95, -0.6), Vector3.UP)
			camera.fov = 45.0
		3: # Open-World Water, Puddles, Rain & Lumen Reflections Low Angle
			camera.position = Vector3(3.2, 1.45, 8.2)
			camera.look_at(Vector3(0.0, 0.75, 0.8), Vector3.UP)
			camera.fov = 48.0
		4: # Material Lab Row
			camera.position = Vector3(0.0, 1.65, 5.2)
			camera.look_at(Vector3(0.0, 1.15, 0.0), Vector3.UP)
			camera.fov = 42.0
	var fwd := -camera.global_transform.basis.z
	_cam_yaw = atan2(-fwd.x, -fwd.z)
	_cam_pitch = asin(clampf(fwd.y, -0.99, 0.99))

func _apply_sun_angles() -> void:
	sun_light.rotation = Vector3(light_pitch, light_yaw, 0.0)

func _apply_weather_state() -> void:
	var env := world_env.environment
	var r := 0.95 if rain_enabled else 0.0
	env.endfield_rain_intensity = r
	env.endfield_wet_height = 0.25 if (rain_enabled and scene_mode == DemoSceneMode.OPENWORLD_SQUAD) else -1000.0
	env.endfield_screen_rain_drops = 0.85 if rain_enabled else 0.0
	rain_mesh.visible = rain_enabled and (scene_mode == DemoSceneMode.OPENWORLD_SQUAD)
	sky_mat.set_shader_parameter("storm_darken", 0.72 if rain_enabled else 0.0)

func _submit_endfield_frame_data() -> void:
	# Artist-controlled character shadow light direction (preserve steep studio beauty shadow under skirt/hair)
	var sun_fwd := -sun_light.global_transform.basis.z.normalized()
	var char_l_dir := Vector3(sun_fwd.x, clampf(sun_fwd.y, -0.72, -0.22), sun_fwd.z).normalized()
	var capsules := PackedVector4Array()
	var positions := PackedVector3Array()

	if scene_mode == DemoSceneMode.STUDIO_SHOWCASE:
		RenderingServer.endfield_set_character_slot(0, true, AABB(Vector3(-0.75, -0.05, -0.75), Vector3(1.5, 1.9, 1.5)), char_l_dir, 0.0015)
		for s in range(1, 4):
			RenderingServer.endfield_set_character_slot(s, false, AABB(), char_l_dir, 0.0015)
		capsules.append_array(EndFieldRDCCharacterLoader.build_character_capsules(Vector3.ZERO, 0.0, 0.85))
		positions.append(Vector3.ZERO)
	elif scene_mode == DemoSceneMode.OPENWORLD_SQUAD:
		for s in range(4):
			var p: Vector3 = squad_positions[s]
			RenderingServer.endfield_set_character_slot(s, true, AABB(p + Vector3(-0.75, -0.05, -0.75), Vector3(1.5, 1.9, 1.5)), char_l_dir, 0.0018)
			capsules.append_array(EndFieldRDCCharacterLoader.build_character_capsules(p, 0.0, 0.9))
			positions.append(p)
	else:
		RenderingServer.endfield_set_character_slot(0, true, AABB(Vector3(-4.0, 0.0, -2.0), Vector3(8.0, 3.2, 4.0)), char_l_dir, 0.002)
		for s in range(1, 4):
			RenderingServer.endfield_set_character_slot(s, false, AABB(), char_l_dir, 0.002)

	RenderingServer.endfield_set_capsule_shadows(capsules)
	RenderingServer.endfield_set_character_positions(positions)

func _apply_pass_breakdown() -> void:
	if studio_char.is_empty():
		return
	var step := pass_breakdown_step
	for n in studio_char["body"]:
		n.visible = (step == 0 or step >= 1)
	for n in studio_char["hair"]:
		n.visible = (step == 0 or step >= 2)
	for n in studio_char["outlines"]:
		n.visible = outlines_enabled and (step == 0 or step >= 3)
	for n in studio_char["eyes_brows"]:
		n.visible = (step == 0 or step >= 4)
	for n in studio_char["overlays"]:
		n.visible = (step == 0 or step >= 5)
	for n in studio_char["semitrans_bangs"]:
		n.visible = semitrans_bangs_enabled and (step == 0 or step >= 6)

func _process(delta: float) -> void:
	_time_acc += delta
	if rotate_light:
		light_yaw += delta * 0.45
		_apply_sun_angles()

	if scene_mode == DemoSceneMode.OPENWORLD_SQUAD:
		orbit_fire_light.position = Vector3(cos(_time_acc * 1.1) * 2.4, 1.35, sin(_time_acc * 1.1) * 2.2)
		rain_mesh.position = camera.global_position

	_submit_endfield_frame_data()
	_process_camera_movement(delta)
	_process_auto_verify()

func _process_camera_movement(delta: float) -> void:
	if not _flying:
		return
	var speed := 4.0 * (2.5 if Input.is_key_pressed(KEY_SHIFT) else 1.0)
	var mv := Vector3.ZERO
	if Input.is_key_pressed(KEY_W): mv -= camera.global_transform.basis.z
	if Input.is_key_pressed(KEY_S): mv += camera.global_transform.basis.z
	if Input.is_key_pressed(KEY_A): mv -= camera.global_transform.basis.x
	if Input.is_key_pressed(KEY_D): mv += camera.global_transform.basis.x
	if Input.is_key_pressed(KEY_E): mv += Vector3.UP
	if Input.is_key_pressed(KEY_Q): mv -= Vector3.UP
	if mv.length_squared() > 0.0:
		camera.position += mv.normalized() * speed * delta

func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventMouseButton and event.button_index == MOUSE_BUTTON_RIGHT:
		_flying = event.pressed
		Input.mouse_mode = Input.MOUSE_MODE_CAPTURED if _flying else Input.MOUSE_MODE_VISIBLE
	elif event is InputEventMouseMotion and _flying:
		_cam_yaw -= event.relative.x * 0.003
		_cam_pitch = clampf(_cam_pitch - event.relative.y * 0.003, -1.45, 1.45)
		camera.rotation = Vector3(_cam_pitch, _cam_yaw, 0.0)
	elif event is InputEventKey and event.pressed and not event.echo:
		var vp := get_viewport()
		match event.keycode:
			KEY_F1: _switch_scene_mode(DemoSceneMode.STUDIO_SHOWCASE)
			KEY_F2: _switch_scene_mode(DemoSceneMode.OPENWORLD_SQUAD)
			KEY_F3: _switch_scene_mode(DemoSceneMode.MATERIAL_LAB)
			KEY_0: vp.debug_draw = Viewport.DEBUG_DRAW_DISABLED
			KEY_1: vp.debug_draw = Viewport.DEBUG_DRAW_ENDFIELD_GBUFFER_NORMAL
			KEY_2: vp.debug_draw = Viewport.DEBUG_DRAW_ENDFIELD_SS_SHADOW
			KEY_3: vp.debug_draw = Viewport.DEBUG_DRAW_ENDFIELD_CAPSULE_AO
			KEY_4: vp.debug_draw = Viewport.DEBUG_DRAW_ENDFIELD_STENCIL
			KEY_5: vp.debug_draw = Viewport.DEBUG_DRAW_ENDFIELD_CHAR_SHADOW_ARRAY
			KEY_6: vp.debug_draw = Viewport.DEBUG_DRAW_ENDFIELD_CHAR_GI
			KEY_7: vp.debug_draw = Viewport.DEBUG_DRAW_LUMEN_DIFFUSE_INDIRECT
			KEY_8: vp.debug_draw = Viewport.DEBUG_DRAW_LUMEN_REFLECTIONS
			KEY_9: vp.debug_draw = Viewport.DEBUG_DRAW_LUMEN_DISTANCE_FIELD
			KEY_G:
				studio_matcap_mode = not studio_matcap_mode
				world_env.environment.endfield_gi_mode = Environment.ENDFIELD_GI_STUDIO_MATCAP if studio_matcap_mode else Environment.ENDFIELD_GI_SCENE
			KEY_R:
				rain_enabled = not rain_enabled
				_apply_weather_state()
			KEY_T:
				endfield_tonemap = not endfield_tonemap
				world_env.environment.tonemap_mode = Environment.TONE_MAPPER_ENDFIELD if endfield_tonemap else Environment.TONE_MAPPER_ACES
			KEY_O:
				outlines_enabled = not outlines_enabled
				_apply_pass_breakdown()
			KEY_B:
				semitrans_bangs_enabled = not semitrans_bangs_enabled
				_apply_pass_breakdown()
			KEY_P:
				pass_breakdown_step = (pass_breakdown_step + 1) % 7
				_apply_pass_breakdown()
			KEY_C:
				_set_camera_preset(cam_preset + 1)
			KEY_L:
				rotate_light = not rotate_light
			KEY_H:
				hud_panel.visible = not hud_panel.visible
		_update_hud()

func _update_hud() -> void:
	if hud_label == null:
		return
	var mode_names := ["Studio Showcase (frame2697)", "Open-World 4-Squad + Weather (frame16851)", "Material & Tech Lab"]
	var rdc_tag := "RDC Laevatain Loaded" if studio_char.get("loaded_from_rdc", false) else "Procedural Fallback"
	var gi_tag := "Studio Matcap GI" if studio_matcap_mode else "Scene Lumen GI (HSV Clamp)"
	var dbg_name := _debug_mode_name(get_viewport().debug_draw)
	hud_label.text = (
		"EndField HGRP + Lumen Showcase [%s]\n" % rdc_tag +
		"Scene [F1/F2/F3]: %s  |  View [0-9]: %s\n" % [mode_names[scene_mode], dbg_name] +
		"GI [G]: %s  |  Rain+Lens [R]: %s  |  Tonemap [T]: %s\n" % [gi_tag, "ON" if rain_enabled else "OFF", "EndField" if endfield_tonemap else "ACES"] +
		"Outline [O]: %s  |  Bangs [B]: %s  |  PassStep [P]: %d  |  Cam [C]  Light [L]  HUD [H]" % [
			"ON" if outlines_enabled else "OFF", "ON" if semitrans_bangs_enabled else "OFF", pass_breakdown_step
		]
	)

func _debug_mode_name(d: int) -> String:
	match d:
		Viewport.DEBUG_DRAW_DISABLED: return "Final"
		Viewport.DEBUG_DRAW_ENDFIELD_GBUFFER_NORMAL: return "EF GBuffer Normal"
		Viewport.DEBUG_DRAW_ENDFIELD_SS_SHADOW: return "EF SS Shadow (R:Scene G:Char64)"
		Viewport.DEBUG_DRAW_ENDFIELD_CAPSULE_AO: return "EF Capsule AO"
		Viewport.DEBUG_DRAW_ENDFIELD_STENCIL: return "EF Stencil Bitfield"
		Viewport.DEBUG_DRAW_ENDFIELD_CHAR_SHADOW_ARRAY: return "EF 4x1024 Char Shadow Array"
		Viewport.DEBUG_DRAW_ENDFIELD_CHAR_GI: return "EF Char GI / Matcap"
		Viewport.DEBUG_DRAW_LUMEN_DIFFUSE_INDIRECT: return "Lumen Diffuse Indirect"
		Viewport.DEBUG_DRAW_LUMEN_REFLECTIONS: return "Lumen Reflections"
		Viewport.DEBUG_DRAW_LUMEN_DISTANCE_FIELD: return "Lumen Distance Field"
	return "Other"

func _process_auto_verify() -> void:
	if _auto_verify_stage < 0:
		return
	if _auto_verify_wait > 0:
		_auto_verify_wait -= 1
		return

	var vp := get_viewport()
	hud_panel.visible = false
	var img := vp.get_texture().get_image()

	if _auto_verify_stage == 999:
		img.save_png(_rdc_match_out)
		print("[EndFieldRdcMatch] Saved %s" % _rdc_match_out)
		get_tree().quit(0)
		return

	var shots := [
		["01_studio_final.png", func(): _switch_scene_mode(DemoSceneMode.STUDIO_SHOWCASE); vp.debug_draw = Viewport.DEBUG_DRAW_DISABLED; _set_camera_preset(0)],
		["02_studio_face_closeup.png", func(): _set_camera_preset(1)],
		["03_debug_gbuffer_normal.png", func(): _set_camera_preset(0); vp.debug_draw = Viewport.DEBUG_DRAW_ENDFIELD_GBUFFER_NORMAL],
		["04_debug_ss_shadow.png", func(): vp.debug_draw = Viewport.DEBUG_DRAW_ENDFIELD_SS_SHADOW],
		["05_debug_capsule_ao.png", func(): vp.debug_draw = Viewport.DEBUG_DRAW_ENDFIELD_CAPSULE_AO],
		["06_debug_stencil_bitfield.png", func(): vp.debug_draw = Viewport.DEBUG_DRAW_ENDFIELD_STENCIL],
		["07_debug_char_shadow_array.png", func(): vp.debug_draw = Viewport.DEBUG_DRAW_ENDFIELD_CHAR_SHADOW_ARRAY],
		["08_debug_char_gi.png", func(): vp.debug_draw = Viewport.DEBUG_DRAW_ENDFIELD_CHAR_GI],
		["09_openworld_4squad_clear.png", func(): vp.debug_draw = Viewport.DEBUG_DRAW_DISABLED; rain_enabled = false; _switch_scene_mode(DemoSceneMode.OPENWORLD_SQUAD)],
		["10_openworld_4squad_shadow_array.png", func(): vp.debug_draw = Viewport.DEBUG_DRAW_ENDFIELD_CHAR_SHADOW_ARRAY],
		["11_openworld_4squad_capsule_ao.png", func(): vp.debug_draw = Viewport.DEBUG_DRAW_ENDFIELD_CAPSULE_AO],
		["12_openworld_heavy_rain_water.png", func(): vp.debug_draw = Viewport.DEBUG_DRAW_DISABLED; rain_enabled = true; _apply_weather_state(); _set_camera_preset(3)],
		["13_material_lab.png", func(): rain_enabled = false; _apply_weather_state(); _switch_scene_mode(DemoSceneMode.MATERIAL_LAB)],
	]

	if _auto_verify_stage > 0 and _auto_verify_stage <= shots.size():
		var prev_name: String = shots[_auto_verify_stage - 1][0]
		img.save_png(_auto_verify_dir.path_join(prev_name))
		print("[EndField AutoVerify] Saved ", prev_name)

	if _auto_verify_stage < shots.size():
		var fn: Callable = shots[_auto_verify_stage][1]
		fn.call()
		_auto_verify_stage += 1
		_auto_verify_wait = 12
	else:
		print("[EndField AutoVerify] ALL %d SHOTS COMPLETE!" % shots.size())
		get_tree().quit(0)
