@tool
class_name HEGoStrataOutput
extends HEGoOutputHandler
## Publishes the heightfields a cook outputs into Strata terrain layers.
##
## HEGo runs it because it extends [HEGoOutputHandler]; neither HEGo nor Strata names it.
## A volume names its target with the primitive attribute hegostrata_layer_path, a path
## resolved like an input path (relative to the HEGo node, or to the edited or running
## scene); the HDA usually writes it from a target_layer_path parameter. Volumes without it
## belong to other handlers and are left alone. Every target must be a procedural
## [StrataLayer] of a [StrataTerrain3D], and every channel the HDA emits for it is accepted.
##
## One cook is one [StrataProcedural] transaction over all its targets: every target
## receives a complete validated result, or none does and each keeps its previous one. The
## Strata layers the host read as inputs ([HEGoStrataInput]) are the transaction's read
## set, so a result built from an input that changed while Houdini cooked is rejected, as is
## one whose target is also one of its inputs. A committed layer records the host in
## [member StrataLayer.producer_path] and [member StrataLayer.producer_id], the inputs it was
## built from, and the host's [method signature]; the bridge's editor plugin uses these to
## mark it stale when the host changes ([method poll]), and Strata itself when an input does.
##
## A target that is a contribution layer ([method StrataLayer.is_contribution_layer]) receives the
## cook as this host's contribution instead ([StrataContributions]): it replaces only what this
## host contributed before, other hosts' contributions stay, and an explicit-empty result removes
## it. The contributor identity is [method contributor_key], kept in the host's metadata so it
## survives renaming and moving the node. A cook targets either contribution layers or ordinary
## procedural layers, not both. An optional integer primitive attribute
## hegostrata_contribution_priority orders contributions for the priority merge rule.

## Strata stores its field metadata under plain keys (role, channel, ...). In Houdini the
## same values are primitive attributes with this prefix, so they cannot collide with an
## HDA's own attributes.
const ATTR_PREFIX := "hegostrata_"
const STRATA_KEYS := ["layer_path", "empty", "role", "channel", "composition", "snapshot_mode", "resampled_spacing", "contribution_priority"]
const TARGET_ATTR := "hegostrata_layer_path"
const EMPTY_ATTR := "hegostrata_empty"
const COMPOSITION_ATTR := "hegostrata_composition"
const ROLE_ATTR := "hegostrata_role"
const CHANNEL_ATTR := "hegostrata_channel"
const PRIORITY_ATTR := "hegostrata_contribution_priority"
## Primitive attributes fetched with every field.
const FETCHED_ATTRS := [TARGET_ATTR, EMPTY_ATTR, COMPOSITION_ATTR, ROLE_ATTR, CHANNEL_ATTR, PRIORITY_ATTR]
## Host metadata holding its persistent contributor identity (see [method contributor_key]).
const CONTRIBUTOR_META := &"hegostrata_contributor_id"
## Key the bridge keeps its per-cook state under in the shared cook dictionary
## ([member HEGoOutputContext.cook_state]): [code]inputs[/code], the snapshots
## [HEGoStrataInput] uploaded.
const COOK_KEY := "hego_strata"
## Category this file logs under, shown in the session panel filter.
const LOG_CATEGORY := "terrain"
## Status a published layer gets when its producer's inputs or parameters change.
const STALE_PRODUCER := "Producer inputs/parameters changed; explicit recook required"


# ─────────────────────────────────────────────
# HEGoOutputHandler
# ─────────────────────────────────────────────

func output_phase() -> String:
	return "strata_output"


## Any cook with volumes may carry Strata targets; [method handle] looks for them.
func should_handle(summary: Dictionary) -> bool:
	return HEGoNodeUtil.output_has(summary, "has_volumes")


## Compatibility output-handler entry point: publishes and logs the result. To gate the
## replacement of HEGo's Outputs subtree, call commit_cook from a cook extension instead.
func handle(context: HEGoOutputContext) -> void:
	_report(context.host, await commit_cook(context))


