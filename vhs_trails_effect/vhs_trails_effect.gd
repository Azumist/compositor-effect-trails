@tool
class_name VHSTrailsEffect extends CompositorEffect

const FLAG_FIRST_FRAME := 1 << 0
const FLAG_LIGHTEN := 1 << 1
const FLAG_ADDITIVE := 1 << 2
const FLAG_SCREEN := 1 << 3

const TEXTURE_FORMAT := RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT

enum Blending {
	LIGHTEN, ADDITIVE, SCREEN
}

## Time in seconds for a trail to fade to half its brightness (0 = no trails)
@export_range(0.0, 5.0, 0.01, "or_greater", "suffix:s") var trail_half_life := 0.16

## Trail brightness intensity multiplier
@export_range(0.0, 1.0) var trail_intensity := 0.05

## Colors darker than this luminance threshold will be ignored
@export_range(0.0, 1.0) var luminance_threshold := 0.01

## How the trails will be blended with the final image
@export var blend_mode := Blending.LIGHTEN

var rd: RenderingDevice

var trails_shader: RID
var trails_pipeline: RID

# mobile renderer path: compute writes into our own texture, a raster pass copies it into the color buffer
var trails_mobile_shader: RID
var trails_mobile_pipeline: RID
var copy_to_color_shader: RID
var copy_to_color_pipeline: RID
var copy_to_color_framebuffer_format := -1
var nearest_sampler: RID

var context := &"Trails"
var texture_trails_history := &"texture_trails_history"
var texture_trails_result := &"texture_trails_result"

const VIEWPORT_TIMEOUT_USEC := 1_000_000

# viewports can share this resource, so state is tracked per viewport:
# RenderSceneBuffersRD instance id -> last render time (usec)
var viewport_last_usec := {}

func _init() -> void:
	effect_callback_type = CompositorEffect.EFFECT_CALLBACK_TYPE_POST_TRANSPARENT
	needs_motion_vectors = false
	rd = RenderingServer.get_rendering_device()
	if !rd: return

	RenderingServer.call_on_render_thread(_initialize_compute)

func _notification(what: int) -> void:
	if what == NOTIFICATION_PREDELETE:
		# pipelines depend on their shaders and get freed together with them, no need to iterate them
		for rid: RID in [trails_shader, trails_mobile_shader, copy_to_color_shader, nearest_sampler]:
			if rid.is_valid():
				rd.free_rid(rid)

###############################################################################
# Everything after this point is designed to run on our rendering thread

func _create_pipeline(shader_file: RDShaderFile, version: StringName = &"") -> Dictionary:
	var shader_spirv: RDShaderSPIRV = shader_file.get_spirv(version)

	if shader_spirv.compile_error_compute != "":
		printerr(shader_spirv.compile_error_compute)
		return {}

	var _shader = rd.shader_create_from_spirv(shader_spirv)
	if !_shader.is_valid():
		printerr("Trails: Invalid shader %s" % shader_file.resource_name)
		return {}

	var _pipeline = rd.compute_pipeline_create(_shader)
	if !_pipeline.is_valid():
		printerr("Trails: Invalid compute pipeline %s" % shader_file.resource_name)
		rd.free_rid(_shader)
		return {}
	
	return {
		&"shader": _shader,
		&"pipeline": _pipeline
	}

## Raster pipelines depend on the framebuffer format, so only the shader is created here
func _create_raster_shader(shader_file: RDShaderFile) -> RID:
	var shader_spirv: RDShaderSPIRV = shader_file.get_spirv()

	for compile_error in [shader_spirv.compile_error_vertex, shader_spirv.compile_error_fragment]:
		if compile_error != "":
			printerr(compile_error)
			return RID()

	var _shader = rd.shader_create_from_spirv(shader_spirv)
	if !_shader.is_valid():
		printerr("Trails: Invalid shader %s" % shader_file.resource_name)

	return _shader

func _initialize_compute() -> bool:
	var trails_shader_file: RDShaderFile = load("res://vhs_trails_effect/trails.glsl")

	var pipe_res := _create_pipeline(trails_shader_file, &"forward_plus")
	if pipe_res.is_empty():
		return false
	trails_shader = pipe_res.shader
	trails_pipeline = pipe_res.pipeline

	pipe_res = _create_pipeline(trails_shader_file, &"mobile")
	if pipe_res.is_empty():
		return false
	trails_mobile_shader = pipe_res.shader
	trails_mobile_pipeline = pipe_res.pipeline

	copy_to_color_shader = _create_raster_shader(load("res://vhs_trails_effect/copy_to_color.glsl"))
	if !copy_to_color_shader.is_valid():
		return false

	# texelFetch ignores filtering anyway, nearest is the cheapest
	var sampler_state := RDSamplerState.new()
	sampler_state.min_filter = RenderingDevice.SAMPLER_FILTER_NEAREST
	sampler_state.mag_filter = RenderingDevice.SAMPLER_FILTER_NEAREST
	nearest_sampler = rd.sampler_create(sampler_state)

	return true

