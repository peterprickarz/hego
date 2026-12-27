extends "res://tests/runtime_test_base.gd"
## StrataRegionStreamer policy against a recording stand-in for the renderer (Phase B, D2):
## tiers by distance, slot caps with the nearest winning, hysteresis, eviction when the camera
## moves, loads_per_frame, and that external data reaches the renderer only through
## StrataRuntimeData.poll_regions(). binds_per_frame spreads the binds of a moving camera, not
## those of a jump, and ends with the same regions. Synthetic 16 x 16 grid of 16-cell regions over 256 m.

const DIRECTORY := "../build/test-scratch/region_streamer"
const EXTENT := 16.0

## Duck-typed renderer: keeps tier slots and records every call.
class StubRenderer:
	extends Node
	var near_slots := 0
	var far_slots := 0
	var far_level := 0
	var levels: Dictionary = {}
	## xy -> the StrataRegionData last bound there.
	var held: Dictionary = {}
	var calls: Array = []
	var residency: Dictionary = {}
	func configure_runtime(_source: Node3D, _data: StrataRuntimeData, _materials: Array, policy: Dictionary = {}) -> bool:
		residency = policy
		near_slots = int(policy.get("near_slots", 0))
		far_slots = int(policy.get("far_slots", 0))
		far_level = int(policy.get("far_level", 0))
		calls.append(["configure", Vector2i.ZERO, -1])
		return true
	func free_slots(level: int) -> int:
		var used_near := 0
		var used_far := 0
		for xy in levels:
			if levels[xy] == 0: used_near += 1
			else: used_far += 1
		if level == 0: return near_slots - used_near
		if level == far_level and far_slots > 0: return far_slots - used_far
		return 0
	func set_region_level(xy: Vector2i, region: StrataRegionData, level: int) -> bool:
		if region == null or region.region != xy: return false
		if levels.get(xy, -1) != level and free_slots(level) <= 0: return false
		levels[xy] = level
		held[xy] = region
		calls.append(["bind", xy, level])
		return true
	func release_region(xy: Vector2i) -> bool:
		calls.append(["release", xy, -1])
		held.erase(xy)
		return levels.erase(xy)
	func region_level(xy: Vector2i) -> int:
		return levels.get(xy, -1)
	func count(kind: String) -> int:
		var total := 0
		for call in calls:
			if call[0] == kind: total += 1
		return total
	func level_count(level: int) -> int:
		var total := 0
		for xy in levels:
			if levels[xy] == level: total += 1
		return total

var data: StrataRuntimeData
var stub: StubRenderer
var streamer: StrataRegionStreamer
var source: Node3D
var camera: Camera3D

func _initialize() -> void:
	call_deferred("run")

static func scratch() -> String:
	return ProjectSettings.globalize_path("res://").path_join(DIRECTORY).simplify_path()

func make_terrain() -> StrataRuntimeData:
	var result := make_data(Rect2(0, 0, 256, 256), Vector2i(257, 257), func(i: int, j: int) -> float: return 0.01 * (i + j))
	for xy in result.regions: StrataRegions.build_mips(result.regions[xy], 3)
	result.mip_levels = 3
	finish_data(result)
	return result

func distance(point: Vector2, xy: Vector2i) -> float:
	var rect := Rect2(Vector2(xy) * EXTENT, Vector2.ONE * EXTENT)
	return point.distance_to(point.clamp(rect.position, rect.end))

## Regions whose closest point is within [param radius].
func within(point: Vector2, radius: float) -> Array[Vector2i]:
	var result: Array[Vector2i] = []
	for y in range(16):
		for x in range(16):
			if distance(point, Vector2i(x, y)) <= radius: result.append(Vector2i(x, y))
	return result

func make_streamer(target: StrataRuntimeData) -> void:
	if streamer != null:
		streamer.stop()
		streamer.free()
		stub.free()
	stub = StubRenderer.new()
	root.add_child(stub)
	streamer = StrataRegionStreamer.new()
	streamer.renderer = stub
	streamer.data = target
	streamer.camera = camera
	streamer.near_radius = 36.0
	streamer.far_radius = 88.0
	root.add_child(streamer)
	streamer.set_process(false)

func levels_match(expected_near: Array[Vector2i], expected_far: Array[Vector2i], label: String) -> void:
	var ok := stub.level_count(0) == expected_near.size() and stub.level_count(2) == expected_far.size()
	for xy in expected_near:
		if stub.levels.get(xy, -1) != 0: ok = false
	for xy in expected_far:
		if stub.levels.get(xy, -1) != 2: ok = false
	check(ok, "%s: renderer holds %d near and %d far regions as expected (has %d / %d)" % [label, expected_near.size(), expected_far.size(), stub.level_count(0), stub.level_count(2)])

