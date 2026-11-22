extends Node3D

# Run with the project setting enabled. Texture bytes are read on the render thread.
class Snapshot extends CompositorEffect:
	var requested := false
	var owners := PackedByteArray()
	var albedo := PackedByteArray()
	var depth := PackedByteArray()
	var lighting := PackedByteArray()
	var main_direct := 0.0

	func _render_callback(_type: int, data: RenderData) -> void:
		if not requested:
			return
		requested = false
		var buffers: RenderSceneBuffersRD = data.get_render_scene_buffers()
		var rd := RenderingServer.get_rendering_device()
		if not buffers.has_texture(&"lumen_surface_cache", &"owners"):
			owners.clear()
			return
		owners = rd.texture_get_data(buffers.get_texture(&"lumen_surface_cache", &"owners"), 0)
		albedo = rd.texture_get_data(buffers.get_texture(&"lumen_surface_cache", &"albedo_valid"), 0)
		depth = rd.texture_get_data(buffers.get_texture(&"lumen_surface_cache", &"depth"), 0)
		lighting = rd.texture_get_data(buffers.get_texture(&"lumen_surface_cache", &"direct_diffuse"), 0)
		if buffers.has_texture(&"lumen_deferred", &"direct"):
			var image := buffers.get_texture(&"lumen_deferred", &"direct")
			var size := rd.texture_get_format(image)
			var pixels := rd.texture_get_data(image, 0)
			var center := (size.height / 2) * size.width + size.width / 2
			main_direct = pixels.decode_half(center * 8)

var probe := Snapshot.new()
var camera := Camera3D.new()
var cube := BoxMesh.new()
var focus: MeshInstance3D
var morph: MeshInstance3D
var skinned: MeshInstance3D
var skeleton := Skeleton3D.new()
var sun := DirectionalLight3D.new()
var farthest: MeshInstance3D
var isolated: MeshInstance3D
var assertions := {}
var samples := {}


func instance(mesh: Mesh, x: float, layer := 1) -> MeshInstance3D:
	var node := MeshInstance3D.new()
	node.mesh = mesh
	node.layers = layer
	node.position = Vector3(x, 0, 0)
	add_child(node)
	return node


func build_scene() -> void:
	var world := WorldEnvironment.new()
	world.environment = Environment.new()
	world.compositor = Compositor.new()
	probe.effect_callback_type = CompositorEffect.EFFECT_CALLBACK_TYPE_POST_TRANSPARENT
	world.compositor.compositor_effects = [probe]
	add_child(world)
	camera.fov = 22.0
	camera.position.z = 2.5
	camera.cull_mask = 3
	add_child(camera)
	camera.current = true
	sun.light_cull_mask = 1
	add_child(sun)
	var shader := Shader.new()
	shader.code = """shader_type spatial;
instance uniform vec4 tint = vec4(0.8,0.1,0.1,1.0);
void fragment() { ALBEDO = tint.rgb; }"""
	var material := ShaderMaterial.new()
	material.shader = shader
	focus = instance(cube, 4.0)
	focus.material_override = material
	focus.set_instance_shader_parameter(&"tint", Vector4(0.8, 0.1, 0.1, 1))

	# Relative translation along +Z changes the +Z card's measured ray depth.
	# A fixed conservative AABB holds the capture camera in exactly the same position.
	var mesh := ArrayMesh.new()
	mesh.blend_shape_mode = Mesh.BLEND_SHAPE_MODE_RELATIVE
	mesh.add_blend_shape(&"offset")
	var base := cube.get_mesh_arrays()
	var shape := []
	shape.resize(Mesh.ARRAY_MAX)
	var positions := PackedVector3Array()
	positions.resize(base[Mesh.ARRAY_VERTEX].size())
	positions.fill(Vector3(0, 0, 0.35))
	shape[Mesh.ARRAY_VERTEX] = positions
	var normals := PackedVector3Array()
	normals.resize(positions.size())
	shape[Mesh.ARRAY_NORMAL] = normals
	var tangents := PackedFloat32Array()
	tangents.resize(positions.size() * 4)
	shape[Mesh.ARRAY_TANGENT] = tangents
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, base, [shape])
	morph = instance(mesh, 6.0)
	morph.custom_aabb = AABB(Vector3(-1, -1, -1), Vector3(2, 2, 2))
	isolated = instance(cube, 8.0, 2)
	var bones := PackedInt32Array()
	var weights := PackedFloat32Array()
	bones.resize(positions.size() * 4)
	weights.resize(positions.size() * 4)
	for vertex in positions.size():
		weights[vertex * 4] = 1
	base[Mesh.ARRAY_BONES] = bones
	base[Mesh.ARRAY_WEIGHTS] = weights
	var bone_mesh := ArrayMesh.new()
	bone_mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, base)
	skinned = instance(bone_mesh, 10.0)
	skinned.custom_aabb = morph.custom_aabb
	skeleton.add_bone("root")
	skinned.add_child(skeleton)
	var skin := Skin.new()
	skin.add_bind(0, Transform3D.IDENTITY)
	skinned.skeleton = skinned.get_path_to(skeleton)
	skinned.skin = skin
	for i in range(68):
		farthest = instance(cube, 12.0 + 2 * i)


