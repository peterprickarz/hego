@tool
class_name StrataContributions
extends RefCounted
## Shared contribution layers: many independent producers publish into one procedural layer.
##
## A contribution layer ([method StrataLayer.is_contribution_layer]) holds one bounded
## [StrataContribution] per contributor, keyed by a stable contributor identity, all on the
## layer's lattice ([member StrataLayer.contribution_origin], [member StrataLayer.contribution_spacing]).
## The layer's result ([member StrataLayer.procedural_fields]) is their merge, recombined natively
## ([method StrataLayerData.merge_tiles]) only over the 256 x 256 sample tiles the changed
## contribution covered before or covers now. A sample no contribution owns any more is erased,
## so the layers below show through again: nothing is ever "undone" by adding height back.
##
## Channel rules ([member StrataLayer.contribution_rules]) are explicit; a contribution writing a
## channel without a rule is refused:
## [codeblock]
## min       lowest owned value (a river bed: overlapping beds keep the deepest)
## max       highest owned value (masks: overlapping masks keep the union / strongest)
## sum       sum of the owned values (overlapping additive deltas accumulate)
## priority  the owner with the highest StrataContribution.priority (then key) wins
## [/codeblock]
## Each rule also fixes the channel's composition (replace or add) in the terrain stack. The
## merge is between contributions only: it never compares against the terrain below. A bed that
## should cut into the terrain is an [code]add[/code] channel of negative deltas merged with
## [code]min[/code] (deepest cut wins), or a [code]replace[/code] height that owns only the cut.
##
## One cook is one transaction ([method begin], [method commit]): it replaces the contributor's
## previous contribution on every target, or changes nothing. A newer cook of the same contributor,
## a changed input snapshot, a changed target lattice or rule set, or validation failure rejects it
## and the previous good contribution and merged result stay. Commits by other contributors do not
## make an independent cook stale. Inputs are read-set tokens like [StrataProcedural] snapshots; one
## that reads a target layer (feedback) is refused. An empty result (explicit empty, or fields that
## own no sample) removes the contribution, as does [method remove].
##
## The terrain's editor preview is told exactly which tiles changed in which channels
## ([method StrataEditorPreview.refresh_areas]) after its outstanding worker tasks are finished, so
## untouched regions keep their cache. With a storage directory only the changed contributor's
## file and the manifest are written ([method StrataStorage.save_contribution]); the merged result
## is never serialized and is rebuilt from the contributions on load ([method rebuild]).

const TILE_SIZE := 256
## Recorded as the layer's producer_id, so a complete-field producer cannot claim the layer.
const PRODUCER := "strata:contributions"
const MAX_KEY_LENGTH := 256
## Lattice alignment tolerance, in samples (origin offset) and relative step length.
const ALIGNMENT_TOLERANCE := 0.001
const STEP_TOLERANCE := 0.00001
const RULES := {"min": StrataLayerData.MERGE_MIN, "max": StrataLayerData.MERGE_MAX, "sum": StrataLayerData.MERGE_SUM, "priority": StrataLayerData.MERGE_PRIORITY}

static var _generations: Dictionary = {}
static var _tickets: Dictionary = {}
## Read sets per contribution layer owner key and contributor: [code]_reads[/code] holds those of
## committed contributions (the last good ones), [code]_pending[/code] those of cooks in flight
## ([code]{generation, reads}[/code]). The procedural dependency graph sees their union, so
## cycle detection covers cooks in flight too, while a rejected cook never replaces the
## committed read set of its contributor.
static var _reads: Dictionary = {}
static var _pending: Dictionary = {}
static var _next_ticket := 1


static func _error(message: String) -> Dictionary:
	return {"ok": false, "message": message}


# ─────────────────────────────────────────────
# Lattice and rules
# ─────────────────────────────────────────────

## The layer's contribution lattice: [code]{origin, step_x, step_y, spacing}[/code] (terrain-local).
static func lattice(layer: StrataLayer) -> Dictionary:
	var spacing := layer.contribution_spacing
	return {"origin": Vector3(layer.contribution_origin.x, 0.0, layer.contribution_origin.y), "step_x": Vector3(spacing, 0.0, 0.0), "step_y": Vector3(0.0, 0.0, spacing), "spacing": spacing}


## The rule of [param channel] as [code]{ok, merge, composition}[/code] (native merge rule and
## [enum StrataLayer.Composition]), or an error naming what is wrong.
static func rule_of(layer: StrataLayer, channel: String) -> Dictionary:
	var rule: Variant = layer.contribution_rules.get(channel)
	if not rule is Dictionary: return _error("Contribution layer %s has no rule for channel %s" % [layer.name, channel])
	var merge := String(rule.get("merge", ""))
	var composition := String(rule.get("composition", "replace"))
	if not RULES.has(merge): return _error("Channel %s: unknown merge rule %s; expected min, max, sum or priority" % [channel, merge])
	if composition not in ["replace", "add"]: return _error("Channel %s: unknown composition %s; expected replace or add" % [channel, composition])
	return {"ok": true, "merge": int(RULES[merge]), "composition": StrataLayer.Composition.ADD if composition == "add" else StrataLayer.Composition.REPLACE, "composition_name": composition}


static func _check_rules(layer: StrataLayer) -> Dictionary:
	for channel in layer.contribution_rules:
		var name := String(channel)
		if name.strip_edges().is_empty() or name.ends_with(StrataProcedural.OWNERSHIP_SUFFIX) or not name.is_valid_filename(): return _error("Invalid contribution channel name: " + name)
		var rule := rule_of(layer, name)
		if not rule.ok: return rule
	return {"ok": true}


## Whether [param key] can name a contributor: nonempty, bounded, printable.
static func valid_key(key: String) -> bool:
	if key.strip_edges().is_empty() or key.length() > MAX_KEY_LENGTH: return false
	for index in range(key.length()):
		if key.unicode_at(index) < 32: return false
	return true


## The contributions of [param layer] in merge order (priority, then key).
static func ordered(contributions: Dictionary) -> Array[StrataContribution]:
	var result: Array[StrataContribution] = []
	for key in contributions:
		var contribution: StrataContribution = contributions[key]
		if contribution != null and contribution.enabled: result.append(contribution)
	result.sort_custom(func(a: StrataContribution, b: StrataContribution) -> bool: return a.priority < b.priority or (a.priority == b.priority and a.key < b.key))
	return result


## Terrain-local rectangle of a tile of the lattice, grown by one lattice step (bilinear reach).
static func tile_area(layer: StrataLayer, tile: Vector2i) -> Rect2:
	var spacing := layer.contribution_spacing
	var position := layer.contribution_origin + Vector2(tile * TILE_SIZE) * spacing
	return Rect2(position, Vector2.ONE * (TILE_SIZE - 1) * spacing).grow(spacing)


