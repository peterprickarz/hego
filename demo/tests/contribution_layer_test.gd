extends SceneTree
## About 3 seconds on the Windows workstation (Godot 4.8 rc1, headless).
## Shared contribution layers (StrataContributions): independent producers publishing bounded
## contributions into one procedural layer. Headless, no HEGo/Houdini. Artificial fixtures only:
## a flat manual base and rectangular contributions on a 1 m lattice; covers non-overlapping,
## overlapping (min/max/sum/priority), moved, removed and empty contributions, untouched output
## bytes, failure rollback, stale and feedback guards, incremental persistence and reload, and the
## editor preview's local area notification against a fresh composition. Review regressions:
## identity-keyed storage (rename, same-named layers, foreign manifests), one preview update for a
## multi-target commit, renamed/moved producers versus copies, compact raw snapshots of far
## contributions, all-or-nothing multi-target commits (native take_tiles), and the dependency
## graph's in-flight versus committed read sets.

const STORAGE := "user://strata_contribution_test"
var checks := 0
var failures := 0

func _initialize() -> void: _run.call_deferred()

func check(condition: bool, message: String) -> void:
	checks += 1
	if not condition:
		failures += 1
		push_error("CONTRIBUTION: " + message)

## A field covering index rectangle [param rect] of the 1 m lattice, filled with [param value];
## [param ownership] (optional) selects owned samples.
func field(name: String, rect: Rect2i, value: float, composition: String, ownership: Image = null) -> Dictionary:
	var image := Image.create(rect.size.x, rect.size.y, false, Image.FORMAT_RF)
	image.fill(Color(value, 0, 0, 1))
	var result := {"name": name, "image": image, "sample_origin": Vector3(rect.position.x, 0.0, rect.position.y), "sample_step_x": Vector3.RIGHT, "sample_step_y": Vector3.BACK, "composition": composition}
	if ownership != null: result.ownership = ownership
	return result

func river(rect: Rect2i, depth: float, mask: float = -1.0) -> Array:
	var fields := [field("height", rect, depth, "add")]
	if mask >= 0.0: fields.append(field("mask", rect, mask, "replace"))
	return fields

func contribute(host: Node, layer: StrataLayer, fields: Array, inputs: Array = [], context: Dictionary = {}, key: String = "") -> Dictionary:
	var ticket := StrataContributions.begin(host, key if not key.is_empty() else String(host.name), [layer], inputs, context)
	if not ticket.ok: return ticket
	return StrataContributions.commit(ticket, [{"layer_id": layer.layer_id, "fields": fields, "explicit_empty": fields.is_empty()}])

## [param rivers_id] gives the contribution layer a saved identity (a reloaded scene keeps it).
func make_terrain(parent: Node, size: float, storage: String = "", rivers_id: String = "", playback_only: bool = false) -> Dictionary:
	var terrain := StrataTerrain3D.new()
	terrain.playback_only = playback_only
	terrain.base_bounds = Rect2(0, 0, size, size)
	terrain.set_preview_enabled(false)
	terrain.storage_directory = storage
	var base := StrataLayer.new(); base.name = "Base"; terrain.add_child(base)
	base.data.sample_spacing = 4.0
	var count := int(size / 4.0) + 1
	var flat := Image.create(count, count, false, Image.FORMAT_RF); flat.fill(Color(10, 0, 0, 1))
	base.data.patch_dense(&"height", Vector2i.ZERO, flat)
	var rivers := StrataLayer.new(); rivers.name = "Rivers"; rivers.procedural = true
	if not rivers_id.is_empty(): rivers.layer_id = rivers_id
	rivers.contribution_spacing = 1.0
	rivers.contribution_rules = {"height": {"merge": "min", "composition": "add"}, "mask": {"merge": "max", "composition": "replace"}, "flow": {"merge": "sum", "composition": "replace"}, "tag": {"merge": "priority", "composition": "replace"}}
	terrain.add_child(rivers)
	parent.add_child(terrain)
	return {"terrain": terrain, "base": base, "rivers": rivers}

func height(terrain: StrataTerrain3D, x: float, z: float) -> float:
	return terrain.sample_height(Vector2(x, z))

func merged(layer: StrataLayer, channel: String, rect: Rect2i) -> PackedByteArray:
	var field: StrataFieldData = layer.procedural_fields.get(channel)
	if field == null: return PackedByteArray()
	var dense: Dictionary = field.data.read_dense(StringName(channel), rect.position, rect.size)
	return (dense.image as Image).get_data() + (dense.ownership as Image).get_data()

func _run() -> void:
	signed_lattice_axes()
	var scene := Node3D.new(); root.add_child(scene); current_scene = scene
	native_merge()
	native_take()
	await composition(scene)
	await persistence(scene)
	await preview(scene)
	await identity_storage(scene)
	await compact_snapshots(scene)
	await atomic_targets(scene)
	await dependency_registry(scene)
	await reload_dependencies(scene)
	current_scene = null
	scene.free()
	print("CONTRIBUTION checks=%d failures=%d" % [checks, failures])
	print("CONTRIBUTION_LAYER_TEST: %s" % ("PASS" if failures == 0 else "FAIL"))
	quit(1 if failures else 0)

# ─────────────────────────────────────────────
# Native merge
# ─────────────────────────────────────────────

func native_merge() -> void:
	var a := StrataLayerData.new(); var b := StrataLayerData.new(); var out := StrataLayerData.new()
	a.set_sample(&"h", Vector2i(1, 1), 3.0); a.set_sample(&"h", Vector2i(2, 1), 5.0)
	b.set_sample(&"h", Vector2i(2, 1), 4.0); b.set_sample(&"h", Vector2i(300, 1), 7.0)
	out.set_sample(&"h", Vector2i(600, 600), 1.0)
	var tiles := [Vector2i(0, 0), Vector2i(1, 0)]
	var result: Dictionary = out.merge_tiles(&"h", [a, b], PackedFloat64Array([0.0, 0.5]), StrataLayerData.MERGE_MIN, tiles)
	check(result.ok and (result.changed as Array).size() == 2, "merge_tiles reports the two changed tiles")
	check(out.get_sample(&"h", Vector2i(2, 1)) == 4.5 and out.get_sample(&"h", Vector2i(1, 1)) == 3.0 and out.get_sample(&"h", Vector2i(300, 1)) == 7.5, "min merge with per-source offsets")
	check(out.has_sample(&"h", Vector2i(600, 600)), "tiles outside the list are untouched")
	var revision := out.get_revision()
	var again: Dictionary = out.merge_tiles(&"h", [a, b], PackedFloat64Array([0.0, 0.5]), StrataLayerData.MERGE_MIN, tiles)
	check(again.ok and (again.changed as Array).is_empty() and out.get_revision() == revision, "an unchanged merge changes no tile and emits nothing")
	check(out.merge_tiles(&"h", [b, a], PackedFloat64Array(), StrataLayerData.MERGE_PRIORITY, tiles).ok and out.get_sample(&"h", Vector2i(2, 1)) == 5.0, "priority: the last owner wins")
	check(out.merge_tiles(&"h", [a, b], PackedFloat64Array(), StrataLayerData.MERGE_SUM, tiles).ok and out.get_sample(&"h", Vector2i(2, 1)) == 9.0, "sum of owners")
	check(out.merge_tiles(&"h", [a, b], PackedFloat64Array(), StrataLayerData.MERGE_MAX, tiles).ok and out.get_sample(&"h", Vector2i(2, 1)) == 5.0, "max of owners")
	var cleared: Dictionary = out.merge_tiles(&"h", [b], PackedFloat64Array(), StrataLayerData.MERGE_MAX, [Vector2i(0, 0)])
	check(cleared.ok and not out.has_sample(&"h", Vector2i(1, 1)) and out.get_sample(&"h", Vector2i(2, 1)) == 4.0, "a sample no source owns any more is erased, not offset")
	var huge := StrataLayerData.new(); huge.set_sample(&"h", Vector2i(2, 1), 3.0e38)
	var before := out.snapshot()
	var overflow: Dictionary = out.merge_tiles(&"h", [huge, huge], PackedFloat64Array(), StrataLayerData.MERGE_SUM, tiles)
	check(not overflow.ok and out.snapshot() == before, "a merge producing a non-finite value fails without mutation")
	check(not out.merge_tiles(&"h", [a, out], PackedFloat64Array(), 0, tiles).ok and not out.merge_tiles(&"h", [a], PackedFloat64Array([1.0, 2.0]), 0, tiles).ok and not out.merge_tiles(&"h", [a], PackedFloat64Array(), 9, tiles).ok, "invalid sources, offsets and rules are refused")
	check(out.get_owned_tiles(&"h").size() == 3 and a.get_owned_tiles(&"missing").is_empty(), "get_owned_tiles lists tiles holding samples")