## Fetches this cook's Strata volumes, validates its captured inputs/parameters and publishes
## all targets in one transaction. Returns the actual {ok, message, ...} publication result;
## no Strata targets is a successful no-op. A rejection records its reason on the targets (or
## the host's previous targets when none resolve) and preserves their previous layer content.
## An HEGoCookExtension may await this in cook_commit, before Outputs is replaced, and return
## its result to reject that replacement on failure. Such callers must skip this output
## handler for that cook via skips_output_handler, so fields are fetched and published once.
## Optional [param accept_guard] is a synchronous caller dependency check. It runs after
## every asynchronous fetch and again at the transaction boundary; false rejects all targets.
## This method does not log the result; the caller decides how to report it.
func commit_cook(context: HEGoOutputContext, accept_guard: Callable = Callable()) -> Dictionary:
	var host := context.host
	# A cheap metadata probe first, so a cook whose volumes are not Strata's never pays for
	# the full strict sample fetch.
	var layers: Variant = await context.await_task(context.asset.get_heightfield_layers(PackedStringArray([TARGET_ATTR])))
	if layers is Array and not layers.any(_names_target):
		return {"ok": true, "message": "No Strata targets in this cook"}
	var fetched := await HEGoNodeUtil.checked_task(host, context.asset.get_heightfield_fields(PackedStringArray(FETCHED_ATTRS)))
	if not fetched.ok or not fetched.value is Array:
		return _refuse(host, [], "Strict heightfield fetch failed: " + String(fetched.get("message", "unreadable result")))
	var fields: Array = fetched.value.filter(func(field): return field is Dictionary and not String(field.get("attrs", {}).get(TARGET_ATTR, "")).is_empty())
	if fields.is_empty():
		return {"ok": true, "message": "No Strata targets in this cook"}
	# What the cook started from, as HEGoNode3D.cook recorded it. A host that changed while
	# Houdini cooked, or a Houdini node whose parameters no longer match, makes the result
	# stale before it is published.
	var cook := context.cook_state
	var cooked := _signature_of(_asset_name(host), cook.get("parm_stash", host.get("parm_stash")), cook.get("input_stash", host.get("input_stash")), cook.get("transform", _transform_of(host)))
	var unchanged := cooked == signature(host)
	if unchanged and cook.has("parm_stash"):
		var preset := await HEGoNodeUtil.checked_task(host, context.asset.get_preset())
		unchanged = preset.ok and preset.value is PackedByteArray and preset.value == cook.parm_stash
	if not unchanged:
		return _refuse(host, fields, "The HEGo node's parameters, inputs or transform changed during this cook")
	var proof := cached_cook_evidence(host, cook)
	if not proof.ok: return _refuse(host, fields, proof.message)
	var guard := func() -> bool: return signature(host) == cooked and (not accept_guard.is_valid() or bool(accept_guard.call()))
	return publish(host, fields, cook.get(COOK_KEY, {}).get("inputs", []), cooked, guard, proof.evidence)


# ─────────────────────────────────────────────
# Publishing (also usable without Houdini)
# ─────────────────────────────────────────────

## Routes [param fields], as [method HEGoAssetNode.get_heightfield_fields] returns them, to
## the layers their hegostrata_layer_path names and publishes them in one transaction by
## [param host]. [param inputs] are the snapshots the result was built from
## ([method HEGoStrataInput.snapshot]); [param host_signature] is recorded on every published
## layer; [param guard], when valid, must still return true at commit. Fields without a
## target path are ignored. Needs no Houdini session, so tests and fixtures publish through
## it with fields of their own. Returns the transaction's [code]{ok, message}[/code].
static func publish(host: Node, fields: Array, inputs: Array, host_signature: Dictionary = {}, guard: Callable = Callable(), reload_evidence: Dictionary = {}) -> Dictionary:
	if not host is Node3D or not host.is_inside_tree() or not _valid_transform(host.global_transform):
		return _refuse(host, fields, "HEGo terrain hosts must be in the scene with translation/yaw and unit scale")
	var routed := route_fields(host, fields)
	if not routed.ok:
		return _refuse(host, fields, routed.message)
	if routed.targets.is_empty():
		return {"ok": true, "message": "No Strata targets in this cook"}
	if guard.is_valid() and not bool(guard.call()):
		return _refuse(host, fields, "The HEGo node changed during this cook")
	var shared: Array = []
	for target in routed.targets:
		if (target.layer as StrataLayer).is_contribution_layer(): shared.append(target.layer)
	if not shared.is_empty():
		if shared.size() != routed.targets.size():
			return _refuse(host, fields, "A cook publishes either to contribution layers or to ordinary procedural layers, not both")
		var context := {"guard": guard, "signature": host_signature, "priority": _priority_of(fields), "reload_evidence": reload_evidence}
		var key := contributor_key(host, shared)
		if key.is_empty():
			return _refuse(host, fields, "Another node carries this node's contributor identity (%s) and the recorded producer cannot be resolved, so which one is the copy is unknown; clear that metadata on the copy" % String(host.get_meta(CONTRIBUTOR_META, "")))
		var contribution := StrataContributions.begin(host, key, shared, inputs, context)
		if not contribution.ok:
			return _refuse(host, fields, contribution.message)
		return StrataContributions.commit(contribution, routed.results)
	var ticket := StrataProcedural.begin_transaction(host, producer_id(host), routed.targets, inputs, {"guard": guard, "signature": host_signature})
	if not ticket.ok:
		return _refuse(host, fields, ticket.message)
	return StrataProcedural.commit_fields(ticket, routed.results)