func only_far(near: Array[Vector2i], radius_far: Array[Vector2i]) -> Array[Vector2i]:
	var result: Array[Vector2i] = []
	for xy in radius_far:
		if not near.has(xy): result.append(xy)
	return result

func run() -> void:
	source = Node3D.new(); root.add_child(source)
	camera = Camera3D.new(); root.add_child(camera)
	camera.position = Vector3(136.0, 50.0, 136.0)
	data = make_terrain()
	check(data.validate().ok, "synthetic terrain validates: %s" % data.validate())
	var materials: Array[StrataMaterial] = []

	# Embedded regions: tiers by distance.
	make_streamer(data)
	check(streamer.start(source, materials), "start configures the renderer")
	check(stub.residency == {"near_slots": 25, "far_slots": 256, "far_level": 2}, "residency policy reaches the renderer: %s" % stub.residency)
	var point := Vector2(136.0, 136.0)
	var near_set := within(point, 36.0)
	var far_set := only_far(near_set, within(point, 88.0))
	check(near_set.size() > 9 and near_set.size() <= 25 and far_set.size() > near_set.size(), "the radii cover a 5 x 5-ish near and an 11 x 11-ish far set (%d / %d)" % [near_set.size(), far_set.size()])
	levels_match(near_set, far_set, "first update at the camera")
	var stats := streamer.stats()
	check(stats.near == near_set.size() and stats.far == far_set.size() and stats.pending == 0 and stats.loads == 0 and stats.near_slots == 25 and stats.far_slots == 256, "stats agree: %s" % stats)
	var binds := stub.count("bind")
	streamer.update(point)
	check(stub.count("bind") == binds and stub.count("release") == 0, "an unchanged camera changes nothing")

	# Slot caps: the nearest regions win.
	streamer.near_slots = 6
	streamer.far_slots = 20
	streamer.start(source, materials)
	var jitter := Vector2(137.3, 139.1)
	settle(jitter)
	check(stub.level_count(0) == 6 and stub.level_count(2) == 20, "slot caps hold (%d / %d)" % [stub.level_count(0), stub.level_count(2)])
	var worst_near := 0.0
	var best_far := INF
	var worst_far := 0.0
	var best_unbound := INF
	for y in range(16):
		for x in range(16):
			var xy := Vector2i(x, y)
			var d := distance(jitter, xy)
			match stub.levels.get(xy, -1):
				0: worst_near = maxf(worst_near, d)
				2:
					best_far = minf(best_far, d)
					worst_far = maxf(worst_far, d)
				_:
					if d <= 88.0: best_unbound = minf(best_unbound, d)
	check(worst_near <= best_far, "every near region is nearer than every far one (%s <= %s)" % [worst_near, best_far])
	check(worst_far <= best_unbound, "every far region is nearer than any unbound candidate (%s <= %s)" % [worst_far, best_unbound])
	check(streamer.stats().near == 6 and streamer.stats().far == 20, "stats follow the caps")

	# Hysteresis: a region just outside the radius stays, far outside it leaves.
	streamer.near_slots = 49
	streamer.far_slots = 256
	streamer.start(source, materials)
	streamer.update(Vector2(136.0, 136.0))
	var inside := Vector2i(10, 8)
	check(stub.region_level(inside) == 0, "region (10, 8) is near at the start (%d)" % stub.region_level(inside))
	# Move west so (10, 8) is 38 m from the camera: just outside 36, inside 36 x 1.25 = 45.
	var east_point := Vector2(16.0 * 10.0 - 38.0, 136.0)
	check(is_equal_approx(distance(east_point, inside), 38.0), "fixture: the region is 38 m away")
	streamer.update(east_point)
	check(stub.region_level(inside) == 0, "a near region 38 m away stays near (hysteresis 1.25 x 36 = 45)")
	var fresh := Vector2i(11, 8)
	check(distance(east_point, fresh) > 36.0, "fixture: a fresh region at that distance is not eligible")
	var released := stub.count("release")
	streamer.update(Vector2(16.0 * 10.0 - 50.0, 136.0))
	check(stub.region_level(inside) != 0, "past the hysteresis band the region leaves the near tier (%d)" % stub.region_level(inside))
	check(stub.count("release") >= released, "release bookkeeping stays consistent")

	# A far journey: the whole residency follows the camera.
	streamer.update(Vector2(8.0, 8.0))
	var corner_near := within(Vector2(8.0, 8.0), 36.0)
	check(stub.levels.get(Vector2i(0, 0), -1) == 0 and stub.level_count(0) <= 25 and stub.level_count(2) <= 256, "near the origin: corner region near, caps hold")
	check(stub.levels.get(Vector2i(8, 8), -1) == -1, "the old centre is released")
	check(stub.level_count(0) == corner_near.size() or stub.level_count(0) <= 25, "near count at the corner is within the budget")
	check(streamer.stats().evictions == 0, "embedded regions are never evicted")
	camera.position = Vector3(250.0, 50.0, 250.0)
	streamer.update(Vector2(250.0, 250.0))
	check(stub.levels.get(Vector2i(15, 15), -1) == 0 and stub.levels.get(Vector2i(0, 0), -1) == -1, "the opposite corner follows")
	streamer.stop()
	check(stub.levels.is_empty() and not streamer.is_started(), "stop releases every region")

	binds_are_spread(materials)

	# External data: loads are throttled and bound only on poll.
	var folder := scratch()
	DirAccess.make_dir_recursive_absolute(folder)
	for file in DirAccess.get_files_at(folder): DirAccess.remove_absolute(folder.path_join(file))
	for xy in data.regions:
		ResourceSaver.save(data.regions[xy], folder.path_join(StrataRuntimeData.REGION_FILE % [xy.x, xy.y]))
		ResourceSaver.save((data.regions[xy] as StrataRegionData).partial_copy(data.lod_level), folder.path_join(StrataRuntimeData.LOD_REGION_FILE % [xy.x, xy.y]))
	var manifest := data.duplicate_runtime(false)
	manifest.regions = {}
	manifest.region_directory = folder
	ResourceSaver.save(manifest, folder.path_join("runtime_data.res"))
	var external := ResourceLoader.load(folder.path_join("runtime_data.res"), "", ResourceLoader.CACHE_MODE_IGNORE) as StrataRuntimeData
	check(external != null and external.regions.is_empty(), "external manifest loads")
	camera.position = Vector3(136.0, 50.0, 136.0)
	make_streamer(external)
	streamer.loads_per_frame = 2
	check(streamer.start(source, materials), "external start succeeds")
	check(stub.levels.is_empty() and external.pending_count() == 2 and streamer.stats().loads == 2 and streamer.stats().pending == 2, "the first update only requests two loads and binds nothing (%s)" % streamer.stats())
	check(external.cached_region_keys().is_empty(), "nothing is cached before a poll delivers it")
	var edge_point := Vector2(136.0, 136.0)
	near_set = within(edge_point, 36.0)
	far_set = only_far(near_set, within(edge_point, 88.0))
	var wanted := near_set.size() + far_set.size()
	var last_loads: int = streamer.stats().loads
	var steady := 0
	var frames := 0
	var overshoot := false
	var bound_without_cache := false
	while frames < 1500 and stub.levels.size() < wanted:
		await process_frame
		frames += 1
		streamer.update(edge_point)
		var current: Dictionary = streamer.stats()
		if current.loads - last_loads > 2: overshoot = true
		last_loads = current.loads
		for xy in stub.levels:
			if not external.has_cached_region(xy, stub.levels[xy]): bound_without_cache = true
	check(stub.levels.size() == wanted and stub.level_count(0) == near_set.size() and stub.level_count(2) == far_set.size(), "external regions arrive and bind (%d of %d after %d frames)" % [stub.levels.size(), wanted, frames])
	check(not overshoot, "never more than loads_per_frame new loads per update")
	check(not bound_without_cache, "bound regions are always cached ones")
	check(streamer.stats().loads == wanted and external.cached_region_keys().size() == wanted, "every region loaded exactly once and cached (loads %d, cached %d)" % [streamer.stats().loads, external.cached_region_keys().size()])
	var tier_stats: Dictionary = streamer.stats()
	var near_full := true
	var far_lod := true
	for xy in stub.levels:
		var region: StrataRegionData = stub.held[xy]
		if stub.levels[xy] == 0 and region.first_level != 0: near_full = false
		if stub.levels[xy] == 2 and region.first_level != 2: far_lod = false
	check(near_full and far_lod, "the near tier is bound to full regions and the far tier to lod regions")
	check(tier_stats.lod_loaded == far_set.size() and tier_stats.full_loaded == near_set.size() and tier_stats.cached == wanted, "stats count lod and full regions: %s" % [tier_stats])
	# Promotion keeps the far binding until the full file arrives; demotion keeps the full data.
	var border := far_set[0]
	for xy in far_set:
		if distance(edge_point, xy) < distance(edge_point, border): border = xy
	check(stub.levels[border] == 2 and external.cached_first_level(border) == 2, "fixture: the border region is far with lod data")
	var centre := (Vector2(border) + Vector2(0.5, 0.5)) * EXTENT
	camera.position = Vector3(centre.x, 50.0, centre.y)
	var unbound := false
	var promoted_loads: int = streamer.stats().loads
	for frame in range(900):
		await process_frame
		streamer.update(centre)
		if not stub.levels.has(border): unbound = true
		if stub.levels.get(border, -1) == 0 and external.cached_first_level(border) == 0: break
	check(stub.levels.get(border, -1) == 0 and not unbound, "a promoted region stays bound (far) until the full data arrives, then moves to near")
	check(stub.held[border].first_level == 0 and streamer.stats().loads > promoted_loads and external.get_region(border, 0) == stub.held[border], "the near binding holds the full region")
	camera.position = Vector3(edge_point.x, 50.0, edge_point.y)
	for frame in range(900):
		await process_frame
		streamer.update(edge_point)
		if stub.levels.get(border, -1) == 2: break
	check(stub.levels.get(border, -1) == 2 and stub.held[border].first_level == 0 and external.cached_first_level(border) == 0, "a demoted region keeps its full data bound at the far level (no reload)")
	check(not external.is_region_pending(border) and streamer.stats().full_loaded >= 1, "no load is pending for the demoted region and stats still count it")
	for frame in range(300):
		await process_frame
		streamer.update(edge_point)
	# Move away: regions leave and are evicted from the cache.
	var before_evictions: int = streamer.stats().evictions
	camera.position = Vector3(250.0, 50.0, 250.0)
	edge_point = Vector2(250.0, 250.0)
	for frame in range(600):
		await process_frame
		streamer.update(edge_point)
	var far_near := within(edge_point, 36.0)
	check(streamer.stats().evictions > before_evictions, "regions that left both tiers are evicted (%d)" % streamer.stats().evictions)
	check(stub.levels.get(Vector2i(15, 15), -1) == 0 and stub.levels.get(Vector2i(8, 8), -1) == -1 and stub.level_count(0) == far_near.size(), "the residency followed the camera")
	check(external.cached_region_keys().size() == stub.levels.size(), "the cache holds exactly the bound regions (%d vs %d)" % [external.cached_region_keys().size(), stub.levels.size()])
	check(streamer.stats().lod_loaded + streamer.stats().full_loaded == stub.levels.size(), "lod and full counts cover the cache")
	check(external.cache_bytes() > 0 and streamer.stats().cached == stub.levels.size(), "cache bytes and stats agree")
	# A load that arrives for a region outside both tiers (the camera left it meanwhile) is not kept.
	var evictions: int = streamer.stats().evictions
	check(external.request_region(Vector2i(0, 0), 2), "fixture: a load of a region outside both tiers starts")
	for frame in range(600):
		await process_frame
		streamer.update(edge_point)
		if not external.is_region_pending(Vector2i(0, 0)): break
	check(not external.is_region_pending(Vector2i(0, 0)) and not external.has_cached_region(Vector2i(0, 0), 2) and streamer.stats().evictions == evictions + 1, "a load that arrives outside both tiers is evicted at once")
	await missing_region_keeps_the_limit(folder, materials)
	# Without far mips there is no far tier.
	var flat := external.duplicate_runtime(false)
	flat.mip_levels = 1
	make_streamer(flat)
	check(streamer.start(source, materials) and stub.residency.far_slots == 0, "no far mips, no far slots")
	terrain_bake_is_not_saved(flat)
	finish("region_streamer_test")

