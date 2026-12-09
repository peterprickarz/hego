extends SceneTree
## HEGo's extension points with the HEGo Strata bridge installed. Never starts Houdini:
## Strata results are fabricated and published through HEGoStrataOutput.publish, the entry
## point the bridge's output handler hands a fetched cook to.
## About 3 seconds headless on the Windows workstation. Includes persisted reload proofs,
## graph/mesh/store input races, corrupt-cache rejection and session dependency rebinding; no Houdini session.
## Needs a project with addons/hego, addons/strata and addons/hego_strata;
## demo/tests/addon_split_runner.py stages one.

var checks := 0
var failures := 0


func receiver_fixture(offset := 0.0, reversed := false) -> ArrayMesh:
	var arrays := []; arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = PackedVector3Array([Vector3(offset, 0, 0), Vector3(2, 0, 0), Vector3(0, 0, 2)])
	arrays[Mesh.ARRAY_COLOR] = PackedColorArray([Color.WHITE, Color.WHITE, Color.WHITE])
	arrays[Mesh.ARRAY_INDEX] = PackedInt32Array([0, 2, 1] if reversed else [0, 1, 2])
	var mesh := ArrayMesh.new(); mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	return mesh


func mesh_reload_proofs() -> void:
	# Artificial mesh/terrain fixtures check the bridge contract without Houdini.
	var definition := "user://mesh_reload_proof.hda"
	var saved := "user://mesh_reload_proof.res"
	var mesh_path := "user://mesh_reload_receiver.res"
	var file := FileAccess.open(definition, FileAccess.WRITE); file.store_string("mesh proof fixture"); file.close()
	var scene := Node3D.new(); root.add_child(scene)
	var terrain := StrataTerrain3D.new(); terrain.name = "Terrain"; terrain.set_preview_enabled(false); terrain.base_bounds = Rect2(0, 0, 4, 4)
	var source := StrataLayer.new(); source.name = "Source"; terrain.add_child(source)
	var flat := Image.create(5, 5, false, Image.FORMAT_RF); flat.fill(Color(4, 0, 0, 1)); source.data.replace_dense(&"height", Vector2i.ZERO, flat)
	var layer := StrataLayer.new(); layer.name = "Shared"; layer.procedural = true; layer.contribution_spacing = 1.0
	layer.contribution_rules = {"height": {"merge": "min", "composition": "add"}}; terrain.add_child(layer); scene.add_child(terrain)
	var receiver := MeshInstance3D.new(); receiver.name = "Receiver"; receiver.mesh = receiver_fixture(); scene.add_child(receiver)
	var host := HEGoNode3D.new(); host.name = "River"; host.asset_name = "Sop/mesh_proof_fixture"; scene.add_child(host)
	var settings := {"terrain_input": true, "terrain_bounds": Rect2(0, 0, 4, 4), "terrain_spacing": 1.0}
	host.input_stash = [{"inputs": ["../Terrain/Source"], "settings": settings}, {"inputs": ["../Receiver"], "settings": {}}]
	var cook := proof_cook(host, source, settings, definition)
	var evidence := HEGoStrataOutput.cached_cook_evidence(host, cook)
	check(evidence.ok, "mesh input seals uploaded terrain evidence")
	receiver.position.x = 1.0
	check(not HEGoStrataOutput.cached_cook_evidence(host, cook).ok, "mesh transform edit during cook rejects older output")
	receiver.position.x = 0.0
	var same_mesh := receiver.mesh as ArrayMesh
	var changed := receiver_fixture(0.25)
	same_mesh.clear_surfaces(); same_mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, changed.surface_get_arrays(0))
	check(not HEGoStrataOutput.cached_cook_evidence(host, cook).ok, "in-place mesh vertex edit rejects proof despite stable resource identity")
	receiver.mesh = receiver_fixture()
	check(HEGoStrataOutput.cached_cook_evidence(host, cook).ok, "identical replacement mesh preserves content proof")
	var result := HEGoStrataOutput.publish(host, [shared_volume(-2.0)], cook.hego_strata.inputs, HEGoStrataOutput.signature(host), Callable(), evidence.evidence)
	check(result.ok, "mesh-dependent contribution publishes with evidence")
	var key := String(host.get_meta(HEGoStrataOutput.CONTRIBUTOR_META))
	check(ResourceSaver.save(layer.contributions[key], saved) == OK and ResourceSaver.save(receiver.mesh, mesh_path) == OK, "mesh and contribution can be saved independently")
	receiver.mesh = ResourceLoader.load(mesh_path, "", ResourceLoader.CACHE_MODE_IGNORE)
	var record := load_proof(layer, key, saved)
	check(HEGoStrataOutput.revalidate_cached_contribution(host, layer, definition).ok and not record.stale, "identical saved mesh verifies after resource identity/path changes")
	receiver.position.z = 1.0
	check(not HEGoStrataOutput.revalidate_cached_contribution(host, layer, definition).ok, "verified-session path detects receiver transform changes")
	receiver.position.z = 0.0
	receiver.mesh = receiver_fixture(0.5)
	check(not HEGoStrataOutput.revalidate_cached_contribution(host, layer, definition).ok, "replacement receiver geometry rejects cached contribution")
	receiver.mesh = receiver_fixture(0.0, true)
	check(not HEGoStrataOutput.revalidate_cached_contribution(host, layer, definition).ok, "changed mesh triangle topology rejects cached contribution")
	receiver.mesh = null
	check(not HEGoStrataOutput.revalidate_cached_contribution(host, layer, definition).ok, "missing mesh resource rejects cached contribution")
	receiver.mesh = receiver_fixture(); scene.remove_child(receiver)
	check(not HEGoStrataOutput.revalidate_cached_contribution(host, layer, definition).ok, "missing mesh node rejects cached contribution")
	scene.add_child(receiver)
	check(HEGoStrataOutput.revalidate_cached_contribution(host, layer, definition).ok, "restoring identical explicit mesh input restores verification")
	scene.free()


