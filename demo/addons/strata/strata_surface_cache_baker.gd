@tool
class_name StrataSurfaceCacheBaker
extends Node
## Bakes the coarse mips of a StrataRenderer's surface cache into a StrataSurfaceCachePages
## file, which the cache then loads instead of filling those pages
## (StrataRenderSettings.surface_cache_baked_pages).
##
## The pages are the cache's own: the baker moves the camera over the terrain tile by tile, so
## the terrain data under each tile is the full data (with a StrataRegionStreamer, its near
## tier), has the cache fill the tile's pages with their surface writers, and reads their
## blocks back from the atlases. Mips coarser than a tile are filled one page at a time from
## above their centre, with the data a camera there gets (the far tier and the coarse maps,
## whose cells are no larger than those pages').
##
## Add the node to the running scene and call start(). It takes over the camera, emits
## finished(result) and frees nothing. The window must render (not headless), and the scene
## should be in the state the far terrain is to show: a writer material that changes over time
## (rain on a road) is baked as it is now.

signal finished(result: Dictionary)

const _Pages := preload("res://addons/strata/strata_surface_cache_pages.gd")

enum { IDLE, WAIT_CACHE, MOVE, SETTLE, FILL, READ }

## Finest mip to bake (a mip's cells are 2^mip cache cells wide). Each finer mip takes four
## times the pages: file size and bake time roughly quadruple.
var first_mip := 7
## Side in metres of the tiles the terrain is baked in at most. Keep it within the streamer's
## near radius, so that a tile and its border are covered by full data.
var tile_metres := 256.0
## Terrain-local height the camera is put at.
var camera_height := 600.0
## Frames the terrain data must have been complete for before a tile's pages are filled.
var settle_frames := 12
## Seconds a tile may wait for its terrain data (it is then baked from what is loaded, and
## counted in the result), and seconds its pages may take to fill (the bake then fails).
var data_timeout := 30.0
var fill_timeout := 120.0
## Called with (batches done, batches in all) after each batch, if valid.
var progress: Callable

var _renderer: Node
var _terrain: Node3D
var _camera: Camera3D
var _streamer: Node
var _path := ""
var _cache: RefCounted
var _pages: _Pages
var _content := {}
var _first := 0
var _tile_mip := 0
var _batches: Array = []
var _batch := 0
var _state := IDLE
var _state_frames := 0
var _state_msec := 0
var _quiet := 0
var _started_msec := 0
var _without_near_data := 0
var _read := {}


func _ready() -> void:
	set_process(_state != IDLE)


## Starts baking the surface cache of [param renderer] (a StrataRenderer drawing
## [param terrain], the node whose local space is the terrain's) with [param camera], which
## the renderer and [param streamer] (a StrataRegionStreamer, or null) must follow. The file
## goes to [param path], or where the renderer reads it from when empty.
func start(renderer: Node, terrain: Node3D, camera: Camera3D, streamer: Node = null, path := "") -> void:
	_renderer = renderer
	_terrain = terrain
	_camera = camera
	_streamer = streamer
	_path = path
	_renderer.surface_cache_baking = true
	_started_msec = Time.get_ticks_msec()
	_enter(WAIT_CACHE)
	set_process(true)


func is_baking() -> bool:
	return _state != IDLE


func _enter(state: int) -> void:
	_state = state
	_state_frames = 0
	_state_msec = Time.get_ticks_msec()
	_quiet = 0


func _seconds() -> float:
	return (Time.get_ticks_msec() - _state_msec) / 1000.0


func _process(_delta: float) -> void:
	if _state == IDLE: return
	if not is_instance_valid(_renderer) or not is_instance_valid(_camera) or not is_instance_valid(_terrain):
		_finish("The renderer, terrain or camera is gone")
		return
	_state_frames += 1
	match _state:
		WAIT_CACHE: _wait_cache()
		MOVE: _move()
		SETTLE: _settle()
		FILL: _fill()
		READ: _take_read()


func _wait_cache() -> void:
	var cache: RefCounted = _renderer.get_surface_cache()
	var ready := cache != null and int(cache.resolution) > 0 and not String(cache.bake_content(0).signature).is_empty()
	if not ready or _state_frames < maxi(settle_frames, 30):
		if _seconds() > data_timeout: _finish("The renderer has no surface cache (StrataRenderSettings.surface_cache_enabled)")
		return
	if not bool(cache.compressed):
		_finish("The surface cache is not block compressed (StrataRenderSettings.surface_cache_compression, or the device lacks it)")
		return
	_cache = cache
	if _path.is_empty(): _path = String(_renderer.surface_cache_baked_path())
	if _path.is_empty():
		_finish("No path: the renderer has no runtime data, and none was given")
		return
	_first = clampi(first_mip, int(cache.min_mip), int(cache.top_mip))
	_tile_mip = _first
	while _tile_mip < int(cache.top_mip) and float(cache.level_texel(_tile_mip + 1)) * int(cache.page_size) <= tile_metres: _tile_mip += 1
	_batches = []
	# A first mip whose pages are larger than a tile is baked like the coarser ones.
	var near := float(cache.level_texel(_tile_mip)) * int(cache.page_size) <= tile_metres
	var span: Rect2i = cache.page_range(_tile_mip)
	for y in span.size.y:
		for i in span.size.x:
			# Back and forth, so that the next tile is a neighbour and most of its data is loaded.
			var x: int = i if y % 2 == 0 else span.size.x - 1 - i
			var tile := Vector3i(x, y, _tile_mip)
			var keys: Array[Vector3i] = []
			for mip in range(_first, _tile_mip + 1): keys.append_array(cache.pages_under(tile, mip))
			_batches.append({"rect": cache.page_rect(tile), "pages": keys, "near": near})
	for mip in range(_tile_mip + 1, int(cache.top_mip) + 1):
		span = cache.page_range(mip)
		for y in span.size.y:
			for i in span.size.x:
				var x: int = i if y % 2 == 0 else span.size.x - 1 - i
				var keys: Array[Vector3i] = [Vector3i(x, y, mip)]
				_batches.append({"rect": cache.page_rect(keys[0]), "pages": keys, "near": false})
	_content = cache.bake_content(_first)
	var blocks: int = (int(cache.page_size) + 2 * int(cache.BORDER)) / 4
	_pages = _Pages.new()
	if not _pages.begin(_path, cache.bake_layout(), _content, _first, blocks * blocks * 16):
		_pages = null
		_finish("Cannot write %s" % _path)
		return
	_batch = 0
	_enter(MOVE)