# ─────────────────────────────────────────────
# Composition, transactions and guards
# ─────────────────────────────────────────────

func composition(scene: Node3D) -> void:
	var built := make_terrain(scene, 768.0)
	var terrain: StrataTerrain3D = built.terrain
	var rivers: StrataLayer = built.rivers
	var base: StrataLayer = built.base
	var a := Node3D.new(); a.name = "RiverA"; scene.add_child(a)
	var b := Node3D.new(); b.name = "RiverB"; scene.add_child(b)
	var c := Node3D.new(); c.name = "RiverC"; scene.add_child(c)
	await process_frame
	check(rivers.is_contribution_layer() and not rivers.procedural_stale, "an empty contribution layer is a current empty result")

	# Non-overlapping contributions.
	var first := contribute(a, rivers, river(Rect2i(10, 10, 50, 50), -2.0, 0.3))
	check(first.ok, "first contribution commits: %s" % first.get("message", ""))
	check(first.ok and (first.changed[rivers.layer_id].height as Array) == [Vector2i(0, 0)], "only the contribution's tile changed")
	var second := contribute(b, rivers, river(Rect2i(500, 500, 60, 60), -3.0))
	check(second.ok, "second, independent contribution commits")
	check(is_equal_approx(height(terrain, 30.5, 30.5), 8.0) and is_equal_approx(height(terrain, 530.5, 530.5), 7.0) and is_equal_approx(height(terrain, 300.5, 300.5), 10.0), "both contributions apply, the rest keeps the base")
	check(rivers.composition_modes.get("height") == StrataLayer.Composition.ADD and rivers.composition_modes.get("mask") == StrataLayer.Composition.REPLACE, "channel compositions come from the rules")
	var b_rect := Rect2i(490, 490, 80, 80)
	var b_bytes := merged(rivers, "height", b_rect)

	# Overlap: min height, max mask.
	var third := contribute(c, rivers, river(Rect2i(40, 40, 50, 50), -5.0, 0.8))
	check(third.ok, "overlapping contribution commits")
	check(is_equal_approx(height(terrain, 50.5, 50.5), 5.0) and is_equal_approx(height(terrain, 20.5, 20.5), 8.0) and is_equal_approx(height(terrain, 80.5, 80.5), 5.0), "overlapping beds keep the deepest (min)")
	check(is_equal_approx(rivers.sample_channel(&"mask", Vector2(50.5, 50.5)).value, 0.8) and is_equal_approx(rivers.sample_channel(&"mask", Vector2(20.5, 20.5)).value, 0.3), "overlapping masks keep the strongest (max)")
	check(merged(rivers, "height", b_rect) == b_bytes, "an unrelated contribution leaves the other tiles' bytes untouched")

	# Move A: its old samples are restored where no other contributor owns them.
	var revision_before_move: int = rivers.contributions["RiverA"].revision
	var moved := contribute(a, rivers, river(Rect2i(120, 120, 30, 30), -2.0, 0.3))
	check(moved.ok and rivers.contributions["RiverA"].revision == revision_before_move + 1, "moving a contribution replaces it")
	check(is_equal_approx(height(terrain, 20.5, 20.5), 10.0) and is_equal_approx(height(terrain, 50.5, 50.5), 5.0) and is_equal_approx(height(terrain, 130.5, 130.5), 8.0), "the old area is restored to the terrain below, the overlap keeps C")
	check(float(rivers.sample_channel(&"mask", Vector2(20.5, 20.5)).coverage) == 0.0, "no contribution owns the vacated mask samples")
	check(merged(rivers, "height", b_rect) == b_bytes, "moving A leaves B's bytes untouched")

	# Remove C; then remove B through an empty result and through zero ownership.
	var removed := StrataContributions.remove(rivers, "RiverC")
	check(removed.ok and not rivers.contributions.has("RiverC") and is_equal_approx(height(terrain, 80.5, 80.5), 10.0) and is_equal_approx(height(terrain, 50.5, 50.5), 10.0), "removing a contribution restores what it covered")
	var empty := contribute(b, rivers, [])
	check(empty.ok and not rivers.contributions.has("RiverB") and is_equal_approx(height(terrain, 530.5, 530.5), 10.0), "an explicit-empty cook removes its contribution")
	var restored := contribute(b, rivers, river(Rect2i(500, 500, 60, 60), -3.0))
	var zero := Image.create(60, 60, false, Image.FORMAT_RF)
	var unowned := contribute(b, rivers, [field("height", Rect2i(500, 500, 60, 60), -3.0, "add", zero)])
	check(restored.ok and unowned.ok and not rivers.contributions.has("RiverB"), "a result owning no sample is an empty contribution")
	check(not rivers.procedural_fields.has("height") or rivers.procedural_fields["height"].data.get_owned_tiles(&"height") == [Vector2i(0, 0)], "the merged height keeps only A's tile")

	# Lifecycle: disable keeps the contribution but restores the terrain; a recook keeps it disabled;
	# replace() puts back an earlier state (undo) or removes it (null).
	var with_a := merged(rivers, "height", Rect2i(0, 0, 256, 256))
	var before_disable: StrataContribution = rivers.contributions["RiverA"]
	var disabled := StrataContributions.set_enabled(rivers, "RiverA", false)
	check(disabled.ok and rivers.contributions.has("RiverA") and not rivers.contributions["RiverA"].enabled and is_equal_approx(height(terrain, 130.5, 130.5), 10.0), "a disabled contribution stays but restores the terrain below")
	var recooked := contribute(a, rivers, river(Rect2i(120, 120, 30, 30), -2.0, 0.3))
	check(recooked.ok and not rivers.contributions["RiverA"].enabled and is_equal_approx(height(terrain, 130.5, 130.5), 10.0), "a recook keeps a disabled contribution disabled")
	check(StrataContributions.set_enabled(rivers, "RiverA", true).ok and merged(rivers, "height", Rect2i(0, 0, 256, 256)) == with_a, "enabling it again restores the merge byte for byte")
	var revision_now: int = rivers.contributions["RiverA"].revision
	check(contribute(a, rivers, river(Rect2i(60, 60, 10, 10), -9.0, 0.3)).ok and not is_equal_approx(height(terrain, 130.5, 130.5), 8.0), "a further cook moves A")
	var undone := StrataContributions.replace(rivers, "RiverA", before_disable)
	check(undone.ok and merged(rivers, "height", Rect2i(0, 0, 256, 256)) == with_a and rivers.contributions["RiverA"].revision > revision_now, "replace() restores an earlier contribution as a new revision (undo)")
	check(not StrataContributions.replace(rivers, "RiverA", rivers.contributions["RiverC"] if rivers.contributions.has("RiverC") else StrataContribution.new()).ok, "replace() refuses a contribution of another key")
	check(StrataContributions.replace(rivers, "Temp", null).ok, "replace() with null is a removal (a no-op for a missing key)")

	# Priority and sum rules.
	var low := contribute(a, rivers, [field("tag", Rect2i(0, 0, 4, 4), 1.0, "replace"), field("flow", Rect2i(0, 0, 4, 4), 2.0, "replace")], [], {"priority": 5}, "TagLow")
	var high := contribute(b, rivers, [field("tag", Rect2i(2, 2, 4, 4), 2.0, "replace"), field("flow", Rect2i(2, 2, 4, 4), 3.0, "replace")], [], {"priority": 1}, "TagHigh")
	check(low.ok and high.ok and rivers.procedural_fields.tag.data.get_sample(&"tag", Vector2i(3, 3)) == 1.0, "priority: the higher priority contribution wins the overlap")
	check(rivers.procedural_fields.flow.data.get_sample(&"flow", Vector2i(3, 3)) == 5.0 and rivers.procedural_fields.flow.data.get_sample(&"flow", Vector2i(0, 0)) == 2.0, "sum: overlapping contributions accumulate")

	# Validation failures keep the previous good result.
	var good_revision := rivers.procedural_revision
	var good_bytes := merged(rivers, "height", Rect2i(0, 0, 256, 256))
	var off_lattice := field("height", Rect2i(10, 10, 4, 4), -9.0, "add"); off_lattice.sample_origin = Vector3(10.5, 0, 10)
	check(not contribute(a, rivers, [off_lattice]).ok, "a field off the contribution lattice is refused")
	check(not contribute(a, rivers, [field("height", Rect2i(10, 10, 4, 4), -9.0, "replace")]).ok, "a composition that differs from the rule is refused")
	check(not contribute(a, rivers, [field("unruled", Rect2i(10, 10, 4, 4), 1.0, "replace")]).ok, "a channel without a rule is refused")
	var fractional := Image.create(4, 4, false, Image.FORMAT_RF); fractional.fill(Color(0.5, 0, 0, 1))
	check(not contribute(a, rivers, [field("height", Rect2i(10, 10, 4, 4), -9.0, "add", fractional)]).ok, "fractional ownership is refused")
	# A multi-channel commit whose second merge overflows: the first channel is rolled back.
	var overflow := contribute(c, rivers, [field("height", Rect2i(0, 0, 8, 8), -7.0, "add"), field("flow", Rect2i(0, 0, 8, 8), 3.4e38, "replace")], [], {}, "Overflow1")
	var overflow2 := contribute(c, rivers, [field("height", Rect2i(0, 0, 8, 8), -8.0, "add"), field("flow", Rect2i(0, 0, 8, 8), 3.4e38, "replace")], [], {}, "Overflow2")
	check(overflow.ok and not overflow2.ok, "a merge overflow rejects the commit")
	check(not rivers.contributions.has("Overflow2") and is_equal_approx(rivers.procedural_fields.height.data.get_sample(&"height", Vector2i(3, 3)), -7.0), "the rejected commit's height merge was rolled back")
	StrataContributions.remove(rivers, "Overflow1")
	check(merged(rivers, "height", Rect2i(0, 0, 256, 256)) == good_bytes, "rejections and a removal leave the previous good bytes")
	check(rivers.procedural_revision > good_revision, "the successful commit and removal advanced the revision")

	# Stale cooks: a newer cook of the same contributor wins; other contributors do not stale it.
	var old_ticket := StrataContributions.begin(a, "RiverA", [rivers], [])
	var new_ticket := StrataContributions.begin(a, "RiverA", [rivers], [])
	var independent := contribute(c, rivers, river(Rect2i(300, 300, 10, 10), -1.0), [], {}, "RiverC")
	var newer := StrataContributions.commit(new_ticket, [{"layer_id": rivers.layer_id, "fields": river(Rect2i(120, 120, 30, 30), -4.0)}])
	check(independent.ok and newer.ok, "another contributor's commit does not stale an independent cook")
	var late := StrataContributions.commit(old_ticket, [{"layer_id": rivers.layer_id, "fields": river(Rect2i(120, 120, 30, 30), -1.0)}])
	check(not late.ok and is_equal_approx(height(terrain, 130.5, 130.5), 6.0), "a late older cook cannot overwrite the newer contribution")
	var removal_race := StrataContributions.begin(c, "RiverC", [rivers], [])
	StrataContributions.remove(rivers, "RiverC")
	check(not StrataContributions.commit(removal_race, [{"layer_id": rivers.layer_id, "fields": river(Rect2i(300, 300, 10, 10), -1.0)}]).ok and not rivers.contributions.has("RiverC"), "a cook in flight when its contribution was removed is stale")

	# Inputs: stale snapshots and feedback.
	var snapshot := StrataProcedural.create_snapshot(base, "raw", {"channels": ["height"]})
	check(snapshot.ok, "raw base snapshot")
	var input_ticket := StrataContributions.begin(a, "RiverA", [rivers], [snapshot])
	base.data.set_sample(&"height", Vector2i(1, 1), 11.0)
	var stale := StrataContributions.commit(input_ticket, [{"layer_id": rivers.layer_id, "fields": river(Rect2i(120, 120, 30, 30), -1.0)}])
	check(not stale.ok and is_equal_approx(height(terrain, 130.5, 130.5), 6.0), "a cook whose input changed is rejected and the previous contribution stays")
	check(rivers.contributions["RiverA"].stale and rivers.procedural_stale and rivers.procedural_status.contains("rejected"), "the rejection is reported on the contribution and layer")
	var feedback := StrataProcedural.create_snapshot(rivers, "cumulative", {"channels": ["height"], "spacing": 8.0})
	check(feedback.ok and not StrataContributions.begin(a, "RiverA", [rivers], [feedback]).ok, "a contribution reading its own target layer is refused")
	var fresh_snapshot := StrataProcedural.create_snapshot(base, "raw", {"channels": ["height"]})
	var tracked := contribute(a, rivers, river(Rect2i(120, 120, 30, 30), -4.0), [fresh_snapshot])
	check(tracked.ok and not rivers.contributions["RiverA"].stale, "a current cook clears the contribution's staleness")
	base.data.set_sample(&"height", Vector2i(2, 2), 11.0)
	terrain.check_procedural_sources()
	check(rivers.contributions["RiverA"].stale and rivers.procedural_stale, "an input change marks that contribution, and the layer, stale")

	# Ownership guards.
	var duplicate := Node3D.new(); duplicate.name = "RiverACopy"; scene.add_child(duplicate)
	check(not StrataContributions.begin(duplicate, "RiverA", [rivers], []).ok, "a second live host cannot take over another host's contribution key")
	# Renamed and moved, the original is still known (by instance), even when another node now
	# sits at its recorded path.
	var recorded_path: NodePath = rivers.contributions["RiverA"].producer_path
	var holder := Node3D.new(); holder.name = "Holder"; scene.add_child(holder)
	a.name = "RiverAMoved"; a.reparent(holder)
	var impostor := Node3D.new(); impostor.name = "RiverA"; scene.add_child(impostor)
	check(rivers.get_node_or_null(recorded_path) == impostor and not StrataContributions.begin(impostor, "RiverA", [rivers], []).ok and not StrataContributions.begin(duplicate, "RiverA", [rivers], []).ok, "a renamed and moved producer keeps its key from a copy, even one at its old path")
	check(contribute(a, rivers, river(Rect2i(120, 120, 30, 30), -4.0), [], {}, "RiverA").ok and StrataContributions.producer_of(rivers, rivers.contributions["RiverA"]) == a, "the renamed and moved original still recooks its own contribution")
	impostor.free()
	var other := StrataLayer.new(); other.name = "Complete"; other.procedural = true; terrain.add_child(other)
	check(not StrataContributions.begin(a, "RiverA", [other], []).ok, "an ordinary procedural layer takes no contributions")
	check(not StrataProcedural.begin_transaction(a, "complete", [{"layer": rivers}], []).ok, "a complete-field transaction to a contribution layer is refused")
	rivers.contribution_spacing = 2.0
	check(rivers.contribution_spacing == 1.0, "the lattice cannot change while the layer holds contributions")
	duplicate.free(); other.free()
	terrain.free(); a.free(); b.free(); c.free()