## Updates at [param point] until nothing is bound any more; returns the binds of each update.
func settle(point: Vector2) -> Array[int]:
	var result: Array[int] = []
	for index in range(400):
		var before := stub.count("bind")
		streamer.update(point)
		if stub.count("bind") == before: break
		result.append(stub.count("bind") - before)
	return result

func binds_are_spread(materials: Array[StrataMaterial]) -> void:
	var start := Vector2(136.0, 136.0)
	var moved := Vector2(148.0, 136.0)  # less than a region: no jump
	var far_away := Vector2(40.0, 40.0)
	camera.position = Vector3(start.x, 50.0, start.y)
	# The regions each stage ends with when nothing is held back.
	var expected := []
	make_streamer(data)
	streamer.binds_per_frame = 100000
	streamer.start(source, materials)
	for point: Vector2 in [start, moved, far_away]:
		settle(point)
		expected.append(stub.levels.duplicate())
	for limit: int in [1, 3]:
		make_streamer(data)
		streamer.binds_per_frame = limit
		streamer.start(source, materials)
		check(stub.levels == expected[0], "limit %d: the start binds every loaded region at once" % limit)
		var steps: Array[int] = []
		var kept := true
		for index in range(400):
			var before := stub.count("bind")
			streamer.update(moved)
			if stub.count("bind") == before: break
			steps.append(stub.count("bind") - before)
			for xy in expected[0]:
				if expected[1].has(xy) and not stub.levels.has(xy): kept = false
		check(steps.size() > 3 and steps.max() == limit and steps.slice(0, -1).min() == limit, "limit %d: a moving camera binds that many regions per update (%s)" % [limit, steps])
		check(stub.levels == expected[1], "limit %d: the updates end with the same regions and tiers as without a limit" % limit)
		check(kept, "limit %d: a region needed before and after the move is bound throughout" % limit)
		streamer.update(far_away)
		check(stub.levels == expected[2], "limit %d: a jump binds every loaded region in one update" % limit)
	# A changed radius takes effect without the camera moving.
	streamer.near_radius = 20.0
	settle(far_away)
	check(stub.level_count(0) == within(far_away, 20.0 * streamer.hysteresis).size(), "a smaller near radius takes effect at the next update (%d near)" % stub.level_count(0))