# ─────────────────────────────────────────────
# Transactions
# ─────────────────────────────────────────────

static func _layer_state(layer: StrataLayer) -> Dictionary:
	var terrain := layer.get_parent() as StrataTerrain3D
	return {"instance": layer.get_instance_id(), "parent": terrain.get_instance_id() if terrain != null else 0, "id": layer.layer_id, "procedural": layer.procedural, "spacing": layer.contribution_spacing, "origin": layer.contribution_origin, "rules": layer.contribution_rules.duplicate(true), "order": StrataProcedural._target_order(layer) if terrain != null else [], "bounds": terrain.base_bounds if terrain != null else Rect2(), "transform": terrain.global_transform if terrain != null else Transform3D()}


static func _generation_key(layer: StrataLayer, key: String) -> String:
	return "%d/%s" % [layer.get_instance_id(), key]


## Whether contribution [param key] of [param layer] was cooked by a live node other than
## [param host] (a duplicated host still carrying the original's identity).
static func _claimed_by_other(layer: StrataLayer, key: String, host: Node) -> bool:
	var recorded := producer_of(layer, layer.contributions.get(key))
	return recorded != null and recorded != host and recorded.is_inside_tree()


## The node that cooked [param contribution] of [param layer], or null: the node that cooked it
## in this session (found by instance, so renaming or moving it keeps it), else the node at its
## recorded [member StrataContribution.producer_path].
static func producer_of(layer: StrataLayer, contribution: StrataContribution) -> Node:
	if contribution == null: return null
	if contribution.producer_instance != 0:
		var node := instance_from_id(contribution.producer_instance) as Node
		if is_instance_valid(node): return node
	if contribution.producer_path.is_empty() or not is_instance_valid(layer) or not layer.is_inside_tree(): return null
	return layer.get_node_or_null(contribution.producer_path)


## Records [param node] as the producer of [param contribution] for this session (for example the
## one live node carrying its contributor identity after loading).
static func bind_producer(contribution: StrataContribution, node: Node) -> void:
	if contribution != null and is_instance_valid(node): contribution.producer_instance = node.get_instance_id()


static func _owner_key(layer: StrataLayer) -> String:
	return "contributions/%d" % layer.get_instance_id()


## The read set the dependency graph sees for a contribution layer: every committed
## contributor's reads and every in-flight cook's.
static func _union(committed: Dictionary, pending: Dictionary) -> Array:
	var union: Array = []
	for reads in committed.values(): union.append_array(reads)
	for entry in pending.values(): union.append_array(entry.reads)
	return union


static func _publish_reads(owner_key: String) -> void:
	StrataProcedural._reads[owner_key] = _union(_reads.get(owner_key, {}), _pending.get(owner_key, {}))


## Drops the in-flight read set of contributor [param key] of [param layer] while it is still
## generation [param generation]'s, so the committed read set stands alone again.
static func _drop_pending(layer: StrataLayer, key: String, generation: int) -> void:
	var owner_key := _owner_key(layer)
	var pending: Dictionary = _pending.get(owner_key, {})
	if pending.has(key) and int(pending[key].generation) == generation:
		pending.erase(key)
		_publish_reads(owner_key)


## Prepares one contribution by [param host] under contributor [param key] to every layer of
## [param targets] (contribution layers), built from [param inputs] (snapshots, as
## [method StrataProcedural.create_snapshot] returns them). [param context] may hold a
## [code]guard[/code] Callable that must still return true at commit, a [code]signature[/code]
## Dictionary recorded on the contributions and a [code]priority[/code] int.
static func begin(host: Node, key: String, targets: Array, inputs: Array, context: Dictionary = {}) -> Dictionary:
	if not is_instance_valid(host) or not host.is_inside_tree(): return _error("A contribution needs a live scene host")
	if not valid_key(key): return _error("Invalid contributor key")
	if targets.is_empty(): return _error("A contribution needs at least one target layer")
	var declared: Dictionary = {}
	var target_instances: Array = []
	for target in targets:
		var layer := target as StrataLayer
		if not is_instance_valid(layer) or not layer.is_inside_tree() or not layer.get_parent() is StrataTerrain3D or not layer.is_contribution_layer():
			return _error("Every contribution target must be a contribution layer of a Strata terrain")
		if not layer.contribution_load_error.is_empty(): return _error("Saved contributions need recovery: " + layer.contribution_load_error)
		if not layer.data.get_channel_names().is_empty(): return _error("A contribution layer contains manual data; move those edits to a manual layer")
		var identity := layer.ensure_identity()
		for sibling in (layer.get_parent() as StrataTerrain3D).get_layers():
			if sibling != layer and sibling.ensure_identity() == identity: return _error("Duplicate persistent layer identity in one terrain")
		if declared.has(identity): return _error("Duplicate contribution target")
		if not (layer.get_parent() as StrataTerrain3D).is_transform_valid(): return _error("Terrain transforms must remain translation/yaw and unit scale")
		var rules := _check_rules(layer)
		if not rules.ok: return rules
		if _claimed_by_other(layer, key, host): return _error("Contributor %s of %s belongs to another live producer (a duplicated node keeps its identity; give the copy a new one)" % [key, layer.name])
		declared[identity] = {"ref": weakref(layer), "state": _layer_state(layer)}
		target_instances.append(layer.get_instance_id())
	var tokens: Array = []
	var read_layers: Array = []
	for input in inputs:
		if not input is Dictionary or not input.get("ok", false) or not input.get("token") is Dictionary or not StrataProcedural.token_is_current(input.token): return _error("Input snapshot is already stale or invalid")
		tokens.append(input.token.duplicate(true))
		for dependency in input.token.get("layers", []):
			var read: StrataLayer = dependency.ref.get_ref()
			if is_instance_valid(read) and target_instances.has(read.get_instance_id()): return _error("Contribution feedback: a target layer occurs in its own input read set")
			read_layers.append(dependency.ref)
	# Register the read set in the procedural dependency graph: the contribution layer is owned
	# by its contributor set, which reads the union of the contributors' inputs. This cook's reads
	# are in flight until it commits: they take part in cycle detection now (together with every
	# other cook in flight) and replace the contributor's committed reads only when it commits.
	var proposed_owners: Dictionary = StrataProcedural._owners.duplicate()
	var proposed_reads: Dictionary = StrataProcedural._reads.duplicate()
	for identity in declared:
		var layer: StrataLayer = declared[identity].ref.get_ref()
		var owner_key := _owner_key(layer)
		proposed_owners[layer.get_instance_id()] = {"host": weakref(layer), "key": owner_key}
		var pending: Dictionary = (_pending.get(owner_key, {}) as Dictionary).duplicate()
		pending[key] = {"generation": 0, "reads": read_layers}
		proposed_reads[owner_key] = _union(_reads.get(owner_key, {}), pending)
	for identity in declared:
		var layer: StrataLayer = declared[identity].ref.get_ref()
		if StrataProcedural._cycle(_owner_key(layer), proposed_owners, proposed_reads, [], {}): return _error("Terrain producer dependency cycle through a contribution layer")
	StrataProcedural._owners = proposed_owners
	var generations := {}
	for identity in declared:
		var layer: StrataLayer = declared[identity].ref.get_ref()
		var generation_key := _generation_key(layer, key)
		_generations[generation_key] = int(_generations.get(generation_key, 0)) + 1
		generations[identity] = _generations[generation_key]
		# A newer cook of the same contributor makes an older one stale, so its reads replace the
		# older cook's in-flight reads.
		var owner_key := _owner_key(layer)
		if not _pending.has(owner_key): _pending[owner_key] = {}
		_pending[owner_key][key] = {"generation": _generations[generation_key], "reads": read_layers}
		_publish_reads(owner_key)
		var existing: StrataContribution = layer.contributions.get(key)
		if existing != null:
			existing.reload_pending = false
			existing.status = "Cooking generation %d; previous contribution retained" % _generations[generation_key]
	var id := _next_ticket
	_next_ticket += 1
	_tickets[id] = {"host": weakref(host), "key": key, "targets": declared, "generations": generations, "inputs": tokens, "reads": read_layers, "context": context.duplicate(true)}
	return {"ok": true, "message": "Contribution prepared", "id": id, "key": key, "target_ids": PackedStringArray(declared.keys())}


