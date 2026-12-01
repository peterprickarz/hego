extends SceneTree
## Local runtime updates reaching the real StrataRenderer (Forward+, needs a display):
## the direct (Phase A) runtime renderer rebinds the regions a local update replaced, and a
## streamed renderer takes the coarse maps through update_coarse_maps, which re-uploads the coarse
## textures in place and invalidates only the surface-cache pages over the changed regions.
## Checks that untouched resident cache pages stay resident and clean, that the visible (render)
## heights of updated regions equal the data, that invalid coarse input changes nothing, that a
## renderer which missed an update is reported (never silently fresh), and that a height change
## beyond the encoded range does invalidate every page (the cache's encoding changed). Artificial
## fixture: a 512 m terrain of 8 x 8 regions with a contribution layer.
## Runtime: approximately 10 seconds on a desktop GPU.
## Run: godot --rendering-method forward_plus --audio-driver Dummy --path demo --script res://tests/runtime_local_render_test.gd

var checks := 0
var failures := 0

func _initialize() -> void: run.call_deferred()

func check(condition: bool, message: String) -> void:
	checks += 1
	if not condition:
		failures += 1
		push_error("LOCAL_RENDER: " + message)

func field(name: String, rect: Rect2i, value: float, composition: String) -> Dictionary:
	var image := Image.create(rect.size.x, rect.size.y, false, Image.FORMAT_RF)
	image.fill(Color(value, 0, 0, 1))
	return {"name": name, "image": image, "sample_origin": Vector3(rect.position.x, 0.0, rect.position.y), "sample_step_x": Vector3.RIGHT, "sample_step_y": Vector3.BACK, "composition": composition}

func contribute(host: Node, layer: StrataLayer, rect: Rect2i, depth: float) -> Dictionary:
	var ticket := StrataContributions.begin(host, String(host.name), [layer], [])
	if not ticket.ok: return ticket
	return StrataContributions.commit(ticket, [{"layer_id": layer.layer_id, "fields": [field("height", rect, depth, "add")]}])

func frames(count: int) -> void:
	for index in range(count): await process_frame

## Waits until the surface cache has no page left to fill (or gives up), so a later dirty set
## is exactly what an update invalidated.
func settle(renderer: StrataRenderer) -> void:
	for index in range(240):
		await process_frame
		var cache: RefCounted = renderer.get_surface_cache()
		if index > 20 and cache != null and (cache.get("_dirty") as Dictionary).is_empty(): return

func local_settings() -> StrataRenderSettings:
	var settings := StrataRenderSettings.new()
	settings.surface_cache_enabled = true
	settings.surface_cache_texels_per_metre = 16.0
	return settings