# ─────────────────────────────────────────────
# Persistence
# ─────────────────────────────────────────────

func _wipe(path: String) -> void:
	var absolute := ProjectSettings.globalize_path(path)
	if not DirAccess.dir_exists_absolute(absolute): return
	for directory in DirAccess.get_directories_at(absolute): _wipe(path.path_join(directory))
	for file in DirAccess.get_files_at(absolute): DirAccess.remove_absolute(absolute.path_join(file))
	DirAccess.remove_absolute(absolute)

func _bytes(path: String) -> PackedByteArray:
	return FileAccess.get_file_as_bytes(path)

func persistence(scene: Node3D) -> void:
	_wipe(STORAGE)
	var built := make_terrain(scene, 512.0, STORAGE)
	var terrain: StrataTerrain3D = built.terrain
	var rivers: StrataLayer = built.rivers
	var a := Node3D.new(); a.name = "SavedA"; scene.add_child(a)
	var b := Node3D.new(); b.name = "SavedB"; scene.add_child(b)
	await process_frame
	check(contribute(a, rivers, river(Rect2i(10, 10, 40, 40), -2.0, 0.5)).ok and contribute(b, rivers, river(Rect2i(300, 300, 40, 40), -3.0)).ok, "two saved contributions")
	var folder := StrataStorage.contributions_directory(terrain, rivers)
	var manifest_path := StrataStorage.contribution_manifest_path(terrain, rivers)
	var a_path: String = rivers.contributions["SavedA"].resource_path
	var b_path: String = rivers.contributions["SavedB"].resource_path
	check(a_path.get_base_dir() == folder and FileAccess.file_exists(a_path) and FileAccess.file_exists(b_path) and FileAccess.file_exists(manifest_path), "each contributor revision has its own file and the set a manifest")
	check(not FileAccess.file_exists(StrataStorage.field_path(terrain, rivers, "height")), "the merged channel is never serialized")
	var a_bytes := _bytes(a_path)
	check(contribute(b, rivers, river(Rect2i(310, 300, 40, 40), -3.0)).ok, "B recooks")
	var b2_path: String = rivers.contributions["SavedB"].resource_path
	check(_bytes(a_path) == a_bytes and rivers.contributions["SavedA"].resource_path == a_path and rivers.contributions["SavedB"].saved_revision == 2, "the other contributor's file is untouched")
	check(b2_path != b_path and FileAccess.file_exists(b2_path) and not FileAccess.file_exists(b_path), "a new revision gets a new file; the superseded one is removed after the manifest moved on")
	var manifest: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(manifest_path))
	check(int(manifest.contributions.SavedB.revision) == 2 and String(manifest.contributions.SavedB.file) == b2_path.get_file() and int(manifest.contributions.SavedA.revision) == 1 and int(manifest.format_version) == StrataStorage.CONTRIBUTION_FORMAT, "the manifest records each contributor's file and revision")
	var disk_height := merged(rivers, "height", Rect2i(0, 0, 512, 512))

	# A failed manifest publication: the new revision stays in memory, unsaved; disk keeps the
	# previous generation, and the file written for the new revision is removed again.
	var blocker := ProjectSettings.globalize_path(manifest_path + "~")
	DirAccess.make_dir_absolute(blocker)
	var manifest_text := FileAccess.get_file_as_string(manifest_path)
	var files_before := DirAccess.get_files_at(folder)
	var blocked := contribute(b, rivers, river(Rect2i(320, 300, 40, 40), -3.0))
	check(blocked.ok and String(blocked.message).contains("not saved") and rivers.procedural_status.contains("NOT SAVED") and rivers.contributions["SavedB"].revision == 3 and rivers.contributions["SavedB"].saved_revision != 3, "a failed save is reported, the newer publication stays in memory as unsaved")
	check(FileAccess.get_file_as_string(manifest_path) == manifest_text and DirAccess.get_files_at(folder) == files_before and _bytes(a_path) == a_bytes and FileAccess.file_exists(b2_path), "the previous manifest and every file it names are kept; no unpublished file remains")
	var previous := make_terrain(scene, 512.0, STORAGE, rivers.layer_id)
	await process_frame
	check((previous.rivers as StrataLayer).contributions.size() == 2 and (previous.rivers as StrataLayer).contributions.SavedB.revision == 2 and merged(previous.rivers, "height", Rect2i(0, 0, 512, 512)) == disk_height, "a reload after the failure gets the previous valid generation")
	previous.terrain.free()
	DirAccess.remove_absolute(blocker)
	check(StrataStorage.save_layers(terrain).ok and int((JSON.parse_string(FileAccess.get_file_as_string(manifest_path)) as Dictionary).contributions.SavedB.revision) == 3 and rivers.contributions["SavedB"].saved_revision == 3, "saving the layers publishes the unsaved revision")
	check(_bytes(a_path) == a_bytes and not FileAccess.file_exists(b2_path), "the retry rewrites only the unsaved contributor")

	var reference_height := merged(rivers, "height", Rect2i(0, 0, 512, 512))
	var reference_mask := merged(rivers, "mask", Rect2i(0, 0, 512, 512))
	# Removal deletes the file after the manifest stops naming it.
	check(contribute(a, rivers, []).ok and not FileAccess.file_exists(a_path) and not (JSON.parse_string(FileAccess.get_file_as_string(manifest_path)) as Dictionary).contributions.has("SavedA"), "a removed contributor's file and manifest entry are gone")
	check(contribute(a, rivers, river(Rect2i(10, 10, 40, 40), -2.0, 0.5)).ok, "A contributes again")
	var rivers_id := rivers.layer_id
	terrain.free()

	# Reload: a fresh terrain on the same storage rebuilds the identical merged result.
	var again := make_terrain(scene, 512.0, STORAGE, rivers_id)
	var reloaded: StrataLayer = again.rivers
	await process_frame
	check(reloaded.contributions.size() == 2 and reloaded.procedural_stale and reloaded.contributions.SavedA.stale, "reloaded contributions are stale until recooked")
	check(merged(reloaded, "height", Rect2i(0, 0, 512, 512)) == reference_height and merged(reloaded, "mask", Rect2i(0, 0, 512, 512)) == reference_mask, "the rebuilt merged result equals the saved session's bytes")
	check(is_equal_approx(height(again.terrain, 20.5, 20.5), 8.0), "the reloaded terrain composes the contributions")
	var props := {}
	for property in reloaded.get_property_list(): props[property.name] = property.usage
	check(not (int(props.procedural_fields) & PROPERTY_USAGE_STORAGE) and not (int(props.contributions) & PROPERTY_USAGE_STORAGE), "with storage, neither the merged result nor the contributions are saved in the scene")
	check(StrataStorage.save_procedural_fields(again.terrain, reloaded).ok and not FileAccess.file_exists(StrataStorage.field_path(again.terrain, reloaded, "height")), "save_procedural_fields routes a contribution layer to its contributions")
	check(contribute(a, reloaded, river(Rect2i(10, 10, 40, 40), -2.0, 0.5)).ok and contribute(b, reloaded, river(Rect2i(320, 300, 40, 40), -3.0)).ok and not reloaded.procedural_stale, "recooking every contributor makes the layer current")
	var last_b: String = reloaded.contributions["SavedB"].resource_path
	again.terrain.free()

	# A manifest whose revision does not match its file is refused, not silently accepted.
	var good_manifest := FileAccess.get_file_as_string(manifest_path)
	var tampered: Dictionary = JSON.parse_string(good_manifest)
	tampered.contributions.SavedA.revision = int(tampered.contributions.SavedA.revision) + 1
	var writer := FileAccess.open(manifest_path, FileAccess.WRITE); writer.store_string(JSON.stringify(tampered)); writer.close()
	var mismatched := make_terrain(scene, 512.0, STORAGE, rivers_id)
	await process_frame
	check((mismatched.rivers as StrataLayer).contributions.is_empty() and (mismatched.rivers as StrataLayer).procedural_status.contains("not loaded"), "a revision mismatch between manifest and file fails the whole set")
	check_rejected_storage(mismatched.terrain, mismatched.rivers, a, "revision mismatch")
	mismatched.terrain.free()
	writer = FileAccess.open(manifest_path, FileAccess.WRITE); writer.store_string(good_manifest); writer.close()

	# Earlier experimental formats are rejected and retained, never swept as an empty set.
	var unsupported: Dictionary = JSON.parse_string(good_manifest)
	unsupported.format_version = 1
	writer = FileAccess.open(manifest_path, FileAccess.WRITE); writer.store_string(JSON.stringify(unsupported)); writer.close()
	var old_format := make_terrain(scene, 512.0, STORAGE, rivers_id)
	await process_frame
	check(not (old_format.rivers as StrataLayer).contribution_load_error.is_empty(), "an earlier contribution format is rejected explicitly")
	check_rejected_storage(old_format.terrain, old_format.rivers, a, "old experimental format")
	old_format.terrain.free()
	writer = FileAccess.open(manifest_path, FileAccess.WRITE); writer.store_string(good_manifest); writer.close()

	# A rejected read also blocks a transaction prepared before storage was damaged.
	var healthy := make_terrain(scene, 512.0, STORAGE, rivers_id)
	await process_frame
	var recovery_layer: StrataLayer = healthy.rivers
	var pending := StrataContributions.begin(a, "SavedA", [recovery_layer], [])
	var before_corruption := recovery_layer.contributions.duplicate()
	writer = FileAccess.open(manifest_path, FileAccess.WRITE); writer.store_string("{corrupt"); writer.close()
	check(not StrataStorage.load_contributions(healthy.terrain, recovery_layer).ok and recovery_layer.contributions == before_corruption, "a corrupted manifest read retains the existing in-memory set")
	check(not StrataContributions.commit(pending, [{"layer_id": recovery_layer.layer_id, "fields": [], "explicit_empty": true}]).ok, "a rejected load blocks an already prepared contribution transaction")
	check_rejected_storage(healthy.terrain, recovery_layer, a, "corrupt manifest")
	writer = FileAccess.open(manifest_path, FileAccess.WRITE); writer.store_string(good_manifest); writer.close()
	check(StrataStorage.reload_contributions(healthy.terrain, recovery_layer).ok and recovery_layer.contribution_load_error.is_empty() and StrataStorage.save_contributions(healthy.terrain, recovery_layer).ok, "an explicit successful reload after repair clears the save/commit block")
	healthy.terrain.free()

	# A missing manifest with remaining resource files must not be treated as a new empty set.
	DirAccess.remove_absolute(ProjectSettings.globalize_path(manifest_path))
	var missing_manifest := make_terrain(scene, 512.0, STORAGE, rivers_id)
	await process_frame
	check(not (missing_manifest.rivers as StrataLayer).contribution_load_error.is_empty(), "orphan contribution files cause a missing manifest to be rejected")
	check_rejected_storage(missing_manifest.terrain, missing_manifest.rivers, a, "missing manifest")
	missing_manifest.terrain.free()
	writer = FileAccess.open(manifest_path, FileAccess.WRITE); writer.store_string(good_manifest); writer.close()

	# Damaged storage: a missing contributor file loads nothing rather than a partial merge.
	DirAccess.remove_absolute(ProjectSettings.globalize_path(last_b))
	var damaged := make_terrain(scene, 512.0, STORAGE, rivers_id)
	await process_frame
	check((damaged.rivers as StrataLayer).contributions.is_empty() and (damaged.rivers as StrataLayer).procedural_status.contains("missing"), "a missing contributor file fails the whole set loudly")
	check_rejected_storage(damaged.terrain, damaged.rivers, a, "missing contribution file")
	damaged.terrain.free()
	_wipe(STORAGE)

	# Without storage the contributions are saved in the scene and the merge is rebuilt on load.
	var embedded := make_terrain(scene, 512.0)
	var inline_layer: StrataLayer = embedded.rivers
	await process_frame
	check(contribute(a, inline_layer, river(Rect2i(10, 10, 40, 40), -2.0, 0.5)).ok and contribute(b, inline_layer, river(Rect2i(30, 30, 40, 40), -4.0)).ok, "contributions without storage")
	var inline_height := merged(inline_layer, "height", Rect2i(0, 0, 512, 512))
	for child in (embedded.terrain as Node).get_children(): child.owner = embedded.terrain
	var packed := PackedScene.new()
	check(packed.pack(embedded.terrain) == OK, "the terrain packs")
	var scene_path := "user://strata_contribution_scene.tscn"
	check(ResourceSaver.save(packed, scene_path) == OK, "the scene saves")
	var text := FileAccess.get_file_as_string(scene_path)
	check(text.contains("strata_contribution.gd") and text.contains("contributions = {") and not text.contains("procedural_fields"), "the scene holds the contributions, not the merged result")
	embedded.terrain.free()
	var loaded_scene := ResourceLoader.load(scene_path, "", ResourceLoader.CACHE_MODE_IGNORE) as PackedScene
	var instance := loaded_scene.instantiate() as StrataTerrain3D
	scene.add_child(instance)
	await process_frame
	var instance_layer := instance.get_node("Rivers") as StrataLayer
	check(instance_layer.contributions.size() == 2 and merged(instance_layer, "height", Rect2i(0, 0, 512, 512)) == inline_height and instance_layer.procedural_stale, "the reloaded scene rebuilds the identical merged result, stale until recooked")
	instance.free()
	DirAccess.remove_absolute(ProjectSettings.globalize_path(scene_path))
	a.free(); b.free()

