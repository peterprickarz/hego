extends SceneTree
## Native dense transport/composition regressions. Pass -- --large for 4km data.

var failures: Array[String] = []
var checks := 0

func _initialize() -> void:
	run.call_deferred()

func check(condition: bool, message: String) -> void:
	checks += 1
	if not condition:
		failures.append(message)
		push_error(message)

func rf(size: Vector2i, value: float) -> Image:
	var image := Image.create(size.x, size.y, false, Image.FORMAT_RF)
	image.fill(Color(value, 0, 0, 1))
	return image

func payload(name: String, image: Image, origin: Vector3, sx: Vector3, sy: Vector3, owner: Image = null) -> Dictionary:
	return {"name": name, "image": image, "sample_origin": origin, "sample_step_x": sx, "sample_step_y": sy, "ownership": owner}

func descriptor(data: StrataLayerData, origin: Vector3, sx: Vector3, sy: Vector3, mode: int = 0, offset: float = 0.0) -> Dictionary:
	return {"data": data, "origin": origin, "step_x": sx, "step_y": sy, "mode": mode, "height_offset": offset}

func run() -> void:
	check_bulk_ownership()
	check_mixed_grids()
	check_region_scale_windows()
	check_region_scale_cell_mask_windows()
	check_region_helpers()
	check_concurrent_reads()
	print("TERRAIN_BULK checks=%d failures=%d" % [checks, failures.size()])
	if OS.get_cmdline_user_args().has("--large"):
		check_large_grid()
	if failures.is_empty():
		print("HEGO_TERRAIN_BULK_PASS")
		quit(0)
	else:
		push_error("%d bulk data test(s) failed" % failures.size())
		quit(1)

func check_bulk_ownership() -> void:
	var image := rf(Vector2i(3, 3), 0)
	var owner := rf(Vector2i(3, 3), 0)
	for y in range(3):
		for x in range(3): image.set_pixel(x, y, Color(10 * y + x, 0, 0, 1))
	for p in [Vector2i(0, 0), Vector2i(1, 0), Vector2i(0, 2), Vector2i(2, 2)]: owner.set_pixelv(p, Color(1, 0, 0, 1))
	image.set_pixel(1, 1, Color(-17, 0, 0, 1))
	image.set_pixel(2, 0, Color(37, 0, 0, 1))
	var validation := StrataLayerData.validate_dense(image, owner)
	check(validation.ok and validation.samples == 9 and validation.owned_count == 4 and validation.min == -17 and validation.max == 37, "native image validation returns extrema over all pixels, including unowned values")
	var data := StrataLayerData.new()
	data.set_sample(&"height", Vector2i(500, 500), 999)
	var revision := data.get_revision()
	check(data.replace_dense(&"height", Vector2i(-257, -257), image, owner), "bulk replacement accepts explicit binary ownership")
	check(data.get_revision() == revision + 1 and not data.has_sample(&"height", Vector2i(500, 500)), "one atomic bulk replacement emits one revision and removes old channel contents")
	check(data.has_sample(&"height", Vector2i(-257, -257)) and data.get_sample(&"height", Vector2i(-257, -257)) == 0.0, "owned zero survives bulk import")
	check(not data.has_sample(&"height", Vector2i(-255, -257)), "unowned nonzero input values do not invent ownership")
	check(data.get_owned_rect(&"height") == Rect2i(-257, -257, 3, 3), "owned bounds span four negative tile corners exactly")
	var exported := data.read_dense(&"height", Vector2i(-258, -258), Vector2i(5, 5))
	check(exported.ok and exported.owned_count == 4 and exported.ownership.get_pixel(1, 1).r == 1.0, "bulk export preserves exact binary support with unowned padding")
	revision = data.get_revision()
	check(data.replace_dense(&"height", Vector2i(-257, -257), image, owner) and data.get_revision() == revision, "identical accepted bulk replacement does not advance revision")
	image.fill(Color(777, 0, 0, 1))
	exported.image.fill(Color(888, 0, 0, 1))
	check(data.get_sample(&"height", Vector2i(-255, -255)) == 22.0, "caller and exported images cannot mutate native storage")
	owner.set_pixel(1, 1, Color(0.5, 0, 0, 1))
	check(not data.replace_dense(&"height", Vector2i.ZERO, image, owner) and data.get_revision() == revision, "nonbinary bulk ownership fails without partial mutation")
	image.set_pixel(0, 0, Color(NAN, 0, 0, 1))
	check(not data.replace_dense(&"height", Vector2i.ZERO, image) and data.get_revision() == revision, "nonfinite dense values fail atomically")
	var thin := rf(Vector2i(1, 420000), 1)
	check(not data.replace_dense(&"height", Vector2i.ZERO, thin) and data.get_revision() == revision, "thin fields cannot bypass the preallocation native tile-memory budget")
	check(not StrataLayerData.compose_dense([], &"height", Vector3.ZERO, Vector3.RIGHT, Vector3.BACK, Vector2i(100000, 100000), Rect2(0, 0, 1, 1)).ok, "oversized composition rejects before allocating")

