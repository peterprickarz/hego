extends SceneTree
## Artificial small cook fixtures in a disposable user:// storage directory only.
## Forced filesystem failures and zero-total material coverage are intentional;
## no HAPI or user saves. About 2 seconds headless.
class DeferredLayer extends StrataLayer:
	var deferred_fields := {}
	var restore_error := OK
	var save_requests := 0
	func restore_scene_fields(for_save := false) -> Error:
		if for_save: save_requests += 1
		if restore_error != OK: return restore_error
		procedural_fields = deferred_fields
		return OK
## Models a stored layer whose channel payload and physical metadata restore on first access.
class LazyLayer extends StrataLayer:
	var deferred_fields := {}
	var restore_error := OK
	func restore_scene_fields(_for_save := false) -> Error:
		if restore_error != OK: return restore_error
		if procedural_fields.is_empty():
			var before := StrataBake.layer_signature(self)
			procedural_fields = deferred_fields.duplicate()
			var terrain := get_parent() as StrataTerrain3D
			if terrain != null: terrain.runtime_layer_fields_restored(self, before)
		return OK
	func get_channel_data(channel: StringName) -> StrataLayerData:
		restore_scene_fields(true)
		return super.get_channel_data(channel)

var checks := 0
var failures := 0
var storage := "user://stage_persistence_%d" % OS.get_process_id()

func _initialize() -> void: run.call_deferred()
func check(value: bool, message: String) -> void:
	checks += 1
	if not value: failures += 1; push_error("STAGE_MATERIAL_PERSISTENCE: " + message)

func outputs(value: float, mask_spacing := 4.0) -> Array:
	var result: Array = []
	var assigned := HEGoIslandMaterials.channels()[1]
	for name in HEGoIslandStageMaterials.output_channels():
		var spacing := 2.0 if name == "height" else mask_spacing
		var side := roundi(8.0 / spacing) + 1
		var image := Image.create(side, side, false, Image.FORMAT_RF)
		image.fill(Color(value if name == "height" else 1.0 if name == assigned else 0.0, 0, 0, 1))
		result.append({"name": String(name), "image": image, "sample_origin": Vector3(-4, 0, -4), "sample_step_x": Vector3(spacing, 0, 0), "sample_step_y": Vector3(0, 0, spacing)})
	return result

func publish(host: Node, stage: StrataLayer, fields: Array) -> Dictionary:
	var names := HEGoIslandStageMaterials.output_channels()
	var ticket := StrataProcedural.begin_transaction(host, "persistence-fixture", [{"layer": stage, "channels": names, "required_channels": names}], [])
	return StrataProcedural.commit_fields(ticket, [{"layer_id": stage.layer_id, "fields": fields}])

func publish_final(host: Node, target: StrataLayer, assigned: bool) -> Dictionary:
	# The island's validation requires the terrain's 1 m lattice over its bounds (4097 x 4097);
	# the fixture terrain is 8 m wide. Reuse the same input images across zero channels;
	# native field ownership stays separate.
	var zero := Image.create(9, 9, false, Image.FORMAT_RF)
	var one := Image.create(9, 9, false, Image.FORMAT_RF); one.fill(Color(1, 0, 0, 1))
	var names := HEGoIslandMaterials.channels()
	var fields: Array = []
	for index in range(names.size()):
		fields.append({"name": String(names[index]), "image": one if assigned and index == 1 else zero, "sample_origin": Vector3(-4, 0, -4), "sample_step_x": Vector3(1, 0, 0), "sample_step_y": Vector3(0, 0, 1)})
	var producer := target.producer_id if not target.producer_id.is_empty() else "final-persistence-fixture"
	var ticket := StrataProcedural.begin_transaction(host, producer, [{"layer": target, "channels": names, "required_channels": names}], [])
	if not ticket.ok: return ticket
	return StrataProcedural.commit_fields(ticket, [{"layer_id": target.layer_id, "fields": fields}])