# ─────────────────────────────────────────────
# Editor preview notification
# ─────────────────────────────────────────────

func regions_match(terrain: StrataTerrain3D, bridge: StrataEditorPreview) -> bool:
	var spec := terrain.region_spec()
	var grid := StrataRegions.grid_size(spec)
	for y in range(grid.y):
		for x in range(grid.x):
			var fresh := StrataRegions.compose_region(terrain, null, Vector2i(x, y), spec)
			var cached := bridge.get_region(Vector2i(x, y))
			if not fresh.ok or cached == null: return false
			for name in spec.maps:
				if cached.get_image(name).get_data() != fresh.region.get_image(name).get_data(): return false
	return true

func preview(scene: Node3D) -> void:
	var built := make_terrain(scene, 512.0)
	var terrain: StrataTerrain3D = built.terrain
	var rivers: StrataLayer = built.rivers
	terrain.region_spacing = 4.0
	terrain.region_cells = 32
	var bridge := StrataEditorPreview.new()
	terrain.add_child(bridge)
	bridge.terrain = terrain
	terrain.editor_preview_bridge = bridge
	var a := Node3D.new(); a.name = "PreviewA"; scene.add_child(a)
	await process_frame
	check(bridge.compose_cache() and StrataRegions.grid_size(terrain.region_spec()) == Vector2i(4, 4), "the headless preview cache composes 4 x 4 regions")
	var far := bridge.get_region(Vector2i(3, 3))
	var far_revision := far.revision
	var far_bytes := far.get_image("height").get_data()
	var stats := bridge.get_stats()
	var committed := contribute(a, rivers, river(Rect2i(20, 20, 30, 30), -2.0, 0.5))
	var after := bridge.get_stats()
	check(committed.ok and after.area_refreshes == stats.area_refreshes + 1 and after.last_area_count == 1, "a contribution notifies the preview with one local area")
	check(after.full_compiles == stats.full_compiles and after.region_compositions - stats.region_compositions <= 1, "only the touched region is recomposed, no full composition")
	check(regions_match(terrain, bridge), "the patched cache equals a fresh composition bit for bit")
	check(bridge.get_region(Vector2i(3, 3)) == far and far.revision == far_revision and far.get_image("height").get_data() == far_bytes, "an untouched region keeps its cache entry and bytes")
	var moved := contribute(a, rivers, river(Rect2i(200, 20, 120, 30), -2.0, 0.5))
	var after_move := bridge.get_stats()
	check(moved.ok and after_move.area_refreshes == after.area_refreshes + 1 and after_move.last_area_count == 3 and after_move.full_compiles == stats.full_compiles, "a move notifies the old area and the two new tile clips without filling the gap")
	check(regions_match(terrain, bridge) and far.revision == far_revision, "the move restores the old area and patches the new one exactly")
	var mask_only := StrataContributions.begin(a, "PreviewMask", [rivers], [])
	var before_mask := bridge.get_stats()
	check(StrataContributions.commit(mask_only, [{"layer_id": rivers.layer_id, "fields": [field("mask", Rect2i(400, 400, 10, 10), 0.9, "replace")]}]).ok, "a mask-only contribution commits")
	check(bridge.get_stats().region_compositions == before_mask.region_compositions and bridge.get_stats().full_compiles == stats.full_compiles, "a channel no preview class reads recomposes nothing")
	check(StrataContributions.remove(rivers, "PreviewA").ok and regions_match(terrain, bridge) and bridge.get_stats().full_compiles == stats.full_compiles, "a removal is patched locally and restores the terrain exactly")
	# One commit to two contribution layers of this terrain, both writing height in different
	# regions: one preview update covers both, and both regions match a fresh composition.
	var second := add_contribution_layer(terrain, "SecondRivers")
	await process_frame
	check(bridge.compose_cache(), "the cache composes with the second layer")
	var before_both := bridge.get_stats()
	var both := StrataContributions.begin(a, "Both", [rivers, second], [])
	var committed_both := StrataContributions.commit(both, [{"layer_id": rivers.layer_id, "fields": river(Rect2i(20, 20, 30, 30), -2.0)}, {"layer_id": second.layer_id, "fields": river(Rect2i(400, 400, 30, 30), -3.0)}])
	var after_both := bridge.get_stats()
	check(committed_both.ok and after_both.area_refreshes == before_both.area_refreshes + 1 and after_both.last_area_count == 2 and after_both.full_compiles == before_both.full_compiles, "a multi-target commit sends one preview update with both layers' areas")
	check(regions_match(terrain, bridge), "both layers' changed regions match a fresh composition")
	terrain.free()
	a.free()