func check_mixed_grids() -> void:
	var terrain := StrataTerrain3D.new()
	root.add_child(terrain)
	terrain.set_preview_enabled(false)
	terrain.base_bounds = Rect2(0, 0, 4, 4)
	var base := StrataLayer.new()
	var edits := StrataLayer.new()
	terrain.add_child(base); terrain.add_child(edits)
	base.procedural_fields = {"height": StrataFieldData.from_field(payload("height", rf(Vector2i(3, 3), 10), Vector3(0, 5, 0), Vector3(2, 0, 0), Vector3(0, 0, 2)))}
	var value := rf(Vector2i(2, 2), -2)
	var owner := rf(Vector2i(2, 2), 0)
	owner.set_pixel(0, 0, Color(1, 0, 0, 1))
	edits.procedural_fields = {"height": StrataFieldData.from_field(payload("height", value, Vector3(1, 0, 1), Vector3.RIGHT, Vector3.BACK, owner)), "mask": StrataFieldData.from_field(payload("mask", rf(Vector2i(4, 2), 0.25), Vector3(3, 0, 0), Vector3.BACK, Vector3(-2, 0, 0)))}
	edits.set_composition(&"height", StrataLayer.Composition.ADD)
	var compiled := StrataProcedural.compile_heightfield(terrain, null, 0.5, {"include_coverage": true})
	check(compiled.ok and compiled.resolution == Vector2i(9, 9), "bulk compiler includes both endpoints and returns its actual native resolution")
	if compiled.ok:
		for y in range(9):
			for x in range(9):
				var p := Vector2(x, y) * 0.5
				check(absf(compiled.image.get_pixel(x, y).r - terrain.sample_height(p)) < 0.00001, "native mixed-grid Replace/Add/datum result matches point sampling")
		check(compiled.min == 13.0 and compiled.max == 15.0, "native compiler min/max includes Add deltas and height datum")
		check(StrataProcedural.token_is_current(compiled.token), "compiled image carries a current cumulative revision token")
	var snapshot := StrataProcedural.create_snapshot(edits, "cumulative", {"channels": PackedStringArray(["height", "mask"])})
	check(snapshot.ok, "bulk cumulative snapshots support independent rotated channel grids")
	if snapshot.ok:
		for field: Dictionary in snapshot.fields:
			if field.name.ends_with("__ownership"): continue
			for y in range(field.image.get_height()):
				for x in range(field.image.get_width()):
					var world: Vector3 = field.sample_origin + field.sample_step_x * x + field.sample_step_y * y
					var expected := terrain.sample_channel(StringName(field.name), Vector2(world.x, world.z), edits)
					if field.name == "height": expected -= field.sample_origin.y
					check(absf(field.image.get_pixel(x, y).r - expected) < 0.00001, "native snapshot matches point composition on each channel's physical lattice")
	var raw := StrataProcedural.create_snapshot(edits, "raw", {"channels": PackedStringArray(["height"])})
	check(raw.ok and raw.fields[0].image.get_size() == Vector2i(2, 2) and raw.fields[1].image.get_pixel(1, 1).r == 0.0, "raw snapshots preserve native resolution and binary ownership independently")
	if compiled.ok:
		edits.procedural_fields["height"].data.set_sample(&"height", Vector2i.ZERO, -3)
		check(not StrataProcedural.token_is_current(compiled.token), "later source edits invalidate compiled revision tokens")
	terrain.free()

