extends SceneTree
## Local runtime publication (StrataBake.update_regions, StrataTerrain3D.publish_runtime_changes):
## contribution commits recompose only the bake regions they reach. Headless; artificial
## fixtures only (a flat-ish manual base and rectangular contributions on an 8 x 8 region grid).
## Checks two distant changes, move and delete, untouched region objects and files, equality with a
## fresh full bake at every region (seams included), coarse maps and extrema, targeted collision
## and navigation refresh, streamer rebinding with a recording renderer, reload of the persisted
## manifest, failure keeping the previous publication, spec changes refused, and the claim rule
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
	var scene := Node3D.new(); root.add_child(scene); current_scene = scene
	_wipe(STORAGE)
	await directory_bake(scene)
	_wipe(STORAGE)
	await embedded_bake(scene)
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
	check(data.full_region_path(Vector2i(7, 7)) != far_file and FileAccess.file_exists(data.full_region_path(Vector2i(7, 7))) and not FileAccess.file_exists(far_file), "superseded region files are swept once the manifest moved on")

	# Untouched regions keep their object, file and bytes throughout.
	check(data.get_region(keep_xy) == keep_region and data.full_region_path(keep_xy) == keep_file and region_file_bytes(data, keep_xy) == keep_bytes and keep_file.get_file() == StrataRuntimeData.REGION_FILE % [keep_xy.x, keep_xy.y], "a region no change reached keeps its object, the full bake's file and its bytes")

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