# ─────────────────────────────────────────────
# Review regressions
# ─────────────────────────────────────────────

## A second contribution layer on [param terrain] with a min/add height rule.
func add_contribution_layer(terrain: StrataTerrain3D, layer_name: String) -> StrataLayer:
	var layer := StrataLayer.new(); layer.name = layer_name; layer.procedural = true
	layer.contribution_spacing = 1.0
	layer.contribution_rules = {"height": {"merge": "min", "composition": "add"}, "flow": {"merge": "sum", "composition": "replace"}}
	terrain.add_child(layer)
	return layer

## Native take_tiles: validated before anything changes, moves exactly the listed tiles.
func native_take() -> void:
	var target := StrataLayerData.new(); var scratch := StrataLayerData.new()
	target.set_sample(&"h", Vector2i(1, 1), 1.0); target.set_sample(&"h", Vector2i(300, 1), 2.0); target.set_sample(&"h", Vector2i(600, 600), 3.0)
	scratch.set_sample(&"h", Vector2i(5, 5), 4.0)
	var before := target.snapshot()
	var tiles := [Vector2i(0, 0), Vector2i(1, 0)]
	var dry: Dictionary = target.take_tiles(&"h", scratch, tiles, false)
	check(dry.ok and target.snapshot() == before and scratch.get_sample(&"h", Vector2i(5, 5)) == 4.0, "a dry take checks without changing either resource")
	var taken: Dictionary = target.take_tiles(&"h", scratch, tiles)
	check(taken.ok and (taken.changed as Array).size() == 2 and target.get_sample(&"h", Vector2i(5, 5)) == 4.0 and not target.has_sample(&"h", Vector2i(1, 1)), "a listed tile becomes the source's tile")
	check(not target.has_sample(&"h", Vector2i(300, 1)) and target.get_sample(&"h", Vector2i(600, 600)) == 3.0, "a listed tile the source lacks is erased; unlisted tiles stay")
	check(scratch.get_owned_tiles(&"h").is_empty(), "the source keeps none of the taken tiles")
	var revision := target.get_revision()
	var same := StrataLayerData.new(); same.set_sample(&"h", Vector2i(5, 5), 4.0)
	check(target.take_tiles(&"h", same, [Vector2i(0, 0)]).changed.is_empty() and target.get_revision() == revision, "taking identical bytes changes nothing and emits nothing")
	var unorm := StrataLayerData.new(); unorm.set_channel_format(&"h", StrataLayerData.VALUE_UNORM8); unorm.set_sample(&"h", Vector2i(5, 5), 0.5)
	var snapshot := target.snapshot()
	check(not target.take_tiles(&"h", unorm, [Vector2i(0, 0)]).ok and not target.take_tiles(&"h", target, [Vector2i(0, 0)]).ok and not target.take_tiles(&"h", scratch, ["x"]).ok and target.snapshot() == snapshot, "format mismatch, self-takes and invalid tiles are refused without mutation")

