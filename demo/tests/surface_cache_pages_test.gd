extends SceneTree
## Contract of StrataSurfaceCache's page addressing. The script side (page_key, page_rect,
## lookup_params, lookup_layout, request keys) is held against the lookup of
## shaders/strata_virtual_texture.gdshaderinc and the key packing of the feedback pass, both
## repeated here in script. The per-frame bookkeeping (stale pages of a rectangle, the height pages
## under the requested ones, the slot to evict) is held against its plain definition. Nothing is
## evaluated on the GPU. Runs headless in about a second.
var failures := 0
var checks := 0

func _initialize() -> void: run.call_deferred()

func check(value: bool, message: String) -> void:
	checks += 1
	if not value:
		failures += 1
		push_error("SURFACE_CACHE_PAGES: " + message)

## strata_vt_locate() up to the page table fetch: the table texel a position reads at a mip.
func shader_table_texel(position: Vector2, mip: int, params: Vector4, layout: Vector4i) -> Vector2i:
	var grid := position / (params.x * pow(2.0, float(mip)))
	var page := Vector2i(floori(grid.x / params.y), floori(grid.y / params.y))
	return page - Vector2i(layout.x >> mip, layout.y >> mip)

func random_pages(cache: StrataSurfaceCache, bounds: Rect2, count: int, random: RandomNumberGenerator) -> Array[Vector3i]:
	var result: Array[Vector3i] = []
	for index in count: result.append(cache.page_key(bounds.position + bounds.size * Vector2(random.randf(), random.randf()), random.randi_range(0, cache.top_mip)))
	return result

## invalidate() marks the resident pages whose slot, with the cell it reads beyond, meets the rectangle.
func stale_pages(cache: StrataSurfaceCache, bounds: Rect2) -> void:
	var random := RandomNumberGenerator.new(); random.seed = 11
	for page in random_pages(cache, bounds, 600, random): cache._resident[page] = 0
	var wrong := 0
	var marked := 0
	for index in 200:
		var rect := Rect2(bounds.position + bounds.size * Vector2(random.randf_range(-0.1, 1.0), random.randf_range(-0.1, 1.0)), Vector2(random.randf_range(0.1, 300.0), random.randf_range(0.1, 300.0)))
		# Every other one on page lines.
		if index % 2 == 0: rect = Rect2(rect.position.snappedf(4.0), rect.size.snappedf(4.0) + Vector2(4.0, 4.0))
		cache._dirty.clear()
		cache.invalidate(rect)
		marked += cache._dirty.size()
		for page: Vector3i in cache._resident:
			if cache._dirty.has(page) != cache.page_rect(page).grow(cache.level_texel(page.z) * (StrataSurfaceCache.BORDER + 1)).intersects(rect): wrong += 1
	check(wrong == 0 and marked > 1000, "a changed rectangle marks exactly the pages it touches (%d wrong of %d marked)" % [wrong, marked])
	cache._resident.clear()
	cache._dirty.clear()

## pages_covering(): the page itself near the camera, else its ancestor at the far mip, also when
## the camera, the far mip or the pool pressure changed since the page was last asked for.
func covering_pages(cache: StrataSurfaceCache, bounds: Rect2) -> void:
	var random := RandomNumberGenerator.new(); random.seed = 12
	var pages := random_pages(cache, bounds, 300, random)
	var wrong := 0
	for index in 12:
		var eye := bounds.position + bounds.size * Vector2(random.randf(), random.randf())
		var far_mip := index / 4
		cache.pressure_bias = 0.4 if index % 4 == 3 else 0.0
		var expected := {}
		for page in pages:
			var rect := cache.page_rect(page)
			var mip := page.z if eye.clamp(rect.position, rect.end).distance_to(eye) <= 200.0 else clampi(maxi(page.z + ceili(cache.pressure_bias), far_mip), page.z, cache.top_mip)
			expected[cache.page_key(rect.get_center(), mip)] = true
		var covering := cache.pages_covering(pages, Vector3(eye.x, 0.0, eye.y), 200.0, far_mip)
		if covering.size() != expected.size() or not covering.all(func(page: Vector3i) -> bool: return expected.has(page)): wrong += 1
	check(wrong == 0, "the height pages under the requested ones (%d of 12 requests wrong)" % wrong)
	cache.pressure_bias = 0.0

## _next_evictable() is always the least recently requested slot off the screen, over frames in
## which slots are requested again, and -1 only without one.
func evicted_slots(cache: StrataSurfaceCache) -> void:
	var random := RandomNumberGenerator.new(); random.seed = 13
	var wrong := 0
	var evicted := 0
	var none := 0
	for slot in cache.pool_pages: cache._slot_used[slot] = -random.randi_range(0, 60)
	for frame in range(1, 160):
		cache._frame = frame
		for index in random.randi_range(0, 90): cache._slot_used[random.randi_range(0, cache.pool_pages - 1)] = frame
		if frame % 16 == 0: cache._slot_used.fill(frame)  # everything on screen
		for index in random.randi_range(1, 60):
			var oldest := frame
			for used in cache._slot_used: oldest = mini(oldest, used)
			var slot := cache._next_evictable()
			if slot < 0:
				none += 1
				if oldest <= frame - cache._on_screen_frames: wrong += 1
				break
			evicted += 1
			if cache._slot_used[slot] != oldest or oldest > frame - cache._on_screen_frames: wrong += 1
			cache._slot_used[slot] = frame
	check(wrong == 0 and evicted > 1000 and none > 0, "the slot to evict is the least recently requested one off the screen (%d wrong of %d, %d times none)" % [wrong, evicted, none])
	cache._slot_used.fill(-1000)