static func _current(state: Dictionary) -> bool:
	var host: Node = state.host.get_ref()
	if not is_instance_valid(host) or not host.is_inside_tree(): return false
	for token in state.inputs:
		if not StrataProcedural.token_is_current(token): return false
	for identity in state.targets:
		var target: Dictionary = state.targets[identity]
		var layer: StrataLayer = target.ref.get_ref()
		if not is_instance_valid(layer) or not layer.is_inside_tree() or not layer.is_contribution_layer(): return false
		if not layer.contribution_load_error.is_empty(): return false
		if _layer_state(layer) != target.state: return false
		if int(_generations.get(_generation_key(layer, state.key), 0)) != int(state.generations[identity]): return false
	var guard: Callable = state.context.get("guard", Callable())
	return not guard.is_valid() or bool(guard.call())


## Rejects a prepared contribution: every target keeps its previous contribution and result;
## the contribution (when one exists) records why. Returns [code]{ok: false, message}[/code].
static func reject(ticket: Dictionary, message: String) -> Dictionary:
	var state: Dictionary = _tickets.get(ticket.get("id", -1), {})
	if not state.is_empty():
		for identity in state.targets:
			var layer: StrataLayer = state.targets[identity].ref.get_ref()
			if not is_instance_valid(layer): continue
			# The rejected cook's reads leave the graph; the committed contribution's stay.
			_drop_pending(layer, state.key, int(state.generations[identity]))
			# A newer cook of the same contributor owns the status now.
			if int(_generations.get(_generation_key(layer, state.key), 0)) != int(state.generations[identity]): continue
			var existing: StrataContribution = layer.contributions.get(state.key)
			if existing != null:
				existing.stale = true
				existing.status = "Cook rejected; previous contribution retained: " + message
			_refresh_status(layer, "Contribution %s rejected; previous result retained: %s" % [state.key, message])
		_tickets.erase(ticket.id)
	return _error(message)


## Builds a contribution from result [param fields] (as [method StrataProcedural.commit_fields]
## takes them: name, image, optional binary ownership, sample basis, composition) on the lattice
## of [param layer]. Returns [code]{ok, contribution}[/code]; a contribution owning no sample is
## null (an empty result).
static func build(layer: StrataLayer, key: String, fields: Array, priority: int = 0) -> Dictionary:
	var contribution := StrataContribution.new()
	contribution.key = key
	contribution.priority = priority
	var grid := lattice(layer)
	var spacing: float = grid.spacing
	var datums := {}
	var total := 0
	for field in fields:
		if not field is Dictionary: return _error("Contribution fields must be dictionaries")
		var checked := StrataProcedural.validate_field(field)
		if not checked.ok: return checked
		var name := String(field.name)
		if datums.has(name): return _error("Duplicate contribution channel " + name)
		var rule := rule_of(layer, name)
		if not rule.ok: return rule
		if String(field.get("composition", "replace")) != String(rule.composition_name): return _error("Channel %s must use %s composition on %s" % [name, rule.composition_name, layer.name])
		var image: Image = field.image
		total += image.get_width() * image.get_height()
		if total > StrataProcedural.MAX_SAMPLES: return _error("Contribution exceeds the sample budget")
		var step_x: Vector3 = field.sample_step_x
		var step_y: Vector3 = field.sample_step_y
		var tolerance := spacing * STEP_TOLERANCE
		var normal := absf(absf(step_x.x) - spacing) <= tolerance and absf(step_x.z) <= tolerance and absf(absf(step_y.z) - spacing) <= tolerance and absf(step_y.x) <= tolerance
		var transposed := absf(absf(step_x.z) - spacing) <= tolerance and absf(step_x.x) <= tolerance and absf(absf(step_y.x) - spacing) <= tolerance and absf(step_y.z) <= tolerance
		if not normal and not transposed:
			return _error("Channel %s is not on the contribution lattice of %s (steps %s, %s; expected %.6f m axis-aligned)" % [name, layer.name, step_x, step_y, spacing])
		var origin: Vector3 = field.sample_origin
		var ownership: Image = field.get("ownership")
		# Houdini heightfields commonly arrive with image columns along +Z and rows
		# along +X. Signed axis permutations describe the same lattice, not a resample.
		# Canonicalize with native Image operations, preserving unowned samples and inputs.
		var reverse_x := (step_y.x if transposed else step_x.x) < 0.0
		var reverse_y := (step_x.z if transposed else step_y.z) < 0.0
		if transposed or reverse_x or reverse_y:
			var x_end := step_x * (image.get_width() - 1)
			var y_end := step_y * (image.get_height() - 1)
			origin.x += minf(x_end.x, 0.0) + minf(y_end.x, 0.0)
			origin.z += minf(x_end.z, 0.0) + minf(y_end.z, 0.0)
			image = image.duplicate()
			if ownership != null: ownership = ownership.duplicate()
			for samples: Image in [image, ownership]:
				if samples == null: continue
				if transposed:
					samples.rotate_90(CLOCKWISE)
					samples.flip_x()
				if reverse_x: samples.flip_x()
				if reverse_y: samples.flip_y()
		var logical := Vector2(origin.x - layer.contribution_origin.x, origin.z - layer.contribution_origin.y) / spacing
		var index := logical.round()
		if absf(logical.x - index.x) > ALIGNMENT_TOLERANCE or absf(logical.y - index.y) > ALIGNMENT_TOLERANCE: return _error("Channel %s origin is not on the contribution lattice of %s" % [name, layer.name])
		if index.x < 0.0 or index.y < 0.0 or index.x + image.get_width() > 2147483647.0 or index.y + image.get_height() > 2147483647.0: return _error("Channel %s lies before the contribution origin of %s" % [name, layer.name])
		var offset := Vector2i(index)
		for band in StrataProcedural.row_bands(image.get_size()):
			var whole := band.size == image.get_size()
			if not contribution.data.patch_dense(StringName(name), offset + band.position, image if whole else image.get_region(band), (ownership if whole else ownership.get_region(band)) if ownership != null else null):
				return _error("Native import rejected channel %s" % name)
		datums[name] = float(origin.y) if name == "height" and int(rule.composition) == StrataLayer.Composition.REPLACE else 0.0
	# Channels whose ownership selected nothing are no part of the contribution.
	var kept := {}
	for name in contribution.data.get_channel_names(): kept[name] = datums[name]
	contribution.datums = kept
	return {"ok": true, "contribution": contribution if not kept.is_empty() else null}