## F1: contributions are stored under the layer's identity, so a rename keeps them and layers
## whose names map to one file name keep separate sets.
func identity_storage(scene: Node3D) -> void:
	_wipe(STORAGE)
	var built := make_terrain(scene, 512.0, STORAGE)
	var terrain: StrataTerrain3D = built.terrain
	var rivers: StrataLayer = built.rivers
	var twin := add_contribution_layer(terrain, "rivers")
	var a := Node3D.new(); a.name = "IdA"; scene.add_child(a)
	var b := Node3D.new(); b.name = "IdB"; scene.add_child(b)
	await process_frame
	check(StrataStorage.layer_file_name(rivers) == StrataStorage.layer_file_name(twin), "fixture: the two layer names map to one file name")
	check(contribute(a, rivers, river(Rect2i(10, 10, 20, 20), -2.0)).ok and contribute(b, twin, river(Rect2i(100, 100, 20, 20), -3.0)).ok, "each layer takes a contribution")
	var rivers_files := DirAccess.get_files_at(StrataStorage.contributions_directory(terrain, rivers))
	var twin_files := DirAccess.get_files_at(StrataStorage.contributions_directory(terrain, twin))
	var rivers_file: String = rivers.contributions.IdA.resource_path.get_file()
	var twin_file: String = twin.contributions.IdB.resource_path.get_file()
	check(StrataStorage.contributions_directory(terrain, rivers) != StrataStorage.contributions_directory(terrain, twin) and rivers_files.has(rivers_file) and twin_files.has(twin_file), "same-named layers keep separate contributor files")
	check(contribute(a, rivers, river(Rect2i(12, 10, 20, 20), -2.0)).ok and DirAccess.get_files_at(StrataStorage.contributions_directory(terrain, twin)).has(twin_file), "saving one layer never deletes the other's files")
	var reference := merged(rivers, "height", Rect2i(0, 0, 256, 256))
	var rivers_id := rivers.layer_id
	var twin_id := twin.layer_id
	rivers.name = "Renamed"
	check(contribute(b, rivers, river(Rect2i(200, 10, 20, 20), -1.0)).ok and StrataStorage.load_contributions(terrain, rivers).contributions.size() == 2, "a renamed layer keeps saving to and loading from its own set")
	check(StrataContributions.remove(rivers, "IdB").ok, "the extra contribution is removed again")
	terrain.free()
	# Reload under another node name: the identity finds the saved set.
	var again := make_terrain(scene, 512.0, STORAGE, rivers_id)
	var reloaded_twin := add_contribution_layer(again.terrain, "rivers"); reloaded_twin.layer_id = twin_id
	var fresh := make_terrain(scene, 512.0, STORAGE)
	var playing := make_terrain(scene, 512.0, STORAGE, rivers_id, true)
	await process_frame
	var played: StrataLayer = playing.rivers
	check(played.contributions.is_empty() and played.procedural_fields.is_empty(), "a terrain that only plays its bake leaves the saved results in storage")
	StrataStorage.load_layers(playing.terrain)
	check(played.contributions.keys() == ["IdA"] and merged(played, "height", Rect2i(0, 0, 256, 256)) == reference, "an explicit load still fills its layers")
	playing.terrain.free()
	var reloaded: StrataLayer = again.rivers
	StrataStorage.load_layers(again.terrain)
	check(reloaded.contributions.keys() == ["IdA"] and merged(reloaded, "height", Rect2i(0, 0, 256, 256)) == reference, "a renamed layer reloads its own contributions")
	check(reloaded_twin.contributions.keys() == ["IdB"], "the same-named layer reloads only its own contributions")
	check((fresh.rivers as StrataLayer).contributions.is_empty(), "a layer with another identity loads nothing")
	# A manifest of another layer placed in this layer's directory is refused, not loaded.
	var foreign := StrataStorage.contribution_manifest_path(fresh.terrain, fresh.rivers)
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(foreign.get_base_dir()))
	DirAccess.copy_absolute(ProjectSettings.globalize_path(StrataStorage.contribution_manifest_path(again.terrain, reloaded)), ProjectSettings.globalize_path(foreign))
	var refused := StrataStorage.load_contributions(fresh.terrain, fresh.rivers)
	check(not refused.ok and String(refused.message).contains("belongs to layer"), "a manifest naming another layer identity is refused")
	again.terrain.free(); fresh.terrain.free()
	a.free(); b.free()
	_wipe(STORAGE)