## Groups [param fields] per target layer and converts each to the target terrain's frame.
## Returns [code]{ok, targets, results}[/code]: [code]targets[/code] as
## [method StrataProcedural.begin_transaction] takes them, [code]results[/code] as
## [method StrataProcedural.commit_fields] takes them; or [code]{ok: false, message}[/code].
static func route_fields(host: Node, fields: Array) -> Dictionary:
	var results: Dictionary = {}; var layers: Dictionary = {}; var companions: Array = []
	for source in fields:
		if not source is Dictionary: continue
		var attrs: Dictionary = source.get("attrs", {})
		var path := String(attrs.get(TARGET_ATTR, ""))
		if path.is_empty(): continue
		var node := HEGoInputNodes.resolve_input_node(host, path)
		if node == null: return {"ok": false, "message": "Cook routed a volume to a missing terrain layer: " + path}
		if not node is StrataLayer or not node.get_parent() is StrataTerrain3D or not node.procedural:
			return {"ok": false, "message": "Cook routed a volume to %s, which is not a procedural layer of a Strata terrain" % path}
		var identity: String = node.ensure_identity()
		if layers.has(identity) and layers[identity] != node: return {"ok": false, "message": "Two routed terrain targets share one layer identity"}
		layers[identity] = node
		if not results.has(identity): results[identity] = {"layer_id": identity, "fields": [], "explicit_empty": false}
		var role := String(attrs.get(ROLE_ATTR, "value"))
		if int(attrs.get(EMPTY_ATTR, 0)) == 1:
			if role != "empty" or results[identity].explicit_empty or not results[identity].fields.is_empty(): return {"ok": false, "message": "An explicit-empty marker must be unique, have role empty and no value volumes"}
			results[identity].explicit_empty = true
			continue
		if results[identity].explicit_empty: return {"ok": false, "message": "An explicit-empty target also contains output fields"}
		if role in ["ownership", "coverage"]:
			companions.append({"target": identity, "source": source, "role": role})
			continue
		if role != "value" or String(source.get("name", "")).ends_with(StrataProcedural.OWNERSHIP_SUFFIX): return {"ok": false, "message": "Invalid scalar/ownership volume role or reserved name"}
		var field := _to_target_frame(host, node, source)
		if not field.ok: return field
		results[identity].fields.append(field.field)
	for companion in companions:
		var source: Dictionary = companion.source
		var channel := String(source.get("attrs", {}).get(CHANNEL_ATTR, ""))
		var paired := false
		for value in results[companion.target].fields:
			if value.name != channel: continue
			paired = true
			# Cumulative coverage is informational. An output owns its complete grid
			# unless the HDA explicitly returns a matching binary ownership role.
			if companion.role == "coverage": continue
			var converted := _to_target_frame(host, layers[companion.target], source, true)
			if not converted.ok: return converted
			var mask: Dictionary = converted.field
			if value.sample_origin != mask.sample_origin or value.sample_step_x != mask.sample_step_x or value.sample_step_y != mask.sample_step_y or value.image.get_size() != mask.image.get_size() or value.has("ownership"): return {"ok": false, "message": "Ownership companion has a mismatched or duplicate native grid"}
			value.ownership = mask.image
		if not paired: return {"ok": false, "message": "Ownership/coverage metadata has no matching value channel"}
	var targets: Array = []
	for identity in layers:
		targets.append({"layer": layers[identity]})
	return {"ok": true, "targets": targets, "results": results.values()}


## Opt-in reload proof for a contribution cook. Call from cook_prepare after input rows are
## finalized, before any uploads. The supplied file must be the authoritative saved definition
## used by this cook (unsaved Session Sync networks cannot be proven by its file hash).
## Explicit graphs, meshes, bounded Strata input rows and replacement-only Copia store rows
## (settings copia_replacement_only) are supported; unsupported inputs reject this opt-in,
## while ordinary bridge publication remains available without reload receipts.
## The current file path is runtime-only: portable receipts contain its content hash.
static func prepare_cached_contribution(host: Node, cook: Dictionary, definition_path: String) -> Dictionary:
	var proof := _reload_producer(host, definition_path)
	if not proof.ok: return proof
	if not cook.get(COOK_KEY) is Dictionary: cook[COOK_KEY] = {}
	cook[COOK_KEY].reload_prepared = {"producer": proof.producer, "definition_path": definition_path}
	return {"ok": true, "message": "Contribution reload proof prepared"}


## Captures the descriptor used for an actual uploaded terrain snapshot. Internal cook state
## is excluded; supported terrain settings and paths are retained in the producer's row proof.
static func reload_source(host: Node, layer: StrataLayer, settings: Dictionary) -> Dictionary:
	var options := {}
	for name in ["terrain_mode", "terrain_channels", "terrain_spacing", "terrain_channel_spacings", "terrain_max_samples", "terrain_compact_empty", "terrain_bounds"]:
		if settings.has(name): options[name] = settings[name]
	return {"path": String(host.get_path_to(layer)), "layer_id": layer.ensure_identity(), "settings": options.duplicate(true)}


