extends RefCounted
class_name EndFieldRDCCharacterLoader

const SKIN_SHADER = preload("res://shaders/character/endfield_character_skin.gdshader")
const HAIR_SHADER = preload("res://shaders/character/endfield_character_hair.gdshader")
const HAIR_SEMITRANS_SHADER = preload("res://shaders/character/endfield_character_hair_semitrans.gdshader")
const EYE_SHADER = preload("res://shaders/character/endfield_character_eye.gdshader")
const CLOTH_SHADER = preload("res://shaders/character/endfield_character_cloth.gdshader")
const OVERLAY_SHADOW_SHADER = preload("res://shaders/character/endfield_character_overlay_shadow.gdshader")
const OUTLINE_SHADER = preload("res://shaders/character/endfield_character_outline.gdshader")
const WEAPON_FLAME_SHADER = preload("res://shaders/character/endfield_weapon_flame.gdshader")
const CLOTH_TRANS_SHADER = preload("res://shaders/character/endfield_character_cloth_trans.gdshader")

static var _tex_cache: Dictionary = {}

static func load_external_texture(abs_path: String) -> ImageTexture:
	if abs_path.is_empty() or not FileAccess.file_exists(abs_path):
		return null
	if _tex_cache.has(abs_path):
		return _tex_cache[abs_path]
	var img := Image.load_from_file(abs_path)
	if img == null or img.is_empty():
		return null
	var tex := ImageTexture.create_from_image(img)
	_tex_cache[abs_path] = tex
	return tex

static func _pick_tex_by_size(part_textures: Dictionary, width: int, height: int, format_substr: String = "") -> String:
	for k in part_textures.keys():
		var info: Dictionary = part_textures[k]
		if int(info.get("width", 0)) == width and int(info.get("height", 0)) == height:
			if format_substr.is_empty() or String(info.get("format", "")).contains(format_substr):
				return String(info.get("path", ""))
	return ""

static func load_studio_matcap(_extract_dir: String) -> ImageTexture:
	# Generate a clean EndField Studio Showcase diffuse hemisphere softbox matcap
	# (neutral-warm overhead key + soft cool studio fill + gentle floor bounce).
	var sz := 128
	var img := Image.create(sz, sz, false, Image.FORMAT_RGBA8)
	for y in range(sz):
		var ny := 1.0 - (float(y) + 0.5) / float(sz) * 2.0
		for x in range(sz):
			var nx := (float(x) + 0.5) / float(sz) * 2.0 - 1.0
			var r2 := nx * nx + ny * ny
			var nz := sqrt(maxf(1.0 - minf(r2, 1.0), 0.0))
			var n := Vector3(nx, ny, nz).normalized()
			var up := clampf(n.y * 0.5 + 0.5, 0.0, 1.0)
			var key := pow(clampf(n.dot(Vector3(0.45, 0.65, 0.60).normalized()), 0.0, 1.0), 2.2)
			var fill := clampf(n.dot(Vector3(-0.65, 0.20, 0.73).normalized()), 0.0, 1.0)
			var rim := pow(1.0 - nz, 3.0) * 0.14
			var col := Color(0.56, 0.58, 0.62).lerp(Color(0.92, 0.94, 0.96), up)
			col += Color(0.22, 0.21, 0.20) * key + Color(0.10, 0.11, 0.13) * fill + Color(0.14, 0.14, 0.16) * rim
			img.set_pixel(x, y, Color(clampf(col.r, 0.0, 1.0), clampf(col.g, 0.0, 1.0), clampf(col.b, 0.0, 1.0), 1.0))
	return ImageTexture.create_from_image(img)

