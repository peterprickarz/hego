@tool
class_name StrataContribution
extends Resource
## One contributor's bounded part of a shared contribution layer (see [StrataContributions]).
##
## [member data] holds the contributor's own samples of every channel it writes, on the layer's
## contribution lattice: index (0, 0) is [member StrataLayer.contribution_origin] and one index is
## [member StrataLayer.contribution_spacing] metres. Ownership is binary and bounded: a sample the
## contributor does not own is no part of it. The layer's merged result is derived from all of its
## contributions and is rebuilt from them; a contribution is never edited in place.

const FORMAT_VERSION := 1

@export var format_version := FORMAT_VERSION
## Stable contributor identity, unique within its layer.
@export var key := ""
## Merge order for the [code]priority[/code] rule: higher wins; equal priorities order by key.
@export var priority := 0
## A disabled contribution is kept (and saved) but takes no part in the merge
## (StrataContributions.set_enabled).
@export var enabled := true
## How many times this contributor committed; written to the storage manifest as well.
@export var revision := 0
## Path from the layer to the node that cooked this contribution, recorded by the commit.
@export var producer_path: NodePath
## Opaque state of the producer when it cooked (see [member StrataLayer.producer_signature]).
@export var producer_signature: Dictionary = {}
## Value offset per channel added during the merge: a Replace height channel's plane datum
## (the field's sample_origin.y), 0 elsewhere.
@export var datums: Dictionary = {}
## Optional producer-supplied reload evidence, sealed with target and output digests at commit.
## Missing evidence keeps a loaded contribution stale until recooked.
@export var reload_receipt: Dictionary = {}
@export var data: StrataLayerData = StrataLayerData.new()

## Runtime only: revision tokens of the inputs this contribution was cooked from, and whether it
## is out of date (true after loading until recooked or explicitly verified).
var source_tokens: Array[Dictionary] = []
var stale := true
## Only a newly loaded cache may be verified without cooking. Actual invalidation closes this gate.
var reload_pending := false
var status := ""
## Runtime only: the revision last written to (or read from) the storage directory, -1 when
## none; [StrataStorage] writes a contribution only when this differs from [member revision].
var saved_revision := -1
## Runtime only: instance id of the node that cooked this contribution in this session (0 when
## unknown, e.g. after loading). Unlike [member producer_path] it survives renaming and moving
## that node, so a duplicate of a renamed producer is still told apart from the original.
var producer_instance := 0

func _init() -> void:
	resource_local_to_scene = true

func _validate_property(property: Dictionary) -> void:
	if property.name in ["format_version", "key", "revision", "producer_path", "producer_signature", "datums", "data", "reload_receipt"]:
		property.usage |= PROPERTY_USAGE_READ_ONLY

func get_channel_names() -> PackedStringArray:
	return data.get_channel_names()

## Tile keys ([constant StrataLayerData.TILE_SIZE] samples per side) of [param channel] it owns.
func owned_tiles(channel: StringName) -> Array:
	return data.get_owned_tiles(channel)

func datum(channel: StringName) -> float:
	return float(datums.get(String(channel), 0.0))

## Whether every input recorded in [member source_tokens] is unchanged.
func sources_current() -> bool:
	for token in source_tokens:
		if not StrataProcedural.token_is_current(token): return false
	return true

## A loaded contribution is usable when it is this format, names itself and holds finite data.
func check() -> Dictionary:
	if format_version != FORMAT_VERSION: return {"ok": false, "message": "Contribution %s is format %d, expected %d" % [key, format_version, FORMAT_VERSION]}
	if key.is_empty() or data == null: return {"ok": false, "message": "Contribution has no key or data"}
	for name in datums:
		if not datums[name] is float or not is_finite(datums[name]): return {"ok": false, "message": "Contribution %s has an invalid datum" % key}
	return {"ok": true, "message": ""}