## Artificial stand-in for a Copia store, reached by its API as HEGo-Strata reaches the real
## one: this test runs in projects without the Copia addon.
class StoreFixture extends Node3D:
	var data_directory := "res://store_fixture"
	func cell_points(_rect := Rect2(), _sets := PackedStringArray(), _exclude := PackedStringArray()) -> Dictionary:
		return {}


func replacement_store_proofs() -> void:
	# A placeholder definition file and the store fixture check the contract without Houdini.
	var definition := "user://replacement_store_proof.hda"
	var file := FileAccess.open(definition, FileAccess.WRITE); file.store_string("replacement proof fixture"); file.close()
	var scene := Node3D.new(); root.add_child(scene)
	var store := StoreFixture.new(); store.name = "Store"; scene.add_child(store)
	var host := HEGoNode3D.new(); host.name = "River"; host.asset_name = "Sop/replacement_proof_fixture"; scene.add_child(host)
	var settings := {"copia_input": true, "copia_replacement_only": true, "sets": ["cleared"]}
	host.input_stash = [{"inputs": ["../Store"], "settings": settings}]
	var cook := {}
	check(HEGoStrataOutput.prepare_cached_contribution(host, cook, definition).ok, "replacement-only store row prepares a reload proof")
	check(HEGoStrataOutput.cached_cook_evidence(host, cook).ok, "an unchanged store binding seals the proof")
	store.position.x = 1.0
	check(not HEGoStrataOutput.cached_cook_evidence(host, cook).ok, "moving the store during the cook rejects the proof")
	store.position.x = 0.0
	store.data_directory = "res://other_store"
	check(not HEGoStrataOutput.cached_cook_evidence(host, cook).ok, "rebinding the store's data directory rejects the proof")
	store.data_directory = "res://store_fixture"
	check(HEGoStrataOutput.cached_cook_evidence(host, cook).ok, "restoring the binding restores the proof")
	for refused: Dictionary in [{"copia_replacement_only": true, "sets": ["cleared"]}, {"copia_input": true, "copia_replacement_only": true, "sets": []},
			{"copia_input": true, "copia_replacement_only": true, "sets": ["cleared"], "points_of_sets": ["cleared"]},
			{"copia_input": true, "copia_replacement_only": true, "sets": ["cleared"], "rect": Rect2(0, 0, 4, 4)},
			{"copia_input": true, "copia_replacement_only": true, "sets": ["cleared"], "exclude_sets": ["kept"]}, {"copia_input": true, "sets": ["cleared"]}]:
		host.input_stash = [{"inputs": ["../Store"], "settings": refused}]
		check(not HEGoStrataOutput.prepare_cached_contribution(host, {}, definition).ok, "a store row that is not replacement-only whole sets is refused: %s" % [refused])
	var plain := Node3D.new(); plain.name = "Plain"; scene.add_child(plain)
	host.input_stash = [{"inputs": ["../Plain"], "settings": settings}]
	check(not HEGoStrataOutput.prepare_cached_contribution(host, {}, definition).ok, "a node without the store API is not taken for a store")
	scene.free()
	DirAccess.remove_absolute(definition)


class RefusingExtension extends HEGoCookExtension:
	func cook_prepare(_host: Node, _cook: Dictionary) -> Dictionary:
		return {"ok": false, "message": "refused for test"}


class RecordingExtension extends HEGoCookExtension:
	var prepared := 0
	var failed: Array = []
	func cook_prepare(_host: Node, _cook: Dictionary) -> Dictionary:
		prepared += 1
		return {"ok": true}
	func cook_failed(_host: Node, _cook: Dictionary, message: String) -> void:
		failed.append(message)


## Records how the cook started, then stops it before anything reaches Houdini.
class StrictnessProbe extends HEGoCookExtension:
	var strict := false
	var started: Dictionary = {}
	func cook_prepare(_host: Node, cook: Dictionary) -> Dictionary:
		strict = cook.strict
		started = cook.duplicate()
		return {"ok": false, "message": "probe stops the cook"}


func _initialize() -> void:
	run.call_deferred()


func check(value: bool, message: String) -> void:
	checks += 1
	if not value:
		failures += 1
		push_error("EXTENSION_POINTS_TEST: " + message)


