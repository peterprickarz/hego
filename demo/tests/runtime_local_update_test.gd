extends SceneTree
## Local runtime publication (StrataBake.update_regions, StrataTerrain3D.publish_runtime_changes):
## contribution commits recompose only the bake regions they reach. Headless; artificial
## fixtures only (a flat-ish manual base and rectangular contributions on an 8 x 8 region grid).
## About 8 seconds on the Windows workstation (Godot 4.8 rc1, headless).
## Checks two distant changes, move and delete, untouched region objects and files, equality with a
## fresh full bake at every region (seams included), coarse maps and extrema, targeted collision
## and navigation refresh, streamer rebinding with a recording renderer, reload of the persisted
## manifest, uncached file UID preservation, failure keeping the previous publication, spec changes refused, and the claim rule
## that keeps unrelated edits stale. Prints work counts and timings; asserts no timing.

const STORAGE := "user://strata_local_update_test"
var checks := 0
var failures := 0

func _initialize() -> void: _run.call_deferred()

func check(condition: bool, message: String) -> void:
	checks += 1
	if not condition:
		failures += 1
		push_error("LOCAL_UPDATE: " + message)

## Records what the streamer asks of a renderer (slot rules of the real one are not needed here).
class Stub:
	extends Node
	var calls: Array = []
	var bound: Dictionary = {}
	var coarse: Dictionary = {}
	func configure_runtime(_source: Node3D, _data: StrataRuntimeData, _materials: Array, _residency: Dictionary) -> bool: return true
	func set_camera(_camera: Camera3D) -> void: pass
	func free_slots(_level: int) -> int: return 1024
	func set_region_level(xy: Vector2i, data: StrataRegionData, level: int) -> bool:
		calls.append(["bind", xy, level])
		bound[xy] = data
		return true
	func release_region(xy: Vector2i) -> bool:
		calls.append(["release", xy])
		return bound.erase(xy)
	func set_coarse_maps(level: int, images: Dictionary) -> bool:
		calls.append(["coarse", level])
		coarse = images
		return true
	func count(kind: String) -> int:
		return calls.filter(func(call: Array) -> bool: return call[0] == kind).size()

func field(name: String, rect: Rect2i, value: float, composition: String) -> Dictionary:
	var image := Image.create(rect.size.x, rect.size.y, false, Image.FORMAT_RF)
	image.fill(Color(value, 0, 0, 1))
	return {"name": name, "image": image, "sample_origin": Vector3(rect.position.x, 0.0, rect.position.y), "sample_step_x": Vector3.RIGHT, "sample_step_y": Vector3.BACK, "composition": composition}

func river(rect: Rect2i, depth: float, hole := false) -> Array:
	var fields := [field("height", rect, depth, "add"), field("mask", rect, 0.75, "replace")]
	if hole: fields.append(field("hole", Rect2i(rect.position + Vector2i(4, 4), Vector2i(4, 4)), 1.0, "replace"))
	return fields

func contribute(host: Node, layer: StrataLayer, fields: Array) -> Dictionary:
	var ticket := StrataContributions.begin(host, String(host.name), [layer], [])
	if not ticket.ok: return ticket
	return StrataContributions.commit(ticket, [{"layer_id": layer.layer_id, "fields": fields, "explicit_empty": fields.is_empty()}])

const BAKE := {"cell_masks": true, "channels": ["mask"]}

func make_terrain(parent: Node, storage: String, rivers_id: String = "") -> Dictionary:
	var terrain := StrataTerrain3D.new()
	terrain.name = "Terrain"
	terrain.base_bounds = Rect2(0, 0, 512, 512)
	terrain.region_spacing = 2.0
	terrain.region_cells = 32
	terrain.set_preview_enabled(false)
	terrain.storage_directory = storage
	var base := StrataLayer.new(); base.name = "Base"; terrain.add_child(base)
	base.data.sample_spacing = 4.0
	var heights := Image.create(129, 129, false, Image.FORMAT_RF)
	for z in range(129):
		for x in range(129): heights.set_pixel(x, z, Color(10.0 + 2.0 * sin(x * 0.11) * cos(z * 0.07), 0, 0, 1))
	base.data.patch_dense(&"height", Vector2i.ZERO, heights)
	var rivers := StrataLayer.new(); rivers.name = "Rivers"; rivers.procedural = true
	if not rivers_id.is_empty(): rivers.layer_id = rivers_id
	rivers.contribution_spacing = 1.0
	rivers.contribution_rules = {"height": {"merge": "min", "composition": "add"}, "mask": {"merge": "max", "composition": "replace"}, "hole": {"merge": "max", "composition": "replace"}}
	terrain.add_child(rivers)
	parent.add_child(terrain)
	return {"terrain": terrain, "base": base, "rivers": rivers}