static func _reload_producer(host: Node, definition_path: String) -> Dictionary:
	if not is_instance_valid(host) or not host.is_inside_tree(): return {"ok": false, "message": "Reload proof needs a live host"}
	var definition := FileAccess.get_sha256(definition_path)
	if definition.is_empty(): return {"ok": false, "message": "Reload proof definition is missing or unreadable: " + definition_path}
	var rows: Variant = host.get("input_stash")
	if not rows is Array: return {"ok": false, "message": "Reload proof needs explicit HEGo input rows"}
	var descriptors: Array = []
	var terrain_inputs: Array = []
	for row in rows:
		if not row is Dictionary or not row.get("inputs", []) is Array or not row.get("settings", {}) is Dictionary: return {"ok": false, "message": "Malformed reload input row"}
		var settings: Dictionary = row.get("settings", {})
		if settings.get("include_children", false): return {"ok": false, "message": "Reload proof requires explicit inputs, without Include Children"}
		for path in row.get("inputs", []):
			var node := HEGoInputNodes.resolve_input_node(host, path)
			if node is StrataLayer and node.get_parent() is StrataTerrain3D:
				if not settings.get("terrain_bounds") is Rect2: return {"ok": false, "message": "Reload proof requires bounded terrain inputs"}
				var source := reload_source(host, node, settings)
				terrain_inputs.append(source)
				descriptors.append(source)
			elif node is HEGoGraph3D:
				descriptors.append({"path": String(path), "graph": StrataContributions.content_digest([node.points, node.connections, node.point_attribs, node.connection_attribs, node.global_transform])})
			elif node is MeshInstance3D and node.mesh != null:
				var surfaces: Array = []
				for index in node.mesh.get_surface_count():
					var arrays: Array = node.mesh.surface_get_arrays(index)
					if arrays.size() != Mesh.ARRAY_MAX: return {"ok": false, "message": "Reload proof mesh surface cannot be read: " + String(path)}
					# Match the native mesh upload: positions, colours, triangle indices,
					# surface order and explicit instance material attributes. Resource
					# identity/path is not geometry and changes on an unchanged save/reload.
					surfaces.append([arrays[Mesh.ARRAY_VERTEX], arrays[Mesh.ARRAY_COLOR], arrays[Mesh.ARRAY_INDEX]])
				descriptors.append({"path": String(path), "mesh": StrataContributions.content_digest([surfaces, HEGoInputNodes._material_attribs(node), node.global_transform])})
			elif settings.get("copia_replacement_only", false) and _is_copia_store(node):
				# Explicit output bookkeeping: this row supplies only cell names to clear,
				# never placement geometry or terrain recipe data. Its own contents change
				# when the result is written, so seal the binding rather than cell hashes.
				# The saved HDA must use this input exclusively for replacement clears.
				if not settings.get("copia_input", false) or settings.get("sets", []).is_empty() or not settings.get("points_of_sets", []).is_empty() or settings.has("rect") or not settings.get("exclude_sets", []).is_empty():
					return {"ok": false, "message": "Replacement-only Copia proof requires explicit whole sets and no instance geometry."}
				descriptors.append({"path": String(path), "replacement_store": node.get("data_directory"), "transform": node.global_transform, "sets": settings.sets})
			else:
				return {"ok": false, "message": "Reload proof input is missing or unsupported: " + String(path)}
	var stable := signature(host).duplicate(true)
	# HEGo captures the actual parameter preset after uploads, including Session Sync changes.
	# commit_cook checks that preset separately; preparation guards graph/definition/rows.
	stable.erase("parameters")
	return {"ok": true, "producer": {"host": stable, "definition": definition, "inputs": descriptors, "terrain_inputs": terrain_inputs}}


## A Copia store as HEGo's Copia input reads it: this addon does not depend on Copia, so the
## store is recognised by its API (cell_points(), data_directory) rather than its class.
static func _is_copia_store(node: Node) -> bool:
	return node is Node3D and node.has_method(&"cell_points") and node.get(&"data_directory") is String


static func _snapshot_digest(snapshot: Dictionary) -> String:
	var identities: Array = []
	for dependency in snapshot.token.layers:
		identities.append(dependency.state.id)
	return StrataContributions.content_digest([snapshot.fields, snapshot.token.mode, identities, snapshot.token.bounds, snapshot.token.transform])