## quantize_material_weights and the mip helpers: small exact cases.
func check_region_helpers() -> void:
	var weights := PackedFloat32Array([
		0.5, 0.25, 0.25, 0.0, # 127.5 -> 128, 64, 64 sum 256: the largest slot gives one back
		0.0, 0.0, 0.0, 0.0, # unassigned stays zero
		1.0, 0.0, 0.0, 0.0,
		1.0, 1.0, 1.0, 0.0,
	])
	var image := Image.create_from_data(4, 1, false, Image.FORMAT_RGBAF, weights.to_byte_array())
	var quantized: Dictionary = StrataLayerData.quantize_material_weights(image)
	var bytes: PackedByteArray = (quantized.image as Image).get_data() if quantized.get("ok", false) else PackedByteArray()
	check(bytes == PackedByteArray([127, 64, 64, 0, 0, 0, 0, 0, 255, 0, 0, 0, 85, 85, 85, 0]), "quantize_material_weights rounds, gives the remainder to the largest slot and keeps unassigned texels at zero: %s" % bytes)
	check(not StrataLayerData.quantize_material_weights(Image.create(2, 2, false, Image.FORMAT_RF)).ok, "quantize_material_weights rejects non-RGBAF images")
	var values := PackedFloat32Array()
	for index in range(25): values.append(float(index))
	var decimated: PackedFloat32Array = StrataLayerData.downsample_samples(values, 1, Vector2i(5, 5), Vector2i(3, 3), 1, 2)
	check(decimated == PackedFloat32Array([0, 1, 3, 5, 6, 8, 15, 16, 18]) , "decimation takes source texel 2u - apron, clamped: %s" % decimated)
	var cells: PackedFloat32Array = StrataLayerData.downsample_samples(PackedFloat32Array([0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0]), 1, Vector2i(4, 4), Vector2i(2, 2), 0, 1)
	check(cells == PackedFloat32Array([0, 0, 1, 0]), "cell downsampling takes the maximum of each 2 x 2 block: %s" % cells)
	var tent: PackedFloat32Array = StrataLayerData.downsample_samples(PackedFloat32Array([4, 4, 4, 4, 4, 4, 4, 4, 4]), 1, Vector2i(3, 3), Vector2i(2, 2), 0, 0)
	check(tent == PackedFloat32Array([4, 4, 4, 4]), "the tent filter preserves a constant field, edges included")
	check(StrataLayerData.downsample_samples(values, 1, Vector2i(4, 4), Vector2i(2, 2), 0, 0).is_empty(), "a source of the wrong size is rejected")
	var mixed: Dictionary = StrataLayerData.downsample_materials(PackedByteArray([3, 5, 0, 0, 3, 7, 0, 0]), PackedByteArray([100, 50, 0, 0, 100, 150, 0, 0]), Vector2i(2, 1), Vector2i(1, 1), 0)
	check(mixed.get("ok", false) and mixed.ids.slice(0, 3) == PackedByteArray([3, 7, 5]) and mixed.weights.slice(0, 3) == PackedByteArray([127, 96, 32]), "material downsampling ranks ids by summed weight, ties to the lower id, and totals 255: %s %s" % [mixed.get("ids"), mixed.get("weights")])
	# A full 2 x 2 footprint carries sixteen distinct ids; the heaviest arrives in the last slot.
	var full_ids := PackedByteArray([13, 10, 14, 15, 16, 17, 12, 18, 19, 11, 20, 21, 22, 23, 24, 25])
	var full_weights := PackedByteArray([5, 60, 4, 3, 2, 1, 60, 6, 7, 55, 8, 9, 10, 11, 12, 90])
	var full: Dictionary = StrataLayerData.downsample_materials(full_ids, full_weights, Vector2i(2, 2), Vector2i(1, 1), 0)
	var expected := reference_material_texel(full_ids, full_weights)
	var full_sum := 0
	if full.get("ok", false):
		for weight in full.weights: full_sum += weight
	check(full.get("ok", false) and full.ids == PackedByteArray([25, 10, 12, 11]) and full.weights == PackedByteArray([86, 58, 58, 53]) and full_sum == 255 and full.ids == expected[0] and full.weights == expected[1], "material downsampling keeps the top four of sixteen distinct footprint ids, matches the reference and totals 255: %s %s ref %s" % [full.get("ids"), full.get("weights"), expected])