## Every region (all levels), the coarse maps and the extrema of [param data] equal a fresh full
## compile of the current stack.
func equals_full_bake(terrain: StrataTerrain3D, data: StrataRuntimeData, label: String) -> bool:
	var started := Time.get_ticks_usec()
	var options := BAKE.duplicate(); options["region_directory"] = ""; options["allow_stale_procedural"] = true
	var fresh := StrataBake.compile(terrain, options)
	print("LOCAL_UPDATE full compile for comparison: %.1f ms" % ((Time.get_ticks_usec() - started) / 1000.0))
	if not fresh.ok:
		push_error("LOCAL_UPDATE fresh compile failed: " + String(fresh.message))
		return false
	var reference: StrataRuntimeData = fresh.data
	var bad: Array = []
	for y in range(data.grid.y):
		for x in range(data.grid.x):
			var xy := Vector2i(x, y)
			var have := data.get_region(xy)
			var want: StrataRegionData = reference.regions[xy]
			if have == null: bad.append("%s missing" % xy); continue
			for name in data.maps:
				for level in range(data.level_count(name)):
					if have.level_bytes(name, level) != want.level_bytes(name, level): bad.append("%s %s L%d" % [xy, name, level])
	for name in reference.coarse_maps:
		if data.coarse_maps.get(name) != reference.coarse_maps[name]: bad.append("coarse " + name)
	if data.region_extrema != reference.region_extrema or data.height_min != reference.height_min or data.height_max != reference.height_max: bad.append("extrema")
	if not bad.is_empty(): push_error("LOCAL_UPDATE %s differs from a full bake: %s" % [label, bad.slice(0, 8)])
	return bad.is_empty()

func _wipe(path: String) -> void:
	var absolute := ProjectSettings.globalize_path(path)
	if not DirAccess.dir_exists_absolute(absolute): return
	for directory in DirAccess.get_directories_at(absolute): _wipe(path.path_join(directory))
	for file in DirAccess.get_files_at(absolute): DirAccess.remove_absolute(absolute.path_join(file))
	DirAccess.remove_absolute(absolute)

func region_file_bytes(data: StrataRuntimeData, xy: Vector2i) -> PackedByteArray:
	return FileAccess.get_file_as_bytes(data.full_region_path(xy))

func _run() -> void:
	uncached_resource_uid()
	var scene := Node3D.new(); root.add_child(scene); current_scene = scene
	_wipe(STORAGE)
	await directory_bake(scene)
	_wipe(STORAGE)
	await embedded_bake(scene)
	await unchanged_contributions(scene)
	await retained_generations(scene)
	await navigation_reach(scene)
	current_scene = null
	scene.free()
	print("LOCAL_UPDATE checks=%d failures=%d" % [checks, failures])
	print("RUNTIME_LOCAL_UPDATE_TEST: %s" % ("PASS" if failures == 0 else "FAIL"))
	quit(1 if failures else 0)