## F4: a raw snapshot of a contribution layer covers only the owned samples, however far they
## lie from the lattice origin.
func compact_snapshots(scene: Node3D) -> void:
	var built := make_terrain(scene, 512.0)
	var rivers: StrataLayer = built.rivers
	var a := Node3D.new(); a.name = "FarA"; scene.add_child(a)
	var b := Node3D.new(); b.name = "FarB"; scene.add_child(b)
	await process_frame
	check(contribute(a, rivers, river(Rect2i(60000, 60000, 16, 12), -2.0)).ok, "a small contribution far from the lattice origin commits")
	var far := StrataProcedural.create_snapshot(rivers, "raw", {"channels": ["height"]})
	var image: Image = far.fields[0].image if far.ok else null
	check(far.ok and image.get_size() == Vector2i(16, 12) and far.fields[0].sample_origin == Vector3(60000, 0, 60000), "its raw snapshot is just the owned rectangle at its lattice position")
	check(far.ok and is_equal_approx(image.get_pixel(0, 0).r, -2.0) and is_equal_approx(image.get_pixel(15, 11).r, -2.0) and (far.fields[1].image as Image).get_pixel(15, 11).r == 1.0, "the snapshot holds the owned values and ownership")
	check(contribute(b, rivers, river(Rect2i(60100, 60020, 4, 4), -1.0)).ok, "a second far contribution commits")
	var both := StrataProcedural.create_snapshot(rivers, "raw", {"channels": ["height"]})
	var both_image: Image = both.fields[0].image if both.ok else null
	check(both.ok and both_image.get_size() == Vector2i(104, 24) and is_equal_approx(both_image.get_pixel(102, 22).r, -1.0) and (both.fields[1].image as Image).get_pixel(50, 5).r == 0.0, "two contributions snapshot as their union rectangle, unowned between them")
	built.terrain.free(); a.free(); b.free()

## F5: a multi-target commit that fails on its second target changes neither target.
func atomic_targets(scene: Node3D) -> void:
	var built := make_terrain(scene, 512.0)
	var rivers: StrataLayer = built.rivers
	var second := add_contribution_layer(built.terrain, "Second")
	var a := Node3D.new(); a.name = "AtomA"; scene.add_child(a)
	var b := Node3D.new(); b.name = "AtomB"; scene.add_child(b)
	await process_frame
	check(contribute(a, rivers, river(Rect2i(0, 0, 8, 8), -1.0)).ok and contribute(a, second, [field("flow", Rect2i(0, 0, 8, 8), 3.4e38, "replace")]).ok, "fixture contributions")
	var rivers_bytes := merged(rivers, "height", Rect2i(0, 0, 256, 256))
	var second_bytes := merged(second, "flow", Rect2i(0, 0, 256, 256))
	var revisions := [rivers.procedural_revision, second.procedural_revision]
	var ticket := StrataContributions.begin(b, "Both", [rivers, second], [])
	var failed := StrataContributions.commit(ticket, [{"layer_id": rivers.layer_id, "fields": river(Rect2i(0, 0, 8, 8), -5.0)}, {"layer_id": second.layer_id, "fields": [field("flow", Rect2i(0, 0, 8, 8), 3.4e38, "replace")]}])
	check(ticket.ok and not failed.ok, "the second target's overflowing merge rejects the whole commit")
	check(merged(rivers, "height", Rect2i(0, 0, 256, 256)) == rivers_bytes and merged(second, "flow", Rect2i(0, 0, 256, 256)) == second_bytes and not rivers.contributions.has("Both") and not second.contributions.has("Both"), "neither target's merged bytes nor contributions changed")
	check([rivers.procedural_revision, second.procedural_revision] == revisions, "neither target was published")
	var expected := StrataContributions.rebuild(rivers)
	check(expected.ok and merged(rivers, "height", Rect2i(0, 0, 256, 256)) == rivers_bytes, "the live merge still equals a rebuild from the registered contributions")
	built.terrain.free(); a.free(); b.free()

## F6: in-flight reads take part in cycle detection; a rejected cook does not replace the
## contributor's committed reads.
func dependency_registry(scene: Node3D) -> void:
	var built := make_terrain(scene, 512.0)
	var terrain: StrataTerrain3D = built.terrain
	var rivers: StrataLayer = built.rivers
	var gen := StrataLayer.new(); gen.name = "Generated"; gen.procedural = true; terrain.add_child(gen)
	var gen2 := StrataLayer.new(); gen2.name = "Generated2"; gen2.procedural = true; terrain.add_child(gen2)
	var k := Node3D.new(); k.name = "K"; scene.add_child(k)
	var p := Node3D.new(); p.name = "P"; scene.add_child(p)
	var q := Node3D.new(); q.name = "Q"; scene.add_child(q)
	await process_frame
	var reads_gen2 := StrataProcedural.create_snapshot(gen2, "raw", {"channels": ["height"]})
	check(reads_gen2.ok and contribute(k, rivers, river(Rect2i(10, 10, 8, 8), -1.0), [reads_gen2]).ok, "K commits a contribution that reads Generated2")
	var reads_gen := StrataProcedural.create_snapshot(gen, "raw", {"channels": ["height"]})
	var in_flight := StrataContributions.begin(k, "K", [rivers], [reads_gen])
	check(in_flight.ok, "K starts a cook that reads Generated")
	var rivers_snapshot := StrataProcedural.create_snapshot(rivers, "cumulative", {"channels": ["height"], "spacing": 8.0})
	check(not StrataProcedural.begin_transaction(p, "P", [{"layer": gen}], [rivers_snapshot]).ok, "a producer closing a cycle with a cook in flight is refused")
	StrataContributions.reject(in_flight, "test rejection")
	var p_rivers := StrataProcedural.create_snapshot(rivers, "cumulative", {"channels": ["height"], "spacing": 8.0})
	check(StrataProcedural.begin_transaction(p, "P", [{"layer": gen}], [p_rivers]).ok, "after the rejection the rejected cook's reads are gone (no false cycle)")
	var q_rivers := StrataProcedural.create_snapshot(rivers, "cumulative", {"channels": ["height"], "spacing": 8.0})
	check(not StrataProcedural.begin_transaction(q, "Q", [{"layer": gen2}], [q_rivers]).ok, "the committed contribution's reads still close a real cycle")
	# Lifecycle restoration must preserve the committed graph, discard a superseded cook's
	# reads, and refuse an undo that would introduce a new cycle.
	var saved: StrataContribution = rivers.contributions.K
	check(StrataProcedural.begin_transaction(p, "P", [{"layer": gen}], []).ok, "P drops its reads for the restore fixture")
	reads_gen = StrataProcedural.create_snapshot(gen, "raw", {"channels": ["height"]})
	var superseded := StrataContributions.begin(k, "K", [rivers], [reads_gen])
	check(superseded.ok and StrataContributions.replace(rivers, "K", saved).ok, "restore supersedes a pending cook")
	p_rivers = StrataProcedural.create_snapshot(rivers, "cumulative", {"channels": ["height"], "spacing": 8.0})
	check(StrataProcedural.begin_transaction(p, "P", [{"layer": gen}], [p_rivers]).ok, "restore drops the superseded cook's pending reads")
	check(not StrataContributions.commit(superseded, [{"layer_id": rivers.layer_id, "fields": river(Rect2i(10, 10, 8, 8), -3.0)}]).ok, "the superseded cook cannot publish after restore")
	check(StrataContributions.remove(rivers, "K").ok and StrataContributions.replace(rivers, "K", saved).ok, "undo restores a removed contribution")
	q_rivers = StrataProcedural.create_snapshot(rivers, "cumulative", {"channels": ["height"], "spacing": 8.0})
	check(not StrataProcedural.begin_transaction(q, "Q", [{"layer": gen2}], [q_rivers]).ok, "undo restores the removed contribution's committed dependencies")
	check(StrataContributions.remove(rivers, "K").ok, "remove the contribution before introducing a new dependency")
	q_rivers = StrataProcedural.create_snapshot(rivers, "cumulative", {"channels": ["height"], "spacing": 8.0})
	check(StrataProcedural.begin_transaction(q, "Q", [{"layer": gen2}], [q_rivers]).ok and not StrataContributions.replace(rivers, "K", saved).ok and not rivers.contributions.has("K"), "an undo that now closes a cycle is refused without restoring samples")
	terrain.free(); k.free(); p.free(); q.free()