static func build_character(extract_dir: String, slot_index: int = 0, tint_override: Color = Color.WHITE) -> Dictionary:
	var root := Node3D.new()
	root.name = "EndFieldChar_Slot%d" % slot_index
	var layer_mask: int = 1 | (1 << (12 + clampi(slot_index, 0, 3)))
	var outline_nodes: Array[Node3D] = []
	var semitrans_bang_nodes: Array[Node3D] = []
	var overlay_nodes: Array[MeshInstance3D] = []
	var hair_nodes: Array[MeshInstance3D] = []
	var eye_brow_nodes: Array[MeshInstance3D] = []
	var body_nodes: Array[MeshInstance3D] = []
	var part_groups := {
		"root": root,
		"outlines": outline_nodes,
		"semitrans_bangs": semitrans_bang_nodes,
		"overlays": overlay_nodes,
		"hair": hair_nodes,
		"eyes_brows": eye_brow_nodes,
		"body": body_nodes,
		"loaded_from_rdc": false,
		"height": 1.72,
	}

	var manifest_path := extract_dir.path_join("manifest.json")
	if not FileAccess.file_exists(manifest_path):
		_build_fallback_character(root, layer_mask, part_groups, tint_override)
		return part_groups

	var manifest = JSON.parse_string(FileAccess.get_file_as_string(manifest_path))
	if typeof(manifest) != TYPE_DICTIONARY:
		_build_fallback_character(root, layer_mask, part_groups, tint_override)
		return part_groups

	var sem: Dictionary = manifest.get("semantic_textures", {})
	var parts: Array = manifest.get("parts", [])
	part_groups["height"] = float(manifest.get("height_meters", 1.72))

	var skin_lut := load_external_texture(extract_dir.path_join(String(sem.get("skin_shadow_3dlut", ""))))
	var skin_ramp := load_external_texture(extract_dir.path_join(String(sem.get("skin_diff_ramp", ""))))
	var cloth_lut := load_external_texture(extract_dir.path_join(String(sem.get("cloth_shadow_3dlut", ""))))
	var cloth_ramp := load_external_texture(extract_dir.path_join(String(sem.get("cloth_diff_ramp", ""))))
	var cloth_spec_ramp := load_external_texture(extract_dir.path_join(String(sem.get("cloth_spec_ramp", ""))))
	var hair_ramp := load_external_texture(extract_dir.path_join(String(sem.get("hair_diff_ramp", ""))))
	var hair_spec_ramp := load_external_texture(extract_dir.path_join(String(sem.get("hair_spec_ramp", ""))))
	var eye_ramp := load_external_texture(extract_dir.path_join(String(sem.get("eye_diff_ramp", ""))))
	var studio_cubemap := load_external_texture(extract_dir.path_join(String(sem.get("studio_env_cubemap", ""))))

	var gltf_loaded_any := false
	for p in parts:
		var pname: String = String(p.get("name", "part"))
		var pshader: String = String(p.get("shader", "cloth"))
		var glb_path := extract_dir.path_join(String(p.get("mesh", "")))
		if not FileAccess.file_exists(glb_path):
			continue

		var gltf := GLTFDocument.new()
		var state := GLTFState.new()
		var err := gltf.append_from_file(glb_path, state)
		if err != OK:
			continue
		var scene_node := gltf.generate_scene(state)
		if scene_node == null:
			continue

		var mesh_inst := _find_first_mesh_instance(scene_node)
		if mesh_inst == null or mesh_inst.mesh == null:
			scene_node.queue_free()
			continue

		var mesh: Mesh = mesh_inst.mesh
		scene_node.queue_free()
		gltf_loaded_any = true

		var mi := MeshInstance3D.new()
		mi.name = pname
		mi.mesh = mesh
		mi.layers = layer_mask
		mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_DOUBLE_SIDED if String(p.get("cull", "back")) == "disabled" else GeometryInstance3D.SHADOW_CASTING_SETTING_ON

		var ptex: Dictionary = p.get("textures", {})
		var mat := ShaderMaterial.new()
		var albedo_tex: ImageTexture = null

		match pshader:
			"face":
				mat.shader = SKIN_SHADER
				albedo_tex = load_external_texture(extract_dir.path_join(String(sem.get("face_albedo", ""))))
				mat.set_shader_parameter("base_map", albedo_tex)
				mat.set_shader_parameter("base_color", Color.WHITE.lerp(tint_override, 0.15))
				if skin_lut:
					mat.set_shader_parameter("use_shadow_lut", true)
					mat.set_shader_parameter("shadow_lut_tex", skin_lut)
				if skin_ramp:
					mat.set_shader_parameter("use_diff_ramp", true)
					mat.set_shader_parameter("diff_ramp_map", skin_ramp)
				var sdf_lm := load_external_texture(extract_dir.path_join(String(sem.get("face_sdf_lightmap", ""))))
				var sdf_m := load_external_texture(extract_dir.path_join(String(sem.get("face_sdf_mask", ""))))
				var fhi := load_external_texture(extract_dir.path_join(String(sem.get("face_highlight_map", ""))))
				if sdf_lm and sdf_m:
					mat.set_shader_parameter("use_sdf_lightmap", true)
					mat.set_shader_parameter("sdf_lightmap", sdf_lm)
					mat.set_shader_parameter("sdf_mask", sdf_m)
				if fhi:
					mat.set_shader_parameter("use_face_highlight", true)
					mat.set_shader_parameter("face_highlight_map", fhi)
				mat.render_priority = 1
				body_nodes.append(mi)

			"skin":
				mat.shader = SKIN_SHADER
				albedo_tex = load_external_texture(extract_dir.path_join(String(sem.get("skin_albedo", ""))))
				var skin_nrm := load_external_texture(extract_dir.path_join(String(sem.get("skin_normal", ""))))
				mat.set_shader_parameter("base_map", albedo_tex)
				mat.set_shader_parameter("base_color", Color.WHITE.lerp(tint_override, 0.15))
				if skin_lut:
					mat.set_shader_parameter("use_shadow_lut", true)
					mat.set_shader_parameter("shadow_lut_tex", skin_lut)
				if skin_ramp:
					mat.set_shader_parameter("use_diff_ramp", true)
					mat.set_shader_parameter("diff_ramp_map", skin_ramp)
				if skin_nrm:
					mat.set_shader_parameter("use_bump_map", true)
					mat.set_shader_parameter("bump_map", skin_nrm)
				mat.render_priority = 1
				body_nodes.append(mi)

			"brow":
				mat.shader = EYE_SHADER
				albedo_tex = load_external_texture(extract_dir.path_join(String(sem.get("face_albedo", ""))))
				mat.set_shader_parameter("is_brow", true)
				mat.set_shader_parameter("base_map", albedo_tex)
				mat.set_shader_parameter("parallax_scale", 0.0)
				mat.set_shader_parameter("eye_highlight_strength", 0.0)
				if skin_lut:
					mat.set_shader_parameter("use_shadow_lut", true)
					mat.set_shader_parameter("shadow_lut_tex", skin_lut)
				if eye_ramp:
					mat.set_shader_parameter("use_diff_ramp", true)
					mat.set_shader_parameter("diff_ramp_map", eye_ramp)
				mat.render_priority = 0
				eye_brow_nodes.append(mi)

			"eye":
				mat.shader = EYE_SHADER
				albedo_tex = load_external_texture(extract_dir.path_join(String(sem.get("eye_albedo", ""))))
				var emat := load_external_texture(extract_dir.path_join(String(sem.get("eye_matcap", ""))))
				mat.set_shader_parameter("base_map", albedo_tex)
				if emat:
					mat.set_shader_parameter("use_matcap", true)
					mat.set_shader_parameter("matcap_tex", emat)
				if eye_ramp:
					mat.set_shader_parameter("use_diff_ramp", true)
					mat.set_shader_parameter("diff_ramp_map", eye_ramp)
				mat.set_shader_parameter("parallax_scale", 0.15)
				mat.render_priority = 0
				eye_brow_nodes.append(mi)

			"hair":
				mat.shader = HAIR_SHADER
				albedo_tex = load_external_texture(extract_dir.path_join(String(sem.get("hair_albedo", ""))))
				var h_mg := load_external_texture(extract_dir.path_join(String(sem.get("hair_metallic_gloss", ""))))
				var h_sn := load_external_texture(extract_dir.path_join(String(sem.get("hair_split_normal", ""))))
				var h_ln := load_external_texture(extract_dir.path_join(String(sem.get("hair_line_or_stroke", ""))))
				var h_bm := load_external_texture(extract_dir.path_join(String(ptex.get("gbuffer_t2", {}).get("path", ""))))
				mat.set_shader_parameter("base_map", albedo_tex)
				mat.set_shader_parameter("hair_base_tint", tint_override)
				if h_mg:
					mat.set_shader_parameter("use_metallic_gloss_map", true)
					mat.set_shader_parameter("metallic_gloss_map", h_mg)
				if h_sn:
					mat.set_shader_parameter("use_split_normal", true)
					mat.set_shader_parameter("split_normal_map", h_sn)
				if h_ln:
					mat.set_shader_parameter("use_line_map", true)
					mat.set_shader_parameter("line_map", h_ln)
				if h_bm:
					mat.set_shader_parameter("use_hair_brow_mask", true)
					mat.set_shader_parameter("hair_brow_mask", h_bm)
				if hair_ramp:
					mat.set_shader_parameter("use_diff_ramp", true)
					mat.set_shader_parameter("diff_ramp_map", hair_ramp)
				if hair_spec_ramp:
					mat.set_shader_parameter("use_spec_ramp", true)
					mat.set_shader_parameter("spec_ramp_map", hair_spec_ramp)
				mat.render_priority = 3
				hair_nodes.append(mi)

				# Step 4 Semi-Transparent Bangs Over Brows (Depth=Greater + AlphaBlend)
				var bang_mi := MeshInstance3D.new()
				bang_mi.name = pname + "_semitrans_bangs"
				bang_mi.mesh = mesh
				bang_mi.layers = layer_mask
				bang_mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
				var bang_mat := ShaderMaterial.new()
				bang_mat.shader = HAIR_SEMITRANS_SHADER
				bang_mat.set_shader_parameter("base_map", albedo_tex)
				bang_mat.set_shader_parameter("base_color", tint_override)
				bang_mat.set_shader_parameter("bang_alpha", 0.44)
				if h_bm:
					bang_mat.set_shader_parameter("use_hair_brow_mask", true)
					bang_mat.set_shader_parameter("hair_brow_mask", h_bm)
				if hair_ramp:
					bang_mat.set_shader_parameter("use_diff_ramp", true)
					bang_mat.set_shader_parameter("diff_ramp_map", hair_ramp)
				bang_mat.render_priority = 9
				bang_mi.material_override = bang_mat
				root.add_child(bang_mi)
				semitrans_bang_nodes.append(bang_mi)

			"overlay_shadow":
				mat.shader = OVERLAY_SHADOW_SHADER
				var okey := "overlay_shadow_a" if pname.ends_with("_a") else "overlay_shadow_b"
				albedo_tex = load_external_texture(extract_dir.path_join(String(sem.get(okey, ""))))
				mat.set_shader_parameter("base_map", albedo_tex)
				mat.render_priority = 8
				mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
				overlay_nodes.append(mi)

			"prop_deferred":
				var pmat := StandardMaterial3D.new()
				var rel_palb := String(ptex.get("texture0", {}).get("path", ""))
				if rel_palb.is_empty():
					rel_palb = _pick_tex_by_size(ptex, 1024, 1024, "SRGB")
				var rel_pnrm := String(ptex.get("texture1", {}).get("path", ""))
				albedo_tex = load_external_texture(extract_dir.path_join(rel_palb))
				var pnrm_tex := load_external_texture(extract_dir.path_join(rel_pnrm))
				if albedo_tex:
					pmat.albedo_texture = albedo_tex
				if pnrm_tex:
					pmat.normal_enabled = true
					pmat.normal_texture = pnrm_tex
				pmat.albedo_color = Color(0.62, 0.66, 0.67)
				pmat.roughness = 0.42
				pmat.metallic = 0.02
				mi.material_override = pmat
				root.add_child(mi)
				body_nodes.append(mi)
				continue

			"weapon_flame":
				mat.shader = WEAPON_FLAME_SHADER
				var f_tex := load_external_texture(extract_dir.path_join(String(ptex.get("texture0", {}).get("path", ""))))
				var m_tex := load_external_texture(extract_dir.path_join(String(ptex.get("texture2", {}).get("path", ""))))
				var n_tex := load_external_texture(extract_dir.path_join(String(ptex.get("texture3", {}).get("path", ""))))
				if f_tex:
					mat.set_shader_parameter("fire_tex", f_tex)
				if m_tex:
					mat.set_shader_parameter("mask_tex", m_tex)
				if n_tex:
					mat.set_shader_parameter("noise_tex", n_tex)
				mat.set_shader_parameter("intensity", 3.2 if pname.ends_with("_a") else 3.8)
				mat.render_priority = 10
				mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
				mi.material_override = mat
				root.add_child(mi)
				overlay_nodes.append(mi)
				continue

			"cloth_trans":
				var tmat := ShaderMaterial.new()
				tmat.shader = CLOTH_TRANS_SHADER
				var rel_talb := String(ptex.get("texture14", {}).get("path", ""))
				if rel_talb.is_empty():
					rel_talb = _pick_tex_by_size(ptex, 2048, 2048, "SRGB")
				var rel_tnrm := String(ptex.get("texture16", {}).get("path", ""))
				albedo_tex = load_external_texture(extract_dir.path_join(rel_talb))
				var tnrm_tex := load_external_texture(extract_dir.path_join(rel_tnrm))
				if albedo_tex:
					tmat.set_shader_parameter("base_map", albedo_tex)
				if tnrm_tex:
					tmat.set_shader_parameter("use_bump_map", true)
					tmat.set_shader_parameter("bump_map", tnrm_tex)
				tmat.set_shader_parameter("tint_color", Color(0.22, 0.14, 0.20, 0.66))
				tmat.render_priority = 6
				mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
				mi.material_override = tmat
				root.add_child(mi)
				body_nodes.append(mi)
				continue

			_: # cloth - bind exact Albedo/MetallicGloss/Normal slots (avoiding shared noise masks tex_139/tex_133)
				mat.shader = CLOTH_SHADER
				var rel_alb := ""
				var rel_mg := ""
				var rel_nrm := ""
				var rel_emit := ""
				var rel_flame_edge := ""
				if pname == "cloth_02_coat":
					rel_alb = String(ptex.get("texture11", {}).get("path", ""))
					rel_mg = String(ptex.get("texture12", {}).get("path", ""))
					rel_nrm = String(ptex.get("texture13", {}).get("path", ""))
					rel_emit = String(ptex.get("texture14", {}).get("path", ""))
				else:
					rel_alb = String(ptex.get("texture10", {}).get("path", ""))
					rel_mg = String(ptex.get("texture11", {}).get("path", ""))
					rel_nrm = String(ptex.get("texture12", {}).get("path", ""))
					rel_emit = String(ptex.get("texture13", {}).get("path", ""))
					rel_flame_edge = String(ptex.get("texture17", {}).get("path", ""))
				if rel_alb.is_empty():
					rel_alb = _pick_tex_by_size(ptex, 2048, 2048, "SRGB")
				if rel_alb.is_empty():
					rel_alb = _pick_tex_by_size(ptex, 1024, 1024, "SRGB")

				albedo_tex = load_external_texture(extract_dir.path_join(rel_alb))
				var mg_tex := load_external_texture(extract_dir.path_join(rel_mg))
				var nrm_tex := load_external_texture(extract_dir.path_join(rel_nrm))
				var emit_tex := load_external_texture(extract_dir.path_join(rel_emit))
				var flame_edge_tex := load_external_texture(extract_dir.path_join(rel_flame_edge))
				if albedo_tex:
					mat.set_shader_parameter("base_map", albedo_tex)
				mat.set_shader_parameter("base_color", tint_override)
				if mg_tex:
					mat.set_shader_parameter("use_metallic_gloss_map", true)
					mat.set_shader_parameter("metallic_gloss_map", mg_tex)
				if nrm_tex:
					mat.set_shader_parameter("use_bump_map", true)
					mat.set_shader_parameter("bump_map", nrm_tex)
				if emit_tex:
					mat.set_shader_parameter("use_emission", true)
					mat.set_shader_parameter("emission_map", emit_tex)
					mat.set_shader_parameter("emission_color", Color(1.0, 0.90, 0.82))
					mat.set_shader_parameter("emission_brightness", 1.3 if pname == "cloth_02_coat" else 2.8)
				if flame_edge_tex:
					mat.set_shader_parameter("use_flame_edge_mask", true)
					mat.set_shader_parameter("flame_edge_map", flame_edge_tex)
					mat.set_shader_parameter("flame_edge_brightness", 0.72)
					# Exact cb5[20].w: 0.0 on cloth_03_acc_a (EID 981), 1.0 on cloth_04_acc_b (EID 996)
					mat.set_shader_parameter("flame_edge_invert_fresnel", pname == "cloth_04_acc_b")
				if studio_cubemap:
					mat.set_shader_parameter("use_env_cubemap", true)
					mat.set_shader_parameter("env_cubemap_equirect", studio_cubemap)
					mat.set_shader_parameter("env_cubemap_intensity", 0.28)
				if cloth_lut:
					mat.set_shader_parameter("use_shadow_lut", true)
					mat.set_shader_parameter("shadow_lut_tex", cloth_lut)
				if cloth_ramp:
					mat.set_shader_parameter("use_diff_ramp", true)
					mat.set_shader_parameter("diff_ramp_map", cloth_ramp)
				if cloth_spec_ramp:
					mat.set_shader_parameter("use_spec_ramp", true)
					mat.set_shader_parameter("spec_ramp_map", cloth_spec_ramp)
				mat.render_priority = 2
				body_nodes.append(mi)

		mi.material_override = mat
		root.add_child(mi)

		# Lit Screen-Space Constant-Width Outline Pass for body, face, skin, cloth, and hair
		if pshader in ["face", "skin", "cloth", "hair"]:
			var out_mi := MeshInstance3D.new()
			out_mi.name = pname + "_outline"
			out_mi.mesh = mesh
			out_mi.layers = layer_mask
			out_mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
			var omat := ShaderMaterial.new()
			omat.shader = OUTLINE_SHADER
			if albedo_tex:
				omat.set_shader_parameter("base_map", albedo_tex)
			omat.set_shader_parameter("base_color", tint_override)
			# Exact frame2697.rdc cb2[8] & cb5[8] per-part outline parameters:
			# cloth/skin: width=0.6, sat=1.5; face/hair: width=0.5, sat=1.5/1.2; brightness=0.50
			omat.set_shader_parameter("outline_width", 0.50 if pshader in ["face", "hair"] else 0.60)
			omat.set_shader_parameter("outline_offset_z", 0.08 if pshader in ["face", "skin"] else 0.0)
			omat.set_shader_parameter("outline_color_brightness", 0.50)
			omat.set_shader_parameter("outline_color_saturation", 1.20 if pshader == "hair" else 1.50)
			if pshader == "hair" and hair_ramp:
				omat.set_shader_parameter("use_diff_ramp", true)
				omat.set_shader_parameter("diff_ramp_map", hair_ramp)
			elif cloth_ramp:
				omat.set_shader_parameter("use_diff_ramp", true)
				omat.set_shader_parameter("diff_ramp_map", cloth_ramp)
			omat.render_priority = 7 if pshader == "hair" else 5
			out_mi.material_override = omat
			root.add_child(out_mi)
			outline_nodes.append(out_mi)

	part_groups["loaded_from_rdc"] = gltf_loaded_any
	if not gltf_loaded_any:
		_build_fallback_character(root, layer_mask, part_groups, tint_override)
	return part_groups