func directory_bake(scene: Node3D) -> void:
	var built := make_terrain(scene, STORAGE)
	var terrain: StrataTerrain3D = built.terrain
	var rivers: StrataLayer = built.rivers
	var a := Node3D.new(); a.name = "RiverA"; scene.add_child(a)
	var b := Node3D.new(); b.name = "RiverB"; scene.add_child(b)
	await process_frame
	check(contribute(a, rivers, river(Rect2i(20, 20, 30, 30), -2.0)).ok, "the first contribution commits before the bake")
	var started := Time.get_ticks_usec()
	var baked := StrataBake.bake(terrain, BAKE)
	var full_ms := (Time.get_ticks_usec() - started) / 1000.0
	check(baked.ok and not terrain.is_runtime_bake_stale(), "the full bake publishes: %s" % baked.get("message", ""))
	if not baked.ok: return
	var data := terrain.runtime_data
	check(data.grid == Vector2i(8, 8) and bool(data.bake_recipe.get("local_updatable", false)), "an 8 x 8 directory bake that records a local-update recipe")
	print("LOCAL_UPDATE full bake of %d regions: %.1f ms" % [data.grid.x * data.grid.y, full_ms])

	# Followers: collision over every chunk, navigation over every tile, a streamer with a stub.
	var collision := StrataCollision.new(); collision.name = "Collision"; collision.chunk_cells = 32; collision.auto_prepare = false
	terrain.add_child(collision)
	var navigation := StrataNavigation.new(); navigation.name = "Navigation"; navigation.tile_cells = 64; navigation.use_async = false; navigation.auto_bake = false
	terrain.add_child(navigation)
	var stub := Stub.new(); stub.name = "Stub"; terrain.add_child(stub)
	var streamer := StrataRegionStreamer.new(); streamer.name = "Streamer"; streamer.auto_start = false
	terrain.add_child(streamer)
	await process_frame
	check(collision.prepare_region(terrain.base_bounds).ok and collision.get_resident_chunks().size() == 64, "collision holds all 64 chunks")
	var nav_baked := navigation.bake_region(terrain.base_bounds)
	check(nav_baked.get("ok", false) and navigation.get_stats().resident_tiles > 0, "navigation holds its tiles")
	streamer.renderer = stub
	streamer.data = data
	streamer.near_slots = 64
	streamer.far_slots = 0
	streamer.near_radius = 10000.0
	check(streamer.start(terrain, []), "the streamer starts on the bake")
	streamer._terrain = terrain
	terrain.runtime_regions_updated.connect(streamer._on_terrain_regions)
	for frame in range(400):
		streamer.update(Vector2(256, 256))
		if stub.bound.size() == 64: break
		await process_frame
	check(stub.bound.size() == 64, "the streamer bound every region")

	var bodies := {}
	for key in collision.get_resident_chunks(): bodies[key] = collision.get_chunk_info(key).body
	var far_file := data.full_region_path(Vector2i(7, 7))
	var keep_xy := Vector2i(4, 5)
	var keep_region := data.get_region(keep_xy)
	var keep_file := data.full_region_path(keep_xy)
	var keep_bytes := region_file_bytes(data, keep_xy)
	terrain.runtime_local_updates = true
	stub.calls.clear()

	# Change 1: B in the far corner. Change 2 (distant): A moves.
	var first := contribute(b, rivers, river(Rect2i(440, 440, 30, 30), -3.0, true))
	var report: Dictionary = terrain.last_runtime_update.get("report", {})
	check(first.ok and terrain.last_runtime_update.get("ok", false), "a contribution publishes locally: %s" % terrain.last_runtime_update.get("message", ""))
	print("LOCAL_UPDATE far change: %d of %d regions, %d files, checks %.1f ms, compose %.1f ms, write %.1f ms, followers %.1f ms, total %.1f ms" % [report.get("region_count", 0), report.get("total_regions", 0), report.get("files_written", 0), report.get("check_ms", 0.0), report.get("compose_ms", 0.0), report.get("write_ms", 0.0), report.get("followers_ms", 0.0), report.get("total_ms", 0.0)])
	var touched: Array = report.get("regions", [])
	check(touched.size() >= 1 and touched.size() <= 4 and touched.has(Vector2i(7, 7)) and not touched.has(Vector2i(0, 0)), "only the regions within reach of the change are recomposed")
	check(not terrain.is_runtime_bake_stale() and terrain.pending_runtime_changes().layers.is_empty(), "the claimed layer makes the bake current again")
	check(stub.count("bind") == touched.size() and stub.count("coarse") == 1 and stub.count("release") == 0, "the streamer rebinds exactly the updated regions and the coarse maps")
	var chunk_stats := collision.get_stats()
	print("LOCAL_UPDATE collision rebuilt %d of %d chunks in %.1f ms; navigation rebaked %d tiles in %.1f ms (synchronous fixture bake)" % [chunk_stats.get("last_refresh_chunks", -1), collision.get_resident_chunks().size(), chunk_stats.get("last_refresh_ms", 0.0), navigation.get_stats().get("last_refresh_tiles", -1), navigation.get_stats().get("last_refresh_ms", 0.0)])
	check(int(chunk_stats.get("last_refresh_chunks", 0)) > 0 and int(chunk_stats.get("last_refresh_chunks", 64)) < 64, "collision rebuilds only the chunks over the updated regions")
	var untouched_chunks := 0
	for key in bodies:
		if collision.get_chunk_info(key).body == bodies[key]: untouched_chunks += 1
	check(untouched_chunks == 64 - int(chunk_stats.get("last_refresh_chunks", 0)), "every other chunk keeps its body")
	check(int(navigation.get_stats().get("last_refresh_tiles", 0)) > 0 and int(navigation.get_stats().get("last_refresh_tiles", 0)) < int(navigation.get_stats().resident_tiles), "navigation rebakes only the tiles over the updated regions")
	check(data.full_region_path(Vector2i(7, 7)) != far_file, "an updated region gets a new file")
	var far_after_first := data.full_region_path(Vector2i(7, 7))
	check(equals_full_bake(terrain, data, "after the far change"), "the published regions equal a full bake after the far change")

	stub.calls.clear()
	var second := contribute(a, rivers, river(Rect2i(100, 120, 30, 30), -2.5))
	report = terrain.last_runtime_update.get("report", {})
	check(second.ok and terrain.last_runtime_update.get("ok", false), "moving A publishes locally")
	print("LOCAL_UPDATE move: %d of %d regions, total %.1f ms" % [report.get("region_count", 0), report.get("total_regions", 0), report.get("total_ms", 0.0)])
	touched = report.get("regions", [])
	check(touched.has(Vector2i(0, 0)) and touched.has(Vector2i(1, 1)) and not touched.has(Vector2i(7, 7)) and touched.size() < 16, "the move recomposes the old and the new place, not the far corner")
	check(data.full_region_path(Vector2i(7, 7)) == far_after_first, "the far region keeps the file of its last update")
	check(equals_full_bake(terrain, data, "after the move"), "the published regions equal a full bake after the move (seams included)")

	# Delete A: its regions return to the base.
	var removed := StrataContributions.remove(rivers, "RiverA")
	check(removed.ok and terrain.last_runtime_update.get("ok", false) and equals_full_bake(terrain, data, "after the removal"), "removing a contribution restores the bake locally")
	check(data.full_region_path(Vector2i(7, 7)) != far_file and FileAccess.file_exists(data.full_region_path(Vector2i(7, 7))) and FileAccess.file_exists(far_file), "superseded region files remain readable by other persisted manifests")

	# Untouched regions keep their object, file and bytes throughout.
	check(data.get_region(keep_xy) == keep_region and data.full_region_path(keep_xy) == keep_file and region_file_bytes(data, keep_xy) == keep_bytes, "a region no change reached keeps its object, the full bake's file and its bytes")

	# Unrelated edits keep the bake stale even though a later local update succeeds.
	built.base.data.set_sample(&"height", Vector2i(64, 64), 30.0)
	check(terrain.is_runtime_bake_stale(), "a manual edit stales the bake")
	var unrelated := contribute(b, rivers, river(Rect2i(440, 440, 30, 30), -4.0, true))
	check(unrelated.ok and terrain.last_runtime_update.get("ok", false) and terrain.is_runtime_bake_stale(), "a local update publishes the contribution but the unrelated edit keeps the bake stale")
	built.base.data.set_sample(&"height", Vector2i(64, 64), 10.0 + 2.0 * sin(64 * 0.11) * cos(64 * 0.07))

	# A failed manifest publication keeps the previous publication in memory and on disk.
	var manifest_path := StrataStorage.runtime_data_path(terrain)
	var blocker := ProjectSettings.globalize_path(manifest_path.get_basename() + StrataStorage.TEMPORARY_SUFFIX)
	DirAccess.make_dir_absolute(blocker)
	var revision := data.bake_revision
	var files := DirAccess.get_files_at(StrataStorage.regions_directory(terrain))
	var cached := data.get_region(Vector2i(7, 7))
	var manifest_bytes := FileAccess.get_file_as_bytes(manifest_path)
	var failed := contribute(b, rivers, river(Rect2i(430, 440, 30, 30), -4.0, true))
	check(failed.ok and not terrain.last_runtime_update.get("ok", true), "the contribution commits but its local publication fails")
	check(data.bake_revision == revision and data.get_region(Vector2i(7, 7)) == cached and DirAccess.get_files_at(StrataStorage.regions_directory(terrain)) == files and FileAccess.get_file_as_bytes(manifest_path) == manifest_bytes, "the previous publication stays in memory and on disk, with no new files left")
	check(terrain.is_runtime_bake_stale() and not terrain.pending_runtime_changes().layers.is_empty(), "the bake is stale and the change stays recorded")
	DirAccess.remove_absolute(blocker)
	var retried := terrain.publish_runtime_changes()
	check(retried.get("ok", false) and terrain.pending_runtime_changes().layers.is_empty(), "the recorded change publishes on retry")

	# The bake's spec no longer matching the terrain needs a full bake.
	terrain.region_cells = 64
	var refused := terrain.update_runtime_regions([Rect2(100, 100, 10, 10)])
	check(not refused.ok and String(refused.message).contains("full bake"), "a changed region spec refuses the local update and asks for a full bake")
	terrain.region_cells = 32
	check(equals_full_bake(terrain, data, "before the reload"), "the published state equals a full bake before the reload")
	var reference_coarse := data.coarse_maps.duplicate()
	var reference_extrema := data.region_extrema.duplicate()
	var rivers_id := rivers.layer_id
	terrain.free()
	a.free(); b.free()

	# Reload: the persisted manifest names the updated files.
	var again := make_terrain(scene, STORAGE, rivers_id)
	await process_frame
	var reloaded: StrataRuntimeData = (again.terrain as StrataTerrain3D).runtime_data
	check(reloaded != null and not reloaded.region_files.is_empty() and reloaded.coarse_maps == reference_coarse and reloaded.region_extrema == reference_extrema, "the reloaded manifest names the updated files, coarse maps and extrema")
	var a2 := Node3D.new(); a2.name = "RiverA"; scene.add_child(a2)
	var b2 := Node3D.new(); b2.name = "RiverB"; scene.add_child(b2)
	# The reloaded stack is the saved one: B's latest contribution is loaded from storage.
	check(reloaded != null and equals_full_bake(again.terrain, reloaded, "after the reload"), "the reloaded bake equals a full bake of the reloaded stack")
	again.terrain.free()
	a2.free(); b2.free()