## Rejected disk state stays byte-identical across automatic saves and mutation attempts.
func check_rejected_storage(terrain: StrataTerrain3D, layer: StrataLayer, host: Node, label: String) -> void:
	var folder := StrataStorage.contributions_directory(terrain, layer)
	var files := DirAccess.get_files_at(folder)
	var bytes := {}
	for file in files: bytes[file] = FileAccess.get_file_as_bytes(folder.path_join(file))
	check(not StrataStorage.save_all(terrain).ok and not StrataStorage.save_contributions(terrain, layer).ok, label + " blocks automatic and explicit saves")
	check(not StrataContributions.begin(host, "SavedA", [layer], []).ok and not StrataContributions.remove(layer, "SavedA").ok and not StrataContributions.replace(layer, "SavedA", null).ok and not StrataContributions.set_enabled(layer, "SavedA", false).ok, label + " blocks contribution mutations")
	var same := DirAccess.get_files_at(folder) == files
	for file in files: same = same and FileAccess.get_file_as_bytes(folder.path_join(file)) == bytes[file]
	check(same, label + " preserves the rejected manifest and every remaining contributor file")


## Real HEGo heightfields may transpose or reverse their image axes. Compare
## asymmetric values AND ownership at world coordinates, without mutating callers.
func signed_lattice_axes() -> void:
	var layer := StrataLayer.new()
	layer.name = "AxisContract"
	layer.procedural = true
	layer.contribution_spacing = 1.0
	layer.contribution_rules = {"height": {"merge": "min", "composition": "add"}}
	for swap in [false, true]:
		for sign_x in [-1.0, 1.0]:
			for sign_z in [-1.0, 1.0]:
				var size := Vector2i(2, 3) if swap else Vector2i(3, 2)
				var sx := Vector3(0, 0, sign_z) if swap else Vector3(sign_x, 0, 0)
				var sy := Vector3(sign_x, 0, 0) if swap else Vector3(0, 0, sign_z)
				var origin := Vector3(32 + (2 if sign_x < 0 else 0), 0, 40 + (1 if sign_z < 0 else 0))
				var values := Image.create(size.x, size.y, false, Image.FORMAT_RF)
				var owned := Image.create(size.x, size.y, false, Image.FORMAT_RF)
				for y in size.y:
					for x in size.x:
						var world := origin + sx * x + sy * y
						values.set_pixel(x, y, Color(world.x + 10 * world.z, 0, 0, 1))
						owned.set_pixel(x, y, Color(0 if world.x == 32 and world.z == 40 else 1, 0, 0, 1))
				var before := values.get_data() + owned.get_data()
				var f := {"name": "height", "image": values, "ownership": owned, "composition": "add", "sample_origin": origin, "sample_step_x": sx, "sample_step_y": sy}
				var built := StrataContributions.build(layer, "axes", [f])
				check(built.ok, "signed/transposed axes on the same lattice are accepted")
				if not built.ok: continue
				var data: StrataLayerData = built.contribution.data
				var dense := data.read_dense(&"height", Vector2i(32, 40), Vector2i(3, 2))
				var matches := true
				for y in 2:
					for x in 3:
						var expected_owned := 0.0 if x == 0 and y == 0 else 1.0
						matches = matches and dense.ownership.get_pixel(x, y).r == expected_owned
						if expected_owned > 0: matches = matches and dense.image.get_pixel(x, y).r == 32 + x + 10 * (40 + y)
				check(matches, "canonicalized field preserves world-space values and ownership")
				check(before == values.get_data() + owned.get_data() and values.get_size() == size, "canonicalization never mutates input images")
	var angled := field("height", Rect2i(10, 10, 2, 2), 1.0, "add")
	angled.sample_step_x = Vector3(1, 0, 1).normalized()
	angled.sample_step_y = Vector3(-1, 0, 1).normalized()
	var rejected := StrataContributions.build(layer, "angled", [angled])
	check(not rejected.ok and String(rejected.message).contains("1.000000 m axis-aligned"), "off-axis grids stay rejected with a formatted diagnostic")
	layer.free()


## Persisted verification rebuilds the same dependency graph as a cook, without overwriting
## pending reads, introducing cycles or publishing another revision.
func reload_dependencies(scene: Node3D) -> void:
	var built := make_terrain(scene, 32.0)
	var terrain: StrataTerrain3D = built.terrain
	var rivers: StrataLayer = built.rivers
	var generated := StrataLayer.new(); generated.name = "ReloadInput"; generated.procedural = true; terrain.add_child(generated)
	var producer := Node3D.new(); producer.name = "ReloadRiver"; scene.add_child(producer)
	var upstream := Node3D.new(); upstream.name = "ReloadUpstream"; scene.add_child(upstream)
	await process_frame
	var source := StrataProcedural.create_snapshot(generated, "raw", {"channels": ["height"]})
	var evidence := {"verified_by_fixture": "unchanged source bytes"}
	check(contribute(producer, rivers, river(Rect2i(2, 2, 4, 4), -1.0), [source], {"reload_evidence": evidence}).ok, "receipt-bearing contribution commits with normal dependency checks")
	var key := String(producer.name)
	var record: StrataContribution = rivers.contributions[key]
	var digest := StrataContributions.contribution_digest(record)
	var revision := record.revision
	StrataContributions.loaded(rivers)
	var owner := StrataContributions._owner_key(rivers)
	StrataContributions._reads.erase(owner); StrataProcedural._reads.erase(owner); StrataProcedural._owners.erase(rivers.get_instance_id())
	var river_input := StrataProcedural.create_snapshot(rivers, "raw", {"channels": ["height"]})
	check(StrataProcedural.begin_transaction(upstream, "reload_upstream", [{"layer": generated}], [river_input]).ok, "fixture installs the reverse dependency before restored reads are known")
	var before_reads := StrataProcedural._reads.duplicate(true)
	var refused := StrataContributions.revalidate_loaded(producer, rivers, key, [source], evidence)
	check(not refused.ok and String(refused.message).contains("cycle") and record.stale and record.reload_pending, "reload verification rejects a cycle and remains unverified")
	check(StrataProcedural._reads == before_reads and record.source_tokens.is_empty() and record.revision == revision and StrataContributions.contribution_digest(record) == digest, "failed verification changes neither graph, tokens nor output")
	check(StrataProcedural.begin_transaction(upstream, "reload_upstream", [{"layer": generated}], []).ok, "fixture removes the reverse dependency")
	check(StrataContributions.revalidate_loaded(producer, rivers, key, [source], evidence).ok and record.sources_current(), "acyclic verified reload restores source tokens")
	river_input = StrataProcedural.create_snapshot(rivers, "raw", {"channels": ["height"]})
	check(not StrataProcedural.begin_transaction(upstream, "reload_upstream", [{"layer": generated}], [river_input]).ok, "restored contribution reads prevent a future producer cycle")
	terrain.free(); producer.free(); upstream.free()