## Checks the prepared graph/mesh/definition against their current bytes and seals the *actual*
## uploaded terrain snapshots. An input edited during the cook cannot bless older output.
## Public for extensions/tests that publish already-fetched fields via publish(..., evidence).
static func cached_cook_evidence(host: Node, cook: Dictionary) -> Dictionary:
	var state: Dictionary = cook.get(COOK_KEY, {})
	if not state.has("reload_prepared"): return {"ok": true, "evidence": {}}
	var prepared: Dictionary = state.reload_prepared
	var current := _reload_producer(host, prepared.definition_path)
	if not current.ok: return current
	if current.producer != prepared.producer: return {"ok": false, "message": "Contribution graph, mesh, definition or input rows changed during cook"}
	var snapshots: Array = state.get("inputs", [])
	var expected: Array = prepared.producer.terrain_inputs
	if snapshots.size() != expected.size(): return {"ok": false, "message": "Reload proof does not cover every uploaded terrain input"}
	var sources: Array = []
	for index in snapshots.size():
		var snapshot: Dictionary = snapshots[index]
		if not snapshot.get("ok", false) or not StrataProcedural.token_is_current(snapshot.get("token", {})) or snapshot.get("reload_source", {}) != expected[index]: return {"ok": false, "message": "Reload proof terrain input differs from its prepared row"}
		sources.append({"source": expected[index], "digest": _snapshot_digest(snapshot)})
	return {"ok": true, "evidence": {"producer": prepared.producer.duplicate(true), "sources": sources}}


## Verifies a loaded producer's saved contribution without cooking it. Call after restoring
## upstream authoring fields. The host must uniquely carry its saved contributor key, and its
## preset, graph, saved HDA, bounded source snapshots, target contract and cached output bytes
## must all match. Failures leave the previous cache and stale state intact. A successful check
## rebinds session tokens/read sets once; later edits use the normal freshness guards.
static func revalidate_cached_contribution(host: Node, layer: StrataLayer, definition_path: String) -> Dictionary:
	if not is_instance_valid(host) or not is_instance_valid(layer): return {"ok": false, "message": "Cached contribution producer or layer is missing"}
	if not layer.is_inside_tree() or not host.is_inside_tree() or not layer.is_contribution_layer() or not layer.contribution_load_error.is_empty(): return {"ok": false, "message": "Contribution layer is unavailable or needs storage recovery"}
	var key := String(host.get_meta(CONTRIBUTOR_META, ""))
	var contribution: StrataContribution = layer.contributions.get(key)
	if key.is_empty() or contribution == null: return {"ok": false, "message": "No saved contribution for " + String(host.name)}
	if _key_holders(_scene_root(host), key).size() != 1 or _contribution_producer(layer, key, contribution) != host: return {"ok": false, "message": "Saved contributor identity is ambiguous or orphaned: " + key}
	if not contribution.reload_pending and (contribution.stale or not contribution.sources_current()): return {"ok": false, "message": "Contribution was invalidated after loading; recook required"}
	if signature(host) != contribution.producer_signature: return {"ok": false, "message": "Saved producer parameters, inputs or transform changed: " + String(host.name)}
	var current := _reload_producer(host, definition_path)
	if not current.ok: return current
	if not StrataContributions.valid_reload_receipt(contribution.reload_receipt): return {"ok": false, "message": "Missing or malformed cached contribution receipt: " + String(host.name)}
	var saved: Dictionary = contribution.reload_receipt.evidence
	if not saved.get("producer") is Dictionary or not saved.get("sources") is Array: return {"ok": false, "message": "Malformed cached contribution evidence: " + String(host.name)}
	if saved.is_empty() or saved.get("producer", {}) != current.producer: return {"ok": false, "message": "Saved graph/definition proof differs or is missing: " + String(host.name)}
	if (StrataContributions._pending.get(StrataContributions._owner_key(layer), {}) as Dictionary).has(key): return {"ok": false, "message": "Contribution has a cook in flight"}
	if contribution.reload_receipt.get("target", "") != StrataContributions.reload_target_digest(layer): return {"ok": false, "message": "Saved contribution target changed"}
	if not contribution.reload_pending: return {"ok": true, "message": "Contribution is already verified"}
	var snapshots: Array = []
	var sources: Array = []
	for source in current.producer.terrain_inputs:
		var selected := host.get_node_or_null(NodePath(source.path)) as StrataLayer
		if selected == null: return {"ok": false, "message": "Saved terrain input is missing: " + String(source.path)}
		var snapshot := HEGoStrataInput.snapshot(selected, source.settings)
		if not snapshot.ok: return snapshot
		snapshots.append(snapshot)
		sources.append({"source": source, "digest": _snapshot_digest(snapshot)})
	var evidence := {"producer": current.producer, "sources": sources}
	return StrataContributions.revalidate_loaded(host, layer, key, snapshots, evidence)


## Records [param snapshot], one Strata input uploaded for this cook, in the shared cook
## dictionary, so the transaction checks it is still current when it commits.
static func record_input(cook: Dictionary, snapshot: Dictionary) -> void:
	if not cook.get(COOK_KEY) is Dictionary: cook[COOK_KEY] = {}
	if not cook[COOK_KEY].get("inputs") is Array: cook[COOK_KEY].inputs = []
	cook[COOK_KEY].inputs.append(snapshot)