func embedded_bake(scene: Node3D) -> void:
	var built := make_terrain(scene, "")
	var terrain: StrataTerrain3D = built.terrain
	var rivers: StrataLayer = built.rivers
	var a := Node3D.new(); a.name = "EmbeddedA"; scene.add_child(a)
	await process_frame
	check(StrataBake.bake(terrain, BAKE).ok and not terrain.runtime_data.regions.is_empty(), "an embedded bake")
	var data := terrain.runtime_data
	var untouched: StrataRegionData = data.regions[Vector2i(6, 6)]
	check(contribute(a, rivers, river(Rect2i(30, 30, 20, 20), -2.0)).ok, "a contribution without auto publication")
	check(terrain.is_runtime_bake_stale() and terrain.pending_runtime_changes().layers.size() == 1, "the change is recorded and the bake stale")
	var published := terrain.publish_runtime_changes()
	check(published.get("ok", false) and not terrain.is_runtime_bake_stale() and data.regions[Vector2i(6, 6)] == untouched and data.validate().ok, "the recorded change publishes into the embedded regions; others keep their objects")
	check(equals_full_bake(terrain, data, "embedded"), "the embedded regions equal a full bake")
	terrain.free()
	a.free()

## Small artificial storage fixture. Old manifests are checked from disk, without resource cache.
func small_terrain(scene: Node3D, storage: String) -> StrataTerrain3D:
	var built := make_terrain(scene, storage)
	var terrain: StrataTerrain3D = built.terrain
	terrain.base_bounds = Rect2(0, 0, 128, 128)
	terrain.region_cells = 16
	return terrain