## A heightfield as HEGoAssetNode.get_heightfield_fields returns it, routed to [param path].
func volume(path: String, value: float, channel := "height") -> Dictionary:
	var image := Image.create(2, 2, false, Image.FORMAT_RF); image.fill(Color(value, 0, 0))
	var attrs := {HEGoStrataOutput.ROLE_ATTR: "value", HEGoStrataOutput.CHANNEL_ATTR: channel}
	if not path.is_empty(): attrs[HEGoStrataOutput.TARGET_ATTR] = path
	return {"name": channel, "image": image, "sample_origin": Vector3.ZERO, "sample_step_x": Vector3.RIGHT, "sample_step_y": Vector3.BACK, "attrs": attrs, "coordinate_space": "sop_local"}


## A volume for the shared contribution layer: an add-composition height delta at [param origin].
func shared_volume(value: float, origin := Vector3.ZERO) -> Dictionary:
	var result := volume("../Terrain/Shared", value)
	result.sample_origin = origin
	result.attrs[HEGoStrataOutput.COMPOSITION_ATTR] = "add"
	return result


func run() -> void:
	# The demo project also has the Terrain3D bridge's handlers; the staged project has only
	# this bridge's.
	var handlers := HEGoInputNodes.extension_handlers().filter(func(handler): return handler is HEGoStrataInput)
	check(handlers.size() == 1, "HEGo discovers the bridge's terrain input handler from the class list")
	check(HEGoInputNodes.extension_handlers().has(handlers[0]) if handlers.size() == 1 else false, "handler instances are reused while the class list is unchanged")
	var outputs := HEGoOutputHandler.extension_handlers().filter(func(handler): return handler is HEGoStrataOutput)
	var listing := HEGoNode3D.new()
	check(outputs.size() == 1 and listing.output_handlers().has(outputs[0]), "HEGo discovers the bridge's terrain output handler and runs it in every cook")
	listing.free()
	check(outputs.size() == 1 and outputs[0].should_handle({"has_volumes": true}) and not outputs[0].should_handle({"has_volumes": false}) and outputs[0].should_handle({}), "the terrain output looks at every cook with volumes, or an unreadable summary")

	var scene := Node3D.new(); scene.name = "Scene"; root.add_child(scene)
	var terrain := StrataTerrain3D.new(); terrain.name = "Terrain"; terrain.base_bounds = Rect2(0, 0, 4, 4); terrain.set_preview_enabled(false)
	scene.add_child(terrain)
	var source := StrataLayer.new(); source.name = "Source"; terrain.add_child(source)
	source.data.set_sample(&"height", Vector2i.ZERO, 3.0)
	var layer := StrataLayer.new(); layer.name = "Generated"; layer.procedural = true; terrain.add_child(layer)
	var orphan := StrataLayer.new(); orphan.name = "Orphan"; scene.add_child(orphan)
	check(HEGoInputNodes.is_compatible_source(layer) and HEGoInputNodes.handler_for(layer) is HEGoStrataInput, "a terrain layer is an input HEGo can send")
	check(not HEGoInputNodes.is_compatible_source(orphan), "a layer outside a terrain is not")

	# A Strata input row alone makes the host explicit and strict; no extension child.
	var host := HEGoNode3D.new(); host.name = "Producer"; host.asset_name = "Sop/test"; scene.add_child(host)
	check(host.cook_extensions().is_empty() and not host.hego_requires_explicit_cook(), "a plain HEGo node has no extensions and recooks automatically")
	var settings := {HEGoStrataInput.SETTINGS_MARKER: true, "terrain_mode": "cumulative", "terrain_channels": "height"}
	host.input_stash = [{"inputs": ["../Terrain/Source"], "settings": settings}]
	check(host.cook_extensions().is_empty() and host.hego_requires_explicit_cook(), "a terrain input makes the host cook only on request")
	host.input_stash = [{"inputs": ["../Terrain/Renamed"], "settings": settings}]
	check(host.hego_requires_explicit_cook(), "stored terrain settings keep the rule while the source layer is missing")
	host.input_stash = [{"inputs": ["../Terrain/Source"], "settings": settings}]
	var probe := StrictnessProbe.new(); host.add_child(probe)
	await host.cook()
	check(probe.strict and probe.started.get("input_stash") == host.input_stash and probe.started.get("transform") == host.global_transform, "a terrain input makes the cook strict, and the cook records what it started from")
	host.remove_child(probe); probe.free()
	var plain := HEGoNode3D.new(); plain.name = "Plain"; plain.asset_name = "Sop/test"; scene.add_child(plain)
	var plain_probe := StrictnessProbe.new(); plain.add_child(plain_probe)
	await plain.cook()
	check(not plain_probe.strict, "a cook without terrain inputs is not strict")
	plain.remove_child(plain_probe); plain_probe.free()

	# A fabricated cook routes to the layer its volume names, in one transaction.
	var snapshot := HEGoStrataInput.snapshot(source, settings)
	var cook := {}
	HEGoStrataOutput.record_input(cook, snapshot)
	check(snapshot.ok and cook[HEGoStrataOutput.COOK_KEY].inputs == [snapshot], "an uploaded terrain input is recorded in the cook dictionary")
	var signature := HEGoStrataOutput.signature(host)
	var published := HEGoStrataOutput.publish(host, [volume("../Terrain/Generated", 7.0), volume("", 99.0, "foreign"), volume("../Terrain/Generated", 0.5, "mask")], cook[HEGoStrataOutput.COOK_KEY].inputs, signature)
	check(published.ok and layer.procedural_fields.keys() == ["height", "mask"] and not layer.procedural_stale and layer.procedural_revision == 1, "a routed result publishes every channel the HDA emits, without an allowlist, and ignores volumes without a target")
	check(is_equal_approx(layer.sample_channel(&"height", Vector2.ZERO).value, 7.0), "the published height is the routed volume's")
	check(layer.producer_path == layer.get_path_to(host) and layer.producer_id == HEGoStrataOutput.producer_id(host) and layer.producer_signature == signature and layer.source_tokens.size() == 1, "the layer records its producer, the host's signature and the inputs it was built from")
	var kept: StrataFieldData = layer.procedural_fields.height

	var missing := HEGoStrataOutput.publish(host, [volume("../Terrain/Generated", 8.0), volume("../Terrain/Missing", 8.0)], [snapshot], signature)
	check(not missing.ok and "missing" in missing.message and layer.procedural_fields.height == kept and layer.procedural_revision == 1, "a result for a missing layer is rejected and every target keeps its previous fields")
	check(layer.procedural_stale and layer.procedural_status.begins_with("Cook rejected"), "the rejection is recorded on the layers the cook was meant for")
	var manual := HEGoStrataOutput.publish(host, [volume("../Terrain/Source", 8.0)], [], signature)
	check(not manual.ok and source.procedural_fields.is_empty() and is_equal_approx(source.data.get_sample(&"height", Vector2i.ZERO), 3.0) and layer.procedural_fields.height == kept, "a result for a non-procedural layer is rejected and changes nothing")
	var cycle := HEGoStrataOutput.publish(host, [volume("../Terrain/Generated", 8.0)], [HEGoStrataInput.snapshot(layer, {"terrain_mode": "raw", "terrain_channels": "height"})], signature)
	check(not cycle.ok and "cycle" in cycle.message and layer.procedural_fields.height == kept, "a target that is also an input is rejected")
	var stale_snapshot := HEGoStrataInput.snapshot(source, settings)
	source.data.set_sample(&"height", Vector2i.ZERO, 4.0)
	var stale := HEGoStrataOutput.publish(host, [volume("../Terrain/Generated", 8.0)], [stale_snapshot], signature)
	check(not stale.ok and layer.procedural_fields.height == kept and layer.procedural_revision == 1, "a result whose input changed after its snapshot is rejected with the previous fields retained")
	var refused := HEGoStrataOutput.publish(host, [volume("../Terrain/Generated", 8.0)], [], signature, func() -> bool: return false)
	check(not refused.ok and layer.procedural_fields.height == kept, "a host that changed during the cook is rejected")

	# Freshness: Strata watches the inputs, the bridge watches the producer.
	var fresh := HEGoStrataOutput.publish(host, [volume("../Terrain/Generated", 9.0)], [HEGoStrataInput.snapshot(source, settings)], HEGoStrataOutput.signature(host))
	check(fresh.ok and not layer.procedural_stale and layer.procedural_revision == 2, "a current result publishes")
	terrain.check_procedural_sources()
	check(not layer.procedural_stale, "an unchanged input leaves the result current")
	source.data.set_sample(&"height", Vector2i.ZERO, 5.0)
	terrain.check_procedural_sources()
	check(layer.procedural_stale, "Strata marks the result stale once an input layer changes")
	HEGoStrataOutput.publish(host, [volume("../Terrain/Generated", 9.0)], [HEGoStrataInput.snapshot(source, settings)], HEGoStrataOutput.signature(host))
	check(not layer.procedural_stale and not HEGoStrataOutput.producer_changed(layer), "a fresh result matches its producer")
	host.input_stash = [{"inputs": ["../Terrain/Source"], "settings": {HEGoStrataInput.SETTINGS_MARKER: true, "terrain_mode": "raw", "terrain_channels": "height"}}]
	check(HEGoStrataOutput.producer_changed(layer) and HEGoStrataOutput.published_layers(host) == [layer], "an edited input row changes the producer's signature")
	var intent := layer.producer_intent_revision
	HEGoStrataOutput.poll(scene)
	check(layer.procedural_stale and layer.procedural_status == HEGoStrataOutput.STALE_PRODUCER and layer.producer_intent_revision == intent + 1, "the editor poll marks a layer stale when its producer changed")
	HEGoStrataOutput.watch_all(scene)
	var watched := host.cook_inputs_changed.get_connections().size()
	HEGoStrataOutput.watch_all(scene)
	check(watched == 1 and host.cook_inputs_changed.get_connections().size() == 1, "watch_all connects every HEGo node's change signal once")
	host.hego_notify_cook_inputs_changed()
	check(layer.producer_intent_revision == intent + 2, "a change the panel reports reaches the published layer at once")

	# Hooks run in child order. The extension that stops a cook records its own reason;
	# the others are told through cook_failed, and nothing reaches Houdini.
	var refusing := HEGoNode3D.new(); refusing.name = "Refusing"; refusing.asset_name = "Sop/test"; scene.add_child(refusing)
	var recorder := RecordingExtension.new(); refusing.add_child(recorder)
	var refuser := RefusingExtension.new(); refusing.add_child(refuser)
	await refusing.cook()
	check(recorder.prepared == 1 and recorder.failed == ["refused for test"] and not refusing.hego_did_last_cook_succeed(), "a refusing extension stops the cook and the others hear why")
	check(not HEGoAPI.get_singleton().is_session_active(), "no Houdini session was started")

	# The panel's input row shows the bridge's terrain options for a layer input.
	var row: Variant = load("res://addons/hego/ui/input_ui.tscn").instantiate()
	scene.add_child(row)
	row.setup("Input", PackedStringArray(["../Terrain/Generated"]), {}, host)
	var editors: Array = row.get_extension_editors()
	check(editors.size() == 1 and editors[0] is HEGoStrataInputSettings and editors[0].visible, "a terrain input row gets the bridge's settings editor")
	var row_settings: Dictionary = row.get_extension_settings()
	check(bool(row_settings.get(HEGoStrataInput.SETTINGS_MARKER, false)) and row_settings.get("terrain_mode") == "cumulative" and row.requires_explicit_cook(), "the row stores terrain settings and cooks only on request")

	# A contribution layer takes each host's cook as that host's own contribution.
	var shared := StrataLayer.new(); shared.name = "Shared"; shared.procedural = true
	shared.contribution_spacing = 1.0
	shared.contribution_rules = {"height": {"merge": "min", "composition": "add"}}
	terrain.add_child(shared)
	var river_a := HEGoNode3D.new(); river_a.name = "RiverA"; river_a.asset_name = "Sop/test"; scene.add_child(river_a)
	var river_b := HEGoNode3D.new(); river_b.name = "RiverB"; river_b.asset_name = "Sop/test"; scene.add_child(river_b)
	var first := HEGoStrataOutput.publish(river_a, [shared_volume(-1.0)], [], HEGoStrataOutput.signature(river_a))
	var key_a := String(river_a.get_meta(HEGoStrataOutput.CONTRIBUTOR_META, ""))
	check(first.ok and not key_a.is_empty() and shared.contributions.has(key_a) and shared.get_node(shared.contributions[key_a].producer_path) == river_a, "a cook into a contribution layer becomes the host's contribution, keyed by its persistent identity")
	var second := HEGoStrataOutput.publish(river_b, [shared_volume(-2.0, Vector3(2, 0, 2))], [], HEGoStrataOutput.signature(river_b))
	check(second.ok and shared.contributions.size() == 2, "a second host adds its own contribution")
	river_a.name = "RiverRenamed"
	var again := HEGoStrataOutput.publish(river_a, [shared_volume(-3.0)], [], HEGoStrataOutput.signature(river_a))
	var merged: StrataLayerData = shared.procedural_fields.height.data
	check(again.ok and shared.contributions.size() == 2 and String(river_a.get_meta(HEGoStrataOutput.CONTRIBUTOR_META)) == key_a, "a renamed host replaces its own contribution")
	check(merged.get_sample(&"height", Vector2i(0, 0)) == -3.0 and merged.get_sample(&"height", Vector2i(2, 2)) == -2.0, "recooking one host leaves the other's contribution in place")
	var copy := river_a.duplicate() as HEGoNode3D; copy.name = "RiverCopy"; scene.add_child(copy)
	var copied := HEGoStrataOutput.publish(copy, [shared_volume(-4.0, Vector3(1, 0, 1))], [], HEGoStrataOutput.signature(copy))
	check(copied.ok and shared.contributions.size() == 3 and String(copy.get_meta(HEGoStrataOutput.CONTRIBUTOR_META)) != key_a and merged.get_sample(&"height", Vector2i(0, 0)) == -3.0, "a duplicated host gets its own identity instead of replacing the original's contribution")
	# Renamed and moved after cooking, then duplicated: the recorded path no longer names the
	# original, which is still known by instance, so the copy gets its own identity again.
	var holder := Node3D.new(); holder.name = "Holder"; scene.add_child(holder)
	river_a.name = "RiverMoved"; river_a.reparent(holder)
	var moved_copy := river_a.duplicate() as HEGoNode3D; moved_copy.name = "RiverMovedCopy"; scene.add_child(moved_copy)
	var revision_a: int = shared.contributions[key_a].revision
	var moved_copied := HEGoStrataOutput.publish(moved_copy, [shared_volume(-6.0, Vector3(5, 0, 5))], [], HEGoStrataOutput.signature(moved_copy))
	var moved_key := String(moved_copy.get_meta(HEGoStrataOutput.CONTRIBUTOR_META))
	check(moved_copied.ok and moved_key != key_a and shared.contributions.has(moved_key) and shared.contributions[key_a].revision == revision_a and StrataContributions.producer_of(shared, shared.contributions[key_a]) == river_a and merged.get_sample(&"height", Vector2i(0, 0)) == -3.0, "a copy of a renamed and moved host gets its own identity; the original keeps its contribution")
	check(StrataContributions.remove(shared, moved_key).ok, "the copy's contribution is removed explicitly")
	moved_copy.free()
	river_a.reparent(scene); river_a.name = "RiverRenamed"; holder.free()
	var empty_marker := {"name": "empty", "attrs": {HEGoStrataOutput.TARGET_ATTR: "../Terrain/Shared", HEGoStrataOutput.EMPTY_ATTR: 1, HEGoStrataOutput.ROLE_ATTR: "empty"}}
	var emptied := HEGoStrataOutput.publish(river_b, [empty_marker], [], HEGoStrataOutput.signature(river_b))
	check(emptied.ok and shared.contributions.size() == 2 and not merged.has_sample(&"height", Vector2i(3, 3)) and merged.get_sample(&"height", Vector2i(2, 2)) == -4.0, "an explicit-empty cook removes the host's contribution")
	var mixed := HEGoStrataOutput.publish(river_a, [shared_volume(-5.0), volume("../Terrain/Generated", 1.0)], [], HEGoStrataOutput.signature(river_a))
	check(not mixed.ok and merged.get_sample(&"height", Vector2i(0, 0)) == -3.0, "a cook cannot mix contribution and complete-field targets")
	check(not shared.contributions[key_a].stale, "the latest contribution is current")
	river_a.input_stash = [{"inputs": ["../Terrain/Source"], "settings": settings}]
	HEGoStrataOutput.poll(scene)
	check(shared.contributions[key_a].stale and shared.procedural_stale and HEGoStrataOutput.contributions_of(river_a).size() == 1, "the editor poll marks a contribution stale when its producer changed")
	# After a reload nothing is known by instance; here the recorded path is stale too (renamed
	# before saving). The poll binds the one node carrying the identity, so a later copy is still
	# told apart from it.
	var record: StrataContribution = shared.contributions[key_a]
	record.producer_instance = 0; record.producer_path = NodePath("../../RenamedBeforeSaving")
	HEGoStrataOutput.poll(scene)
	check(StrataContributions.producer_of(shared, record) == river_a, "the poll binds the single node carrying a contribution's identity")
	var late_copy := river_a.duplicate() as HEGoNode3D; late_copy.name = "LateCopy"; scene.add_child(late_copy)
	var late := HEGoStrataOutput.publish(late_copy, [shared_volume(-7.0, Vector3(6, 0, 6))], [], HEGoStrataOutput.signature(late_copy))
	check(late.ok and String(late_copy.get_meta(HEGoStrataOutput.CONTRIBUTOR_META)) != key_a and shared.contributions[key_a] == record, "a copy made after the reload gets its own identity")
	# Unbound and carried by two nodes: neither can be told to be the original, so the cook is
	# refused and the contribution stays.
	record.producer_instance = 0
	var twin := river_a.duplicate() as HEGoNode3D; twin.name = "Twin"; scene.add_child(twin)
	var revision_before: int = record.revision
	var ambiguous := HEGoStrataOutput.publish(twin, [shared_volume(-8.0)], [], HEGoStrataOutput.signature(twin))
	check(not ambiguous.ok and String(twin.get_meta(HEGoStrataOutput.CONTRIBUTOR_META)) == key_a and shared.contributions[key_a] == record and record.revision == revision_before and merged.get_sample(&"height", Vector2i(0, 0)) == -3.0, "an ambiguous duplicate is refused instead of replacing the contribution")
	twin.free()
	check(StrataContributions.remove(shared, String(late_copy.get_meta(HEGoStrataOutput.CONTRIBUTOR_META))).ok, "the post-reload copy is retired independently")
	late_copy.free()
	StrataContributions.bind_producer(record, river_a)
	check(StrataContributions.set_enabled(shared, key_a, false).ok and StrataContributions.set_enabled(shared, key_a, true).ok and StrataContributions.producer_of(shared, shared.contributions[key_a]) == river_a, "lifecycle toggles preserve the bound identity of a renamed producer")
	check(StrataContributions.replace(shared, key_a, record).ok and StrataContributions.producer_of(shared, shared.contributions[key_a]) == river_a, "restoring a contribution preserves its bound producer identity")
	var retired := HEGoStrataOutput.retire(river_a)
	check(retired.size() == 1 and retired[0].ok and not shared.contributions.has(key_a) and shared.contributions.size() == 1 and not merged.has_sample(&"height", Vector2i(0, 0)), "retiring a host removes exactly its contributions")
	var copy_key := String(copy.get_meta(HEGoStrataOutput.CONTRIBUTOR_META))
	copy.free()
	check(shared.contributions.has(copy_key), "a producer leaving the tree does not remove its contribution")
	river_a.free(); river_b.free()

	scene.free()
	reload_proofs()
	mesh_reload_proofs()
	replacement_store_proofs()
	print("HEGO_EXTENSION_POINTS_TEST: %s (%d checks, %d failures)" % ["PASS" if failures == 0 else "FAIL", checks, failures])
	quit(0 if failures == 0 else 1)