func _get_copy_to_color_pipeline(framebuffer: RID) -> RID:
	var framebuffer_format := rd.framebuffer_get_format(framebuffer)
	if copy_to_color_pipeline.is_valid() && framebuffer_format == copy_to_color_framebuffer_format:
		return copy_to_color_pipeline

	if copy_to_color_pipeline.is_valid(): rd.free_rid(copy_to_color_pipeline)

	# plain overwrite, no blending
	var blend_state := RDPipelineColorBlendState.new()
	blend_state.attachments = [RDPipelineColorBlendStateAttachment.new()]

	copy_to_color_pipeline = rd.render_pipeline_create(copy_to_color_shader, framebuffer_format, RenderingDevice.INVALID_FORMAT_ID,
		RenderingDevice.RENDER_PRIMITIVE_TRIANGLES, RDPipelineRasterizationState.new(), RDPipelineMultisampleState.new(),
		RDPipelineDepthStencilState.new(), blend_state)
	copy_to_color_framebuffer_format = framebuffer_format

	return copy_to_color_pipeline

func _get_image_uniform(image: RID, binding: int = 0) -> RDUniform:
	var uniform: RDUniform = RDUniform.new()
	uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	uniform.binding = binding
	uniform.add_id(image)

	return uniform

func _get_sampler_uniform(image: RID, binding: int = 0) -> RDUniform:
	var uniform: RDUniform = RDUniform.new()
	uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
	uniform.binding = binding
	uniform.add_id(nearest_sampler)
	uniform.add_id(image)

	return uniform

## Return true when the textures were (re)created, meaning the history is empty
func _ensure_textures(render_scene_buffers: RenderSceneBuffersRD, size: Vector2i, view_count: int, needs_result: bool) -> bool:
	var names: Array[StringName] = [texture_trails_history]
	if needs_result: names.push_back(texture_trails_result)

	var up_to_date := true
	for name in names:
		if !render_scene_buffers.has_texture(context, name):
			up_to_date = false
			break
		var tf: RDTextureFormat = render_scene_buffers.get_texture_format(context, name)
		if tf.width != size.x || tf.height != size.y || tf.array_layers != view_count:
			up_to_date = false
			break
	
	if up_to_date:
		return false
	
	render_scene_buffers.clear_context(context)

	for name in names:
		var usage_bits := RenderingDevice.TEXTURE_USAGE_STORAGE_BIT
		# result gets sampled by the copy to color pass
		if name == texture_trails_result: usage_bits |= RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
		render_scene_buffers.create_texture(context, name, TEXTURE_FORMAT, usage_bits, RenderingDevice.TEXTURE_SAMPLES_1, size, view_count, 1, true, false)

	return true

func _prune_viewports(now: int) -> void:
	for id in viewport_last_usec.keys():
		if now - viewport_last_usec[id] > VIEWPORT_TIMEOUT_USEC:
			viewport_last_usec.erase(id)

func _build_flags(first_frame: bool) -> int:
	var trail_flags := 0

	if first_frame: trail_flags |= FLAG_FIRST_FRAME
	
	match blend_mode:
		Blending.LIGHTEN:
			trail_flags |= FLAG_LIGHTEN
		Blending.ADDITIVE:
			trail_flags |= FLAG_ADDITIVE
		Blending.SCREEN:
			trail_flags |= FLAG_SCREEN
		_:
			trail_flags |= FLAG_LIGHTEN

	return trail_flags