func retained_generations(scene: Node3D) -> void:
	var folder := STORAGE + "_retention"
	_wipe(folder)
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(folder))
	var terrain := small_terrain(scene, "")
	await process_frame
	check(StrataBake.bake(terrain, {"region_directory": folder.path_join("regions"), "cell_masks": true}).ok, "directory bake without storage")
	var data := terrain.runtime_data
	var xy := Vector2i.ZERO
	var original := data.full_region_path(xy)
	var original_bytes := FileAccess.get_file_as_bytes(original)
	var packed := PackedScene.new()
	var scene_path := folder.path_join("original.tscn")
	check(packed.pack(terrain) == OK and ResourceSaver.save(packed, scene_path) == OK, "a scene persists its inline directory manifest")
	# A threaded request may be queued or already running; publication must never unlink its file.
	data.clear_region_cache()
	check(data.request_region(xy), "the original generation has a queued threaded reader")
	var updated := terrain.update_runtime_regions([Rect2(0, 0, 4, 4)])
	check(updated.ok and not updated.report.manifest_saved and FileAccess.get_file_as_bytes(original) == original_bytes, "an unsaved local update retains the scene's disk generation")
	check(data._stale_loads.has(original), "the replaced generation's reader is drained as stale")
	for frame in range(200):
		data.poll_regions()
		if data._stale_loads.is_empty(): break
		await process_frame
	check(data._stale_loads.is_empty() and FileAccess.file_exists(original), "stale readers complete while their files remain available")
	var restored := (ResourceLoader.load(scene_path, "", ResourceLoader.CACHE_MODE_IGNORE) as PackedScene).instantiate() as StrataTerrain3D
	check(restored.runtime_data.full_region_path(xy) == original and restored.runtime_data.get_region(xy) != null, "closing without saving leaves the original scene loadable")
	restored.free()
	terrain.storage_directory = folder.path_join("storage")
	check(StrataStorage.save_runtime_data(terrain).ok, "the current directory generation is durably saved")
	var storage_manifest := StrataStorage.runtime_data_path(terrain)
	var prior_manifest := FileAccess.get_file_as_bytes(storage_manifest)
	var prior_file := data.full_region_path(xy)
	var prior_bytes := FileAccess.get_file_as_bytes(prior_file)
	var independent_path := folder.path_join("independent.res")
	check(StrataBake.save_runtime_scene(terrain, folder.path_join("independent.tscn"), {"embed_regions": false, "data_path": independent_path}).ok, "an independent export keeps its own external-region manifest")
	var exported_path := folder.path_join("shared.res")
	check(StrataBake.save_runtime_scene(terrain, folder.path_join("shared.tscn"), {"share_data": true, "data_path": exported_path}).ok, "a shared export takes over the runtime resource path")
	check(terrain.update_runtime_regions([Rect2(0, 0, 4, 4)]).ok, "local update after saving a shared export")
	for path in [storage_manifest, exported_path, independent_path]:
		var saved := ResourceLoader.load(path, "", ResourceLoader.CACHE_MODE_IGNORE) as StrataRuntimeData
		check(saved != null and saved.full_region_path(xy) == prior_file and saved.get_region(xy) != null, "a separately saved manifest still loads its own generation: " + path)
	check(FileAccess.get_file_as_bytes(prior_file) == prior_bytes and FileAccess.get_file_as_bytes(storage_manifest) == prior_manifest, "shared-resource local updates leave prior persisted manifests and data unchanged")
	# Publish locally to the owned manifest, then fail a full bake at the manifest write.
	check(StrataStorage.save_runtime_data(terrain).ok, "local generation is saved back to storage")
	prior_manifest = FileAccess.get_file_as_bytes(storage_manifest)
	prior_file = data.full_region_path(xy)
	prior_bytes = FileAccess.get_file_as_bytes(prior_file)
	var blocker := ProjectSettings.globalize_path(storage_manifest.get_basename() + StrataStorage.TEMPORARY_SUFFIX)
	DirAccess.make_dir_absolute(blocker)
	var failed := StrataBake.bake(terrain, {"cell_masks": true})
	check(not failed.ok and terrain.runtime_data == data and FileAccess.get_file_as_bytes(storage_manifest) == prior_manifest and FileAccess.get_file_as_bytes(prior_file) == prior_bytes, "a full bake manifest failure keeps the live and persisted local generation")
	var after_failure := ResourceLoader.load(storage_manifest, "", ResourceLoader.CACHE_MODE_IGNORE) as StrataRuntimeData
	check(after_failure != null and after_failure.get_region(xy) != null, "the prior manifest reloads after a failed full publication")
	DirAccess.remove_absolute(blocker)
	check(StrataBake.bake(terrain, {"cell_masks": true}).ok and terrain.runtime_data != data and FileAccess.get_file_as_bytes(prior_file) == prior_bytes, "a later full bake succeeds and retains earlier local files")
	var shared_again := ResourceLoader.load(exported_path, "", ResourceLoader.CACHE_MODE_IGNORE) as StrataRuntimeData
	check(shared_again != null and shared_again.get_region(xy) != null and FileAccess.get_file_as_bytes(original) == original_bytes, "full bakes retain external exports and the original scene generation")
	# Embedded-to-directory conversion must have the same publication contract.
	var current := terrain.runtime_data
	var current_manifest := FileAccess.get_file_as_bytes(storage_manifest)
	DirAccess.make_dir_absolute(blocker)
	var embedded_failed := StrataBake.bake(terrain, {"region_directory": "", "cell_masks": true})
	check(not embedded_failed.ok and terrain.runtime_data == current and FileAccess.get_file_as_bytes(storage_manifest) == current_manifest, "embedded-to-directory full publication also preserves the previous bake on failure")
	DirAccess.remove_absolute(blocker)
	check(StrataBake.bake(terrain, {"region_directory": "", "cell_masks": true}).ok and terrain.runtime_data.regions.is_empty() and not terrain.runtime_data.region_files.is_empty(), "embedded-to-directory publication succeeds with immutable region names")
	check(FileAccess.get_file_as_bytes(prior_file) == prior_bytes, "embedded-to-directory conversion retains prior generations")
	terrain.free()
	_wipe(folder)