## Reference for one coarse material texel: sum weights per id, rank by weight then lower id, keep
## four, round to 255 and give the remainder to the first slot.
func reference_material_texel(ids: PackedByteArray, weights: PackedByteArray) -> Array:
	var sums := {}
	for index in ids.size():
		if weights[index] > 0: sums[ids[index]] = sums.get(ids[index], 0) + weights[index]
	var order: Array = sums.keys()
	order.sort_custom(func(a: int, b: int) -> bool: return sums[a] > sums[b] or (sums[a] == sums[b] and a < b))
	order = order.slice(0, 4)
	var total := 0
	for id in order: total += sums[id]
	var out_ids := PackedByteArray([0, 0, 0, 0])
	var out_weights := PackedByteArray([0, 0, 0, 0])
	var assigned := 0
	for slot in order.size():
		var weight := roundi(float(sums[order[slot]]) * 255.0 / float(total))
		out_ids[slot] = order[slot]
		out_weights[slot] = weight
		assigned += weight
	out_weights[0] = clampi(out_weights[0] + 255 - assigned, 0, 255)
	return [out_ids, out_weights]

## compose_dense, pack and compile_cell_mask read-only paths are thread safe: many tasks reading the
## same layer data compose exactly what a single thread composes.
func check_concurrent_reads() -> void:
	var data := StrataLayerData.new()
	data.sample_spacing = 2.0
	var image := Image.create(129, 129, false, Image.FORMAT_RF)
	for y in range(129):
		for x in range(129): image.set_pixel(x, y, Color(sin(x * 0.2) + cos(y * 0.13), 0, 0, 1))
	data.replace_dense(&"height", Vector2i.ZERO, image)
	data.replace_dense(&"hole", Vector2i(8, 8), Image.create_from_data(20, 20, false, Image.FORMAT_RF, _ones(400)))
	var layers := [descriptor(data, Vector3.ZERO, Vector3(2, 0, 0), Vector3(0, 0, 2))]
	var origin := Vector3.ZERO
	var tasks := 64
	var results: Array = []
	results.resize(tasks)
	var mutex := Mutex.new()
	var work := func(index: int) -> void:
		var window := Vector2i((index % 8) * 16 - 4, (index / 8) * 16 - 4)
		var height: Dictionary = StrataLayerData.compose_dense(layers, &"height", origin, Vector3(1, 0, 0), Vector3(0, 0, 1), Vector2i(24, 24), Rect2(0, 0, 256, 256), true, 0.0, window)
		var mask: Dictionary = StrataLayerData.compile_cell_mask(layers, &"hole", Rect2(Vector2(window), Vector2(24, 24)), Vector2i(25, 25))
		mutex.lock()
		results[index] = [(height.image as Image).get_data(), (height.coverage as Image).get_data(), mask.mask]
		mutex.unlock()
	var reference: Array = []
	reference.resize(tasks)
	for index in range(tasks):
		var window := Vector2i((index % 8) * 16 - 4, (index / 8) * 16 - 4)
		var height: Dictionary = StrataLayerData.compose_dense(layers, &"height", origin, Vector3(1, 0, 0), Vector3(0, 0, 1), Vector2i(24, 24), Rect2(0, 0, 256, 256), true, 0.0, window)
		var mask: Dictionary = StrataLayerData.compile_cell_mask(layers, &"hole", Rect2(Vector2(window), Vector2(24, 24)), Vector2i(25, 25))
		reference[index] = [(height.image as Image).get_data(), (height.coverage as Image).get_data(), mask.mask]
	var equal := true
	for round_index in range(3):
		var group := WorkerThreadPool.add_group_task(work, tasks)
		WorkerThreadPool.wait_for_group_task_completion(group)
		equal = equal and results == reference
	check(equal, "concurrent compose_dense and compile_cell_mask over shared layer data equal the serial result, 3 rounds")