## The producer identity a publication by [param host] records on its layers: the host's path
## from the root of the scene it belongs to, or its absolute path when it belongs to none.
static func producer_id(host: Node) -> String:
	return String(host.owner.get_path_to(host)) if host.owner != null else String(host.get_path())


## The stable identity [param host] contributes under to contribution layers, kept in its
## metadata ([constant CONTRIBUTOR_META], saved with the scene). A host without one adopts the
## key of a contribution in [param layers] it cooked before (its scene was not saved after the
## first cook), or gets a new random one. A duplicated host still carrying the original's key
## gets a new one while the original is live in the tree, so the copy never replaces the
## original's contribution: the original is found by instance in the session that cooked it
## (renaming or moving it keeps it), else by the recorded path, else as the one node carrying the
## key (see [method poll]). Returns "" when another live node carries the key and neither can be
## told to be the original; the caller refuses the cook rather than guess.
static func contributor_key(host: Node, layers: Array = []) -> String:
	var key := String(host.get_meta(CONTRIBUTOR_META, ""))
	if key.is_empty():
		for layer: StrataLayer in layers:
			for existing in layer.contributions:
				if StrataContributions.producer_of(layer, layer.contributions[existing]) == host:
					key = String(existing)
					break
			if not key.is_empty(): break
	else:
		for layer: StrataLayer in layers:
			var contribution: StrataContribution = layer.contributions.get(key)
			if contribution == null: continue
			var recorded := StrataContributions.producer_of(layer, contribution)
			if recorded == host: continue
			if recorded != null and recorded.is_inside_tree():
				key = ""
				break
			if recorded == null and _key_holders(_scene_root(host), key).size() > 1: return ""
	if key.is_empty(): key = Crypto.new().generate_random_bytes(16).hex_encode()
	if String(host.get_meta(CONTRIBUTOR_META, "")) != key:
		host.set_meta(CONTRIBUTOR_META, key)
		# The key is part of the scene; it must be saved for the contribution to stay this host's.
		if Engine.is_editor_hint() and host.is_inside_tree() and host.get_tree().edited_scene_root != null:
			var editor := Engine.get_singleton("EditorInterface")
			if editor != null: editor.call("mark_scene_as_unsaved")
	return key


## Removes every contribution [param host] made under the scene of [param root] (or the host's
## scene), restoring what they covered. Call it from the user action that deletes or retires a
## producer, never from the node leaving the tree: closing or switching a scene does that too.
## For undo, keep [code]entry.layer.contributions[entry.key][/code] from
## [method contributions_of] first and put it back with [method StrataContributions.replace].
## Returns the results per removed contribution.
static func retire(host: Node, root: Node = null) -> Array:
	var results: Array = []
	for entry in contributions_of(host, root):
		results.append(StrataContributions.remove(entry.layer, entry.key))
	return results


## The contributions [param host] made: [code][{layer, key}][/code] over the scene under
## [param root].
static func contributions_of(host: Node, root: Node = null) -> Array:
	var result: Array = []
	if host == null or not host.is_inside_tree(): return result
	_collect_layers(root if root != null else _scene_root(host), func(layer: StrataLayer):
		for key in layer.contributions:
			if StrataContributions.producer_of(layer, layer.contributions[key]) == host:
				result.append({"layer": layer, "key": String(key)}))
	return result


## Contributions whose producer [method poll] already tried to find by its key, by instance id.
static var _searched: Dictionary = {}

## The producer of contribution [param key] of [param layer]. One whose record no longer
## resolves (it was renamed or moved since the scene was saved, and has not cooked in this
## session) is bound once to the single live node carrying its contributor identity, so a later
## duplicate of that node is told apart from it.
static func _contribution_producer(layer: StrataLayer, key: String, contribution: StrataContribution) -> Node:
	var producer := StrataContributions.producer_of(layer, contribution)
	if producer != null or _searched.has(contribution.get_instance_id()): return producer
	_searched[contribution.get_instance_id()] = true
	var holders := _key_holders(_scene_root(layer), key)
	if holders.size() != 1: return null
	StrataContributions.bind_producer(contribution, holders[0])
	return holders[0]


## Nodes under [param root] whose contributor identity is [param key].
static func _key_holders(root: Node, key: String) -> Array[Node]:
	var result: Array[Node] = []
	if root == null: return result
	if String(root.get_meta(CONTRIBUTOR_META, "")) == key: result.append(root)
	for child in root.get_children(): result.append_array(_key_holders(child, key))
	return result


# ─────────────────────────────────────────────
# Freshness
# ─────────────────────────────────────────────