func navigation_reach(scene: Node3D) -> void:
	var terrain := small_terrain(scene, "")
	await process_frame
	check(StrataBake.bake(terrain, {"cell_masks": true}).ok, "small navigation fixture bakes")
	var nav := StrataNavigation.new()
	nav.auto_bake = false
	nav.use_async = false
	nav.tile_cells = 18
	nav.agent_radius = 5.0
	terrain.add_child(nav)
	await process_frame
	check(nav.bake_region(terrain.base_bounds).ok, "non-aligned navigation tiles bake")
	var key := Vector2i(2, 1)
	var before := (nav._tiles[key] as Node).get_instance_id() if nav._tiles.has(key) else 0
	check(before != 0 and not nav.get_tile_cells(key).grow(1).intersects(Rect2i(16, 16, 17, 17)), "padding fixture lies outside the old one-cell refresh margin")
	check(nav.refresh_runtime_regions([Vector2i(1, 1)]).ok and nav._tiles.has(key) and (nav._tiles[key] as Node).get_instance_id() != before, "actual bake padding invalidates the neighboring bulk tile")
	var base := terrain.get_node("Base") as StrataLayer
	var holes := Image.create(33, 33, false, Image.FORMAT_RF)
	holes.fill(Color(1, 0, 0, 1))
	base.data.patch_dense(&"hole", Vector2i.ZERO, holes)
	check(terrain.update_runtime_regions([terrain.base_bounds]).ok and nav._tiles.is_empty() and not nav._bulk_keys.is_empty(), "fully blocked bulk area retains its requested empty tile keys")
	holes.fill(Color(0, 0, 0, 1))
	base.data.patch_dense(&"hole", Vector2i.ZERO, holes)
	check(terrain.update_runtime_regions([terrain.base_bounds]).ok and nav._tiles.has(key), "a formerly empty bulk tile becomes walkable after local publication")
	# Tracked tiles use the same padding, but are released for the next tracking step.
	var target := Node3D.new(); scene.add_child(target)
	nav.track_target = nav.get_path_to(target)
	check(nav.refresh_runtime_regions([Vector2i(1, 1)]).ok and not nav._tiles.has(key), "actual bake padding also invalidates tracked navigation")
	target.free()
	terrain.free()

