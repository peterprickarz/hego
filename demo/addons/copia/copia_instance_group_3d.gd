@tool
class_name CopiaInstanceGroup3D
extends Node3D
## A scene-owned contribution to a Copia store. Instances, LODs and collision are
## streamed by the store. This node creates no draw calls or bodies of its own.
##
## In the editor, changes are collected after a short delay. For command-line builds
## call CopiaStore3D.sync_instance_groups() after editing the scene.

const Data = preload("res://addons/copia/copia_instance_data.gd")
const GROUP := &"_copia_instance_groups"
const STORES := &"_copia_group_stores"
static var _revision := 0
var _generation := 0

## Relative path to the destination store. Empty finds the only enabled store in this world.
@export var store: NodePath:
	set(value):
		store = value
		_touch()

## Shared until a generator replaces it. May be embedded in a scene or saved separately.
@export var data: Data:
	set(value):
		if data != null and data.changed.is_connected(_touch):
			data.changed.disconnect(_touch)
		data = value
		if data != null:
			data.changed.connect(_touch)
		_touch()

## Number of placements before streaming and density selection.
@export_custom(PROPERTY_HINT_NONE, "", PROPERTY_USAGE_EDITOR | PROPERTY_USAGE_READ_ONLY)
var instance_count: int:
	get: return 0 if not data else data.points.get("object", []).size()
## Object library referenced by the group.
@export_custom(PROPERTY_HINT_NONE, "", PROPERTY_USAGE_EDITOR | PROPERTY_USAGE_READ_ONLY)
var objects: PackedStringArray:
	get: return data.points.get("object_paths", PackedStringArray()) if data else PackedStringArray()
## Bounds of the instance origins in group-local metres.
@export_custom(PROPERTY_HINT_NONE, "", PROPERTY_USAGE_EDITOR | PROPERTY_USAGE_READ_ONLY)
var bounds: AABB:
	get: return data.placement_bounds() if data else AABB()


func _touch() -> void:
	_generation += 1
	_revision += 1
	if Engine.is_editor_hint() and is_inside_tree():
		update_configuration_warnings()


func _notification(what: int) -> void:
	match what:
		NOTIFICATION_ENTER_TREE:
			add_to_group(GROUP)
			set_notify_transform(true)
			_touch()
		NOTIFICATION_EXIT_TREE:
			remove_from_group(GROUP)
			_revision += 1
		NOTIFICATION_VISIBILITY_CHANGED, NOTIFICATION_TRANSFORM_CHANGED:
			_revision += 1


## The receiving store, or null for an isolated subscene or ambiguous binding.
func get_store() -> Node:
	if not is_inside_tree():
		return null
	if not store.is_empty():
		var target := get_node_or_null(store)
		return target if target and target.is_in_group(STORES) and target.get_world_3d() == get_world_3d() else null
	var found: Node
	for target in get_tree().get_nodes_in_group(STORES):
		if target.get_world_3d() != get_world_3d():
			continue
		if found:
			return null
		found = target
	return found


func _get_configuration_warnings() -> PackedStringArray:
	var warnings := PackedStringArray()
	if not get_store():
		warnings.append("Assign a store with Instance Groups Enabled, or place this scene in a world with one enabled store.")
	if data:
		var problem := data.validate()
		if not problem.is_empty():
			warnings.append(problem)
	return warnings