## Publishes a prepared contribution. [param results] holds one entry per target,
## [code]{layer_id, fields, explicit_empty}[/code] as [method StrataProcedural.commit_fields] takes
## them; an explicit-empty entry (or fields that own no sample) removes the contribution. Every
## target changes or none does. Returns [code]{ok, message, changed}[/code] where
## [code]changed[/code] maps each target's layer_id to [code]{channel: Array[Vector2i] tiles}[/code].
static func commit(ticket: Dictionary, results: Array) -> Dictionary:
	var state: Dictionary = _tickets.get(ticket.get("id", -1), {})
	if state.is_empty(): return _error("Unknown or completed contribution transaction")
	if not _current(state): return reject(ticket, "Stale inputs, target, rules, contributor generation or producer")
	var host: Node = state.host.get_ref()
	var prepared: Dictionary = {}
	for result in results:
		if not result is Dictionary: return reject(ticket, "Contribution results must be dictionaries")
		var identity := String(result.get("layer_id", ""))
		if not state.targets.has(identity) or prepared.has(identity): return reject(ticket, "Unexpected or duplicate contribution target")
		var fields: Array = result.get("fields", [])
		if fields.is_empty() and not result.get("explicit_empty", false): return reject(ticket, "Empty contributions require an explicit-empty marker")
		if not fields.is_empty() and result.get("explicit_empty", false): return reject(ticket, "An explicit-empty contribution also contains fields")
		var layer: StrataLayer = state.targets[identity].ref.get_ref()
		var built := build(layer, state.key, fields, int(state.context.get("priority", 0)))
		if not built.ok: return reject(ticket, String(built.message))
		var contribution: StrataContribution = built.contribution
		if contribution != null:
			var previous: StrataContribution = layer.contributions.get(state.key)
			contribution.revision = (previous.revision if previous != null else 0) + 1
			# A recook keeps a disabled contribution disabled; only set_enabled turns it back on.
			contribution.enabled = previous.enabled if previous != null else true
			contribution.producer_path = layer.get_path_to(host)
			contribution.producer_instance = host.get_instance_id()
			contribution.producer_signature = state.context.get("signature", {}).duplicate(true)
			contribution.source_tokens.assign(state.inputs)
			var evidence: Dictionary = state.context.get("reload_evidence", {})
			if not evidence.is_empty():
				contribution.reload_receipt = {"version": 1, "evidence": evidence.duplicate(true), "target": reload_target_digest(layer), "output": contribution_digest(contribution)}
		prepared[identity] = contribution
	if prepared.size() != state.targets.size(): return reject(ticket, "A declared contribution target is missing; previous contributions retained")
	# Final check and publication have no awaits or notifications in between.
	if not _current(state): return reject(ticket, "Cook became stale during contribution validation")
	var changes: Array = []
	for identity in prepared:
		changes.append({"layer": state.targets[identity].ref.get_ref(), "contribution": prepared[identity]})
	var applied := _apply(state.key, changes, "Committed contribution %s" % state.key, true)
	_tickets.erase(ticket.id)
	for identity in state.targets:
		var layer: StrataLayer = state.targets[identity].ref.get_ref()
		_drop_pending(layer, state.key, int(state.generations[identity]))
		if applied.ok:
			# The committed contribution reads this cook's inputs now (nothing once it is removed).
			var owner_key := _owner_key(layer)
			if not _reads.has(owner_key): _reads[owner_key] = {}
			if layer.contributions.has(state.key): _reads[owner_key][state.key] = state.reads
			else: (_reads[owner_key] as Dictionary).erase(state.key)
			_publish_reads(owner_key)
	if not applied.ok:
		for identity in state.targets:
			var layer: StrataLayer = state.targets[identity].ref.get_ref()
			var existing: StrataContribution = layer.contributions.get(state.key)
			if existing != null:
				existing.stale = true
				existing.status = "Merge rejected; previous contribution retained: " + String(applied.message)
			_refresh_status(layer, "Contribution %s rejected; previous result retained: %s" % [state.key, applied.message])
	return applied


## Removes contribution [param key] from [param layer] (a deleted or retired producer) and
## restores what lies below wherever it was the only owner. A cook of that contributor still
## in flight is made stale. Returns [code]{ok, message, changed}[/code].
static func remove(layer: StrataLayer, key: String) -> Dictionary:
	if not is_instance_valid(layer) or not layer.is_contribution_layer(): return _error("Not a contribution layer")
	if not layer.contribution_load_error.is_empty(): return _error("Saved contributions need recovery: " + layer.contribution_load_error)
	var generation_key := _generation_key(layer, key)
	_generations[generation_key] = int(_generations.get(generation_key, 0)) + 1
	var owner_key := _owner_key(layer)
	if _reads.has(owner_key): (_reads[owner_key] as Dictionary).erase(key)
	if _pending.has(owner_key): (_pending[owner_key] as Dictionary).erase(key)
	_publish_reads(owner_key)
	if not layer.contributions.has(key): return {"ok": true, "message": "No contribution %s" % key, "changed": {}}
	return _apply(key, [{"layer": layer, "contribution": null}], "Removed contribution %s" % key)