## No sample changes require no regional publication, but cook metadata still advances.
func unchanged_contributions(scene: Node3D) -> void:
	var terrain := small_terrain(scene, "")
	var layer := terrain.get_node("Rivers") as StrataLayer
	var host := Node3D.new(); host.name = "UnchangedRiver"; scene.add_child(host)
	await process_frame
	var shape := Rect2i(20, 20, 20, 20)
	check(contribute(host, layer, river(shape, -2.0)).ok and StrataBake.bake(terrain, BAKE).ok, "unchanged-cook fixture starts from a fresh bake")
	var bake_revision := terrain.runtime_data.bake_revision
	var unchanged := contribute(host, layer, river(shape, -2.0))
	check(unchanged.ok and (unchanged.changed[layer.layer_id] as Dictionary).is_empty() and not terrain.is_runtime_bake_stale() and terrain.runtime_data.bake_revision == bake_revision, "an identical contribution recook keeps the bake current without recomposition")
	StrataContributions.mark_stale(layer, String(host.name), "Fixture producer changed")
	check(terrain.is_runtime_bake_stale(), "producer intent makes the bake stale until a recook confirms its result")
	check(contribute(host, layer, river(shape, -2.0)).ok and not terrain.is_runtime_bake_stale(), "an unchanged successful recook acknowledges refreshed producer intent")
	check(contribute(host, layer, river(shape, -3.0)).ok and terrain.is_runtime_bake_stale(), "a changed contribution leaves pending runtime work")
	var pending := terrain.pending_runtime_changes()
	var still_pending := contribute(host, layer, river(shape, -3.0))
	check(still_pending.ok and (still_pending.changed[layer.layer_id] as Dictionary).is_empty() and terrain.pending_runtime_changes() == pending and terrain.is_runtime_bake_stale() and terrain.runtime_data.bake_revision == bake_revision, "an identical recook never acknowledges or erases an earlier unpublished change")
	check(terrain.publish_runtime_changes().ok and not terrain.is_runtime_bake_stale(), "the pending changed samples publish explicitly")
	var base := terrain.get_node("Base") as StrataLayer
	base.data.set_sample(&"height", Vector2i(20, 20), 35.0)
	check(contribute(host, layer, river(shape, -3.0)).ok and terrain.is_runtime_bake_stale(), "unchanged contribution acknowledgement preserves unrelated manual edits")
	check(StrataBake.bake(terrain, BAKE).ok, "a full bake publishes the unrelated manual edit")
	terrain.runtime_bake_stale = true
	check(contribute(host, layer, river(shape, -3.0)).ok and terrain.is_runtime_bake_stale(), "an explicit stale flag survives an unchanged contribution recook")
	check(StrataBake.bake(terrain, BAKE).ok and not terrain.is_runtime_bake_stale(), "a full bake clears explicit staleness")
	host.free()
	terrain.free()


## Saving from a CLI cannot rely on the editor UID cache (binary/compressed files).
func uncached_resource_uid() -> void:
	var path := "user://strata_uncached_uid.res"
	var uid := ResourceUID.create_id()
	var value := Resource.new()
	value.set_meta("value", 1)
	for flags in [0, ResourceSaver.FLAG_COMPRESS]:
		check(ResourceSaver.save(value, path, flags) == OK and ResourceSaver.set_uid(ProjectSettings.globalize_path(path), uid) == OK, "uncached UID fixture saves")
		if ResourceUID.has_id(uid): ResourceUID.remove_id(uid)
		check(StrataStorage.resource_file_uid(path) == uid, "UID is read from the file without an editor cache")
		value.set_meta("value", 2)
		check(StrataStorage._save_resources([{ "resource": value, "path": path }]).ok, "resource replacement succeeds without an editor cache")
		check(StrataStorage.resource_file_uid(path) == uid, "atomic replacement preserves the on-disk UID")
		var reloaded := ResourceLoader.load(path, "", ResourceLoader.CACHE_MODE_IGNORE)
		check(reloaded.get_meta("value") == 2, "UID preservation retains the replacement payload")
	DirAccess.remove_absolute(ProjectSettings.globalize_path(path))
