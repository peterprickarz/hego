@tool
class_name HEGoCopiaGroup
extends HEGoCookExtension

## Publishes one HDA's local placements as a scene-owned [CopiaInstanceGroup3D].
##
## Add this directly under a [HEGoNode3D] to replace its [HEGoCopiaOutput] set writes.
## The extension converts the entire result before HEGo removes the previous output.
## Each successful cook creates [code]Outputs/Instances[/code] with a fresh embedded
## [CopiaInstanceData]. A valid empty output replaces the previous placements too.
## Put this child before extensions that read the Copia report in [code]cook_finished[/code].
## The host's [code]hegocopia[/code] options still select extra attributes.

const Bridge := preload("res://addons/hego_copia/hego_copia_output.gd")
const Group := preload("res://addons/copia/copia_instance_group_3d.gd")
const Data := preload("res://addons/copia/copia_instance_data.gd")
const _PENDING := &"_hego_copia_group"

## Path from this extension to a [CopiaStore3D] with scene groups enabled.
## Leave blank to bind to the only enabled store or to cook a standalone scene.
@export var store: NodePath


func cook_prepare(_host: Node, cook: Dictionary) -> Dictionary:
	if cook.has(_PENDING):
		return _fail(cook, "Only one HEGoCopiaGroup can publish this host's instances.")
	cook.strict = true
	cook[_PENDING] = {}
	return {"ok": true}


func skips_output_handler(handler: Variant, _cook: Dictionary) -> bool:
	return handler is Bridge


func cook_commit(context: HEGoOutputContext) -> Dictionary:
	var result := await _read_points(context)
	if not result.ok:
		return _fail(context.cook_state, result.message)
	var host := context.host
	var target: Node = null
	if not store.is_empty():
		target = get_node_or_null(store)
		if not Bridge.is_store(target) or not target.is_in_group(Group.STORES) or target.get_world_3d() != host.get_world_3d():
			return _fail(context.cook_state, "Choose a Copia store with instance groups enabled at '%s'." % store)
	else:
		for node in get_tree().get_nodes_in_group(Group.STORES):
			if node.get_world_3d() == host.get_world_3d():
				if target != null:
					return _fail(context.cook_state, "Several Copia stores accept instance groups. Choose one on %s." % name)
				target = node

	if target != null and (target.data_directory.is_empty() or is_zero_approx(target.global_basis.determinant())):
		return _fail(context.cook_state, "The Copia store needs a data directory and an invertible transform.")
	var data := Data.new()
	data.points = target.prepare_instance_group(result.points) if target != null else result.points
	var error := data.validate()
	if not error.is_empty():
		return _fail(context.cook_state, error)
	var previous := host.get_node_or_null("Outputs/Instances") as Group
	var old_store := previous.get_store() if previous != null else null
	# HEGo frees Outputs before awaiting the mesh handlers. Keep the editor from
	# publishing that temporary absence, even during a long mixed-output cook.
	var stores: Array[Node] = []
	if target != null:
		stores.append(target)
	if old_store != null and old_store != target:
		stores.append(old_store)
	for destination in stores:
		destination.begin_instance_group_batch()
	var abandoned := _abandon.bind(stores)
	tree_exiting.connect(abandoned, CONNECT_ONE_SHOT)
	context.cook_state[_PENDING] = {
		"stores": stores, "abandoned": abandoned,
		"data": data, "target": target, "explicit": not store.is_empty(),
		"visible": previous == null or previous.visible, "skipped_count": result.skipped_count,
	}
	return {"ok": true}


func cook_finished(context: HEGoOutputContext) -> Dictionary:
	var state := context.cook_state
	var pending: Dictionary = state[_PENDING]
	if pending.target != null and not is_instance_valid(pending.target):
		_close_batches(state)
		return _fail(state, "The Copia store was removed during the cook.")
	var outputs := context.outputs_root()
	if outputs.has_node("Instances"):
		_close_batches(state)
		return _fail(state, "Another output already uses the reserved path Outputs/Instances.")
	var group := Group.new()
	group.name = "Instances"
	group.data = pending.data
	group.visible = pending.visible
	if pending.explicit:
		group.store = NodePath("../" + str(outputs.get_path_to(pending.target)))
	outputs.add_child(group)
	context.own(group)
	# The editor sets both owners. A headless cook must also survive PackedScene.pack().
	if outputs.owner == null:
		outputs.owner = context.host.owner if context.host.owner != null else context.host
	if group.owner == null:
		group.owner = outputs.owner

	var report := _report()
	state[Bridge.REPORT_KEY] = report
	report.point_count = group.instance_count
	report.skipped_count = pending.skipped_count
	_close_batches(state, report)
	return {"ok": report.errors.is_empty(), "message": ", ".join(report.errors)}