## A region whose file is missing never binds; the start still ends, and binds are spread from then on.
func missing_region_keeps_the_limit(folder: String, materials: Array[StrataMaterial]) -> void:
	var lost := Vector2i(8, 8)
	for file: String in [StrataRuntimeData.REGION_FILE, StrataRuntimeData.LOD_REGION_FILE]: DirAccess.remove_absolute(folder.path_join(file % [lost.x, lost.y]))
	var damaged := ResourceLoader.load(folder.path_join("runtime_data.res"), "", ResourceLoader.CACHE_MODE_IGNORE) as StrataRuntimeData
	var point := Vector2(136.0, 136.0)
	camera.position = Vector3(point.x, 50.0, point.y)
	make_streamer(damaged)
	streamer.start(source, materials)
	var wanted := within(point, 88.0).size() - 1
	for frame in range(1500):
		await process_frame
		streamer.update(point)
		if stub.levels.size() == wanted: break
	streamer.update(point)
	check(stub.levels.size() == wanted and damaged.is_region_missing(lost), "every region but the missing one is bound (%d of %d)" % [stub.levels.size(), wanted])
	var most := 0
	for frame in range(120):
		var before := stub.count("bind")
		streamer.update(point + Vector2(12.0, 0.0))
		most = maxi(most, stub.count("bind") - before)
		await process_frame
	check(most == 1, "a missing region does not lift the limit (%d binds in one update)" % most)

