@tool
class_name StrataLayer
extends Node
## A sparse edit layer. Its native resource stores explicit sample ownership.

signal procedural_fields_saved

enum Composition { REPLACE, ADD }

## Procedural targets are replaced by complete validated cook results. Paint on
## a separate manual layer; its data and ownership remain independent.
@export var procedural := false:
	set(value):
		if value == procedural: return
		if value and data != null and not data.get_channel_names().is_empty():
			push_warning("Move owned manual samples to a hand layer before making this a procedural target.")
			return
		if not value and (not procedural_fields.is_empty() or not producer_id.is_empty() or not contributions.is_empty()):
			push_warning("Explicitly clear/detach the procedural cache and producer binding before making this a manual layer.")
			return
		procedural = value
		_data_changed()
@export var layer_id := ""
## Identity of the producer that last published this layer. A transaction from another
## producer is refused while that producer is still in the tree; see [member producer_path].
@export var producer_id := ""
## Path from this layer to the node whose cook last published it, recorded by every commit
## (see [method StrataProcedural.commit_fields]). Relative to this layer, so it still
## resolves when the scene is instanced elsewhere. Empty until a producer has published.
@export var producer_path: NodePath
## What the producer looked like when it last published, written by whatever drives it and
## recorded by the commit. Strata treats it as opaque: the producer compares it with its
## current state to tell whether this result is out of date.
@export var producer_signature: Dictionary = {}
## Revision tokens of the input snapshots the current result was built from, recorded by
## the commit. [StrataTerrain3D] polls them and marks this layer stale once one of those
## inputs changes. Runtime only: the tokens hold weak references to live layers, so they are
## not saved, and a loaded layer has none (it starts stale until its producer cooks again).
var source_tokens: Array[Dictionary] = []
## The procedural result, one [StrataFieldData] per channel. On a contribution layer it is
## derived from [member contributions] and is not saved (it is rebuilt on load).
@export var procedural_fields: Dictionary = {}
@export_group("Contributions")
## A positive spacing makes this procedural layer a shared contribution layer
## ([StrataContributions]): many independent producers each own a bounded contribution on one
## lattice of this spacing in metres, starting at [member contribution_origin] (terrain-local
## X/Z), and the layer's result is their merge. Changing the lattice is refused while the layer
## holds a result.
@export var contribution_spacing := 0.0:
	set(value):
		if value == contribution_spacing: return
		if not is_finite(value) or value < 0.0:
			push_warning("Contribution spacing must be 0 (off) or positive metres.")
			return
		if not contributions.is_empty() or not procedural_fields.is_empty():
			push_warning("Remove every contribution and clear the procedural result before changing the contribution lattice.")
			return
		contribution_spacing = value
		notify_property_list_changed()
		_data_changed()
@export var contribution_origin := Vector2.ZERO:
	set(value):
		if value == contribution_origin: return
		if not value.is_finite():
			push_warning("Contribution origin must be finite.")
			return
		if not contributions.is_empty() or not procedural_fields.is_empty():
			push_warning("Remove every contribution and clear the procedural result before changing the contribution lattice.")
			return
		contribution_origin = value
		_data_changed()
## Merge rule per channel a contribution may write:
## [code]{channel: {"merge": "min"|"max"|"sum"|"priority", "composition": "replace"|"add"}}[/code].
## A contribution writing a channel without a rule is refused. See [StrataContributions].
@export var contribution_rules: Dictionary = {}:
	set(value):
		if value == contribution_rules: return
		if not contributions.is_empty():
			push_warning("Remove every contribution before changing the contribution rules.")
			return
		contribution_rules = value
		_data_changed()
## Contributions by key ([StrataContribution]). Written by [StrataContributions] only. With a
## terrain storage directory they live in files there and are not saved in the scene.
@export var contributions: Dictionary = {}
## A rejected disk set must not be replaced by automatic saves or contribution commits.
## Repair storage and call StrataStorage.reload_contributions to clear this guard.
var contribution_load_error := ""
@export_group("")
@export var procedural_revision := 0
@export var procedural_stale := true
@export_multiline var procedural_status := "Manual layer"
## How many times this layer's producer has recorded new intent, such as changed inputs or
## parameters. A runtime bake built before the latest intent is stale even while the cached
## result is unchanged. Only [method mark_producer_intent] advances it.
@export var producer_intent_revision := 0