func remove_tree(path: String) -> void:
	if not DirAccess.dir_exists_absolute(path): return
	for file in DirAccess.get_files_at(path): DirAccess.remove_absolute(ProjectSettings.globalize_path(path + "/" + file))
	for child in DirAccess.get_directories_at(path): remove_tree(path + "/" + child)
	DirAccess.remove_absolute(ProjectSettings.globalize_path(path))

func file_hashes(directory: String) -> Dictionary:
	var result := {}
	for file in DirAccess.get_files_at(directory): result[file] = FileAccess.get_sha256(directory + "/" + file)
	return result

func run() -> void:
	remove_tree(storage)
	var scene := Node3D.new(); root.add_child(scene); current_scene = scene
	lazy_field_capture(scene)
	lazy_runtime_freshness(scene)
	var terrain := StrataTerrain3D.new(); terrain.name = "Terrain"; terrain.base_bounds = Rect2(-4, -4, 8, 8); terrain.storage_directory = storage; scene.add_child(terrain)
	var hand := StrataLayer.new(); hand.name = "ManualFine"; terrain.add_child(hand)
	hand.data.set_sample(&"height", Vector2i.ZERO, 0.0)
	var coarse := StrataLayer.new(); coarse.name = "CoarseErosion"; coarse.procedural = true; terrain.add_child(coarse)
	var detail := StrataLayer.new(); detail.name = "DetailErosion"; detail.procedural = true; terrain.add_child(detail)
	await process_frame
	check(coarse.procedural_fields.is_empty() and detail.procedural_fields.is_empty() and not DirAccess.dir_exists_absolute(storage + "/coarse_erosion"), "opening/tracking stages never invents or persists a cook")
	var expected := 9 + HEGoIslandMaterialRegistry.count()
	for stage in [coarse, detail]:
		check(publish(scene, stage, outputs(19.0, 8.0 if stage == coarse else 4.0)).ok, "complete mixed-stage fixture commits: " + String(stage.name))
		var folder := StrataStorage.layer_directory(terrain, stage)
		var external := true
		for channel in stage.procedural_fields:
			var field: StrataFieldData = stage.procedural_fields[channel]
			external = external and field.resource_path == folder + "/" + String(channel) + ".res" and FileAccess.file_exists(field.resource_path)
		check(external and stage.procedural_fields.size() == expected and not stage.procedural_stale and DirAccess.get_files_at(folder).size() == expected, "a committed stage is saved as one file per channel at fixed paths: " + String(stage.name))
	check(terrain.editor_control_ids == null and terrain.editor_control_weights == null, "stage persistence never creates the retired control maps")
	var before := HEGoIslandMaterials.layer_content_hash(detail)
	var packed_before := StrataMaterialControls.compose(terrain, HEGoIslandMaterials.channels(), detail)
	var fixture := PackedScene.new(); var fixture_path := "user://stage_persistence_%d.tscn" % OS.get_process_id()
	check(fixture.pack(detail) == OK and ResourceSaver.save(fixture, fixture_path) == OK, "mixed-stage text scene saves external field references")
	check(FileAccess.get_file_as_bytes(fixture_path).size() < 30000, "text scene does not embed native tile payloads")
	var loaded := ResourceLoader.load(fixture_path, "", ResourceLoader.CACHE_MODE_IGNORE) as PackedScene
	var reopened := loaded.instantiate() as StrataLayer
	var second_terrain := StrataTerrain3D.new(); second_terrain.base_bounds = terrain.base_bounds; scene.add_child(second_terrain); second_terrain.add_child(reopened)
	var packed_after := StrataMaterialControls.compose(second_terrain, HEGoIslandMaterials.channels(), reopened)
	check(HEGoIslandMaterials.layer_content_hash(reopened) == before and packed_after.ok and packed_before.ids.get_data() == packed_after.ids.get_data() and packed_before.weights.get_data() == packed_after.weights.get_data(), "text scene roundtrip preserves mixed lattices, values, ownership, modes and exact material controls")

	# A recook overwrites the same files; nothing new appears beside them.
	var detail_folder := StrataStorage.layer_directory(terrain, detail)
	var files_before := file_hashes(detail_folder)
	check(publish(scene, detail, outputs(25.0)).ok, "second explicit stage cook commits")
	var files_after := file_hashes(detail_folder)
	check(files_after.keys() == files_before.keys() and files_after["height.res"] != files_before["height.res"] and detail.procedural_fields.height.resource_path == detail_folder + "/height.res", "a recook overwrites the same channel files in place and creates no new ones")
	check(detail.sample_channel(&"height", Vector2.ZERO).value == 25.0, "the overwritten file holds the new result")

	# A save that fails part-way leaves every previous file intact: a directory sits where
	# one channel's temporary file would be written.
	var blocked := detail_folder + "/sediment" + StrataStorage.TEMPORARY_SUFFIX
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(blocked))
	var retained_files := file_hashes(detail_folder)
	hand.data.set_sample(&"height", Vector2i.ZERO, 5.0)
	var hand_hash := HEGoIslandTransition.manual_hash(hand)
	var failed := publish(scene, detail, outputs(27.0))
	check(failed.ok and "not saved to storage" in String(failed.message) and "NOT SAVED" in detail.procedural_status, "a persistence failure publishes in memory and says the result is unsaved")
	var same_files := true
	for name in retained_files:
		same_files = same_files and FileAccess.get_sha256(detail_folder + "/" + name) == retained_files[name]
	check(same_files and FileAccess.file_exists(detail_folder + "/height.res"), "a partial save failure leaves every previous channel file byte-identical")
	check(DirAccess.get_files_at(detail_folder).size() == expected, "no temporary files are left behind by the failed save")
	check(HEGoIslandTransition.manual_hash(hand) == hand_hash and hand.data.get_sample(&"height", Vector2i.ZERO) == 5.0, "a failed save never touches hand edits")
	DirAccess.remove_absolute(ProjectSettings.globalize_path(blocked))
	check(publish(scene, detail, outputs(29.0)).ok and FileAccess.file_exists(detail_folder + "/sediment.res") and detail.sample_channel(&"height", Vector2.ZERO).value == 29.0 and not "NOT SAVED" in detail.procedural_status, "a later cook saves normally once the directory is writable again")

	# The final material stage commits its fields; nothing is packed, no control maps exist.
	var final_target := StrataLayer.new(); final_target.name = HEGoIslandMaterials.LAYER; final_target.procedural = true; terrain.add_child(final_target)
	await process_frame
	check(publish_final(scene, final_target, true).ok, "a complete final material cook commits")
	await process_frame
	check(not final_target.procedural_stale and final_target.procedural_fields.size() == HEGoIslandMaterialRegistry.count(), "the final stage holds every registry field")
	check(HEGoIslandMaterials.validate(final_target).ok, "the committed fields are on the terrain's region lattice and cover its bounds")
	check(terrain.editor_control_ids == null and terrain.editor_control_weights == null and not FileAccess.file_exists(StrataStorage.control_ids_path(terrain)) and not FileAccess.file_exists(StrataStorage.control_weights_path(terrain)), "no control maps are packed or written for the final stage")
	terrain.editor_material_channels = HEGoIslandMaterials.channels()
	var composed := StrataRegions.compose_region(terrain, null, Vector2i.ZERO, terrain.region_spec())
	check(composed.get("ok", false), "the region composes the committed materials from the stack: " + str(composed.get("message")))
	if composed.get("ok", false):
		var apron: int = terrain.region_spec().maps.material_ids.apron
		check(composed.region.get_image(StrataRegions.MAP_MATERIAL_IDS, 0).get_pixel(apron, apron).r8 == 1, "the stack composition carries the assigned material id")
	for layer in terrain.get_layers():
		if layer.procedural: continue
		var saved := StrataStorage.save_layer_data(terrain, layer)
		check(saved.ok and FileAccess.file_exists(StrataStorage.layer_data_path(terrain, layer)), "a hand layer saves to its fixed file: " + String(layer.name))
	# Deferred scene fields must be restored before saving; failure cannot erase a
	# previously saved field set or trigger legacy directory discovery on load.
	var deferred := DeferredLayer.new()
	deferred.name = "DeferredFixture"
	deferred.procedural = true
	terrain.add_child(deferred)
	deferred.deferred_fields = {"height": StrataFieldData.from_field(outputs(42.0)[0])}
	var saved_signals := [0]
	deferred.procedural_fields_saved.connect(func(): saved_signals[0] += 1)
	check(StrataStorage.save_procedural_fields(terrain, deferred).ok, "save restores deferred fields")
	var deferred_folder := StrataStorage.layer_directory(terrain, deferred)
	var deferred_hashes := file_hashes(deferred_folder)
	check(deferred.save_requests == 1 and saved_signals[0] == 1 and deferred_hashes.has("height.res"), "successful deferred save emits exactly one completion signal")
	deferred.procedural_fields = {}
	deferred.restore_error = ERR_UNAVAILABLE
	check(not StrataStorage.save_procedural_fields(terrain, deferred).ok, "failed restore rejects save")
	check(file_hashes(deferred_folder) == deferred_hashes and saved_signals[0] == 1, "failed restore preserves files and emits no save signal")
	StrataStorage.load_layers(terrain)
	check(deferred.procedural_fields.is_empty(), "deferred load failure does not discover and substitute old fields")
	DirAccess.remove_absolute(ProjectSettings.globalize_path(fixture_path))
	current_scene = null; scene.free()
	remove_tree(storage)
	print("STAGE_MATERIAL_PERSISTENCE checks=%d failures=%d (failure errors above are intentional fixtures)" % [checks, failures])
	quit(1 if failures else 0)