## Turns contribution [param key] of [param layer] on or off without deleting it: a disabled
## contribution stays stored (and is kept disabled by recooks) but takes no part in the merge, so
## the terrain it covered shows what lies below. Each change is a new revision, saved like a commit.
static func set_enabled(layer: StrataLayer, key: String, enabled: bool) -> Dictionary:
	if not is_instance_valid(layer) or not layer.is_contribution_layer(): return _error("Not a contribution layer")
	if not layer.contribution_load_error.is_empty(): return _error("Saved contributions need recovery: " + layer.contribution_load_error)
	var existing: StrataContribution = layer.contributions.get(key)
	if existing == null: return _error("No contribution %s on %s" % [key, layer.name])
	if existing.enabled == enabled: return {"ok": true, "message": "Contribution %s is already %s" % [key, "enabled" if enabled else "disabled"], "changed": {}}
	var copy := _successor(existing, existing)
	copy.enabled = enabled
	return _apply(key, [{"layer": layer, "contribution": copy}], "%s contribution %s" % ["Enabled" if enabled else "Disabled", key])


## Puts [param contribution] (or nothing, for null) back as contribution [param key] of
## [param layer], for undo and redo: take [code]layer.contributions.get(key)[/code] before a
## change and pass it here to revert. The contribution is published as a new revision (its
## samples are shared, never edited); a cook of that contributor still in flight becomes stale.
## Callers own the lifecycle: contributions are never removed because a producer node left the
## tree (a scene unload or tab switch does that too); call this, [method remove] or
## [method set_enabled] from the user action that deletes or disables a producer.
static func replace(layer: StrataLayer, key: String, contribution: StrataContribution) -> Dictionary:
	if not is_instance_valid(layer) or not layer.is_contribution_layer(): return _error("Not a contribution layer")
	if not layer.contribution_load_error.is_empty(): return _error("Saved contributions need recovery: " + layer.contribution_load_error)
	if not valid_key(key): return _error("Invalid contributor key")
	if contribution == null: return remove(layer, key)
	var checked := contribution.check()
	if not checked.ok: return checked
	if contribution.key != key: return _error("Contribution %s cannot be restored as %s" % [contribution.key, key])
	for name in contribution.get_channel_names():
		var rule := rule_of(layer, name)
		if not rule.ok: return rule
	# Undo restores this contribution's committed dependencies, and supersedes only its own
	# pending cook. Check that restoring old reads does not close a newly introduced cycle.
	var owner_key := _owner_key(layer)
	var restored_reads: Array = []
	for token in contribution.source_tokens:
		for dependency in token.get("layers", []):
			var read: StrataLayer = dependency.ref.get_ref()
			if is_instance_valid(read): restored_reads.append(dependency.ref)
	var committed: Dictionary = (_reads.get(owner_key, {}) as Dictionary).duplicate()
	committed[key] = restored_reads
	var pending: Dictionary = (_pending.get(owner_key, {}) as Dictionary).duplicate()
	pending.erase(key)
	var proposed_owners := StrataProcedural._owners.duplicate()
	proposed_owners[layer.get_instance_id()] = {"host": weakref(layer), "key": owner_key}
	var proposed_reads := StrataProcedural._reads.duplicate()
	proposed_reads[owner_key] = _union(committed, pending)
	if StrataProcedural._cycle(owner_key, proposed_owners, proposed_reads, [], {}): return _error("Restored contribution would create a terrain producer dependency cycle")
	var generation_key := _generation_key(layer, key)
	_generations[generation_key] = int(_generations.get(generation_key, 0)) + 1
	_pending[owner_key] = pending
	_publish_reads(owner_key)
	var applied := _apply(key, [{"layer": layer, "contribution": _successor(contribution, layer.contributions.get(key))}], "Restored contribution %s" % key)
	if applied.ok:
		_reads[owner_key] = committed
		StrataProcedural._owners = proposed_owners
		_publish_reads(owner_key)
	return applied


## A new revision of [param source]'s samples and settings, numbered after [param current].
static func _successor(source: StrataContribution, current: StrataContribution) -> StrataContribution:
	var copy := StrataContribution.new()
	copy.key = source.key
	copy.priority = source.priority
	copy.enabled = source.enabled
	copy.producer_path = source.producer_path
	copy.producer_instance = source.producer_instance
	copy.producer_signature = source.producer_signature.duplicate(true)
	copy.reload_receipt = source.reload_receipt.duplicate(true)
	copy.reload_pending = source.reload_pending
	copy.datums = source.datums.duplicate()
	copy.data = source.data
	copy.revision = (current.revision if current != null else source.revision) + 1
	copy.source_tokens = source.source_tokens.duplicate()
	copy.stale = source.stale
	return copy