func _ones(count: int) -> PackedByteArray:
	var floats := PackedFloat32Array()
	floats.resize(count)
	floats.fill(1.0)
	return floats.to_byte_array()

func memory_kib(field: String) -> int:
	var file := FileAccess.open("/proc/self/status", FileAccess.READ)
	var contents := file.get_buffer(65536).get_string_from_utf8() if file != null else ""
	for line in contents.split("\n"):
		if line.begins_with(field + ":"):
			return int(line.trim_prefix(field + ":").strip_edges().split(" ", false)[0])
	return 0

func check_large_grid() -> void:
	var rss_before := memory_kib("VmRSS")
	var terrain := StrataTerrain3D.new()
	root.add_child(terrain); terrain.set_preview_enabled(false)
	terrain.base_bounds = Rect2(-2048, -2048, 4096, 4096)
	var base := StrataLayer.new()
	var fine := StrataLayer.new()
	var manual := StrataLayer.new()
	terrain.add_child(base); terrain.add_child(fine); terrain.add_child(manual)
	var start := Time.get_ticks_usec()
	base.procedural_fields = {"height": StrataFieldData.from_field(payload("height", rf(Vector2i(513, 513), 10), Vector3(-2048, 0, -2048), Vector3(8, 0, 0), Vector3(0, 0, 8)))}
	fine.procedural_fields = {"height": StrataFieldData.from_field(payload("height", rf(Vector2i(2049, 2049), 2), Vector3(-2048, 0, -2048), Vector3(2, 0, 0), Vector3(0, 0, 2)))}
	fine.set_composition(&"height", StrataLayer.Composition.ADD)
	manual.data.sample_spacing = 2.0
	manual.data.set_sample(&"height", Vector2i(50, 50), 20)
	var import_ms := float(Time.get_ticks_usec() - start) / 1000.0
	check(fine.procedural_fields["height"] != null and fine.procedural_fields["height"].data.get_revision() == 1, "2049² dense field imports in one native revision")
	start = Time.get_ticks_usec()
	var snapshot := StrataProcedural.create_snapshot(fine, "cumulative", {"channels": PackedStringArray(["height"])})
	var snapshot_ms := float(Time.get_ticks_usec() - start) / 1000.0
	check(snapshot.ok and snapshot.fields[0].image.get_size() == Vector2i(2049, 2049), "native cumulative transport supports a complete 4km field at 2m")
	snapshot.clear()
	start = Time.get_ticks_usec()
	var compiled := StrataProcedural.compile_heightfield(terrain, null, 1.0)
	var compile_ms := float(Time.get_ticks_usec() - start) / 1000.0
	check(compiled.ok and compiled.resolution == Vector2i(4097, 4097), "native runtime compilation supports all 16,785,409 samples at 1m")
	if compiled.ok:
		check(compiled.image.get_pixel(0, 0).r == 12 and compiled.image.get_pixel(4096, 4096).r == 12, "large compiled corners reconstruct coarse and fine fields exactly")
		check(compiled.image.get_pixel(2148, 2148).r == 20 and compiled.image.get_pixel(2149, 2148).r == 16 and compiled.image.get_pixel(2149, 2149).r == 14, "large runtime preserves authored samples and bilinear binary-ownership influence")
		check(compiled.min == 12 and compiled.max == 20 and not compiled.has("coverage"), "runtime compilation omits an unnecessary 64 MiB coverage image")
	print("BULK_4KM import_ms=%.1f snapshot_2m_ms=%.1f compile_1m_ms=%.1f rss_delta_mib=%.1f peak_rss_mib=%.1f" % [import_ms, snapshot_ms, compile_ms, float(memory_kib("VmRSS") - rss_before) / 1024.0, float(memory_kib("VmHWM")) / 1024.0])
	terrain.free()