@export var data: StrataLayerData = StrataLayerData.new():
	set(value):
		if data != null and data.changed.is_connected(_data_changed):
			data.changed.disconnect(_data_changed)
		data = value if value != null else StrataLayerData.new()
		if not data.changed.is_connected(_data_changed):
			data.changed.connect(_data_changed)
		_data_changed()

@export var enabled: bool = true:
	set(value):
		enabled = value
		_data_changed()

## Missing channels default to Replace. Channels compose independently.
@export var composition_modes: Dictionary = {}:
	set(value):
		composition_modes = value
		_data_changed()

func _ready() -> void:
	ensure_identity()
	if is_contribution_layer():
		StrataContributions.loaded(self)
	elif procedural:
		procedural_stale = true
		procedural_status = "Cached procedural result; explicit recook required" if not procedural_fields.is_empty() else "Procedural target; no result yet"
	if not data.changed.is_connected(_data_changed):
		data.changed.connect(_data_changed)
	_data_changed()

## Give a scene with deferred field references a chance to restore its exact set.
## ERR_DOES_NOT_EXIST lets storage discover a legacy layer from its directory.
## A save requires the fields in memory, even when playback deferred them.
func restore_scene_fields(_for_save := false) -> Error:
	return OK if not procedural_fields.is_empty() else ERR_DOES_NOT_EXIST

func ensure_identity() -> String:
	if layer_id.is_empty():
		layer_id = Crypto.new().generate_random_bytes(16).hex_encode()
	return layer_id

func get_channel_names() -> PackedStringArray:
	var names := data.get_channel_names()
	for channel in procedural_fields:
		if not names.has(String(channel)):
			names.append(String(channel))
	return names

func sample_channel(channel: StringName, position: Vector2) -> Dictionary:
	var field: StrataFieldData = procedural_fields.get(String(channel))
	if field == null:
		return data.sample_channel(channel, position)
	var result := field.sample(position)
	# Keep native scalar values untouched. A Replace height is projected from
	# its physical plane datum; Add height is already a signed delta.
	if channel == &"height" and get_composition(channel) == Composition.REPLACE:
		result.value = float(result.value) + field.sample_origin.y
	return result

func get_channel_data(channel: StringName) -> StrataLayerData:
	var field: StrataFieldData = procedural_fields.get(String(channel))
	return field.data if field != null else data

func _validate_property(property: Dictionary) -> void:
	if property.name in ["procedural_status", "procedural_revision", "procedural_stale", "layer_id", "producer_intent_revision", "producer_signature"]:
		property.usage |= PROPERTY_USAGE_READ_ONLY
	if property.name in ["procedural_fields", "contributions"] or (procedural and property.name == "data"):
		property.usage |= PROPERTY_USAGE_READ_ONLY
	# A contribution layer's result is derived from its contributions and rebuilt on load; the
	# contributions themselves live in the storage directory when the terrain has one.
	if property.name == "procedural_fields" and is_contribution_layer():
		property.usage &= ~PROPERTY_USAGE_STORAGE
	if property.name == "contributions" and is_contribution_layer() and get_parent() is StrataTerrain3D and StrataStorage.has_storage(get_parent()):
		property.usage &= ~PROPERTY_USAGE_STORAGE

## True for a procedural layer whose result is merged from independent contributions.
func is_contribution_layer() -> bool:
	return procedural and contribution_spacing > 0.0

## Records that whatever produces this layer has new inputs or parameters, so a runtime bake
## of its current result is out of date before the producer has cooked again. Status and
## loading changes must not call this.
func mark_producer_intent() -> void:
	producer_intent_revision += 1
	_data_changed()

## Whether every input recorded in [member source_tokens] is unchanged since this layer's
## result was built from it. True when none are recorded.
func sources_current() -> bool:
	for token in source_tokens:
		if not StrataProcedural.token_is_current(token): return false
	for key in contributions:
		var contribution: StrataContribution = contributions[key]
		if contribution != null and not contribution.sources_current(): return false
	return true

## Marks the cached result out of date because of [param reason], keeping it in place until
## the producer cooks again. Also records new producer intent, so a runtime bake of the
## result goes stale too.
func mark_stale(reason: String) -> void:
	procedural_stale = true
	procedural_status = reason
	mark_producer_intent()

func get_composition(channel: StringName) -> int:
	return int(composition_modes.get(String(channel), Composition.REPLACE))

func set_composition(channel: StringName, mode: int) -> void:
	composition_modes[String(channel)] = mode
	_data_changed()

func _data_changed() -> void:
	if get_parent() is StrataTerrain3D:
		get_parent().queue_preview_update()
