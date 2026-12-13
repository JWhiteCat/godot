extends Node3D

@onready var world_env: WorldEnvironment = $WorldEnvironment
@onready var sun_light: DirectionalLight3D = $SunLight
@onready var camera: Camera3D = $Camera3D
@onready var sliding_door: MeshInstance3D = $DynamicObjects/SlidingDoor
@onready var moving_emitter: MeshInstance3D = $DynamicObjects/MovingEmitter

var env: Environment
var anim_enabled := true
var anim_time := 0.0
var sun_orbit := false

var cam_yaw := 0.0
var cam_pitch := -0.09
var rmb_held := false
var move_speed := 4.5

var stats_label: Label
var ui_panel: PanelContainer
var chk_gi: CheckBox
var chk_refl: CheckBox
var chk_radiosity: CheckBox
var chk_ao: CheckBox
var chk_screen: CheckBox
var chk_fog: CheckBox
var opt_tracing: OptionButton
var opt_quality: OptionButton
var opt_refl_mode: OptionButton
var opt_gather: OptionButton
var opt_debug: OptionButton

const DEBUG_VIEWS := [
	["0 · 正常渲染 (Beauty)", Viewport.DEBUG_DRAW_DISABLED],
	["1 · Lumen Albedo", Viewport.DEBUG_DRAW_LUMEN_ALBEDO],
	["2 · Lumen Direct Light", Viewport.DEBUG_DRAW_LUMEN_DIRECT_LIGHT],
	["3 · Lumen Surface Cache", Viewport.DEBUG_DRAW_LUMEN_SURFACE_CACHE],
	["4 · Lumen Diffuse Indirect (GI)", Viewport.DEBUG_DRAW_LUMEN_DIFFUSE_INDIRECT],
	["5 · Lumen Reflections", Viewport.DEBUG_DRAW_LUMEN_REFLECTIONS],
	["6 · Lumen Short-Range AO", Viewport.DEBUG_DRAW_LUMEN_SHORT_RANGE_AO],
	["7 · Lumen Radiance Cache", Viewport.DEBUG_DRAW_LUMEN_RADIANCE_CACHE],
	["8 · Lumen Hit Source", Viewport.DEBUG_DRAW_LUMEN_HIT_SOURCE],
	["9 · Lumen Distance Field (SDF)", Viewport.DEBUG_DRAW_LUMEN_DISTANCE_FIELD],
]


func _ready() -> void:
	env = world_env.environment
	RenderingServer.viewport_set_measure_render_time(get_viewport().get_viewport_rid(), true)
	var euler := camera.rotation
	cam_yaw = euler.y
	cam_pitch = euler.x
	_build_hud()
	_sync_ui_from_env()
	var uargs := OS.get_cmdline_user_args()
	if uargs.size() >= 2 and uargs[0] == "--screenshot-dir":
		_capture_preview_set(uargs[1])


func _capture_preview_set(out_dir: String) -> void:
	DirAccess.make_dir_recursive_absolute(out_dir)
	anim_enabled = false
	ui_panel.visible = false
	var vp := get_viewport()
	for _i in range(30):
		await get_tree().process_frame
	var shots := [
		["beauty_hw", Viewport.DEBUG_DRAW_DISABLED],
		["diffuse_indirect", Viewport.DEBUG_DRAW_LUMEN_DIFFUSE_INDIRECT],
		["reflections", Viewport.DEBUG_DRAW_LUMEN_REFLECTIONS],
		["distance_field", Viewport.DEBUG_DRAW_LUMEN_DISTANCE_FIELD],
		["direct_light", Viewport.DEBUG_DRAW_LUMEN_DIRECT_LIGHT],
	]
	for entry in shots:
		vp.debug_draw = entry[1]
		for _f in range(6):
			await get_tree().process_frame
		await RenderingServer.frame_post_draw
		vp.get_texture().get_image().save_png(out_dir.path_join(entry[0] + ".png"))
	# Also capture pure Software SDF beauty shot for comparison
	vp.debug_draw = Viewport.DEBUG_DRAW_DISABLED
	env.lumen_tracing_mode = Environment.LUMEN_TRACING_SOFTWARE
	for _f in range(25):
		await get_tree().process_frame
	await RenderingServer.frame_post_draw
	vp.get_texture().get_image().save_png(out_dir.path_join("beauty_sw.png"))
	get_tree().quit(0)


