@tool
extends RefCounted
## Spatial index for a store's scene contributions. The scene is authoritative.
## A single derived set lets the native builder combine them with painted and
## procedural sets, including far cells. No per-node filenames or persistent IDs.

const Group = preload("res://addons/copia/copia_instance_group_3d.gd")
const CACHE := "_copia_scene_groups"
var depth := 0
var _previous := {}
var _initial := true
var _revision := -1
var _delay := 0.0
var _store_transform := Transform3D.IDENTITY


func invalidate() -> void:
	_initial = true
	_previous.clear()
	_revision = -1


func poll(store: Node3D, delta: float) -> void:
	if depth or store.data_directory.is_empty():
		return
	var root := store.get_tree().edited_scene_root
	if not root or (store != root and not root.is_ancestor_of(store)):
		return
	if _revision != Group._revision or _store_transform != store.global_transform:
		_revision = Group._revision
		_store_transform = store.global_transform
		_delay = 0.2
	if _delay > 0.0:
		_delay -= delta
		if _delay <= 0.0:
			var report := sync(store)
			if not report.ok:
				push_error("Copia instance groups: " + str(report.error))


func sync(store: Node3D) -> Dictionary:
	if depth:
		return {"ok": true, "error": "", "deferred": true}
	if not store.is_inside_tree() or not store.instance_groups_enabled or store.data_directory.is_empty():
		return {"ok": false, "error": "Enable instance groups on a store in the tree with a data directory"}
	if is_zero_approx(store.global_basis.determinant()):
		return {"ok": false, "error": "The destination store has a singular transform"}
	var dirty := {}
	var current := {}
	var inverse := store.global_transform.affine_inverse()
	for group in store.get_tree().get_nodes_in_group(Group.GROUP):
		if group.get_store() != store or not group.is_visible_in_tree() or not group.data:
			continue
		var id: int = group.get_instance_id()
		var relative: Transform3D = inverse * group.global_transform
		var old: Dictionary = _previous.get(id, {})
		if not old.is_empty() and old.revision == group._generation and old.relative == relative:
			current[id] = old
			continue
		var problem: String = group.data.validate()
		if not problem.is_empty():
			return {"ok": false, "error": "%s: %s" % [group.get_path(), problem]}
		var entry := _index(group, relative, store.cell_size)
		current[id] = entry
		dirty.merge(entry.cells)
		if not old.is_empty():
			dirty.merge(old.cells)
	for id in _previous:
		if not current.has(id):
			dirty.merge(_previous[id].cells)
	if _initial:
		# Pick up cells left by a previous edit session, including the last deletion.
		for row in store._native_static("CopiaSets", "list_cells", [store.data_directory, CACHE]):
			dirty[row.cell] = true
	var report := {"ok": true, "error": ""}
	if not dirty.is_empty():
		var merged := _merge(current, dirty)
		if not merged.ok:
			return merged
		var clears := []
		for cell in dirty:
			clears.append({"set": CACHE, "cell": cell})
		report = store.write(clears, merged.points, "generated")
	if report.ok:
		_previous = current
		_initial = false
		_revision = Group._revision
		_store_transform = store.global_transform
		_delay = 0.0
		report.cells = dirty.keys()
		report.groups = current.size()
	else:
		invalidate()
	return report


func _index(group: Node3D, relative: Transform3D, size: float) -> Dictionary:
	var points: Dictionary = group.data.points
	var columns: PackedFloat32Array = points.get("transform", PackedFloat32Array())
	var cells := {}
	var transformed := PackedFloat32Array()
	for i in range(0, columns.size(), 12):
		var placement := relative * Transform3D(
			Vector3(columns[i], columns[i + 1], columns[i + 2]),
			Vector3(columns[i + 3], columns[i + 4], columns[i + 5]),
			Vector3(columns[i + 6], columns[i + 7], columns[i + 8]),
			Vector3(columns[i + 9], columns[i + 10], columns[i + 11]))
		for vector in [placement.basis.x, placement.basis.y, placement.basis.z, placement.origin]:
			transformed.append(vector.x)
			transformed.append(vector.y)
			transformed.append(vector.z)
		var cell := Vector2i(floori(transformed[i + 9] / size), floori(transformed[i + 11] / size))
		if not cells.has(cell):
			cells[cell] = []
		@warning_ignore("integer_division")
		cells[cell].append(i / 12)
	return {"relative": relative, "revision": group._generation, "cells": cells,
		"points": points, "transformed": transformed}


# Recollect every contributor in a dirty cell, including unmodified neighbours.
# Missing colours/custom data use Copia's NaN sentinel for the object's default.
func _merge(entries: Dictionary, dirty: Dictionary) -> Dictionary:
	var sources := []
	var types := {}
	var extras := {}
	var count := 0
	for entry in entries.values():
		var rows := []
		for cell in entry.cells:
			if dirty.has(cell):
				rows.append_array(entry.cells[cell])
		if rows.is_empty():
			continue
		sources.append([entry, rows])
		count += rows.size()
		var points: Dictionary = entry.points
		for name in points.get("extra", {}):
			var column: Variant = points.extra[name]
			var width := 1 if column.size() == points.object.size() else 3
			var schema := Vector2i(typeof(column), width)
			if types.has(name) and types[name] != schema:
				return {"ok": false, "error": "Incompatible scene group columns for %s" % name}
			types[name] = schema
			extras[name] = column.slice(0, 0)
	if count == 0:
		return {"ok": true, "points": {}}
	var paths := PackedStringArray()
	var indices := {}
	var objects := PackedInt32Array()
	var transforms := PackedFloat32Array()
	var colours := PackedFloat32Array()
	var custom := PackedFloat32Array()
	var keep := PackedFloat32Array()
	var missing := PackedFloat32Array([NAN, NAN, NAN, NAN])
	for source in sources:
		var entry: Dictionary = source[0]
		var points: Dictionary = entry.points
		for row: int in source[1]:
			var path: String = points.object_paths[points.object[row]]
			if not indices.has(path):
				indices[path] = paths.size()
				paths.append(path)
			objects.append(indices[path])
			transforms.append_array(entry.transformed.slice(row * 12, row * 12 + 12))
			colours.append_array(points.color.slice(row * 4, row * 4 + 4) if points.has("color") else missing)
			custom.append_array(points.custom.slice(row * 4, row * 4 + 4) if points.has("custom") else missing)
			keep.append(points.keep[row] if points.has("keep") else 1.0)
			for name in types:
				var width: int = types[name].y
				if points.get("extra", {}).has(name):
					extras[name].append_array(points.extra[name].slice(row * width, (row + 1) * width))
				else:
					for channel in width:
						extras[name].append(Vector3.ZERO if types[name].x == TYPE_PACKED_VECTOR3_ARRAY else 0)
	var sets := PackedInt32Array()
	sets.resize(count)
	return {"ok": true, "points": {"object_paths": paths, "object": objects, "transform": transforms,
		"set_names": PackedStringArray([CACHE]), "set": sets, "color": colours, "custom": custom,
		"keep": keep, "extra": extras}}