func run() -> void:
	create_timer(300.0).timeout.connect(func(): push_error("Local render test watchdog expired"); quit(1))
	if RenderingServer.get_rendering_device() == null:
		push_error("runtime_local_render_test requires graphical Forward+ (--rendering-method forward_plus).")
		quit(2)
		return
	var terrain := StrataTerrain3D.new()
	terrain.name = "Terrain"
	terrain.base_bounds = Rect2(0, 0, 512, 512)
	terrain.region_spacing = 2.0
	terrain.region_cells = 32
	terrain.set_preview_enabled(false)
	var base := StrataLayer.new(); base.name = "Base"; terrain.add_child(base)
	base.data.sample_spacing = 4.0
	var heights := Image.create(129, 129, false, Image.FORMAT_RF)
	for z in range(129):
		for x in range(129): heights.set_pixel(x, z, Color(10.0 + 2.0 * sin(x * 0.11) * cos(z * 0.07), 0, 0, 1))
	base.data.patch_dense(&"height", Vector2i.ZERO, heights)
	var rivers := StrataLayer.new(); rivers.name = "Rivers"; rivers.procedural = true
	rivers.contribution_spacing = 1.0
	rivers.contribution_rules = {"height": {"merge": "min", "composition": "add"}}
	terrain.add_child(rivers)
	root.add_child(terrain)
	var host := Node3D.new(); host.name = "River"; root.add_child(host)
	var camera := Camera3D.new()
	root.add_child(camera)
	camera.position = Vector3(64, 70, 64)
	camera.look_at(Vector3(96, 0, 96))
	camera.current = true
	await process_frame
	check(StrataBake.bake(terrain, {"cell_masks": true}).ok, "the fixture bakes")
	var data := terrain.runtime_data
	terrain.runtime_local_updates = true
	var materials: Array[StrataMaterial] = [StrataMaterial.new()]

	# ── Direct (Phase A) runtime renderer: every region bound, follows updates itself. ──
	var direct := StrataRenderer.new(); direct.name = "Direct"
	direct.render_settings = local_settings()
	terrain.add_child(direct)
	direct.set_camera(camera)
	check(direct.configure_runtime(terrain, data, materials) and direct.is_runtime_current(), "the direct runtime renderer binds the bake")
	await settle(direct)
	var cache: RefCounted
	cache = direct.get_surface_cache()
	check(cache != null and not (cache.get("_resident") as Dictionary).is_empty(), "the surface cache holds resident pages")
	if cache == null:
		quit(1)
		return
	var resident_before := (cache.get("_resident") as Dictionary).duplicate()
	var signature_before: String = cache.get("_material_signature")
	var range_before: Vector2 = cache.call("height_decode")
	var result := contribute(host, rivers, Rect2i(90, 90, 20, 20), -2.0)
	var report: Dictionary = terrain.last_runtime_update.get("report", {})
	var updated: Array = report.get("regions", [])
	check(result.ok and terrain.last_runtime_update.get("ok", false) and updated.size() >= 1 and updated.size() <= 4, "a local update of a few regions")
	check(direct.is_runtime_current() and (report.get("stale_renderers", ["?"]) as PackedStringArray).is_empty(), "the direct renderer took the update and the report lists no stale renderer")
	var dirty: Dictionary = cache.get("_dirty")
	var spec := data.get_spec()
	var outside := 0
	for key: Vector3i in dirty:
		var rect: Rect2 = cache.call("page_rect", key)
		var near := false
		for xy: Vector2i in updated:
			if rect.intersects(StrataRegions.region_bounds(spec, xy).grow(16.0)): near = true
		if not near: outside += 1
	var untouched := 0
	for key: Vector3i in resident_before:
		if not dirty.has(key) and (cache.get("_resident") as Dictionary).has(key): untouched += 1
	print("LOCAL_RENDER direct update: %d regions, %d of %d resident pages invalidated, %d untouched" % [updated.size(), dirty.size(), resident_before.size(), untouched])
	check(outside == 0 and untouched > 0 and dirty.size() < resident_before.size(), "only pages over the updated regions are invalidated; the rest stay resident and clean")
	var worst := 0.0
	for point in [Vector2(100.5, 100.5), Vector2(95.25, 104.75), Vector2(300.5, 300.5)]:
		worst = maxf(worst, absf(direct.sample_render_height(point) - float(data.sample_height(point, StrataRuntimeData.Interpolation.TRIANGLE, true).value)))
	check(worst < 0.0005 and direct.get_region(Vector2i(1, 1)) == data.get_region(Vector2i(1, 1)), "render heights of the updated region equal the data (worst %f)" % worst)
	await frames(3)
	check(String(cache.get("_material_signature")) == signature_before and cache.call("height_decode") == range_before, "no material or encoding change, so no global refill")

	# A renderer that missed the update is reported instead of looking fresh.
	terrain.runtime_regions_updated.disconnect(direct._on_runtime_regions)
	contribute(host, rivers, Rect2i(90, 90, 20, 20), -3.0)
	report = terrain.last_runtime_update.get("report", {})
	check(not direct.is_runtime_current() and (report.get("stale_renderers", PackedStringArray()) as PackedStringArray).has("Direct"), "a renderer that did not apply the update is reported stale")
	terrain.runtime_regions_updated.connect(direct._on_runtime_regions)
	var alternate := StrataTerrain3D.new()
	alternate.set_preview_enabled(false)
	alternate.base_bounds = terrain.base_bounds
	alternate.runtime_data = data
	root.add_child(alternate)
	direct.reparent(alternate)
	check(direct.configure_runtime(alternate, data, materials) and not terrain.runtime_regions_updated.is_connected(direct._on_runtime_regions) and alternate.runtime_regions_updated.is_connected(direct._on_runtime_regions), "reconfiguration follows only the new runtime source")
	direct.free()
	alternate.free()

	# ── Streamed renderer: regions through the streamer, coarse maps locally. ──
	var streamed := StrataRenderer.new(); streamed.name = "Streamed"
	streamed.render_settings = local_settings()
	terrain.add_child(streamed)
	var streamer := StrataRegionStreamer.new(); streamer.name = "Streamer"; streamer.auto_start = false
	terrain.add_child(streamer)
	streamer.renderer = streamed
	streamer.data = data
	streamer.camera = camera
	streamer.near_slots = 9
	streamer.far_slots = 64
	streamer.near_radius = 100.0
	streamer.far_radius = 10000.0
	check(streamer.start(terrain, materials), "the streamer configures the renderer with a coarse tier")
	streamer._terrain = terrain
	terrain.runtime_regions_updated.connect(streamer._on_terrain_regions)
	for index in range(400):
		streamer.update(Vector2(96, 96))
		if streamer.stats().near >= 4 and streamer.stats().pending == 0: break
		await process_frame
	await settle(streamed)
	cache = streamed.get_surface_cache()
	check(cache != null and not (cache.get("_resident") as Dictionary).is_empty(), "the streamed renderer's cache holds pages")
	var coarse_texture: Texture2D = streamed._coarse_textures.get("height")
	var replacements := int(streamed.get_stats().get("coarse_replacements", 0))
	resident_before = (cache.get("_resident") as Dictionary).duplicate()
	signature_before = cache.get("_material_signature")
	# A far change: its region is in the far tier or coarse only.
	result = contribute(host, rivers, Rect2i(400, 400, 30, 30), -2.0)
	report = terrain.last_runtime_update.get("report", {})
	updated = report.get("regions", [])
	var stats := streamed.get_stats()
	check(result.ok and int(stats.get("coarse_local_updates", 0)) >= 1 and int(stats.get("coarse_replacements", 0)) == replacements and streamer.stats().coarse_local_updates >= 1, "the coarse maps were updated locally, not replaced")
	check(streamed._coarse_textures.get("height") == coarse_texture and (streamed._coarse_images["height"] as Image).get_data() == data.coarse_image("height").get_data(), "the coarse texture is updated in place and equals the bake's coarse map")
	check(streamed.is_runtime_current() and (report.get("stale_renderers", ["?"]) as PackedStringArray).is_empty(), "the streamer marks the renderer current")
	dirty = cache.get("_dirty")
	outside = 0
	for key: Vector3i in dirty:
		var rect: Rect2 = cache.call("page_rect", key)
		var near := false
		for xy: Vector2i in updated:
			if rect.intersects(StrataRegions.region_bounds(spec, xy).grow(16.0)): near = true
		if not near: outside += 1
	print("LOCAL_RENDER streamed far update: %d regions, %d of %d resident pages invalidated" % [updated.size(), dirty.size(), resident_before.size()])
	check(outside == 0 and dirty.size() < resident_before.size(), "a far coarse update invalidates no page away from it")
	await frames(3)
	check(String(cache.get("_material_signature")) == signature_before, "the in-place coarse upload changes no material binding")

	# Invalid coarse input leaves the renderer as it was.
	var bytes_before := (streamed._coarse_images["height"] as Image).get_data()
	var dirty_before := (cache.get("_dirty") as Dictionary).size()
	var local_before := int(streamed.get_stats().get("coarse_local_updates", 0))
	var wrong := {}
	for name in streamed._coarse_images: wrong[name] = Image.create(3, 3, false, (streamed._coarse_images[name] as Image).get_format())
	check(not streamed.update_coarse_maps(data.coarse_level, wrong, [Rect2(0, 0, 50, 50)]), "a mis-sized coarse map is refused")
	var poisoned := {}
	for name in streamed._coarse_images: poisoned[name] = (streamed._coarse_images[name] as Image).duplicate()
	(poisoned["height"] as Image).set_pixel(1, 1, Color(NAN, 0, 0))
	check(not streamed.update_coarse_maps(data.coarse_level, poisoned, [Rect2(0, 0, 50, 50)]), "non-finite coarse heights inside the area are refused")
	check(not streamed.update_coarse_maps(data.coarse_level + 1, poisoned, [Rect2(0, 0, 50, 50)]), "another coarse level is refused")
	check(not streamed.set_coarse_maps(data.coarse_level, wrong), "set_coarse_maps refuses the mis-sized maps too")
	check(not streamed.update_coarse_maps(data.coarse_level, poisoned, [Rect2(Vector2(INF, 0), Vector2.ONE)]) and not streamed.update_coarse_maps(data.coarse_level, poisoned, ["bad area"]), "malformed dirty areas are refused before any mutation")
	check((streamed._coarse_images["height"] as Image).get_data() == bytes_before and (cache.get("_dirty") as Dictionary).size() == dirty_before and int(streamed.get_stats().get("coarse_local_updates", 0)) == local_before and streamed._coarse_textures.get("height") == coarse_texture, "refused input changes no coarse data, texture or cache page")

	# Beyond the encoded height range the cache's encoding changes: every page is invalidated.
	var range_now: Vector2 = cache.call("height_decode")
	contribute(host, rivers, Rect2i(400, 400, 30, 30), -200.0)
	await frames(2)
	var range_after: Vector2 = cache.call("height_decode")
	print("LOCAL_RENDER encoding range %s -> %s, dirty %d of %d" % [range_now, range_after, (cache.get("_dirty") as Dictionary).size(), (cache.get("_resident") as Dictionary).size()])
	check(range_after != range_now, "a change beyond the encoded height range widens the cache's encoding (a justified global invalidation)")
	streamer.stop()
	terrain.free()
	host.free()
	print("LOCAL_RENDER checks=%d failures=%d" % [checks, failures])
	print("RUNTIME_LOCAL_RENDER_TEST: %s" % ("PASS" if failures == 0 else "FAIL"))
	quit(1 if failures else 0)