static func saves_data(packed: PackedScene, node_name: String) -> bool:
	var state := packed.get_state()
	for node in state.get_node_count():
		if state.get_node_name(node) != node_name: continue
		for property in state.get_node_property_count(node):
			if state.get_node_property_name(node, property) == &"data": return true
	return false

## A streamer under a terrain streams the terrain's bake without owning it: a scene packed after
## the automatic start, or after a new bake, leaves the bake to the terrain's storage. Data
## assigned to the streamer is its own and is saved.
func terrain_bake_is_not_saved(bake: StrataRuntimeData) -> void:
	var terrain := StrataTerrain3D.new(); terrain.name = "Terrain"; terrain.set_preview_enabled(false)
	terrain.runtime_data = bake
	root.add_child(terrain)
	var renderer := StubRenderer.new(); renderer.name = "Renderer"
	var owned := StrataRegionStreamer.new(); owned.name = "Streamer"; owned.renderer = renderer
	terrain.add_child(renderer); terrain.add_child(owned); owned.owner = terrain
	owned.set_process(false)
	# Headless, _ready() never starts the streamer; start it as a display would.
	owned._auto_start()
	check(owned.is_started() and owned.data == bake, "the automatic start streams the terrain's bake")
	var packed := PackedScene.new()
	check(packed.pack(terrain) == OK and not saves_data(packed, "Streamer"), "a scene packed after the automatic start does not embed the terrain's bake")
	var rebake := bake.duplicate_runtime(false)
	terrain.runtime_data = rebake; terrain.runtime_data_changed.emit()
	check(owned.data == rebake and packed.pack(terrain) == OK and not saves_data(packed, "Streamer"), "a new bake the streamer follows is not saved with the scene either")
	owned.data = bake
	check(packed.pack(terrain) == OK and saves_data(packed, "Streamer"), "data assigned to the streamer is saved with the scene")
	owned.stop()
	terrain.free()