## Recombines the changed tiles of every layer in [param changes]
## ([code]{layer, contribution}[/code], null to remove [param key]) and publishes them, or
## changes nothing and fails. Every touched tile of every layer and channel is merged into a
## scratch resource first and every publication is checked; only then are the prepared tiles
## moved into the live merged fields, so a failure never leaves a live field that differs from
## what the (unchanged) contribution set merges to. [param fresh] marks a cook: only a cook makes
## the contribution current again (a restored or toggled one keeps its staleness).
static func _apply(key: String, changes: Array, verb: String, fresh: bool = false) -> Dictionary:
	# Plan: per layer and channel, the tiles the old or new contribution covers.
	var plans: Array = []
	for change in changes:
		var layer: StrataLayer = change.layer
		if not layer.contribution_load_error.is_empty(): return _error("Saved contributions need recovery: " + layer.contribution_load_error)
		var next: StrataContribution = change.contribution
		var previous: StrataContribution = layer.contributions.get(key)
		var after := layer.contributions.duplicate()
		if next != null: after[key] = next
		else: after.erase(key)
		var channels := {}
		# The owned index rectangle of the old and of the new contribution, kept apart so a moved
		# contribution reports two small places, never one rectangle spanning both.
		var bounds: Array[Rect2i] = []
		for source: StrataContribution in [previous, next]:
			if source == null: continue
			var source_bounds := Rect2i()
			for name in source.get_channel_names():
				if not channels.has(name): channels[name] = {}
				for tile in source.owned_tiles(StringName(name)): channels[name][tile] = true
				# Scans only this contributor's own tiles.
				var owned := source.data.get_owned_rect(StringName(name))
				source_bounds = owned if not source_bounds.has_area() else source_bounds.merge(owned)
			if source_bounds.has_area(): bounds.append(source_bounds)
		plans.append({"layer": layer, "before": layer.contributions, "after": after, "channels": channels, "bounds": bounds})
	# Prepare: merge the touched tiles into scratch resources (bounded by the touched tiles; no
	# live data changes) and check that every live field can take them.
	var takes: Array = []
	for plan in plans:
		var layer: StrataLayer = plan.layer
		plan["fields"] = layer.procedural_fields.duplicate()
		plan["changed"] = {}
		for name in plan.channels:
			var rule := rule_of(layer, name)
			if not rule.ok: return _error(String(rule.message))
			var field: StrataFieldData = plan.fields.get(name)
			if field == null:
				field = _new_field(layer, name)
				plan.fields[name] = field
			var tiles: Array = (plan.channels[name] as Dictionary).keys()
			var scratch := StrataLayerData.new()
			if not scratch.set_channel_format(StringName(name), field.data.get_channel_format(StringName(name))): return _error("Channel %s: unsupported merged format" % name)
			var merged := _merge(scratch, name, plan.after, tiles, int(rule.merge))
			if not merged.ok: return _error("Channel %s: %s" % [name, merged.message])
			var fits: Dictionary = field.data.take_tiles(StringName(name), scratch, tiles, false)
			if not fits.ok: return _error("Channel %s: %s" % [name, fits.message])
			takes.append({"plan": plan, "field": field, "channel": name, "scratch": scratch, "tiles": tiles})
	# Worker tasks of the editor preview read the live merged data; finish them first.
	var previews := {}
	for plan in plans:
		var terrain := (plan.layer as StrataLayer).get_parent() as StrataTerrain3D
		if terrain != null and not previews.has(terrain) and is_instance_valid(terrain.editor_preview_bridge) and terrain.editor_preview_bridge.has_method("refresh_areas"):
			previews[terrain] = terrain.editor_preview_bridge.can_patch_region()
	# Publish: everything was checked above and nothing in between changes these resources.
	for take in takes:
		var taken: Dictionary = (take.field as StrataFieldData).data.take_tiles(StringName(take.channel), take.scratch, take.tiles)
		if not taken.ok:
			# Unreachable unless the checks above are incomplete. Live fields may hold part of the
			# new merge now: rebuild every target from its unchanged contribution set and fail.
			var message := "Channel %s: %s after validation" % [take.channel, taken.message]
			push_error("Strata: contribution publication failed: " + message)
			for plan in plans: _restore(plan.layer, message)
			return _error(message)
		if not (taken.changed as Array).is_empty(): take.plan.changed[take.channel] = taken.changed
	var changed := {}
	var notifications: Array = []
	for plan in plans:
		var layer: StrataLayer = plan.layer
		var fields: Dictionary = plan.fields
		for name in fields.keys():
			var field: StrataFieldData = fields[name]
			if not field.data.get_channel_names().has(name):
				fields.erase(name)
				continue
			if plan.changed.has(name):
				field.resolution = _resolution(field, name)
				notifications.append(field)
		var modes := {}
		for name in fields: modes[String(name)] = int(rule_of(layer, String(name)).composition)
		layer.contributions = plan.after
		layer.procedural_fields = fields
		layer.composition_modes = modes
		layer.producer_id = PRODUCER
		layer.procedural_revision += 1
		var next: StrataContribution = plan.after.get(key)
		if next != null:
			# Only a cook makes a contribution current; a restored or toggled one keeps its state.
			if fresh: next.stale = false
			next.status = "%s revision %d" % [verb, next.revision]
		_refresh_status(layer, "%s; %d contributions, %d channels" % [verb, plan.after.size(), fields.size()])
		changed[layer.layer_id] = plan.changed
	for field in notifications: (field as StrataFieldData).emit_changed()
	# One preview update per terrain: the editor preview patches what all of its layers changed
	# at once (one update per layer would record the second layer's change as already composed).
	var notices := {}
	for plan in plans:
		var layer: StrataLayer = plan.layer
		layer._data_changed()
		plan["areas"] = changed_areas(layer, plan.changed, plan.bounds)
		_collect_preview_areas(layer, plan.areas, plan.changed, previews, notices)
	for terrain: StrataTerrain3D in notices:
		var bridge: Node = terrain.editor_preview_bridge
		if is_instance_valid(bridge): bridge.refresh_areas(notices[terrain].areas, PackedStringArray((notices[terrain].channels as Dictionary).keys()), bool(previews[terrain]))
	var unsaved: PackedStringArray = []
	for plan in plans:
		var layer: StrataLayer = plan.layer
		var terrain := layer.get_parent() as StrataTerrain3D
		if terrain != null and StrataStorage.has_storage(terrain):
			var saved := StrataStorage.save_contribution(terrain, layer, key)
			if not saved.ok:
				layer.procedural_status += "; NOT SAVED: " + String(saved.message)
				unsaved.append(String(layer.name))
	# The runtime bake hears about exactly these areas (and, with
	# StrataTerrain3D.runtime_local_updates, publishes them now).
	var runtime := {}
	for plan in plans:
		var layer: StrataLayer = plan.layer
		var terrain := layer.get_parent() as StrataTerrain3D
		if terrain == null: continue
		if (plan.changed as Dictionary).is_empty():
			terrain.runtime_contribution_unchanged(layer)
			continue
		terrain.note_runtime_change(layer, plan.areas, PackedStringArray((plan.changed as Dictionary).keys()))
		if terrain.runtime_local_updates and terrain.runtime_data != null: runtime[layer.layer_id] = terrain.last_runtime_update
	var message := "%s on %d layers" % [verb, plans.size()]
	if not unsaved.is_empty(): message += "; not saved to storage: " + ", ".join(unsaved)
	return {"ok": true, "message": message, "changed": changed, "runtime": runtime}


## Rebuilds the merged result of [param layer] from its contribution set after a publication
## failed part way; without a consistent result the layer keeps none and says why.
static func _restore(layer: StrataLayer, message: String) -> void:
	var rebuilt := rebuild(layer)
	if not rebuilt.ok:
		layer.procedural_fields = {}
		layer.composition_modes = {}
	layer.procedural_revision += 1
	layer.procedural_stale = true
	layer.procedural_status = "Contribution publication failed (%s); %s" % [message, "merged result rebuilt from the previous contributions" if rebuilt.ok else "no merged result: " + String(rebuilt.message)]
	layer._data_changed()


## Merges [param tiles] of [param channel] from the enabled contributions in merge order into
## [param target]. StrataLayerData.merge_tiles knows only index lattices and merges whatever it
## is given: every contribution here was checked against the layer's lattice by [method build],
## which is the contract that makes the indices comparable.
static func _merge(target: StrataLayerData, channel: String, contributions: Dictionary, tiles: Array, rule: int) -> Dictionary:
	var sources: Array = []
	var offsets := PackedFloat64Array()
	for contribution in ordered(contributions):
		if contribution.get_channel_names().has(channel):
			sources.append(contribution.data)
			offsets.append(contribution.datum(StringName(channel)))
	return target.merge_tiles(StringName(channel), sources, offsets, rule, tiles)