func _render_callback(callback_type: int, render_data: RenderData) -> void:
	if !rd || callback_type != CompositorEffect.EFFECT_CALLBACK_TYPE_POST_TRANSPARENT:
		return

	var render_scene_buffers: RenderSceneBuffersRD = render_data.get_render_scene_buffers()
	if render_scene_buffers:
		var size = render_scene_buffers.get_internal_size()
		if size.x == 0 || size.y == 0:
			return

		# forward+ creates the color buffer with the storage bit, mobile doesn't (it can only be sampled or drawn into)
		var color_format := rd.texture_get_format(render_scene_buffers.get_color_texture())
		var can_store := (color_format.usage_bits & RenderingDevice.TEXTURE_USAGE_STORAGE_BIT) != 0

		# a shader failed to compile in _initialize_compute, the error is already printed there
		if can_store && !trails_pipeline.is_valid():
			return
		if !can_store && (!trails_mobile_pipeline.is_valid() || !copy_to_color_shader.is_valid()):
			return

		var view_count := render_scene_buffers.get_view_count()
		var first_frame := _ensure_textures(render_scene_buffers, size, view_count, !can_store)
		var viewport_id := render_scene_buffers.get_instance_id()
		var now := Time.get_ticks_usec()
		var delta := 0.0

		if viewport_last_usec.has(viewport_id):
			# clamped so a hitch or editor pause doesn't wipe the trails in one frame
			delta = minf((now - viewport_last_usec[viewport_id]) / 1_000_000.0, 0.1)
		else:
			# new viewport, or one that stopped rendering for a while: its history is stale
			first_frame = true

		viewport_last_usec[viewport_id] = now
		_prune_viewports(now)

		var decay_factor := 0.0 if trail_half_life <= 0.0 else pow(0.5, delta / trail_half_life)

		var x_groups: int = (size.x - 1) / 8 + 1
		var y_groups: int = (size.y - 1) / 8 + 1
		var z_groups: int = 1

		# 16-bytes aligned
		var push_constant := PackedFloat32Array()
		push_constant.push_back(size.x)
		push_constant.push_back(size.y)
		push_constant.push_back(float(_build_flags(first_frame)))
		push_constant.push_back(decay_factor)

		push_constant.push_back(trail_intensity)
		push_constant.push_back(luminance_threshold)
		push_constant.push_back(0)
		push_constant.push_back(0)

		var push_constant_bytes := push_constant.to_byte_array()
		var push_constant_size := push_constant.size() * 4

		for view in range(view_count):
			var color_image := render_scene_buffers.get_color_layer(view)
			var trails_history_image := render_scene_buffers.get_texture_slice(context, texture_trails_history, view, 0, 1, 1)
			var history_uniform := _get_image_uniform(trails_history_image, 1)

			if can_store:
				# composite trails onto current frame and feed current frame into the history, both in place
				var color_uniform := _get_image_uniform(color_image, 0)
				var uniform_set := UniformSetCacheRD.get_cache(trails_shader, 0, [color_uniform, history_uniform])

				# rd.draw_command_begin_label("Trails - composite view layer " + str(view), Color.RED)
				var compute_list := rd.compute_list_begin()
				rd.compute_list_bind_compute_pipeline(compute_list, trails_pipeline)
				rd.compute_list_bind_uniform_set(compute_list, uniform_set, 0)
				rd.compute_list_set_push_constant(compute_list, push_constant_bytes, push_constant_size)
				rd.compute_list_dispatch(compute_list, x_groups, y_groups, z_groups)
				rd.compute_list_end()
				# rd.draw_command_end_label()
			else:
				var trails_result_image := render_scene_buffers.get_texture_slice(context, texture_trails_result, view, 0, 1, 1)

				# 1. composite trails into the result texture, color buffer is only read through a sampler
				var color_uniform := _get_sampler_uniform(color_image, 0)
				var result_uniform := _get_image_uniform(trails_result_image, 2)
				var uniform_set := UniformSetCacheRD.get_cache(trails_mobile_shader, 0, [color_uniform, history_uniform, result_uniform])

				# rd.draw_command_begin_label("Trails - composite view layer " + str(view), Color.RED)
				var compute_list := rd.compute_list_begin()
				rd.compute_list_bind_compute_pipeline(compute_list, trails_mobile_pipeline)
				rd.compute_list_bind_uniform_set(compute_list, uniform_set, 0)
				rd.compute_list_set_push_constant(compute_list, push_constant_bytes, push_constant_size)
				rd.compute_list_dispatch(compute_list, x_groups, y_groups, z_groups)
				rd.compute_list_end()
				# rd.draw_command_end_label()

				# first frame leaves the color buffer as rendered, the result texture wasn't written
				if first_frame: continue

				# 2. copy the result back into the color buffer with a fullscreen triangle
				var framebuffer_textures: Array[RID] = [color_image]
				var framebuffer_passes: Array[RDFramebufferPass] = []
				var framebuffer := FramebufferCacheRD.get_cache_multipass(framebuffer_textures, framebuffer_passes, 1)
				var copy_pipeline := _get_copy_to_color_pipeline(framebuffer)

				var result_sampler_uniform := _get_sampler_uniform(trails_result_image, 0)
				var copy_uniform_set := UniformSetCacheRD.get_cache(copy_to_color_shader, 0, [result_sampler_uniform])

				# rd.draw_command_begin_label("Trails - copy to color view layer " + str(view), Color.RED)
				# every pixel gets overwritten, so the old contents don't need to be loaded (saves bandwidth on tiled GPUs)
				var draw_list := rd.draw_list_begin(framebuffer, RenderingDevice.DRAW_IGNORE_COLOR_ALL)
				rd.draw_list_bind_render_pipeline(draw_list, copy_pipeline)
				rd.draw_list_bind_uniform_set(draw_list, copy_uniform_set, 0)
				rd.draw_list_draw(draw_list, false, 1, 3)
				rd.draw_list_end()
				# rd.draw_command_end_label()