## Asymmetric origin/spacing and a nonzero height datum make logical-index fallback observable.
func lazy_field_capture(scene: Node3D) -> void:
	var terrain := StrataTerrain3D.new()
	terrain.set_preview_enabled(false)
	terrain.base_bounds = Rect2(7, -11, 4, 6)
	scene.add_child(terrain)
	var layer := LazyLayer.new()
	layer.procedural = true
	terrain.add_child(layer)
	var image := Image.create(3, 3, false, Image.FORMAT_RF)
	for y in range(3):
		for x in range(3): image.set_pixel(x, y, Color(10.0 + 2.0 * x + 7.0 * y, 0, 0, 1))
	layer.deferred_fields = {"height": StrataFieldData.from_field({"name": "height", "image": image, "sample_origin": Vector3(7, 13, -11), "sample_step_x": Vector3(2, 0, 0), "sample_step_y": Vector3(0, 0, 3)})}
	layer.procedural_fields = {}
	var first := StrataProcedural.compile_heightfield(terrain, layer, 1.0, {"include_coverage": true})
	var second := StrataProcedural.compile_heightfield(terrain, layer, 1.0, {"include_coverage": true})
	check(first.ok and second.ok and first.image.get_data() == second.image.get_data() and first.coverage.get_data() == second.coverage.get_data(), "first lazy composition matches the already-loaded composition byte for byte")
	check(first.ok and is_equal_approx(first.image.get_pixel(2, 3).r, 32.0), "first lazy composition samples the physical world height at (9, -8), including its 13 m datum")
	for mode in ["raw", "cumulative"]:
		layer.procedural_fields = {}
		var initial := StrataProcedural.create_snapshot(layer, mode, {"channels": ["height"]})
		var repeated := StrataProcedural.create_snapshot(layer, mode, {"channels": ["height"]})
		check(initial.ok and repeated.ok, "lazy %s snapshots succeed" % mode)
		if not initial.ok or not repeated.ok: continue
		var same: bool = initial.fields.size() == repeated.fields.size()
		for index in range(initial.fields.size()):
			var have: Dictionary = initial.fields[index]
			var want: Dictionary = repeated.fields[index]
			same = same and have.sample_origin == want.sample_origin and have.sample_step_x == want.sample_step_x and have.sample_step_y == want.sample_step_y and have.attrs == want.attrs and have.image.get_size() == want.image.get_size() and have.image.get_data() == want.image.get_data()
		check(same, "first lazy %s snapshot matches the second, including basis and ownership/coverage" % mode)
		var field: Dictionary = initial.fields[0]
		check(field.sample_origin == Vector3(7, 13, -11) and field.sample_step_x == Vector3(2, 0, 0) and field.sample_step_y == Vector3(0, 0, 3) and field.image.get_size() == Vector2i(3, 3) and is_equal_approx(field.image.get_pixel(1, 1).r + field.sample_origin.y, 32.0), "first lazy %s snapshot retains the physical lattice and correct world height" % mode)
		check(StrataProcedural.token_is_current(initial.token), "first lazy %s snapshot token describes the restored fields" % mode)
	terrain.free()