func _move() -> void:
	var rect: Rect2 = _batches[_batch].rect
	var centre := rect.intersection(_cache.bounds()).get_center()
	_camera.global_transform = Transform3D(Basis.looking_at(Vector3.DOWN, Vector3.FORWARD), _terrain.to_global(Vector3(centre.x, camera_height, centre.y)))
	_enter(SETTLE)


## True when the terrain data a batch needs is bound: nothing loading, and for a tile the
## regions under it and its border at full detail.
func _data_ready(batch: Dictionary) -> bool:
	if not is_instance_valid(_streamer): return true
	if int(_streamer.stats().pending) > 0: return false
	if not bool(batch.near): return true
	var data: StrataRuntimeData = _streamer.data
	var border := float(_cache.level_texel(_tile_mip)) * (int(_cache.BORDER) + 1)
	for xy: Vector2i in StrataRegions.regions_touching(data.get_spec(), (batch.rect as Rect2).grow(border).intersection(_cache.bounds())):
		if data.is_region_missing(xy): continue
		if int(_streamer.bound_level(xy)) != 0: return false
	return true


func _settle() -> void:
	var batch: Dictionary = _batches[_batch]
	_quiet = _quiet + 1 if _data_ready(batch) else 0
	var timed_out := _seconds() > data_timeout
	if _quiet < settle_frames and not timed_out: return
	if timed_out and bool(batch.near): _without_near_data += 1
	# Whatever these pages held was evaluated from other data.
	_cache.invalidate((batch.rect as Rect2))
	var keys: Array[Vector3i] = batch.pages
	_cache.hold_pages(keys)
	_enter(FILL)


func _fill() -> void:
	# The cache takes the held pages up on its next update.
	if _state_frames < 3: return
	var keys: Array[Vector3i] = _batches[_batch].pages
	for key in keys:
		if not _cache.is_page_current(key):
			if _seconds() > fill_timeout: _finish("The pages of batch %d did not fill (cache status: %s)" % [_batch, _cache.stats.get("status", "")])
			return
	_read = {"mutex": Mutex.new(), "done": false, "pages": {}}
	_cache.read_pages(keys, _read)
	_enter(READ)


func _take_read() -> void:
	var mutex: Mutex = _read.mutex
	mutex.lock()
	var done := bool(_read.done)
	var read: Dictionary = _read.pages
	mutex.unlock()
	if not done:
		if _seconds() > fill_timeout: _finish("Reading the pages of batch %d back did not finish" % _batch)
		return
	var keys: Array[Vector3i] = _batches[_batch].pages
	for key in keys:
		var page: Array = read.get(key, [])
		if page.size() != 2 or (page[0] as PackedByteArray).size() != _pages.page_bytes or (page[1] as PackedByteArray).size() != _pages.page_bytes:
			_finish("Page %s could not be read back" % key)
			return
		_pages.add_page(key, page[0], page[1])
	_batch += 1
	if progress.is_valid(): progress.call(_batch, _batches.size())
	if _batch < _batches.size():
		_enter(MOVE)
		return
	if _cache.bake_content(_first) != _content:
		_finish("The cache's content changed during the bake (window size, materials or terrain data)")
		return
	_finish("")


func _finish(error: String) -> void:
	_state = IDLE
	set_process(false)
	var none: Array[Vector3i] = []
	if _cache != null: _cache.hold_pages(none)
	var result := {"ok": error.is_empty(), "message": error, "path": _path, "first_mip": _first, "tile_mip": _tile_mip, "seconds": (Time.get_ticks_msec() - _started_msec) / 1000.0}
	if _pages != null:
		if error.is_empty():
			result.pages = _pages._entries.size()
			result.bytes = _pages.finish()
			result.page_bytes = _pages.page_bytes
			result.far_blend = _content.get("far_blend", [])
			result.tiles_without_near_data = _without_near_data
			if int(result.bytes) == 0:
				result.ok = false
				result.message = "Cannot move the file to %s" % _path
		else:
			_pages.abort()
		_pages = null
	_cache = null
	if is_instance_valid(_renderer):
		_renderer.surface_cache_baking = false
		_renderer.reload_surface_cache_baked_pages()
	finished.emit(result)
