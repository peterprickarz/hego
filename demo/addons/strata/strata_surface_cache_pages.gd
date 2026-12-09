@tool
class_name StrataSurfaceCachePages
extends RefCounted
## Baked pages of a StrataSurfaceCache on disk: its coarse mips as the cache holds them (albedo
## with roughness as BC3 blocks, the normal as BC5 blocks, a page with its border), written once
## by StrataSurfaceCacheBaker. The cache loads them on worker threads instead of filling them,
## so the far terrain costs no page fill and no writer tile, and does not change with the
## terrain data that happens to be loaded around the camera (as the streaming low mips of an
## Unreal runtime virtual texture).
##
## File, little endian: "SSCP", version, first mip, bytes of one atlas's blocks per page, page
## count, index offset (64 bit), the layout string and the content JSON the pages were baked
## for (StrataSurfaceCache.bake_layout() and bake_content()), then per page its albedo blocks
## and its normal blocks, each Zstandard compressed, then the index: per page its mip, table x,
## table y, offset (64 bit), albedo bytes and normal bytes.

const MAGIC := 0x50435353
const VERSION := 1
## Pages read at once at most.
const MAX_IN_FLIGHT := 32

var path := ""
var layout := ""
var content := {}
## Finest mip in the file, and the bytes of one atlas's blocks of a page.
var first_mip := 0
var page_bytes := 0

## Page key (Vector3i table x, table y, mip) -> [offset, albedo bytes, normal bytes].
var _index := {}
var _mutex := Mutex.new()
## Read pages: [key, albedo blocks, normal blocks] (empty arrays when the read failed).
var _done: Array = []
## Page key -> WorkerThreadPool task.
var _tasks := {}
var _file: FileAccess
var _entries: Array = []


## The baked pages in [param file_path], or null when there is no such file or it is not one.
static func open(file_path: String) -> RefCounted:
	if not FileAccess.file_exists(file_path): return null
	var file := FileAccess.open(file_path, FileAccess.READ)
	if file == null or file.get_length() < 32 or file.get_32() != MAGIC or file.get_32() != VERSION: return null
	var pages := new()
	pages.path = file_path
	pages.first_mip = file.get_32()
	pages.page_bytes = file.get_32()
	var count := file.get_32()
	var index_at := file.get_64()
	pages.layout = file.get_pascal_string()
	var parsed: Variant = JSON.parse_string(file.get_pascal_string())
	pages.content = parsed if parsed is Dictionary else {}
	if index_at <= 0 or index_at + count * 28 > file.get_length(): return null
	file.seek(index_at)
	for i in count:
		var mip := file.get_32()
		var x := file.get_32()
		var y := file.get_32()
		var offset := file.get_64()
		var albedo := file.get_32()
		var normal := file.get_32()
		pages._index[Vector3i(x, y, mip)] = [offset, albedo, normal]
	return pages


func page_count() -> int:
	return _index.size()


func has_page(key: Vector3i) -> bool:
	return _index.has(key)


## Starts reading a page on a worker thread; take_ready() returns it. False while too many
## reads are in flight (ask again).
func request(key: Vector3i) -> bool:
	if _tasks.has(key): return true
	if not _index.has(key) or _tasks.size() >= MAX_IN_FLIGHT: return false
	_tasks[key] = WorkerThreadPool.add_task(_read.bind(key, _index[key]), false, "StrataSurfaceCachePages")
	return true


func in_flight() -> int:
	return _tasks.size()


## Pages read since the last call: [key, albedo blocks, normal blocks] each (page_bytes long),
## or [key, empty, empty] for a page that could not be read.
func take_ready() -> Array:
	_mutex.lock()
	var ready := _done
	_done = []
	_mutex.unlock()
	for entry: Array in ready:
		if _tasks.has(entry[0]):
			WorkerThreadPool.wait_for_task_completion(_tasks[entry[0]])
			_tasks.erase(entry[0])
	return ready


func _read(key: Vector3i, entry: Array) -> void:
	var albedo := PackedByteArray()
	var normal := PackedByteArray()
	var file := FileAccess.open(path, FileAccess.READ)
	if file != null:
		file.seek(int(entry[0]))
		albedo = file.get_buffer(int(entry[1])).decompress(page_bytes, FileAccess.COMPRESSION_ZSTD)
		normal = file.get_buffer(int(entry[2])).decompress(page_bytes, FileAccess.COMPRESSION_ZSTD)
		if albedo.size() != page_bytes or normal.size() != page_bytes:
			albedo = PackedByteArray()
			normal = PackedByteArray()
	_mutex.lock()
	_done.append([key, albedo, normal])
	_mutex.unlock()


func _notification(what: int) -> void:
	if what != NOTIFICATION_PREDELETE: return
	# A read in flight calls back into this object.
	for key: Vector3i in _tasks: WorkerThreadPool.wait_for_task_completion(_tasks[key])
	if _file != null: _file.close()


# ─────────────────────────────────────────────
# Writing
# ─────────────────────────────────────────────

## Starts a new file at [param file_path] (written beside it and moved there by finish()).
func begin(file_path: String, layout_string: String, content_values: Dictionary, first: int, bytes_per_page: int) -> bool:
	path = file_path
	layout = layout_string
	content = content_values
	first_mip = first
	page_bytes = bytes_per_page
	_entries = []
	_file = FileAccess.open(file_path + ".tmp", FileAccess.WRITE)
	if _file == null: return false
	_write_header(0, 0)
	return true


func _write_header(count: int, index_at: int) -> void:
	_file.seek(0)
	_file.store_32(MAGIC)
	_file.store_32(VERSION)
	_file.store_32(first_mip)
	_file.store_32(page_bytes)
	_file.store_32(count)
	_file.store_64(index_at)
	_file.store_pascal_string(layout)
	_file.store_pascal_string(JSON.stringify(content))


## Appends a page's blocks (page_bytes each).
func add_page(key: Vector3i, albedo: PackedByteArray, normal: PackedByteArray) -> void:
	if _file == null or albedo.size() != page_bytes or normal.size() != page_bytes: return
	var packed_albedo := albedo.compress(FileAccess.COMPRESSION_ZSTD)
	var packed_normal := normal.compress(FileAccess.COMPRESSION_ZSTD)
	_file.seek_end()
	_entries.append([key, _file.get_position(), packed_albedo.size(), packed_normal.size()])
	_file.store_buffer(packed_albedo)
	_file.store_buffer(packed_normal)


## Gives up a file begun with begin().
func abort() -> void:
	if _file == null: return
	_file.close()
	_file = null
	DirAccess.remove_absolute(ProjectSettings.globalize_path(path) + ".tmp")


## Writes the index and moves the file into place. Returns its size in bytes, 0 on failure.
func finish() -> int:
	if _file == null: return 0
	_file.seek_end()
	var index_at := _file.get_position()
	for entry: Array in _entries:
		var key: Vector3i = entry[0]
		_file.store_32(key.z)
		_file.store_32(key.x)
		_file.store_32(key.y)
		_file.store_64(int(entry[1]))
		_file.store_32(int(entry[2]))
		_file.store_32(int(entry[3]))
	var size := _file.get_position()
	_write_header(_entries.size(), index_at)
	_file.close()
	_file = null
	var target := ProjectSettings.globalize_path(path)
	if FileAccess.file_exists(path): DirAccess.remove_absolute(target)
	if DirAccess.rename_absolute(target + ".tmp", target) != OK: return 0
	return size