## A merged field's resolution: the lattice up to the end of its last owned tile (tile
## granular, so it costs no sample scan; samples past the owned ones are unowned). Raw
## snapshots of a contribution layer read only the owned rectangle, not this extent.
static func _resolution(field: StrataFieldData, channel: String) -> Vector2i:
	var end := Vector2i.ONE
	for tile: Vector2i in field.data.get_owned_tiles(StringName(channel)):
		end = end.max((tile + Vector2i.ONE) * TILE_SIZE)
	return end


static func _new_field(layer: StrataLayer, channel: String) -> StrataFieldData:
	var grid := lattice(layer)
	var field := StrataFieldData.new()
	field.channel = StringName(channel)
	field.sample_origin = grid.origin
	field.sample_step_x = grid.step_x
	field.sample_step_y = grid.step_y
	field.resolution = Vector2i.ONE
	field.attrs = {"role": "value", "contributions": true}
	return field


## Terrain-local areas a change touched: for each changed tile of [param changed]
## ({channel: Array[Vector2i]}), the tile grown by one lattice step and clipped to each of
## [param bounds] (the index rectangles the old and the new contribution own), so a small or
## moved contribution reports only the places it was and is, never its whole tiles or a
## rectangle spanning both places. Without bounds the grown tiles are reported.
## The editor preview and the runtime record get the same areas.
static func changed_areas(layer: StrataLayer, changed: Dictionary, bounds: Array[Rect2i]) -> Array[Rect2]:
	var spacing := layer.contribution_spacing
	var owned: Array[Rect2] = []
	for rect in bounds:
		owned.append(Rect2(layer.contribution_origin + Vector2(rect.position) * spacing, Vector2(rect.size - Vector2i.ONE) * spacing).grow(spacing))
	var areas: Array[Rect2] = []
	var seen := {}
	for name in changed:
		for tile: Vector2i in changed[name]:
			if seen.has(tile): continue
			seen[tile] = true
			var area := tile_area(layer, tile)
			if owned.is_empty():
				areas.append(area)
				continue
			for clip in owned:
				var part := area.intersection(clip)
				if part.has_area(): areas.append(part)
	return areas


## Adds [param areas] and the channels of [param changed] of [param layer] to its terrain's
## pending preview notice in [param notices] ([code]{terrain: {areas, channels}}[/code]); the
## caller sends one [method StrataEditorPreview.refresh_areas] per terrain.
static func _collect_preview_areas(layer: StrataLayer, areas: Array[Rect2], changed: Dictionary, previews: Dictionary, notices: Dictionary) -> void:
	var terrain := layer.get_parent() as StrataTerrain3D
	if terrain == null or not previews.has(terrain) or changed.is_empty(): return
	if not notices.has(terrain): notices[terrain] = {"areas": [] as Array[Rect2], "channels": {}}
	var notice: Dictionary = notices[terrain]
	(notice.areas as Array).append_array(areas)
	for name in changed: notice.channels[name] = true


static func _refresh_status(layer: StrataLayer, message: String) -> void:
	var stale := 0
	for key in layer.contributions:
		var contribution: StrataContribution = layer.contributions[key]
		if contribution == null or contribution.stale: stale += 1
	layer.procedural_stale = stale > 0
	layer.procedural_status = message + (" · %d stale contributions" % stale if stale > 0 else "")


# ─────────────────────────────────────────────
# Loading and freshness
# ─────────────────────────────────────────────

## Rebuilds the merged result of [param layer] from all its contributions (after loading).
## Every contribution is checked first; on failure the layer keeps no result and says why.
static func rebuild(layer: StrataLayer) -> Dictionary:
	if not layer.is_contribution_layer(): return _error("Not a contribution layer")
	var rules := _check_rules(layer)
	if not rules.ok: return rules
	var channels := {}
	for key in layer.contributions:
		var contribution: StrataContribution = layer.contributions[key]
		if contribution == null: return _error("Contribution %s is missing" % key)
		var checked := contribution.check()
		if not checked.ok: return checked
		if contribution.key != String(key): return _error("Contribution file %s names itself %s" % [key, contribution.key])
		for name in contribution.get_channel_names():
			if not rule_of(layer, name).ok: return _error("Contribution %s writes channel %s, which has no rule" % [key, name])
			if not channels.has(name): channels[name] = {}
			for tile in contribution.owned_tiles(StringName(name)): channels[name][tile] = true
	var fields := {}
	var modes := {}
	for name in channels:
		var field := _new_field(layer, name)
		var merged := _merge(field.data, name, layer.contributions, (channels[name] as Dictionary).keys(), int(rule_of(layer, name).merge))
		if not merged.ok: return _error("Channel %s: %s" % [name, merged.message])
		if not field.data.get_channel_names().has(name): continue
		field.resolution = _resolution(field, name)
		fields[name] = field
		modes[name] = int(rule_of(layer, name).composition)
	layer.procedural_fields = fields
	layer.composition_modes = modes
	return {"ok": true, "message": "Rebuilt %d channels from %d contributions" % [fields.size(), layer.contributions.size()]}


## Called when a contribution layer enters the scene or its contributions were loaded from
## storage: rebuilds the merged result and marks every contribution stale until its producer
## cooks again or verifies saved evidence and installs new session tokens (tokens are not saved).
static func loaded(layer: StrataLayer) -> void:
	for key in layer.contributions:
		var contribution: StrataContribution = layer.contributions[key]
		if contribution != null:
			contribution.stale = true
			contribution.reload_pending = true
			contribution.source_tokens.clear()
			contribution.status = "Loaded; verification or explicit recook required"
	if layer.procedural_fields.is_empty() and not layer.contributions.is_empty():
		var rebuilt := rebuild(layer)
		if not rebuilt.ok:
			layer.procedural_fields = {}
			layer.procedural_stale = true
			layer.procedural_status = "Contributions could not be merged: " + String(rebuilt.message)
			push_error("Strata: %s: %s" % [layer.name, layer.procedural_status])
			return
	_refresh_status(layer, "%d saved contributions loaded" % layer.contributions.size() if not layer.contributions.is_empty() else "Contribution layer; no contributions yet")