func _build_hud() -> void:
	var canvas := CanvasLayer.new()
	add_child(canvas)

	ui_panel = PanelContainer.new()
	ui_panel.position = Vector2(14, 14)
	ui_panel.custom_minimum_size = Vector2(310, 0)
	var sb := StyleBoxFlat.new()
	sb.bg_color = Color(0.06, 0.07, 0.09, 0.80)
	sb.set_corner_radius_all(8)
	sb.set_content_margin_all(12)
	ui_panel.add_theme_stylebox_override("panel", sb)
	canvas.add_child(ui_panel)

	var vbox := VBoxContainer.new()
	vbox.add_theme_constant_override("separation", 6)
	ui_panel.add_child(vbox)

	var title := Label.new()
	title.text = "Godot 4.7 · Lumen 实时交互控制台"
	title.add_theme_font_size_override("font_size", 15)
	vbox.add_child(title)

	stats_label = Label.new()
	stats_label.text = "FPS: -- | GPU: -- ms | VRAM: -- MiB"
	stats_label.add_theme_font_size_override("font_size", 12)
	stats_label.modulate = Color(0.72, 0.92, 1.0)
	vbox.add_child(stats_label)

	vbox.add_child(HSeparator.new())

	chk_gi = _add_check(vbox, "Lumen 动态 GI [G]", func(v: bool): env.lumen_gi_enabled = v)
	chk_refl = _add_check(vbox, "Lumen 反射 [R]", func(v: bool): env.lumen_reflection_enabled = v)
	chk_radiosity = _add_check(vbox, "多次漫反射 (Radiosity)", func(v: bool): env.lumen_radiosity_enabled = v)
	chk_ao = _add_check(vbox, "短程接触 AO (Short-Range AO)", func(v: bool): env.lumen_short_range_ao_enabled = v)
	chk_screen = _add_check(vbox, "屏幕空间追踪 (Screen Traces)", func(v: bool): env.lumen_screen_traces_enabled = v)
	chk_fog = _add_check(vbox, "体积雾 + 透明体积 GI [V]", func(v: bool): env.volumetric_fog_enabled = v)

	vbox.add_child(HSeparator.new())

	opt_tracing = _add_option(vbox, "追踪后端 [T]", ["Auto (自动)", "Hardware RT (硬件光追)", "Software SDF (纯软件距离场)"], func(idx: int):
		env.lumen_tracing_mode = idx
	)
	opt_quality = _add_option(vbox, "质量档位 [Q]", ["Low (低)", "Medium (中)", "High (高)", "Epic (影视)"], func(idx: int):
		env.lumen_quality = idx
	)
	opt_refl_mode = _add_option(vbox, "反射光照模式", ["Surface Cache", "Hit Lighting Reflections", "Hit Lighting All"], func(idx: int):
		env.lumen_reflection_lighting_mode = idx
	)
	opt_gather = _add_option(vbox, "终采集器", ["Screen Probe (默认)", "Irradiance Field", "ReSTIR (仅硬件/软件回退)"], func(idx: int):
		env.lumen_final_gather_method = idx
	)
	var debug_names: Array[String] = []
	for item in DEBUG_VIEWS:
		debug_names.append(item[0])
	opt_debug = _add_option(vbox, "调试视图 [0-9]", debug_names, func(idx: int):
		get_viewport().debug_draw = DEBUG_VIEWS[idx][1]
	)

	vbox.add_child(HSeparator.new())

	var btn_row := HBoxContainer.new()
	vbox.add_child(btn_row)

	var btn_anim := Button.new()
	btn_anim.text = "暂停/继续动画 [Space]"
	btn_anim.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	btn_anim.pressed.connect(func(): anim_enabled = !anim_enabled)
	btn_row.add_child(btn_anim)

	var btn_sun := Button.new()
	btn_sun.text = "太阳旋转 [L]"
	btn_sun.pressed.connect(func(): sun_orbit = !sun_orbit)
	btn_row.add_child(btn_sun)

	var hint := Label.new()
	hint.text = "视角: 右键拖动 + WASD / Q E 移动 | [H] 隐藏/显示面板"
	hint.add_theme_font_size_override("font_size", 11)
	hint.modulate = Color(0.75, 0.78, 0.82)
	vbox.add_child(hint)


func _add_check(parent: Control, label_text: String, cb: Callable) -> CheckBox:
	var c := CheckBox.new()
	c.text = label_text
	c.toggled.connect(cb)
	parent.add_child(c)
	return c


func _add_option(parent: Control, label_text: String, items: Array, cb: Callable) -> OptionButton:
	var row := HBoxContainer.new()
	parent.add_child(row)
	var lbl := Label.new()
	lbl.text = label_text
	lbl.custom_minimum_size = Vector2(115, 0)
	lbl.add_theme_font_size_override("font_size", 12)
	row.add_child(lbl)
	var opt := OptionButton.new()
	opt.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	for s in items:
		opt.add_item(str(s))
	opt.item_selected.connect(cb)
	row.add_child(opt)
	return opt


