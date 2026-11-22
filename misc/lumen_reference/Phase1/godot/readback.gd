extends CompositorEffect

var output_file := ""
var layers := 0
var clip_planes := Vector2.ZERO
var failure := ""
var shader := RID()
var pipeline := RID()
var sampler := RID()
var output := RID()


func _render_callback(_callback_type: int, render_data: RenderData) -> void:
	if output_file.is_empty() or not failure.is_empty():
		return
	var dest := output_file
	output_file = ""
	var buffers: RenderSceneBuffersRD = render_data.get_render_scene_buffers()
	var rd := RenderingServer.get_rendering_device()
	var size := buffers.get_internal_size()
	var byte_count := size.x * size.y * 16 * layers
	if not shader.is_valid():
		var source := RDShaderSource.new()
		source.source_compute = FileAccess.get_file_as_string("res://readback.glsl.txt")
		var spirv := rd.shader_compile_spirv_from_source(source)
		if not spirv.compile_error_compute.is_empty():
			failure = spirv.compile_error_compute
			return
		shader = rd.shader_create_from_spirv(spirv)
		pipeline = rd.compute_pipeline_create(shader)
		sampler = rd.sampler_create(RDSamplerState.new())
		output = rd.storage_buffer_create(byte_count)

	var color := buffers.get_color_layer(0)
	var textures: Array[RID] = [color, color, color, color, color, color]
	if layers >= 2:
		textures[1] = buffers.get_texture_slice("forward_clustered", "specular", 0, 0, 1, 1)
	if layers >= 3:
		textures[2] = buffers.get_depth_layer(0)
		textures[3] = buffers.get_texture_slice("forward_clustered", "normal_roughness", 0, 0, 1, 1)
		textures[4] = buffers.get_texture_slice("rbgi", "ambient", 0, 0, 1, 1)
		textures[5] = buffers.get_texture_slice("rbgi", "reflection", 0, 0, 1, 1)
	var uniforms: Array[RDUniform] = []
	for index in textures.size():
		if not textures[index].is_valid():
			failure = "Missing native texture at binding %d" % index
			return
		var u := RDUniform.new()
		u.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
		u.binding = index
		u.add_id(sampler)
		u.add_id(textures[index])
		uniforms.append(u)
	var storage := RDUniform.new()
	storage.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
	storage.binding = 6
	storage.add_id(output)
	uniforms.append(storage)
	var uniform_set := rd.uniform_set_create(uniforms, shader, 0)
	var basis := render_data.get_render_scene_data().get_cam_transform().basis
	var params := PackedFloat32Array([basis.x.x, basis.x.y, basis.x.z, 0,
			basis.y.x, basis.y.y, basis.y.z, 0, basis.z.x, basis.z.y, basis.z.z, 0,
			clip_planes.x, clip_planes.y, float(layers), 0]).to_byte_array()
	var cmd := rd.compute_list_begin()
	rd.compute_list_bind_compute_pipeline(cmd, pipeline)
	rd.compute_list_bind_uniform_set(cmd, uniform_set, 0)
	rd.compute_list_set_push_constant(cmd, params, params.size())
	rd.compute_list_dispatch(cmd, ceili(size.x / 8.0), ceili(size.y / 8.0), 1)
	rd.compute_list_end()
	var raw := rd.buffer_get_data(output)
	rd.free_rid(uniform_set)
	var file := FileAccess.open(dest, FileAccess.WRITE)
	if raw.size() != byte_count or file == null:
		failure = "GPU readback or output failed: " + dest
		return
	file.store_buffer(raw)
	file.close()


func release() -> void:
	var rd := RenderingServer.get_rendering_device()
	for item: RID in [output, sampler, pipeline, shader]:
		if item.is_valid():
			rd.free_rid(item)
