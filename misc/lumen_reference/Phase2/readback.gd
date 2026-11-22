extends CompositorEffect

var destinations := {}
var requested: Array = []
var completed := {}
var error := ""
var shaders: Array[RID] = []
var pipelines: Array[RID] = []
var sampler := RID()


func _render_callback(_type: int, data: RenderData) -> void:
	if destinations.is_empty():
		return
	var targets := destinations
	destinations = {}
	var buffers: RenderSceneBuffersRD = data.get_render_scene_buffers()
	var rd := RenderingServer.get_rendering_device()
	if shaders.is_empty():
		var source := RDShaderSource.new()
		source.source_compute = """
#version 450
layout(local_size_x=8,local_size_y=8) in;
layout(set=0,binding=0) uniform sampler2D input_image;
layout(set=0,binding=1,std430) writeonly buffer Output { vec4 pixels[]; };
void main() {
	ivec2 xy=ivec2(gl_GlobalInvocationID.xy);
	ivec2 size=textureSize(input_image,0);
	if(all(lessThan(xy,size))) pixels[xy.x+xy.y*size.x]=texelFetch(input_image,xy,0);
}
"""
		for unsigned in [false, true]:
			if unsigned:
				source.source_compute = source.source_compute.replace("sampler2D","usampler2D").replace("vec4 pixels[]","uvec4 pixels[]")
			var code := rd.shader_compile_spirv_from_source(source)
			if not code.compile_error_compute.is_empty():
				error = code.compile_error_compute
				return
			shaders.append(rd.shader_create_from_spirv(code))
			pipelines.append(rd.compute_pipeline_create(shaders.back()))
		sampler = rd.sampler_create(RDSamplerState.new())
	for key: String in targets:
		var image: RID
		if key == "final":
			image = buffers.get_color_layer(0)
		elif key == "depth":
			image = buffers.get_depth_layer(0)
		elif key == "native_velocity":
			image = buffers.get_velocity_layer(0)
		else:
			var source: Array = requested.filter(func(s): return s[0] == key)
			var entry: Array = source[0]
			if not buffers.has_texture(entry[1], entry[2]):
				continue
			image = buffers.get_texture_slice(entry[1], entry[2], 0, 0, 1, 1)
		if not image.is_valid():
			error = "No valid texture: " + key
			return
		var format := rd.texture_get_format(image)
		var size := Vector2i(format.width, format.height)
		var data_bytes := size.x * size.y * 16
		var storage := rd.storage_buffer_create(data_bytes)
		var texture := RDUniform.new()
		texture.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
		texture.binding = 0
		texture.add_id(sampler)
		texture.add_id(image)
		var output := RDUniform.new()
		output.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
		output.binding = 1
		output.add_id(storage)
		var index := 1 if key in ["cards_owners", "gb_instance", "gb_instance_properties"] else 0
		var uniform_set := rd.uniform_set_create([texture, output], shaders[index], 0)
		var cmd := rd.compute_list_begin()
		rd.compute_list_bind_compute_pipeline(cmd, pipelines[index])
		rd.compute_list_bind_uniform_set(cmd, uniform_set, 0)
		rd.compute_list_dispatch(cmd, ceili(size.x/8.0), ceili(size.y/8.0), 1)
		rd.compute_list_end()
		var bytes := rd.buffer_get_data(storage)
		rd.free_rid(uniform_set)
		rd.free_rid(storage)
		var file := FileAccess.open(targets[key], FileAccess.WRITE)
		if bytes.size() != data_bytes or file == null:
			error = "Readback failed: " + key
			return
		file.store_buffer(bytes)
		file.close()
		completed[key] = {"width": size.x, "height": size.y, "format": format.format}


func release() -> void:
	var rd := RenderingServer.get_rendering_device()
	for rid: RID in [sampler] + pipelines + shaders:
		if rid.is_valid():
			rd.free_rid(rid)