func region_layer(spacing: float, seed_value: int, blocks: Array, scattered: Array) -> StrataLayerData:
	var data := StrataLayerData.new()
	data.sample_spacing = spacing
	for block: Array in blocks:
		var origin: Vector2i = block[0]
		var size: Vector2i = block[1]
		var image := Image.create(size.x, size.y, false, Image.FORMAT_RF)
		var owner := Image.create(size.x, size.y, false, Image.FORMAT_RF)
		for y in range(size.y):
			for x in range(size.x):
				image.set_pixel(x, y, Color(sin(float(x + seed_value) * 0.05) * 4.0 + cos(float(y) * 0.07) + seed_value, 0, 0, 1))
				owner.set_pixel(x, y, Color(1.0 if (x * 7 + y * 3) % 11 != 0 else 0.0, 0, 0, 1))
		data.patch_dense(&"height", origin, image, owner)
	for p: Vector2i in scattered:
		data.set_sample(&"height", p, float(p.x % 13) - 5.0 + seed_value)
	return data

func same_window(full: Image, window: Image, offset: Vector2i) -> bool:
	return full.get_region(Rect2i(offset, window.get_size())).get_data() == window.get_data()

func check_region_scale_windows() -> void:
	# A 4097 lattice (16.8 M texels) with sparse owned data: the 261 window used for a
	# 256-cell region plus an apron of 2 equals the same rectangle of the whole composition.
	var base := region_layer(1.0, 1, [[Vector2i(3000, 3100), Vector2i(1000, 900)]], [Vector2i(5, 5), Vector2i(4095, 4095), Vector2i(2000, 3900)])
	var add := region_layer(1.0, 2, [[Vector2i(3600, 3500), Vector2i(430, 430)]], [Vector2i(3700, 3700), Vector2i(4096, 100)])
	var layers: Array = [
		descriptor(base, Vector3(-0.37, 0, 0.21), Vector3.RIGHT, Vector3.BACK, 0),
		descriptor(add, Vector3(0.5, 0, -0.5), Vector3.RIGHT, Vector3.BACK, 1),
	]
	var size := Vector2i(4097, 4097)
	var bounds := Rect2(0, 0, 4096, 4096)
	var full := StrataLayerData.compose_dense(layers, &"height", Vector3.ZERO, Vector3.RIGHT, Vector3.BACK, size, bounds, true, 0.0)
	check(full.ok and full.image.get_size() == size, "4097 lattice composes in full")
	for offset: Vector2i in [Vector2i(3700, 3650), Vector2i(3836, 3836), Vector2i(0, 0), Vector2i(3198, 3098)]:
		var window := StrataLayerData.compose_dense(layers, &"height", Vector3.ZERO, Vector3.RIGHT, Vector3.BACK, Vector2i(261, 261), bounds, true, 0.0, offset)
		check(window.ok and same_window(full.image, window.image, offset), "261 window at %s equals the full composition (values)" % offset)
		check(window.ok and same_window(full.coverage, window.coverage, offset), "261 window at %s equals the full composition (coverage)" % offset)
	# Replace layer alone and Add layer alone, plus a datum, bit identical as well.
	for single in [[layers[0]], [layers[1]]]:
		var full_single := StrataLayerData.compose_dense(single, &"height", Vector3.ZERO, Vector3.RIGHT, Vector3.BACK, size, bounds, false, 1.5)
		var window_single := StrataLayerData.compose_dense(single, &"height", Vector3.ZERO, Vector3.RIGHT, Vector3.BACK, Vector2i(261, 261), bounds, false, 1.5, Vector2i(3700, 3650))
		check(full_single.ok and window_single.ok and same_window(full_single.image, window_single.image, Vector2i(3700, 3650)), "single-mode window with datum equals the full composition")
	var inside := StrataLayerData.compose_dense(layers, &"height", Vector3.ZERO, Vector3.RIGHT, Vector3.BACK, Vector2i(261, 261), bounds, false, 0.0, Vector2i(3700, 3650))
	check(inside.ok and inside.max > inside.min, "the checked window actually contains data")
	# A negative offset addresses lattice points before the origin (a region's apron) and must
	# equal the full lattice composed from a shifted origin.
	var shifted: Dictionary = StrataLayerData.compose_dense(layers, &"height", Vector3(-2, 0, -2), Vector3.RIGHT, Vector3.BACK, Vector2i(261, 261), bounds, false, 0.0)
	var negative: Dictionary = StrataLayerData.compose_dense(layers, &"height", Vector3.ZERO, Vector3.RIGHT, Vector3.BACK, Vector2i(261, 261), bounds, false, 0.0, Vector2i(-2, -2))
	check(negative.ok and shifted.ok and negative.image.get_data() == shifted.image.get_data(), "a negative window offset composes the apron before the origin bit-identically")
	check(not StrataLayerData.compose_dense(layers, &"height", Vector3.ZERO, Vector3.RIGHT, Vector3.BACK, Vector2i(261, 261), bounds, false, 0.0, Vector2i(-30000000, 0)).ok, "window offsets beyond the dense budget are rejected")