## What a published result depends on in [param host] besides its terrain inputs: the HDA,
## its parameters (as a hash of [member HEGoNode3D.parm_stash]), its input rows and its
## transform. Recorded on the layers it publishes as [member StrataLayer.producer_signature].
static func signature(host: Node) -> Dictionary:
	return _signature_of(_asset_name(host), host.get("parm_stash"), host.get("input_stash"), _transform_of(host))


## Whether the HEGo node that published [param layer] has changed since: its
## [method signature] differs from the one recorded on the layer. False when the layer
## records no producer or its producer is not an HEGo node in the tree.
static func producer_changed(layer: StrataLayer) -> bool:
	var host := _producer_of(layer)
	return host != null and not layer.producer_signature.is_empty() and signature(host) != layer.producer_signature


## The procedural layers under [param root] whose recorded producer is [param host].
static func published_layers(host: Node, root: Node = null) -> Array[StrataLayer]:
	var result: Array[StrataLayer] = []
	if host == null or not host.is_inside_tree(): return result
	_collect_layers(root if root != null else _scene_root(host), func(layer: StrataLayer): if _producer_of(layer) == host: result.append(layer))
	return result


## Makes [param host]'s [signal HEGoNode3D.cook_inputs_changed] mark the layers it published
## stale at once, rather than at the next [method poll]. Connecting twice does nothing.
static func watch(host: Node) -> void:
	if not host is HEGoNode3D: return
	for connection in host.cook_inputs_changed.get_connections():
		if connection.callable.get_method() == &"inputs_changed": return
	host.cook_inputs_changed.connect(Callable(HEGoStrataOutput, &"inputs_changed").bind(host))


## Marks every layer [param host] published stale, with new producer intent, because its
## inputs or parameters changed. Also for layers that are already stale, so a runtime bake of
## them goes stale too.
static func inputs_changed(host: Node) -> void:
	for layer in published_layers(host):
		layer.mark_stale(STALE_PRODUCER)
	for entry in contributions_of(host):
		StrataContributions.mark_stale(entry.layer, entry.key, STALE_PRODUCER)


## One pass of the bridge's editor watch over the scene under [param root]: marks every current
## procedural layer of its terrains stale whose producer changed since it published
## ([method producer_changed]). The bridge's editor plugin runs this a few times a second; a
## changed input layer is Strata's own check
## ([method StrataTerrain3D.check_procedural_sources]).
static func poll(root: Node) -> void:
	if root == null or not root.is_inside_tree(): return
	# The terrains' group, not a walk of the scene: streamed content can add tens of thousands
	# of nodes, and this runs a few times a second. HEGo nodes are watched by watch_all() when
	# the scene opens and by the plugin as they enter the tree.
	for terrain in root.get_tree().get_nodes_in_group(StrataTerrain3D.GROUP):
		if terrain != root and not root.is_ancestor_of(terrain): continue
		for layer: StrataLayer in terrain.get_layers():
			if layer.is_contribution_layer():
				for key in layer.contributions:
					var contribution: StrataContribution = layer.contributions[key]
					if contribution == null: continue
					var producer := _contribution_producer(layer, String(key), contribution)
					if contribution.stale or contribution.producer_signature.is_empty() or not producer is HEGoNode3D: continue
					if producer != null and signature(producer) != contribution.producer_signature:
						StrataContributions.mark_stale(layer, String(key), STALE_PRODUCER)
			elif layer.procedural and not layer.procedural_stale and producer_changed(layer):
				layer.mark_stale(STALE_PRODUCER)


## [method watch]es every HEGo node under [param root] (once, when a scene opens) and puts
## terrains that entered the tree before their script added them to their group (a script
## reload) in it.
static func watch_all(root: Node) -> void:
	if root == null: return
	if root is HEGoNode3D:
		watch(root)
	elif root is StrataTerrain3D and not root.is_in_group(StrataTerrain3D.GROUP):
		root.add_to_group(StrataTerrain3D.GROUP)
	for child in root.get_children():
		watch_all(child)


# ─────────────────────────────────────────────
# Houdini attribute names
# ─────────────────────────────────────────────

## Strata field metadata as Houdini primitive attributes. Other keys pass through as-is.
static func to_houdini_attrs(attrs: Dictionary) -> Dictionary:
	var result := {}
	for key in attrs:
		result[ATTR_PREFIX + String(key) if STRATA_KEYS.has(String(key)) else key] = attrs[key]
	return result

## Fetched primitive attributes as Strata stores them, with the prefix removed.
static func from_houdini_attrs(attrs: Dictionary) -> Dictionary:
	var result := {}
	for key in attrs:
		var name := String(key)
		result[name.trim_prefix(ATTR_PREFIX) if name.begins_with(ATTR_PREFIX) else key] = attrs[key]
	return result


# ─────────────────────────────────────────────
# Internals
# ─────────────────────────────────────────────