func cook_failed(_host: Node, cook: Dictionary, _message: String) -> void:
	_close_batches(cook)


# A different extension can reject either side of publication. Consume the batch
# exactly once, including when a later cook_finished rejects an already synced cook.
func _close_batches(state: Dictionary, report := {}) -> void:
	var pending: Dictionary = state.get(_PENDING, {})
	if not pending.has("stores"):
		return
	if tree_exiting.is_connected(pending.abandoned):
		tree_exiting.disconnect(pending.abandoned)
	var stores: Array = pending.stores
	pending.erase("stores")
	while not stores.is_empty():
		var destination: Variant = stores.pop_front()
		if not is_instance_valid(destination):
			continue
		var written: Dictionary = destination.end_instance_group_batch()
		if report.is_empty():
			if not written.ok:
				push_error("HEGo Copia: " + str(written.error))
			continue
		var path := str(Bridge.scene_root(get_parent()).get_path_to(destination))
		report.stores[path] = {"ok": written.ok, "write": written, "errors": [],
			"point_count": report.point_count if destination == pending.target else 0, "clear_count": 0,
			"skipped_count": report.skipped_count}
		if not written.ok:
			var message := "%s: %s" % [path, written.get("error", "Copia instance group sync failed")]
			report.stores[path].errors.append(message)
			report.errors.append(message)


# Removing the host while HEGo is awaiting a task may stop the coroutine entirely.
# Reconcile after tree exit so the store sees the final scene.
func _abandon(stores: Array[Node]) -> void:
	while not stores.is_empty():
		var destination: Variant = stores.pop_front()
		if is_instance_valid(destination):
			destination.call_deferred("end_instance_group_batch")


# Use the same native conversion as direct set writes. The group owns all placements.
# Set names and store routes never reach the resource, and no clear is applied.
func _read_points(context: HEGoOutputContext) -> Dictionary:
	var empty := {"ok": true, "points": {}, "skipped_count": 0}
	if not HEGoNodeUtil.output_has_attribute(context.summary, "point_attributes", Bridge.OBJECT_ATTRIB):
		return empty
	var fetched := await HEGoNodeUtil.checked_task(context.host, context.asset.get_point_output())
	if not fetched.ok:
		return fetched
	var output: HEGoPointOutput = fetched.value
	if output == null or not output.is_valid():
		return {"ok": false, "message": "Cannot read the cooked Copia point output."}
	if not output.has_attribute(Bridge.OBJECT_ATTRIB) or output.get_point_count() == 0:
		return empty

	var options := Bridge.options_of(context.host, context.cook_state)
	var names := PackedStringArray()
	var extras := PackedStringArray()
	for attribute: String in Bridge.NAMES.values():
		if attribute != Bridge.NAMES["set"] and output.has_attribute(attribute):
			names.append(attribute)
	for attribute: String in options.get("extra_attributes", PackedStringArray()):
		if attribute != Bridge.STORE_ATTRIB and not Bridge.NAMES.values().has(attribute) and output.has_attribute(attribute) and not names.has(attribute):
			names.append(attribute)
			extras.append(attribute)
	var loaded := await HEGoNodeUtil.checked_task(context.host, output.load_attributes(names))
	if not loaded.ok:
		return loaded
	var columns := {}
	for attribute in names:
		columns[attribute] = output.get_attribute(attribute)
		if columns[attribute].size() != output.get_point_count():
			return {"ok": false, "message": "Incomplete Copia attribute '%s'." % attribute}
	var converted: Variant = Bridge.native_static("CopiaPoints", "from_attributes", [columns, Bridge.NAMES, extras])
	if not converted is Dictionary:
		return {"ok": false, "message": "The Copia native library is not loaded."}
	if not converted.errors.is_empty():
		return {"ok": false, "message": ", ".join(converted.errors)}
	converted.points.erase("set_names")
	converted.points.erase("set")
	return {"ok": true, "points": converted.points, "skipped_count": converted.skipped_count + converted.clear_count}


static func _report() -> Dictionary:
	return {"stores": {}, "errors": [], "warnings": [], "point_count": 0, "clear_count": 0, "skipped_count": 0}


static func _fail(cook: Dictionary, message: String) -> Dictionary:
	var report := _report()
	report.errors.append(message)
	cook[Bridge.REPORT_KEY] = report
	push_error("HEGo Copia: " + message)
	return {"ok": false, "message": message}