func _sync_ui_from_env() -> void:
	chk_gi.set_pressed_no_signal(env.lumen_gi_enabled)
	chk_refl.set_pressed_no_signal(env.lumen_reflection_enabled)
	chk_radiosity.set_pressed_no_signal(env.lumen_radiosity_enabled)
	chk_ao.set_pressed_no_signal(env.lumen_short_range_ao_enabled)
	chk_screen.set_pressed_no_signal(env.lumen_screen_traces_enabled)
	chk_fog.set_pressed_no_signal(env.volumetric_fog_enabled)
	opt_tracing.selected = env.lumen_tracing_mode
	opt_quality.selected = env.lumen_quality
	opt_refl_mode.selected = env.lumen_reflection_lighting_mode
	opt_gather.selected = env.lumen_final_gather_method
	opt_debug.selected = 0


func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventMouseButton and event.button_index == MOUSE_BUTTON_RIGHT:
		rmb_held = event.pressed
		Input.mouse_mode = Input.MOUSE_MODE_CAPTURED if rmb_held else Input.MOUSE_MODE_VISIBLE
	elif event is InputEventMouseMotion and rmb_held:
		cam_yaw -= event.relative.x * 0.003
		cam_pitch = clampf(cam_pitch - event.relative.y * 0.003, -1.35, 1.35)
		camera.rotation = Vector3(cam_pitch, cam_yaw, 0.0)
	elif event is InputEventKey and event.pressed and not event.echo:
		match event.keycode:
			KEY_H:
				ui_panel.visible = !ui_panel.visible
			KEY_G:
				env.lumen_gi_enabled = !env.lumen_gi_enabled
				_sync_ui_from_env()
			KEY_R:
				env.lumen_reflection_enabled = !env.lumen_reflection_enabled
				_sync_ui_from_env()
			KEY_V:
				env.volumetric_fog_enabled = !env.volumetric_fog_enabled
				_sync_ui_from_env()
			KEY_T:
				env.lumen_tracing_mode = (env.lumen_tracing_mode + 1) % 3
				_sync_ui_from_env()
			KEY_Q:
				env.lumen_quality = (env.lumen_quality + 1) % 4
				_sync_ui_from_env()
			KEY_SPACE:
				anim_enabled = !anim_enabled
			KEY_L:
				sun_orbit = !sun_orbit
			KEY_0, KEY_1, KEY_2, KEY_3, KEY_4, KEY_5, KEY_6, KEY_7, KEY_8, KEY_9:
				var idx: int = event.keycode - KEY_0
				if idx >= 0 and idx < DEBUG_VIEWS.size():
					get_viewport().debug_draw = DEBUG_VIEWS[idx][1]
					opt_debug.selected = idx


func _process(delta: float) -> void:
	# Free-fly camera movement (WASD + Q/E + Shift boost)
	var dir := Vector3.ZERO
	if Input.is_key_pressed(KEY_W):
		dir -= camera.global_transform.basis.z
	if Input.is_key_pressed(KEY_S):
		dir += camera.global_transform.basis.z
	if Input.is_key_pressed(KEY_A):
		dir -= camera.global_transform.basis.x
	if Input.is_key_pressed(KEY_D):
		dir += camera.global_transform.basis.x
	if Input.is_key_pressed(KEY_E):
		dir += Vector3.UP
	if Input.is_key_pressed(KEY_C):
		dir -= Vector3.UP
	if dir.length_squared() > 0.0001:
		var spd := move_speed * (2.5 if Input.is_key_pressed(KEY_SHIFT) else 1.0)
		camera.global_position += dir.normalized() * spd * delta

	if anim_enabled:
		anim_time += delta
		# Move emissive amber cube across the room to observe live dynamic GI + reflection tracking
		moving_emitter.position = Vector3(sin(anim_time * 0.85) * 2.8, 2.35 + cos(anim_time * 1.3) * 0.35, -0.6 + sin(anim_time * 0.5) * 1.4)
		moving_emitter.rotation.y = anim_time * 0.7
		# Slide door in and out to observe real-time occlusion & GI recovery
		sliding_door.position.x = -4.1 + (0.5 + 0.5 * sin(anim_time * 0.6)) * 2.2

	if sun_orbit:
		sun_light.rotate_y(delta * 0.35)

	var gpu_ms := RenderingServer.viewport_get_measured_render_time_gpu(get_viewport().get_viewport_rid())
	var vram_mib := float(RenderingServer.get_rendering_info(RenderingServer.RENDERING_INFO_VIDEO_MEM_USED)) / (1024.0 * 1024.0)
	stats_label.text = "FPS: %d | GPU: %.2f ms | VRAM: %.1f MiB" % [Engine.get_frames_per_second(), gpu_ms, vram_mib]