static func _signature_of(asset: String, parameters: Variant, inputs: Variant, transform: Variant) -> Dictionary:
	var hashing := HashingContext.new(); hashing.start(HashingContext.HASH_SHA256)
	if parameters is PackedByteArray and not parameters.is_empty(): hashing.update(parameters)
	return {"asset": asset, "parameters": hashing.finish().hex_encode(), "inputs": inputs.duplicate(true) if inputs is Array else [], "transform": transform if transform is Transform3D else Transform3D()}

## The contribution priority the fields carry (hegostrata_contribution_priority), 0 when none.
static func _priority_of(fields: Array) -> int:
	for source in fields:
		if source is Dictionary and source.get("attrs", {}).has(PRIORITY_ATTR):
			return int(source.attrs[PRIORITY_ATTR])
	return 0

static func _names_target(layer: Variant) -> bool:
	var path: Variant = HEGoNodeUtil.get_attrib_value(layer, "attrs", TARGET_ATTR) if layer is Dictionary else null
	return path != null and not str(path).is_empty()

static func _asset_name(host: Node) -> String:
	var asset: Variant = host.get("asset_name")
	return String(asset) if asset is String else ""

static func _transform_of(host: Node) -> Transform3D:
	if not host is Node3D: return Transform3D()
	return host.global_transform if host.is_inside_tree() else host.transform

static func _producer_of(layer: StrataLayer) -> HEGoNode3D:
	if layer.producer_path.is_empty() or not layer.is_inside_tree(): return null
	return layer.get_node_or_null(layer.producer_path) as HEGoNode3D

static func _scene_root(host: Node) -> Node:
	var tree := host.get_tree()
	for scene in [tree.edited_scene_root, tree.current_scene]:
		if scene != null and (scene == host or scene.is_ancestor_of(host)): return scene
	return tree.root

static func _collect_layers(node: Node, visit: Callable) -> void:
	if node is StrataLayer: visit.call(node)
	for child in node.get_children():
		_collect_layers(child, visit)

## Rejects a result before or without a transaction: every procedural layer [param fields]
## name, or else every layer [param host] published before, says why and keeps its result.
static func _refuse(host: Node, fields: Array, message: String) -> Dictionary:
	var marked: Array = []
	if host != null and host.is_inside_tree():
		for source in fields:
			var path := String(source.get("attrs", {}).get(TARGET_ATTR, "")) if source is Dictionary else ""
			var node := HEGoInputNodes.resolve_input_node(host, path)
			if node is StrataLayer and node.procedural and not marked.has(node): marked.append(node)
		if marked.is_empty(): marked.assign(published_layers(host))
	for layer in marked:
		layer.procedural_stale = true
		layer.procedural_status = "Cook rejected; previous cache retained: " + message
	return {"ok": false, "message": message}

static func _report(host: Node, result: Dictionary) -> void:
	var message := String(result.get("message", "Unknown terrain cook status"))
	if result.get("ok", false): HEGoLog.get_singleton().info(LOG_CATEGORY, "%s: %s" % [host.name, message])
	else: HEGoLog.get_singleton().warning(LOG_CATEGORY, "%s: %s" % [host.name, message])

static func _valid_transform(transform: Transform3D) -> bool:
	var basis := transform.basis
	return transform.origin.is_finite() and basis.y.is_equal_approx(Vector3.UP) and is_equal_approx(basis.x.length(), 1.0) and is_equal_approx(basis.z.length(), 1.0) and is_equal_approx(basis.determinant(), 1.0)

static func _to_target_frame(host: Node3D, target: StrataLayer, source: Dictionary, metadata := false) -> Dictionary:
	if source.get("coordinate_space", "sop_local") != "sop_local": return {"ok": false, "message": "Unknown fetched heightfield coordinate space"}
	if source.get("grid_valid", true) == false: return {"ok": false, "message": source.get("grid_error", "Invalid heightfield grid")}
	for key in ["sample_origin", "sample_step_x", "sample_step_y"]:
		if not source.get(key) is Vector3: return {"ok": false, "message": "Fetched field lacks exact sample basis metadata"}
	var terrain := target.get_parent() as StrataTerrain3D
	if terrain == null or not terrain.is_transform_valid() or not _valid_transform(host.global_transform): return {"ok": false, "message": "Terrain/host transforms must remain translation/yaw and unit scale"}
	var transform := terrain.global_transform.affine_inverse() * host.global_transform
	var field := {"name": String(source.get("name", "")), "image": source.get("image"), "sample_origin": transform * source.sample_origin, "sample_step_x": transform.basis * source.sample_step_x, "sample_step_y": transform.basis * source.sample_step_y, "attrs": from_houdini_attrs(source.get("attrs", {}).duplicate(true)), "composition": String(source.get("attrs", {}).get(COMPOSITION_ATTR, "replace"))}
	if metadata: field.attrs["role"] = "value"
	return {"ok": true, "field": field}