## Saved fresh runtime with authoring fields deliberately deferred until queried.
func deferred_runtime(scene: Node3D, baked: StrataRuntimeData, stale := false) -> Dictionary:
	var terrain := StrataTerrain3D.new()
	terrain.set_preview_enabled(false)
	terrain.base_bounds = Rect2(-4, -4, 8, 8)
	terrain.runtime_data = baked
	terrain.runtime_bake_stale = stale
	var hand := StrataLayer.new(); terrain.add_child(hand)
	var layer := LazyLayer.new(); layer.procedural = true; terrain.add_child(layer)
	layer.deferred_fields = {"height": StrataFieldData.from_field(outputs(42.0)[0])}
	scene.add_child(terrain)
	return {"terrain": terrain, "layer": layer, "hand": hand}

func lazy_runtime_freshness(scene: Node3D) -> void:
	var source := StrataTerrain3D.new(); source.set_preview_enabled(false)
	source.base_bounds = Rect2(-4, -4, 8, 8)
	var source_layer := StrataLayer.new(); source_layer.procedural = true
	source_layer.procedural_fields = {"height": StrataFieldData.from_field(outputs(42.0)[0])}
	source.add_child(source_layer); scene.add_child(source)
	var baked := StrataBake.bake(source, {"allow_stale_procedural": true})
	check(baked.ok, "lazy freshness fixture has a saved runtime bake")
	if not baked.ok: source.free(); return
	for mode in ["fresh", "edited_after_restore", "saved_stale", "explicit_stale", "nonfield_edit", "unrelated_edit", "pending", "failed_restore"]:
		var fixture := deferred_runtime(scene, source.runtime_data, mode == "saved_stale")
		var terrain: StrataTerrain3D = fixture.terrain
		var layer: LazyLayer = fixture.layer
		check(layer.procedural_fields.is_empty(), "%s: loading a baked scene keeps authoring fields deferred" % mode)
		match mode:
			"explicit_stale": terrain.runtime_bake_stale = true
			"nonfield_edit": layer.enabled = false
			"unrelated_edit": (fixture.hand as StrataLayer).data.set_sample(&"height", Vector2i.ZERO, 7.0)
			"pending": terrain.note_runtime_change(layer, [Rect2(-4, -4, 2, 2)], PackedStringArray(["height"]))
			"failed_restore": layer.restore_error = ERR_CANT_OPEN
		var before: Variant = terrain._runtime_signature
		var restored := layer.restore_scene_fields(true)
		if mode == "fresh":
			check(restored == OK and not terrain.is_runtime_bake_stale() and terrain._runtime_signature == StrataBake.stack_signature(terrain), "a trusted first restore fills only its initially empty runtime baseline")
		elif mode == "edited_after_restore":
			(layer.procedural_fields.height as StrataFieldData).data.set_sample(&"height", Vector2i(1, 1), 99.0)
			var changed_before := StrataBake.layer_signature(layer)
			terrain.runtime_layer_fields_restored(layer, changed_before)
			check(terrain.is_runtime_bake_stale(), "restoration acknowledgement cannot absorb edits to already loaded fields")
		elif mode == "pending":
			check(terrain._runtime_signature == before and terrain.pending_runtime_changes().areas == 1 and terrain.is_runtime_bake_stale(), "a pending dirty layer cannot have its restoration acknowledged")
		elif mode == "failed_restore":
			check(restored == ERR_CANT_OPEN and layer.procedural_fields.is_empty() and terrain._runtime_signature == before, "a failed restore does not establish a new baseline")
		else:
			check(terrain.is_runtime_bake_stale(), "%s remains stale after restoring saved fields" % mode)
		terrain.free()
	source.free()