func snap(label: String, frames: int) -> Dictionary:
	for i in frames:
		await RenderingServer.frame_post_draw
	probe.requested = true
	await RenderingServer.frame_post_draw
	var result := {}
	for page in range(probe.owners.size() / 16):
		var offset := page * 16
		var revision := probe.owners.decode_u32(offset + 12)
		if revision == 0:
			continue
		var id := probe.owners.decode_u64(offset)
		if not result.has(id):
			result[id] = { "faces": 0 }
		result[id].faces += 1
		if probe.owners.decode_u32(offset + 8) == 4:
			var pixel := ((page / 24 * 32 + 16) * 768 + page % 24 * 32 + 16) * 4
			result[id].red = probe.albedo[pixel] / 255.0
			result[id].green = probe.albedo[pixel + 1] / 255.0
			result[id].depth = probe.depth.decode_float(pixel)
			result[id].lighting = probe.lighting.decode_half(2 * pixel)
			result[id].revision = revision
	samples[label] = {
		"main_direct": probe.main_direct,
		"residents": result.size(), "focus": result.get(focus.get_instance().get_id(), {}),
		"morph": result.get(morph.get_instance().get_id(), {}),
		"skinned": result.get(skinned.get_instance().get_id(), {}),
		"farthest": result.get(farthest.get_instance().get_id(), {}),
		"isolated": result.get(isolated.get_instance().get_id(), {}),
	}
	return result


func _ready() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() != 1:
		get_tree().quit(2)
		return
	build_scene()
	var focus_id := focus.get_instance().get_id()
	var morph_id := morph.get_instance().get_id()
	var skin_id := skinned.get_instance().get_id()
	var far_id := farthest.get_instance().get_id()
	var isolated_id := isolated.get_instance().get_id()
	var first := await snap("initial", 50)
	assertions.offscreen = not camera.is_position_in_frustum(focus.position) and not camera.is_position_in_frustum(morph.position)
	assertions.initial_budget = first.size() == 64 and not first.has(far_id)
	assertions.six_faces = first.size() > 0 and first.values().all(func(row): return row.faces == 6)
	focus.set_instance_shader_parameter(&"tint", Vector4(0.1, 0.8, 0.1, 1))
	morph.set_blend_shape_value(0, 1.0)
	skeleton.set_bone_pose_position(0, Vector3(0, 0, 0.24))
	sun.light_cull_mask = 2
	var edited := await snap("edited", 8)
	assertions.instance_uniform = first.has(focus_id) and edited.has(focus_id) and first[focus_id].red > 0.7 and edited[focus_id].green > 0.7 and edited[focus_id].red < 0.2
	assertions.offscreen_deformation = first.has(morph_id) and edited.has(morph_id) and absf(first[morph_id].depth - edited[morph_id].depth - 0.35) < 0.035
	assertions.offscreen_skinning = first.has(skin_id) and edited.has(skin_id) and absf(first[skin_id].depth - edited[skin_id].depth - 0.24) < 0.035
	assertions.light_mask = first.has(focus_id) and edited.has(focus_id) and first[focus_id].lighting > 0.1 and edited[focus_id].lighting < 0.001 and first[isolated_id].lighting < 0.001 and edited[isolated_id].lighting > 0.1
	camera.position.x = farthest.position.x
	var swapped := await snap("relocated", 50)
	assertions.eviction = swapped.size() == 64 and swapped.has(far_id) and not swapped.has(focus_id)
	camera.position.x = 0
	camera.cull_mask = 2
	var isolated_view := await snap("layer_2", 5)
	assertions.camera_mask = isolated_view.size() == 1 and isolated_view.has(isolated_id)
	camera.cull_mask = 3
	var restored := await snap("restored", 50)
	assertions.reentry = restored.size() == 64 and restored.has(focus_id) and not restored.has(far_id) and restored[focus_id].green > 0.7
	camera.position.x = isolated.position.x
	sun.visible = false
	var spot := SpotLight3D.new()
	spot.position = isolated.position + Vector3(0, 0, 2)
	spot.spot_range = 8
	spot.spot_angle = 25
	spot.light_energy = 4
	spot.visible = false
	add_child(spot)
	var area := AreaLight3D.new()
	area.position = spot.position
	area.area_size = Vector2(1, 1)
	area.area_range = 8
	area.light_energy = 4
	area.visible = false
	add_child(area)
	await snap("lights_off", 4)
	spot.visible = true
	await snap("spot_on", 4)
	spot.rotation.y = PI
	await snap("spot_reversed", 4)
	spot.visible = false
	area.visible = true
	await snap("area_on", 4)
	area.area_attenuation = 3.0
	await snap("area_steep", 4)
	area.rotation.y = PI
	await snap("area_reversed", 4)
	for kind: String in ["spot", "area"]:
		var lit: Dictionary = samples[kind + "_on"]
		var reversed_light: Dictionary = samples[kind + "_reversed"]
		assertions[kind + "_primary"] = lit.main_direct > samples.lights_off.main_direct + 0.02 and reversed_light.main_direct < lit.main_direct * 0.1
		assertions[kind + "_cards"] = lit.isolated.lighting > samples.lights_off.isolated.lighting + 0.02 and reversed_light.isolated.lighting < lit.isolated.lighting * 0.1
	assertions.area_decay_primary = samples.area_steep.main_direct > 0.02 and samples.area_steep.main_direct < samples.area_on.main_direct * 0.7
	assertions.area_decay_cards = samples.area_steep.isolated.lighting > 0.02 and samples.area_steep.isolated.lighting < samples.area_on.isolated.lighting * 0.7
	var file := FileAccess.open(args[0], FileAccess.WRITE)
	file.store_string(JSON.stringify({ "gpu": RenderingServer.get_video_adapter_name(), "driver": RenderingServer.get_current_rendering_driver_name(), "instances": 72, "checks": assertions, "measurements": samples }, "  "))
	file.close()
	get_tree().quit(0 if assertions.values().all(func(ok): return ok) else 1)