func run() -> void:
	var cache := StrataSurfaceCache.new()
	# Bounds that start at negative coordinates and are not a whole number of pages.
	var bounds := Rect2(-1000.5, -300.25, 2500.0, 1700.0)
	check(cache.configure(bounds, 16.0, 64, 256), "a terrain whose page table fits is accepted")
	var params := cache.lookup_params()
	var layout := cache.lookup_layout()
	check(is_equal_approx(params.x, 1.0 / 16.0) and int(params.y) == cache.page_size and int(params.z) == StrataSurfaceCache.BORDER and int(params.w) == cache.top_mip, "lookup_params: cell size, page size, border, top mip")
	check(layout.z > 0 and layout.z <= StrataSurfaceCache.MAX_TABLE_SIZE and (layout.z & (layout.z - 1)) == 0, "the page table is a power of two within MAX_TABLE_SIZE")
	check(cache.resolution == layout.w * (cache.page_size + 2 * StrataSurfaceCache.BORDER) and cache.resolution <= StrataSurfaceCache.MAX_ATLAS_SIZE, "an atlas layer holds whole slots of a page and its border")
	check(cache.pool_pages >= 256, "the pool holds at least the slots asked for")
	var inside := 0.001
	var corners := [bounds.position + Vector2(inside, inside), bounds.end - Vector2(inside, inside), Vector2(bounds.position.x + inside, bounds.end.y - inside), Vector2(bounds.end.x - inside, bounds.position.y + inside)]
	var samples: Array = corners.duplicate()
	samples.append_array([Vector2.ZERO, Vector2(-0.001, -0.001), Vector2(0.001, 0.001), Vector2(-999.9, 1399.7), Vector2(733.3, 211.7), Vector2(1499.4, -300.2)])
	for mip in cache.top_mip + 1:
		var side := maxi(layout.z >> mip, 1)
		for position: Vector2 in samples:
			var key := cache.page_key(position, mip)
			check(key.z == mip and Vector2i(key.x, key.y) == shader_table_texel(position, mip, params, layout), "mip %d: the script and the shader lookup agree on the table texel of %s" % [mip, position])
			check(key.x >= 0 and key.y >= 0 and key.x < side and key.y < side, "mip %d: %s lies inside the mip's page table" % [mip, position])
			check(cache.page_rect(key).has_point(position), "mip %d: the page of %s contains it" % [mip, position])
			var size := cache.page_rect(key).size
			check(is_equal_approx(size.x, params.x * params.y * pow(2.0, float(mip))) and is_equal_approx(size.x, size.y), "mip %d: a page is page_size cells of that mip wide" % mip)
	# Request keys: mip << 28 | table y << 14 | table x, read back from a 32-bit buffer.
	check(StrataSurfaceCache.MAX_TABLE_SIZE <= 16384, "table coordinates fit the 14 bits of a request key")
	for page: Vector3i in [Vector3i(0, 0, 0), Vector3i(StrataSurfaceCache.MAX_TABLE_SIZE - 1, StrataSurfaceCache.MAX_TABLE_SIZE - 1, 0), Vector3i(5, 9, 7), Vector3i(1, 2, 8), Vector3i(3, 0, 15)]:
		var packed := PackedInt32Array([StrataSurfaceCache.request_key(page)])
		check(StrataSurfaceCache.request_page(packed[0]) == page, "request key of %s survives a signed 32-bit buffer" % page)
	check(cache.top_mip <= 15, "mips fit the 4 bits of a request key")
	# A terrain too large for the page table is refused with a reason, and a later layout works.
	check(not cache.configure(Rect2(0.0, 0.0, 100000.0, 100000.0), 128.0, 64, 256), "a page table beyond MAX_TABLE_SIZE is refused")
	check("surface_cache_page_size" in str(cache.stats.get("status", "")), "the refusal names the settings to change")
	check(cache.configure(bounds, 16.0, 64, 256), "a fitting layout is accepted after a refused one")
	stale_pages(cache, bounds)
	covering_pages(cache, bounds)
	evicted_slots(cache)
	# Settings keep invalid values out.
	var settings := StrataRenderSettings.new()
	var filter: int = settings.surface_cache_filter
	settings.surface_cache_filter = 7
	check(settings.surface_cache_filter == filter, "an unknown filter is rejected")
	var page_size: int = settings.surface_cache_page_size
	settings.surface_cache_page_size = 100
	check(settings.surface_cache_page_size == page_size, "a page size that is not offered is rejected")
	var anisotropy: int = settings.surface_cache_anisotropy
	settings.surface_cache_anisotropy = 3
	check(settings.surface_cache_anisotropy == anisotropy, "an anisotropy that is not offered is rejected")
	print("SURFACE_CACHE_PAGES checks=", checks, " failures=", failures)
	quit(0 if failures == 0 else 1)