static func _find_first_mesh_instance(node: Node) -> MeshInstance3D:
	if node is MeshInstance3D:
		return node
	for child in node.get_children():
		var found := _find_first_mesh_instance(child)
		if found != null:
			return found
	return null

# 20 anatomical bone capsules (matching frame2697.rdc's 20-capsule instanced shadow caster)
static func build_character_capsules(origin: Vector3, yaw: float = 0.0, strength: float = 0.85) -> PackedVector4Array:
	var caps := PackedVector4Array()
	var basis := Basis(Vector3.UP, yaw)
	var defs := [
		# [posA, radius, posB, strength]
		[Vector3(0.0, 0.92, 0.0), 0.15, Vector3(0.0, 1.32, 0.0), strength],       # Torso
		[Vector3(0.0, 1.44, 0.02), 0.12, Vector3(0.0, 1.62, 0.02), strength],     # Head
		[Vector3(-0.11, 0.50, 0.0), 0.095, Vector3(-0.10, 0.88, 0.0), strength],  # L Thigh
		[Vector3(0.11, 0.50, 0.0), 0.095, Vector3(0.10, 0.88, 0.0), strength],    # R Thigh
		[Vector3(-0.12, 0.08, -0.02), 0.075, Vector3(-0.11, 0.48, 0.0), strength],# L Calf
		[Vector3(0.12, 0.08, 0.02), 0.075, Vector3(0.11, 0.48, 0.0), strength],   # R Calf
		[Vector3(-0.12, 0.04, 0.05), 0.06, Vector3(-0.12, 0.04, -0.05), strength],# L Foot
		[Vector3(0.12, 0.04, 0.07), 0.06, Vector3(0.12, 0.04, -0.03), strength],  # R Foot
		[Vector3(-0.24, 1.05, 0.0), 0.065, Vector3(-0.18, 1.32, 0.0), strength],  # L Upper Arm
		[Vector3(0.24, 1.05, 0.0), 0.065, Vector3(0.18, 1.32, 0.0), strength],    # R Upper Arm
	]
	for d in defs:
		var pa: Vector3 = origin + basis * d[0]
		var pb: Vector3 = origin + basis * d[2]
		caps.append(Vector4(pa.x, pa.y, pa.z, float(d[1])))
		caps.append(Vector4(pb.x, pb.y, pb.z, float(d[3])))
	return caps