func proof_cook(host: HEGoNode3D, source: StrataLayer, settings: Dictionary, definition: String) -> Dictionary:
	var cook := {}
	var prepared := HEGoStrataOutput.prepare_cached_contribution(host, cook, definition)
	check(prepared.ok, "explicit inputs and bounded terrain prepare reload evidence")
	var snapshot := HEGoStrataInput.snapshot(source, settings)
	snapshot.reload_source = HEGoStrataOutput.reload_source(host, source, settings)
	HEGoStrataOutput.record_input(cook, snapshot)
	return cook


func load_proof(layer: StrataLayer, key: String, path: String) -> StrataContribution:
	var record := ResourceLoader.load(path, "", ResourceLoader.CACHE_MODE_IGNORE) as StrataContribution
	layer.contributions = {key: record}
	layer.procedural_fields = {}
	StrataContributions.loaded(layer)
	# A fresh process has no session dependency registry.
	var owner := StrataContributions._owner_key(layer)
	StrataContributions._reads.erase(owner)
	StrataProcedural._reads.erase(owner)
	StrataProcedural._owners.erase(layer.get_instance_id())
	return record


func reload_proofs() -> void:
	# Artificial definition bytes exercise content identity; this never loads an HDA.
	var definition := "user://strata_reload_proof.hda"
	var saved := "user://strata_reload_proof.res"
	var file := FileAccess.open(definition, FileAccess.WRITE); file.store_string("saved definition v1"); file.close()
	var scene := Node3D.new(); root.add_child(scene)
	var terrain := StrataTerrain3D.new(); terrain.name = "Terrain"; terrain.set_preview_enabled(false); terrain.base_bounds = Rect2(0, 0, 4, 4)
	var source := StrataLayer.new(); source.name = "Source"; terrain.add_child(source)
	var flat := Image.create(5, 5, false, Image.FORMAT_RF); flat.fill(Color(4, 0, 0, 1))
	source.data.replace_dense(&"height", Vector2i.ZERO, flat)
	var layer := StrataLayer.new(); layer.name = "Shared"; layer.procedural = true; layer.contribution_spacing = 1.0
	layer.contribution_rules = {"height": {"merge": "min", "composition": "add"}}
	terrain.add_child(layer); scene.add_child(terrain)
	var graph := HEGoGraph3D.new(); graph.name = "Guide"; graph.points = PackedVector3Array([Vector3.ZERO, Vector3(2, 0, 2)]); graph.connections = PackedInt32Array([0, 1]); scene.add_child(graph)
	var host := HEGoNode3D.new(); host.name = "River"; host.asset_name = "Sop/proof_fixture"; scene.add_child(host)
	var settings := {"terrain_input": true, "terrain_bounds": Rect2(0, 0, 4, 4), "terrain_spacing": 1.0}
	host.input_stash = [{"inputs": ["../Guide"], "settings": {}}, {"inputs": ["../Terrain/Source"], "settings": settings}]
	var cook := proof_cook(host, source, settings, definition)
	var evidence := HEGoStrataOutput.cached_cook_evidence(host, cook)
	check(evidence.ok and not evidence.evidence.is_empty(), "proof seals actual uploaded source fields")
	graph.points[0] = Vector3(1, 0, 0)
	check(not HEGoStrataOutput.cached_cook_evidence(host, cook).ok, "graph edit during cook rejects proof before publication")
	graph.points[0] = Vector3.ZERO
	file = FileAccess.open(definition, FileAccess.WRITE); file.store_string("edited during cook"); file.close()
	check(not HEGoStrataOutput.cached_cook_evidence(host, cook).ok, "definition edit during cook rejects proof")
	file = FileAccess.open(definition, FileAccess.WRITE); file.store_string("saved definition v1"); file.close()
	var result := HEGoStrataOutput.publish(host, [shared_volume(-2.0)], cook.hego_strata.inputs, HEGoStrataOutput.signature(host), Callable(), evidence.evidence)
	check(result.ok, "proof-bearing publication succeeds")
	var key := String(host.get_meta(HEGoStrataOutput.CONTRIBUTOR_META))
	check(ResourceSaver.save(layer.contributions[key], saved) == OK, "reload receipt persists with bounded contribution data")
	var record := load_proof(layer, key, saved)
	var output_digest := StrataContributions.contribution_digest(record)
	var revision := record.revision
	var dirty_before := terrain.pending_runtime_changes().duplicate(true)
	check(record.reload_pending and record.stale and record.source_tokens.is_empty(), "reload starts unverified without session tokens")
	check(HEGoStrataOutput.revalidate_cached_contribution(host, layer, definition).ok and not record.stale and record.sources_current(), "identical saved input and output verify without recook")
	check(record.revision == revision and StrataContributions.contribution_digest(record) == output_digest and terrain.pending_runtime_changes() == dirty_before, "verification changes no samples, revision or pending runtime edits")
	var reads: Dictionary = StrataContributions._reads.get(StrataContributions._owner_key(layer), {})
	check(reads.has(key) and reads[key].size() == 1 and reads[key][0].get_ref() == source, "verification restores committed dependency read set")
	graph.points[0] = Vector3(1, 0, 0)
	check(not HEGoStrataOutput.revalidate_cached_contribution(host, layer, definition).ok, "verified-session fast path still rejects changed graph payload")
	graph.points[0] = Vector3.ZERO
	layer.contribution_rules.height.merge = "max"
	check(not HEGoStrataOutput.revalidate_cached_contribution(host, layer, definition).ok, "verified-session fast path still checks target contract")
	layer.contribution_rules.height.merge = "min"
	source.data.set_sample(&"height", Vector2i.ZERO, 6.0)
	check(not record.sources_current() and not HEGoStrataOutput.revalidate_cached_contribution(host, layer, definition).ok, "rebound tokens detect subsequent source edits")
	source.data.set_sample(&"height", Vector2i.ZERO, 4.0)
	record = load_proof(layer, key, saved)
	graph.points[0] = Vector3(1, 0, 0)
	check(not HEGoStrataOutput.revalidate_cached_contribution(host, layer, definition).ok and record.stale, "offline guide edits retain stale cached output")
	graph.points[0] = Vector3.ZERO
	graph.point_attribs = {"width": PackedFloat32Array([1.0, 2.0])}
	check(not HEGoStrataOutput.revalidate_cached_contribution(host, layer, definition).ok, "offline graph attributes are part of proof")
	graph.point_attribs = {}
	scene.remove_child(graph)
	check(not HEGoStrataOutput.revalidate_cached_contribution(host, layer, definition).ok, "missing graph input fails closed")
	scene.add_child(graph)
	host.parm_stash = PackedByteArray([1, 2])
	check(not HEGoStrataOutput.revalidate_cached_contribution(host, layer, definition).ok, "offline parameters are part of proof")
	host.parm_stash = PackedByteArray()
	file = FileAccess.open(definition, FileAccess.WRITE); file.store_string("saved definition v2"); file.close()
	check(not HEGoStrataOutput.revalidate_cached_contribution(host, layer, definition).ok, "offline definition bytes are part of proof")
	file = FileAccess.open(definition, FileAccess.WRITE); file.store_string("saved definition v1"); file.close()
	source.data.set_sample(&"height", Vector2i.ZERO, 9.0)
	check(not HEGoStrataOutput.revalidate_cached_contribution(host, layer, definition).ok and record.stale, "offline terrain samples reject even with unchanged saved paths")
	source.data.set_sample(&"height", Vector2i.ZERO, 4.0)
	record.data.set_sample(&"height", Vector2i.ZERO, -99.0)
	check(not HEGoStrataOutput.revalidate_cached_contribution(host, layer, definition).ok and record.data.get_sample(&"height", Vector2i.ZERO) == -99.0, "finite altered cached samples fail output proof without mutation")
	record = load_proof(layer, key, saved)
	layer.contribution_rules.height.merge = "max"
	check(not HEGoStrataOutput.revalidate_cached_contribution(host, layer, definition).ok, "changed target rules fail proof")
	layer.contribution_rules.height.merge = "min"
	StrataContributions.mark_stale(layer, key, "Explicit producer invalidation")
	check(not record.reload_pending and not HEGoStrataOutput.revalidate_cached_contribution(host, layer, definition).ok, "explicit invalidation cannot be overridden by reload proof")
	record = load_proof(layer, key, saved)
	var valid_receipt := record.reload_receipt.duplicate(true)
	for name in ["version", "target", "output"]:
		record.reload_receipt[name] = {"invalid": true}
		check(not HEGoStrataOutput.revalidate_cached_contribution(host, layer, definition).ok and record.stale, "malformed receipt %s fails without a script error" % name)
		record.reload_receipt = valid_receipt.duplicate(true)
	record.reload_receipt["evidence"] = "corrupt scalar"
	check(not HEGoStrataOutput.revalidate_cached_contribution(host, layer, definition).ok and record.stale, "malformed receipt evidence fails without a script error")
	record.reload_receipt["evidence"] = {"producer": "corrupt nested scalar", "sources": false}
	check(not HEGoStrataOutput.revalidate_cached_contribution(host, layer, definition).ok and record.stale, "malformed nested receipt values fail without a script error")
	record.reload_receipt = {}
	check(not HEGoStrataOutput.revalidate_cached_contribution(host, layer, definition).ok and record.stale, "legacy cache without receipt requires recook")
	record = load_proof(layer, key, saved)
	var pending := StrataContributions.begin(host, key, [layer], [])
	check(pending.ok and not HEGoStrataOutput.revalidate_cached_contribution(host, layer, definition).ok, "verification cannot override a pending cook")
	StrataContributions.reject(pending, "fixture cancelled")
	record = load_proof(layer, key, saved)
	record.producer_path = NodePath("../../MissingProducer")
	check(not HEGoStrataOutput.revalidate_cached_contribution(host, layer, definition).ok or StrataContributions.producer_of(layer, record) == host, "orphan resolution uses unique saved identity, never guesses")
	host.remove_meta(HEGoStrataOutput.CONTRIBUTOR_META)
	check(not HEGoStrataOutput.revalidate_cached_contribution(host, layer, definition).ok, "orphan with no identity holder cannot be verified")
	host.set_meta(HEGoStrataOutput.CONTRIBUTOR_META, key)
	var twin := host.duplicate() as HEGoNode3D; scene.add_child(twin)
	record = load_proof(layer, key, saved)
	check(not HEGoStrataOutput.revalidate_cached_contribution(host, layer, definition).ok, "duplicate producer identity refuses cached reuse")
	twin.free()
	layer.contributions = {}
	check(not HEGoStrataOutput.revalidate_cached_contribution(host, layer, definition).ok, "missing contribution fails closed")
	check(not HEGoStrataOutput.prepare_cached_contribution(host, {}, "user://absent_definition_for_proof.hda").ok, "missing definition fails closed")
	scene.free()
	DirAccess.remove_absolute(saved); DirAccess.remove_absolute(definition)