func mask_source(data: StrataLayerData) -> Dictionary:
	return {"data": data, "origin": Vector3.ZERO, "step_x": Vector3.RIGHT, "step_y": Vector3.BACK, "mode": 0}

func check_region_scale_cell_mask_windows() -> void:
	# compile_cell_mask needs no extra argument for a window: passing the window's bounds and
	# its vertex resolution gives the matching cells of the full mask (cell size must be exact).
	var lower := StrataLayerData.new()
	var upper := StrataLayerData.new()
	for y in range(3400, 3416):
		for x in range(3300, 3321): lower.set_sample(&"hole", Vector2i(x, y), 1.0)
	for y in range(3650, 3661):
		for x in range(3700, 3707): lower.set_sample(&"hole", Vector2i(x, y), 1.0)
	lower.set_sample(&"hole", Vector2i(3591, 3591), 1.0)
	for y in range(3652, 3655):
		for x in range(3702, 3704): upper.set_sample(&"hole", Vector2i(x, y), 0.0)
	var layers: Array = [mask_source(lower), mask_source(upper)]
	var full := StrataLayerData.compile_cell_mask(layers, &"hole", Rect2(0, 0, 4096, 4096), Vector2i(4097, 4097))
	check(full.ok and full.cells == Vector2i(4096, 4096) and full.count > 0, "full 4096-cell mask compiles")
	for first: Vector2i in [Vector2i(3582, 3582), Vector2i(3198, 3298), Vector2i(0, 0), Vector2i(3800, 3800)]:
		var window := StrataLayerData.compile_cell_mask(layers, &"hole", Rect2(Vector2(first), Vector2(260, 260)), Vector2i(261, 261))
		var equal: bool = window.ok and window.cells == Vector2i(260, 260)
		var count := 0
		for y in range(260):
			for x in range(260):
				var full_cell: int = full.mask[(first.y + y) * 4096 + first.x + x]
				var window_cell: int = 0 if window.mask.is_empty() else window.mask[y * 260 + x]
				if window_cell == 255: count += 1
				if full_cell != window_cell: equal = false
		check(equal and count == window.count, "cell mask window at %s equals the matching cells of the full mask (%d holes)" % [first, count])
	var holes_in_window := StrataLayerData.compile_cell_mask(layers, &"hole", Rect2(3582, 3582, 260, 260), Vector2i(261, 261))
	check(holes_in_window.count > 0 and holes_in_window.count < full.count, "the cell mask window contains part of the holes, with the upper Solid restoring some")