static func _build_fallback_character(root: Node3D, layer_mask: int, part_groups: Dictionary, tint: Color) -> void:
	# Stylized parametric fallback silhouette if rdc_extracted/ is not present
	var parts_def := [
		["fallback_head", SphereMesh.new(), Vector3(0, 1.54, 0), Vector3(0.14, 0.16, 0.14), SKIN_SHADER, Color(0.96, 0.84, 0.78)],
		["fallback_hair", SphereMesh.new(), Vector3(0, 1.59, -0.03), Vector3(0.17, 0.19, 0.18), HAIR_SHADER, Color(0.75, 0.14, 0.18) * tint],
		["fallback_torso", CapsuleMesh.new(), Vector3(0, 1.08, 0), Vector3(0.22, 0.35, 0.16), CLOTH_SHADER, Color(0.16, 0.15, 0.20) * tint],
		["fallback_skirt", CylinderMesh.new(), Vector3(0, 0.68, 0), Vector3(0.28, 0.26, 0.26), CLOTH_SHADER, Color(0.22, 0.12, 0.24) * tint],
		["fallback_leg_l", CapsuleMesh.new(), Vector3(-0.11, 0.34, 0), Vector3(0.075, 0.34, 0.075), SKIN_SHADER, Color(0.92, 0.78, 0.72)],
		["fallback_leg_r", CapsuleMesh.new(), Vector3(0.11, 0.34, 0), Vector3(0.075, 0.34, 0.075), SKIN_SHADER, Color(0.92, 0.78, 0.72)],
	]
	for pd in parts_def:
		var mi := MeshInstance3D.new()
		mi.name = pd[0]
		mi.mesh = pd[1]
		mi.position = pd[2]
		mi.scale = pd[3]
		mi.layers = layer_mask
		var mat := ShaderMaterial.new()
		mat.shader = pd[4]
		mat.set_shader_parameter("base_color", pd[5])
		mi.material_override = mat
		root.add_child(mi)
		part_groups["body"].append(mi)
