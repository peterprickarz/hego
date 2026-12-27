extends SceneTree
## The patches StrataRenderer chooses on a worker thread while the camera moves are the ones a
## direct update chooses: same patches, meshes, placement and statistics along a camera path with
## refinement on, with a stale selection dropped when the settings, the field or the camera's
## place changed meanwhile. A synthetic flat 256 m field; the renderer's state is set by hand
## because configure() needs a RenderingDevice. Runs headless in a few seconds.

var failures := 0
var checks := 0
var source: StrataTerrain3D
var camera: Camera3D

func _initialize() -> void: run.call_deferred()

func check(value: bool, message: String) -> void:
	checks += 1
	if not value:
		failures += 1
		push_error("RENDERER_PATCH_WORKER: " + message)

func make_renderer() -> StrataRenderer:
	var renderer := StrataRenderer.new()
	source.add_child(renderer)
	renderer.set_process(false)
	renderer._source = source
	renderer._camera = camera
	renderer._mesher = ClassDB.instantiate(&"StrataMesher")
	renderer._render_bounds = source.base_bounds
	renderer.max_patches = 256
	renderer.min_patch_size = 4.0
	renderer.displacement_enabled = true
	renderer.displacement_refinement_enabled = true
	renderer.displacement_refinement_radius = 6.0
	renderer.displacement_vertex_spacing = 0.0625
	renderer.displacement_refinement_budget = 128
	# Last: the setters above update a material's shader, which this one has not got.
	renderer._shader_material = ShaderMaterial.new()
	return renderer

## What is on screen: per patch its mesh key, placement and bounds.
func shown(renderer: StrataRenderer) -> Dictionary:
	var result := {}
	for key: Vector4i in renderer._patches:
		var patch: MeshInstance3D = renderer._patches[key]
		var state: Dictionary = renderer._patch_state[key]
		if not patch.visible or patch.mesh != renderer._mesh_cache[state.mesh] or patch.material_override != renderer._shader_material: result[key] = "wrong instance"
		else: result[key] = [state.mesh, state.root_bounds, patch.get_instance_shader_parameter("patch_uv_origin"), patch.get_instance_shader_parameter("patch_uv_scale"), patch.get_meta("terrain_patch_bounds"), patch.custom_aabb]
	return result

func triangles(renderer: StrataRenderer) -> int:
	var total := 0
	for state: Dictionary in renderer._patch_state.values(): total += int(renderer._mesh_triangles[state.mesh])
	return total

func finish_task(renderer: StrataRenderer) -> bool:
	var started := Time.get_ticks_msec()
	while renderer._lod_task != -1 and not WorkerThreadPool.is_task_completed(renderer._lod_task) and Time.get_ticks_msec() - started < 10000: OS.delay_usec(100)
	return renderer._finish_lod_update()

func run() -> void:
	source = StrataTerrain3D.new()
	source.set_preview_enabled(false)
	source.base_bounds = Rect2(-128, -128, 256, 256)
	root.add_child(source)
	camera = Camera3D.new()
	root.add_child(camera)
	camera.position = Vector3(-60.0, 2.0, 11.0)
	var direct := make_renderer()
	var worker := make_renderer()
	check(direct.force_lod_update() and worker.force_lod_update() and shown(direct) == shown(worker) and direct._patches.size() > 32, "both renderers start with the same %d patches" % direct._patches.size())
	check(direct.get_stats().refinement_active and int(direct.get_stats().refinement_patch_count) > 0, "fixture: the path runs through refined patches")

	var same := true
	var stats_match := true
	var changed_some := 0
	var here := Vector3(1.0, 2.0, 3.0)
	worker._shader_material.set_shader_parameter("camera_position", here)
	for index in range(40):
		# Small steps, now and then a jump and a stretch above the refined zone.
		camera.position = Vector3(-60.0 + index * 1.7, 40.0 if index % 13 > 9 else 2.0, 11.0 + sin(index * 0.4) * 9.0 + (50.0 if index % 9 == 8 else 0.0))
		var before := shown(worker)
		worker._begin_lod_update()
		check(worker._lod_task != -1 and shown(worker) == before, "step %d: the selection starts and leaves the patches alone" % index)
		check(finish_task(worker), "step %d: the finished selection is applied" % index)
		direct.force_lod_update()
		if shown(worker) != before: changed_some += 1
		same = same and shown(worker) == shown(direct)
		for name: String in ["patches", "triangles", "refinement_active", "refinement_patch_count", "base_patch_count", "refinement_status"]:
			stats_match = stats_match and worker.get_stats()[name] == direct.get_stats()[name]
		stats_match = stats_match and int(worker.get_stats().triangles) == triangles(worker)
		check(worker._last_camera == direct._last_camera and worker._last_refinement_active == direct._last_refinement_active, "step %d: both remember where they chose" % index)
		check(worker.get_child_count() == worker._patches.size() + worker._patch_pool.size() and worker.get_child_count() <= worker.get_patch_capacity(), "step %d: shown and pooled instances stay bounded" % index)
	check(worker._shader_material.get_shader_parameter("camera_position") == here, "the shader keeps the camera of the frame, not the one the selection was made for")
	check(same, "the worker's patches equal the direct selection's at every step")
	check(stats_match, "so do the statistics, and the triangle count is that of the patches shown")
	check(changed_some > 20, "fixture: the path changes the patches (%d of 40 steps)" % changed_some)

	# A direct update while a selection is on its way replaces it.
	worker._begin_lod_update()
	camera.position = Vector3(90.0, 2.0, -70.0)
	check(worker.force_lod_update() and worker._lod_task == -1 and not worker._finish_lod_update(), "a direct update drops the selection on its way")
	direct.force_lod_update()
	check(shown(worker) == shown(direct), "and shows its own patches")

	# Settings that changed meanwhile make the selection useless.
	camera.position = Vector3(20.0, 2.0, 20.0)
	worker._begin_lod_update()
	worker._invalidate_geometry_lod()
	var kept := shown(worker)
	check(not finish_task(worker) and shown(worker) == kept and worker._lod_task == -1, "a selection for old settings is not applied")

	# So does a new field, whose own full selection came first.
	worker.force_lod_update()
	direct.force_lod_update()
	camera.position = Vector3(-90.0, 2.0, 60.0)
	worker._begin_lod_update()
	camera.position = Vector3(70.0, 2.0, 80.0)
	var image := Image.create(257, 257, false, Image.FORMAT_RF)
	var compiled := {"ok": true, "image": image, "bounds": source.base_bounds, "resolution": image.get_size(), "min": 0.0, "max": 0.0}
	check(worker.set_compiled_field(compiled), "a compiled field is accepted")
	check(not finish_task(worker), "the selection it overtook is dropped")
	direct.force_lod_update()
	check(shown(worker).keys().all(func(key: Vector4i) -> bool: return direct._patches.has(key)) and worker._patches.size() == direct._patches.size(), "the new field keeps the patches chosen with it")

	# Leaving the tree waits for the task.
	worker._begin_lod_update()
	source.remove_child(worker)
	check(worker._lod_task == -1, "a renderer leaving the tree has no task left")
	worker.free()
	camera.free()
	source.free()
	print("RENDERER_PATCH_WORKER checks=", checks, " failures=", failures)
	quit(0 if failures == 0 else 1)