## Marks every contribution of [param layer] stale whose recorded inputs changed. Returns
## whether any did.
static func check_sources(layer: StrataLayer) -> bool:
	var marked := false
	for key in layer.contributions:
		var contribution: StrataContribution = layer.contributions[key]
		if contribution != null and not contribution.stale and not contribution.source_tokens.is_empty() and not contribution.sources_current():
			contribution.stale = true
			contribution.status = "An input changed since this contribution was cooked; explicit recook required"
			marked = true
	if marked:
		_refresh_status(layer, "An input of a contribution changed; explicit recook required")
		layer.mark_producer_intent()
	return marked


## Marks contribution [param key] stale (its producer's inputs or parameters changed).
static func mark_stale(layer: StrataLayer, key: String, reason: String) -> void:
	var contribution: StrataContribution = layer.contributions.get(key)
	if contribution == null: return
	contribution.reload_pending = false
	if contribution.stale: return
	contribution.stale = true
	contribution.status = reason
	_refresh_status(layer, "Contribution %s: %s" % [key, reason])
	layer.mark_producer_intent()


## Stable SHA256 of value data. Dictionaries are ordered by encoded key; image/packed-array
## bytes are hashed natively, never by looping over samples. Objects other than Image are not
## supported: callers pass explicit content descriptors, never live resource identities.
static func content_digest(value: Variant) -> String:
	var hashing := HashingContext.new()
	hashing.start(HashingContext.HASH_SHA256)
	_digest_value(hashing, value)
	return hashing.finish().hex_encode()


static func _digest_value(hashing: HashingContext, value: Variant) -> void:
	hashing.update(var_to_bytes(typeof(value)))
	if value is Dictionary:
		var keys: Array = value.keys()
		keys.sort_custom(func(a, b): return var_to_bytes(a).hex_encode() < var_to_bytes(b).hex_encode())
		hashing.update(var_to_bytes(keys.size()))
		for key in keys:
			_digest_value(hashing, key)
			_digest_value(hashing, value[key])
	elif value is Array:
		hashing.update(var_to_bytes(value.size()))
		for entry in value: _digest_value(hashing, entry)
	elif value is Image:
		hashing.update(var_to_bytes([value.get_size(), value.get_format(), value.has_mipmaps()]))
		hashing.update(value.get_data())
	else:
		hashing.update(var_to_bytes(value))


## Bounded contributor bytes, including ownership, datums and merge priority. Enabled is a
## lifecycle switch, not cooked content; toggling it keeps the same evidence.
static func contribution_digest(contribution: StrataContribution) -> String:
	return content_digest([contribution.format_version, contribution.key, contribution.priority, contribution.datums, contribution.data.snapshot()])


## Persistent target contract, independent of scene instance IDs and other contributors.
static func reload_target_digest(layer: StrataLayer) -> String:
	var terrain := layer.get_parent() as StrataTerrain3D
	var order: Array = []
	for entry in terrain.get_layers(): order.append(entry.ensure_identity())
	return content_digest([layer.ensure_identity(), layer.procedural, lattice(layer), layer.contribution_rules, order, terrain.base_bounds, terrain.global_transform])


## Receipt shape is checked before comparisons, so corrupt but loadable metadata fails closed.
static func valid_reload_receipt(receipt: Dictionary) -> bool:
	return receipt.get("version") is int and receipt.version == 1 and receipt.get("evidence") is Dictionary and not receipt.evidence.is_empty() and receipt.get("target") is String and receipt.get("output") is String


## Verifies a loaded cache using producer evidence recomputed by its bridge. The caller must
## compare actual external inputs/definition content, not merely saved paths. This also verifies
## target/output integrity and restores the cycle-checked dependency graph and session tokens.
## It never replaces samples/revisions, clears runtime dirty areas, or revives a cache explicitly
## invalidated in this session. Legacy receipts require one ordinary recook.
static func revalidate_loaded(host: Node, layer: StrataLayer, key: String, inputs: Array, evidence: Dictionary) -> Dictionary:
	if not is_instance_valid(host) or not host.is_inside_tree() or not is_instance_valid(layer) or not layer.is_inside_tree() or not layer.is_contribution_layer(): return _error("Reload verification needs a live producer and contribution layer")
	if not layer.contribution_load_error.is_empty(): return _error("Saved contributions need recovery: " + layer.contribution_load_error)
	var contribution: StrataContribution = layer.contributions.get(key)
	if contribution == null: return _error("Missing cached contribution " + key)
	if not contribution.reload_pending: return _error("Contribution is not awaiting reload verification")
	if producer_of(layer, contribution) != host: return _error("Cached contribution producer is missing or different")
	var owner_key := _owner_key(layer)
	if (_pending.get(owner_key, {}) as Dictionary).has(key): return _error("Contribution has a cook in flight")
	if not layer.data.get_channel_names().is_empty(): return _error("Contribution layer contains manual data")
	var receipt := contribution.reload_receipt
	if not valid_reload_receipt(receipt) or evidence.is_empty() or receipt.evidence != evidence: return _error("Cached contribution input/producer evidence differs or is missing")
	if not contribution.check().ok or receipt.get("target", "") != reload_target_digest(layer) or receipt.get("output", "") != contribution_digest(contribution): return _error("Cached contribution target or output content differs")
	var tokens: Array[Dictionary] = []
	var reads: Array = []
	for input in inputs:
		if not input is Dictionary or not input.get("ok", false) or not input.get("token") is Dictionary or not StrataProcedural.token_is_current(input.token): return _error("Reload input snapshot is invalid or stale")
		tokens.append(input.token.duplicate(true))
		for dependency in input.token.get("layers", []):
			if dependency.ref.get_ref() == layer: return _error("Contribution feedback in reload input")
			reads.append(dependency.ref)
	var owners: Dictionary = StrataProcedural._owners.duplicate()
	owners[layer.get_instance_id()] = {"host": weakref(layer), "key": owner_key}
	var committed: Dictionary = (_reads.get(owner_key, {}) as Dictionary).duplicate()
	committed[key] = reads
	var proposed: Dictionary = StrataProcedural._reads.duplicate()
	proposed[owner_key] = _union(committed, _pending.get(owner_key, {}))
	if StrataProcedural._cycle(owner_key, owners, proposed, [], {}): return _error("Terrain producer dependency cycle during reload verification")
	StrataProcedural._owners = owners
	_reads[owner_key] = committed
	_publish_reads(owner_key)
	contribution.source_tokens = tokens
	contribution.producer_instance = host.get_instance_id()
	contribution.reload_pending = false
	contribution.stale = false
	contribution.status = "Saved contribution verified"
	_refresh_status(layer, "Saved contribution %s verified" % key)
	(layer.get_parent() as StrataTerrain3D).runtime_contribution_unchanged(layer)
	return {"ok": true, "message": contribution.status}
