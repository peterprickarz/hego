@tool
class_name StrataStorage
extends RefCounted
## Fixed-path files for a terrain's data, so every layer and the bake live in one known place
## and a cook overwrites them instead of adding new files.
##
## With [member StrataTerrain3D.storage_directory] set to a project directory, the layout is:
## [codeblock]
## <directory>/<layer>.res             a manual layer's samples (StrataLayerData)
## <directory>/<layer>/<channel>.res   one cooked channel of a procedural layer (StrataFieldData)
## <directory>/contributions/<layer_id>/manifest.json      a contribution layer's contributor set
## <directory>/contributions/<layer_id>/<key>_<hash>.r<revision>.<token>.res   one contributor revision
## <directory>/runtime_data.res        the published bake's manifest (StrataRuntimeData)
## <directory>/regions/region_<i>_<j>.<generation>.res      one StrataRegionData per region of the bake (all levels)
## <directory>/regions/region_<i>_<j>.<generation>.lod.res  the same region from the manifest's lod_level up (see
##                                             StrataRegionData.first_level), for distant tiers
## [/codeblock]
## Layer names become snake_case file names. A procedural commit saves its fields here on its
## own (see [method StrataProcedural.commit_fields]); manual layers are saved with
## [method save_layers], which the terrain exposes as an inspector button. Every write goes
## to a temporary file first and is renamed into place, so a failed save leaves the previous
## file intact. The scene then references these files by path, and a file that changes on
## disk is a visible, reviewable diff.
##
## A contribution layer ([StrataContributions]) saves no merged channel: each commit writes only
## the changed contributor's file and then the manifest (format version, lattice, rules and the
## revision of every contributor), each through a temporary file. A failed write leaves the
## previous file and manifest in place; a contributor file is removed only after a manifest
## without it was written. Loading reads the manifest and rebuilds the merged result.

const RUNTIME_DATA_FILE := "runtime_data.res"
const CONTROL_IDS_FILE := "material_ids.res"
const CONTROL_WEIGHTS_FILE := "material_weights.res"
const REGION_DIRECTORY := "regions"
const TEMPORARY_SUFFIX := "~.res"
const CONTRIBUTION_DIRECTORY := "contributions"
const CONTRIBUTION_MANIFEST := "manifest.json"
const CONTRIBUTION_FORMAT := 2


static func has_storage(terrain: StrataTerrain3D) -> bool:
	return is_instance_valid(terrain) and not terrain.storage_directory.strip_edges().is_empty()


## The terrain's storage directory without a trailing slash, or "" when it has none.
static func directory(terrain: StrataTerrain3D) -> String:
	if not has_storage(terrain):
		return ""
	return terrain.storage_directory.strip_edges().rstrip("/")


static func layer_file_name(layer: StrataLayer) -> String:
	return String(layer.name).to_snake_case()


static func layer_data_path(terrain: StrataTerrain3D, layer: StrataLayer) -> String:
	return directory(terrain).path_join(layer_file_name(layer) + ".res")


static func layer_directory(terrain: StrataTerrain3D, layer: StrataLayer) -> String:
	return directory(terrain).path_join(layer_file_name(layer))


static func field_path(terrain: StrataTerrain3D, layer: StrataLayer, channel: String) -> String:
	return layer_directory(terrain, layer).path_join(channel + ".res")


static func runtime_data_path(terrain: StrataTerrain3D) -> String:
	return directory(terrain).path_join(RUNTIME_DATA_FILE)


static func regions_directory(terrain: StrataTerrain3D) -> String:
	return directory(terrain).path_join(REGION_DIRECTORY)


static func control_ids_path(terrain: StrataTerrain3D) -> String:
	return directory(terrain).path_join(CONTROL_IDS_FILE)


static func control_weights_path(terrain: StrataTerrain3D) -> String:
	return directory(terrain).path_join(CONTROL_WEIGHTS_FILE)


## Saves every layer and the published bake, if any. Returns [code]{ok, message, saved}[/code],
## where [code]saved[/code] lists the files written.
static func save_all(terrain: StrataTerrain3D) -> Dictionary:
	var layers := save_layers(terrain)
	if not layers.ok:
		return layers
	if terrain.runtime_data != null:
		var bake := save_runtime_data(terrain)
		if not bake.ok:
			return bake
		layers.saved.append_array(bake.saved)
	layers.message = "Saved %d terrain files to %s" % [layers.saved.size(), directory(terrain)]
	return layers


## Saves each layer: manual layers by their samples, procedural layers by their fields.
static func save_layers(terrain: StrataTerrain3D) -> Dictionary:
	if not has_storage(terrain):
		return _error("This terrain has no storage directory")
	var saved: Array = []
	for layer in terrain.get_layers():
		var result: Dictionary
		if layer.is_contribution_layer(): result = save_contributions(terrain, layer)
		elif layer.procedural: result = save_procedural_fields(terrain, layer)
		else: result = save_layer_data(terrain, layer)
		if not result.ok:
			return result
		saved.append_array(result.saved)
	_mark_scene_unsaved(terrain)
	return {"ok": true, "message": "Saved %d layer files" % saved.size(), "saved": saved}


## A manual layer's samples to [code]<directory>/<layer>.res[/code]. An empty layer whose
## file does not exist yet is skipped; an existing file is kept current even when empty.
static func save_layer_data(terrain: StrataTerrain3D, layer: StrataLayer) -> Dictionary:
	if not has_storage(terrain):
		return _error("This terrain has no storage directory")
	var path := layer_data_path(terrain, layer)
	if layer.data.get_channel_names().is_empty() and not FileAccess.file_exists(path):
		return {"ok": true, "message": "Empty layer %s has nothing to save" % layer.name, "saved": []}
	var made := _ensure_directory(directory(terrain))
	if not made.ok:
		return made
	return _save_resources([{"resource": layer.data, "path": path}])


## A procedural layer's cooked channels to [code]<directory>/<layer>/<channel>.res[/code], all
## or nothing, with files of channels the result no longer has removed afterwards.
static func save_procedural_fields(terrain: StrataTerrain3D, layer: StrataLayer) -> Dictionary:
	if not has_storage(terrain):
		return _error("This terrain has no storage directory")
	# A contribution layer's merged result is derived and never serialized; its contributions are.
	if layer.is_contribution_layer():
		return save_contributions(terrain, layer)
	var restored := layer.restore_scene_fields(true)
	if restored != OK and restored != ERR_DOES_NOT_EXIST:
		return _error("Could not restore all scene fields for %s. Storage was left intact." % layer.name)
	var folder := layer_directory(terrain, layer)
	var made := _ensure_directory(folder)
	if not made.ok:
		return made
	var entries: Array = []
	for channel in layer.procedural_fields:
		var name := String(channel)
		if not name.is_valid_filename() or name.begins_with("."):
			return _error("Channel %s cannot be a file name" % name)
		entries.append({"resource": layer.procedural_fields[channel], "path": field_path(terrain, layer, name)})
	var result := _save_resources(entries)
	if not result.ok:
		return result
	# Only this layer's own channel files live here, so anything else is a stale channel.
	var keep := {}
	for entry in entries:
		keep[String(entry.path).get_file()] = true
	for file in DirAccess.get_files_at(folder):
		if file.get_extension() == "res" and not keep.has(file):
			DirAccess.remove_absolute(ProjectSettings.globalize_path(folder.path_join(file)))
			result.saved.append("removed " + folder.path_join(file))
	layer.procedural_fields_saved.emit()
	return result


## Saves a runtime manifest after writing any embedded regions under immutable generation
## names. Old region files are retained for other saved manifests/scenes and threaded readers.
## [param source] permits publishing a new bake durably before the terrain switches to it.
static func save_runtime_data(terrain: StrataTerrain3D, embed_regions: bool = false, source: StrataRuntimeData = null) -> Dictionary:
	if not has_storage(terrain): return _error("This terrain has no storage directory")
	var data := source if source != null else terrain.runtime_data
	if data == null: return _error("This terrain has no published bake to save")
	var made := _ensure_directory(directory(terrain))
	if not made.ok: return made
	var checked := data.validate()
	if not checked.ok: return _error("The published bake is invalid and was not saved: " + String(checked.message))
	var saved: Array = []
	var manifest := data
	var converted := false
	if not data.regions.is_empty() and not embed_regions:
		manifest = data.duplicate_runtime(false)
		if manifest == null: return _error("Could not copy the runtime manifest")
		var folder := regions_directory(terrain)
		made = _ensure_directory(folder)
		if not made.ok: return made
		var token := Crypto.new().generate_random_bytes(16).hex_encode()
		var entries: Array = []
		var files := {}
		for xy in data.regions:
			var stem := "region_%d_%d.b%s" % [xy.x, xy.y, token]
			files[xy] = stem
			entries.append({"resource": manifest.regions[xy], "path": folder.path_join(stem + ".res")})
			var lod: StrataRegionData = (manifest.regions[xy] as StrataRegionData).partial_copy(data.lod_level) if data.lod_level > 0 and data.lod_level < data.mip_levels else null
			if lod != null: entries.append({"resource": lod, "path": folder.path_join(stem + ".lod.res")})
		var written := _save_resources(entries)
		if not written.ok:
			for entry in entries: _remove_all(PackedStringArray([entry.path]))
			return written
		saved.append_array(written.saved)
		manifest.attach_region_directory(folder)
		manifest.region_files = files
		converted = true
	elif embed_regions and data.regions.is_empty() and not data.region_directory.is_empty():
		manifest = data.duplicate_runtime(true)
		if manifest == null: return _error("Could not load every region to embed it")
		converted = true
	var published := _save_resources([{"resource": manifest, "path": runtime_data_path(terrain)}])
	if not published.ok:
		_remove_all(PackedStringArray(saved))
		return published
	if converted:
		if manifest.regions.is_empty():
			data.attach_region_directory(manifest.region_directory)
			data.region_files = manifest.region_files.duplicate()
		else:
			data.embed_regions(manifest.regions)
		data.take_over_path(runtime_data_path(terrain))
	saved.append_array(published.saved)
	return {"ok": true, "message": "Saved %d files" % saved.size(), "saved": saved}


## Deprecated: material IDs and weights are composed per region from the stack and saved with
## the bake (see [method save_runtime_data]); [method save_all] no longer writes these two
## files. Kept for old scenes and tests.
static func save_control_maps(terrain: StrataTerrain3D) -> Dictionary:
	if not has_storage(terrain):
		return _error("This terrain has no storage directory")
	if terrain.editor_control_ids == null or terrain.editor_control_weights == null:
		return _error("This terrain has no control maps to save")
	var made := _ensure_directory(directory(terrain))
	if not made.ok:
		return made
	return _save_resources([
		{"resource": terrain.editor_control_ids, "path": control_ids_path(terrain)},
		{"resource": terrain.editor_control_weights, "path": control_weights_path(terrain)},
	])


## Deprecated, see [method save_control_maps]. The control maps saved for this terrain as
## [code]{ids, weights}[/code], or empty when either file is missing. The terrain no longer
## loads them.
static func load_control_maps(terrain: StrataTerrain3D) -> Dictionary:
	if not has_storage(terrain) or not FileAccess.file_exists(control_ids_path(terrain)) or not FileAccess.file_exists(control_weights_path(terrain)):
		return {}
	var ids := ResourceLoader.load(control_ids_path(terrain), "Image", ResourceLoader.CACHE_MODE_IGNORE) as Image
	var weights := ResourceLoader.load(control_weights_path(terrain), "Image", ResourceLoader.CACHE_MODE_IGNORE) as Image
	if ids == null or weights == null:
		return {}
	return {"ids": ids, "weights": weights}


## Fills every layer the scene saved nothing for from its storage files: a hand layer's
## samples, or a procedural layer's channels. Layers that already hold data are left alone,
## so the scene's own references win when they exist. Returns the layers filled.
static func load_layers(terrain: StrataTerrain3D) -> PackedStringArray:
	var filled := PackedStringArray()
	if not has_storage(terrain):
		return filled
	for layer in terrain.get_layers():
		if layer.is_contribution_layer():
			if not layer.contributions.is_empty(): continue
			var loaded := reload_contributions(terrain, layer)
			if not loaded.ok:
				push_error("Strata: %s: %s" % [layer.name, loaded.message])
				layer.procedural_stale = true
				layer.procedural_status = "Saved contributions not loaded: " + String(loaded.message)
				continue
			if loaded.contributions.is_empty(): continue
			if not String(loaded.message).is_empty(): layer.procedural_status += "; " + String(loaded.message)
			filled.append(String(layer.name))
		elif layer.procedural:
			if layer.restore_scene_fields() != ERR_DOES_NOT_EXIST:
				continue
			var folder := layer_directory(terrain, layer)
			if not DirAccess.dir_exists_absolute(folder):
				continue
			var fields := {}
			for file in DirAccess.get_files_at(folder):
				if file.get_extension() != "res" or file.ends_with(TEMPORARY_SUFFIX):
					continue
				var field := ResourceLoader.load(folder.path_join(file), "", ResourceLoader.CACHE_MODE_IGNORE) as StrataFieldData
				if field == null or String(field.channel) != file.get_basename():
					push_error("Strata: %s is not the saved channel %s; ignoring the whole layer" % [folder.path_join(file), file.get_basename()])
					fields.clear()
					break
				fields[String(field.channel)] = field
			if fields.is_empty():
				continue
			layer.procedural_fields = fields
			layer.procedural_stale = true
			layer.procedural_status = "Saved result loaded from storage; explicit recook to refresh"
			filled.append(String(layer.name))
		else:
			if not layer.data.get_channel_names().is_empty():
				continue
			var path := layer_data_path(terrain, layer)
			if not FileAccess.file_exists(path):
				continue
			var data := ResourceLoader.load(path, "", ResourceLoader.CACHE_MODE_IGNORE) as StrataLayerData
			if data == null:
				continue
			layer.data = data
			filled.append(String(layer.name))
	return filled


## The bake saved for this terrain, or null when there is none on disk or it is an older
## format (a warning says to bake again). Its regions load on demand from the storage
## directory's regions folder unless the manifest embeds them.
static func load_runtime_data(terrain: StrataTerrain3D) -> StrataRuntimeData:
	if not has_storage(terrain):
		return null
	var path := runtime_data_path(terrain)
	if not FileAccess.file_exists(path):
		return null
	# A script class is not a loader type hint, so the cast does the type check.
	var data := ResourceLoader.load(path, "", ResourceLoader.CACHE_MODE_IGNORE) as StrataRuntimeData
	if data == null:
		return null
	if data.format_version != StrataRuntimeData.FORMAT_VERSION:
		push_warning("Strata: %s is runtime format %d (current %d); it is not migrated, bake the terrain again" % [path, data.format_version, StrataRuntimeData.FORMAT_VERSION])
		return null
	# The directory is wherever this terrain's storage is now, not where the bake was saved.
	if data.regions.is_empty():
		data.region_directory = regions_directory(terrain)
	return data


# ─────────────────────────────────────────────

# Contribution layers
# ─────────────────────────────────────────────

## A contribution layer's directory, named by its persistent identity
## ([member StrataLayer.layer_id]) rather than its node name: its contributions are not saved in
## the scene, so renaming the layer must not lose them, and layers whose names map to one file
## name must not share (and delete) each other's contributor files.
static func contributions_directory(terrain: StrataTerrain3D, layer: StrataLayer) -> String:
	return directory(terrain).path_join(CONTRIBUTION_DIRECTORY).path_join(layer.ensure_identity())


static func contribution_manifest_path(terrain: StrataTerrain3D, layer: StrataLayer) -> String:
	return contributions_directory(terrain, layer).path_join(CONTRIBUTION_MANIFEST)


## The file name prefix of a contributor's revision: its key made file-safe and shortened, a
## hash of the whole key (distinct keys never share a file) and the revision.
static func contribution_file_prefix(key: String, revision: int) -> String:
	var readable := key.validate_filename().replace(" ", "_").replace(".", "_").left(48)
	return "%s_%s.r%d." % [readable, key.sha256_text().left(16), revision]


## A new file name for a contributor's revision: [method contribution_file_prefix] plus a random
## token, so a write never touches a file any manifest (published or not) may name. Files are
## written once and never replaced; a manifest stays valid until a newer one stops naming them.
static func contribution_file_name(key: String, revision: int) -> String:
	return contribution_file_prefix(key, revision) + Crypto.new().generate_random_bytes(4).hex_encode() + ".res"


## Saves contributor [param key] of [param layer] (its new revision, or its removal) and the
## manifest. Contributors whose current revision has no file yet are written too.
static func save_contribution(terrain: StrataTerrain3D, layer: StrataLayer, key: String) -> Dictionary:
	return _save_contribution_set(terrain, layer)


## Saves every contributor of [param layer] whose current revision has no file, and the manifest.
static func save_contributions(terrain: StrataTerrain3D, layer: StrataLayer) -> Dictionary:
	return _save_contribution_set(terrain, layer)


## Publication order, so the manifest on disk is always a complete, loadable generation:
## 1. every contributor revision the manifest will name and that has no file yet is written to a
##    new, revision-specific file (temporary file, then rename; existing files are never
##    overwritten);
## 2. the manifest is replaced (temporary file, then rename): this single rename publishes the
##    generation;
## 3. only then are files no manifest entry names deleted (superseded revisions, removed
##    contributors, temporaries).
## A failure in 1 or 2 deletes the files written in 1 and leaves the previous manifest and every
## file it names untouched, so a reload gets the previous generation. The in-memory result stays
## and is reported unsaved; the next save writes it again.
static func _save_contribution_set(terrain: StrataTerrain3D, layer: StrataLayer) -> Dictionary:
	if not layer.contribution_load_error.is_empty(): return _error("Saved contributions are blocked until a successful reload: " + layer.contribution_load_error)
	if not has_storage(terrain):
		return _error("This terrain has no storage directory")
	var folder := contributions_directory(terrain, layer)
	var manifest_path := contribution_manifest_path(terrain, layer)
	if layer.contributions.is_empty() and not FileAccess.file_exists(manifest_path):
		return {"ok": true, "message": "Contribution layer %s has nothing to save" % layer.name, "saved": []}
	var made := _ensure_directory(folder)
	if not made.ok:
		return made
	var listed := {}
	var written: Array = []
	for key in layer.contributions:
		var contribution: StrataContribution = layer.contributions[key]
		# A revision already published keeps its file (the path it took over when written or loaded).
		var current := contribution.resource_path
		if contribution.saved_revision == contribution.revision and current.get_base_dir() == folder and current.get_file().begins_with(contribution_file_prefix(String(key), contribution.revision)) and FileAccess.file_exists(current):
			listed[String(key)] = {"file": current.get_file(), "revision": contribution.revision}
			continue
		var path := folder.path_join(contribution_file_name(String(key), contribution.revision))
		listed[String(key)] = {"file": path.get_file(), "revision": contribution.revision}
		var stored := _store_new_file(contribution, path)
		if not stored.ok:
			_remove_all(PackedStringArray(written.map(func(entry: Dictionary) -> String: return entry.path)))
			return stored
		written.append({"resource": contribution, "path": path})
	var manifest := {"format_version": CONTRIBUTION_FORMAT, "layer_id": layer.ensure_identity(), "spacing": layer.contribution_spacing, "origin": [layer.contribution_origin.x, layer.contribution_origin.y], "rules": layer.contribution_rules.duplicate(true), "contributions": listed}
	var published := _write_text(manifest_path, JSON.stringify(manifest, "\t", true))
	if not published.ok:
		_remove_all(PackedStringArray(written.map(func(entry: Dictionary) -> String: return entry.path)))
		return published
	var saved: Array = []
	for entry in written:
		var contribution: StrataContribution = entry.resource
		contribution.saved_revision = contribution.revision
		contribution.take_over_path(entry.path)
		saved.append(entry.path)
	saved.append(manifest_path)
	var keep := {CONTRIBUTION_MANIFEST: true}
	for key in listed: keep[listed[key].file] = true
	for file in DirAccess.get_files_at(folder):
		if not keep.has(file) and (file.get_extension() == "res" or file.ends_with("~")):
			DirAccess.remove_absolute(ProjectSettings.globalize_path(folder.path_join(file)))
			saved.append("removed " + folder.path_join(file))
	_mark_scene_unsaved(terrain)
	return {"ok": true, "message": "Saved %d contribution files" % saved.size(), "saved": saved}


## Writes [param resource] to [param path], a file that does not exist yet, through a temporary
## file. The resource's own path is not changed.
static func _store_new_file(resource: Resource, path: String) -> Dictionary:
	var temporary := path.get_basename() + TEMPORARY_SUFFIX
	var error := ResourceSaver.save(resource, temporary, ResourceSaver.FLAG_COMPRESS)
	if error != OK:
		_remove_all(PackedStringArray([temporary]))
		return _error("Could not write %s (%s); previous files kept" % [path, error_string(error)])
	error = DirAccess.rename_absolute(ProjectSettings.globalize_path(temporary), ProjectSettings.globalize_path(path))
	if error != OK:
		_remove_all(PackedStringArray([temporary]))
		return _error("Could not place %s (%s); previous files kept" % [path, error_string(error)])
	return {"ok": true}


## Reads the saved contributor set of [param layer]: [code]{ok, contributions, message}[/code].
## No manifest and no contributor files is an empty set. A manifest for another lattice or rule set, an entry whose file
## is missing, unreadable, names another contributor or holds another revision than the manifest
## records fails the whole set: the layer keeps none rather than a partial or mixed merge.
## A failed read latches a write/commit block; merely reading successfully does not remove it.
static func load_contributions(terrain: StrataTerrain3D, layer: StrataLayer) -> Dictionary:
	var loaded := _read_contributions(terrain, layer)
	if not loaded.ok:
		layer.contribution_load_error = String(loaded.message)
		layer.procedural_stale = true
		layer.procedural_status = "Saved contributions not loaded: " + String(loaded.message)
	return loaded


## Deliberate recovery after repairing/restoring the saved set. Only a complete successful
## read replaces the in-memory set and clears the rejection guard. No files are deleted.
static func reload_contributions(terrain: StrataTerrain3D, layer: StrataLayer) -> Dictionary:
	var loaded := load_contributions(terrain, layer)
	if not loaded.ok: return loaded
	layer.contributions = loaded.contributions
	layer.procedural_fields = {}
	layer.contribution_load_error = ""
	StrataContributions.loaded(layer)
	return loaded


static func _read_contributions(terrain: StrataTerrain3D, layer: StrataLayer) -> Dictionary:
	var path := contribution_manifest_path(terrain, layer)
	if not FileAccess.file_exists(path):
		var folder := contributions_directory(terrain, layer)
		if DirAccess.dir_exists_absolute(folder):
			for file in DirAccess.get_files_at(folder):
				if file.get_extension() == "res": return _error("Contribution manifest %s is missing while contributor files remain" % path)
		return {"ok": true, "contributions": {}, "message": ""}
	var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(path))
	if not parsed is Dictionary or int(parsed.get("format_version", -1)) != CONTRIBUTION_FORMAT or not parsed.get("contributions") is Dictionary:
		return _error("%s is not a contribution manifest of format %d" % [path, CONTRIBUTION_FORMAT])
	if String(parsed.get("layer_id", "")) != layer.ensure_identity():
		return _error("%s belongs to layer %s, not %s" % [path, String(parsed.get("layer_id", "")), layer.layer_id])
	var origin: Variant = parsed.get("origin")
	if not origin is Array or origin.size() != 2 or not is_equal_approx(float(parsed.get("spacing", 0.0)), layer.contribution_spacing) or not Vector2(float(origin[0]), float(origin[1])).is_equal_approx(layer.contribution_origin):
		return _error("%s was saved for another contribution lattice" % path)
	if JSON.stringify(parsed.get("rules", {}), "", true) != JSON.stringify(layer.contribution_rules, "", true):
		return _error("%s was saved with other contribution rules" % path)
	var folder := contributions_directory(terrain, layer)
	var result := {}
	for key in parsed.contributions:
		var entry: Variant = parsed.contributions[key]
		var name := String(entry.get("file", "")) if entry is Dictionary else ""
		if name.is_empty() or name.get_file() != name or not entry.get("revision") is float:
			return _error("Manifest entry %s is invalid" % key)
		var revision := int(entry.revision)
		if not name.begins_with(contribution_file_prefix(String(key), revision)) or name.get_extension() != "res":
			return _error("Manifest entry %s names file %s, not the file of revision %d" % [key, name, revision])
		var file := folder.path_join(name)
		if not FileAccess.file_exists(file):
			return _error("Contribution file %s is missing" % file)
		var contribution := ResourceLoader.load(file, "", ResourceLoader.CACHE_MODE_IGNORE) as StrataContribution
		if contribution == null:
			return _error("%s is not a StrataContribution" % file)
		var checked := contribution.check()
		if not checked.ok:
			return _error("%s: %s" % [file, checked.message])
		if contribution.key != String(key):
			return _error("%s names contributor %s, the manifest %s" % [file, contribution.key, key])
		if contribution.revision != revision:
			return _error("%s holds revision %d, the manifest records %d" % [file, contribution.revision, revision])
		contribution.saved_revision = contribution.revision
		contribution.take_over_path(file)
		result[String(key)] = contribution
	return {"ok": true, "contributions": result, "message": ""}


static func _write_text(path: String, text: String) -> Dictionary:
	var temporary := path + "~"
	var file := FileAccess.open(temporary, FileAccess.WRITE)
	if file == null:
		return _error("Could not write %s (%s); previous file kept" % [path, error_string(FileAccess.get_open_error())])
	file.store_string(text)
	var error := file.get_error()
	file.close()
	if error != OK:
		DirAccess.remove_absolute(ProjectSettings.globalize_path(temporary))
		return _error("Could not write %s (%s); previous file kept" % [path, error_string(error)])
	error = DirAccess.rename_absolute(ProjectSettings.globalize_path(temporary), ProjectSettings.globalize_path(path))
	if error != OK:
		DirAccess.remove_absolute(ProjectSettings.globalize_path(temporary))
		return _error("Could not replace %s (%s); previous file kept" % [path, error_string(error)])
	return {"ok": true}


# ─────────────────────────────────────────────

## The UID stored in the resource file at [param path] (text, binary or compressed
## binary), or [constant ResourceUID.INVALID_ID].
##
## Reads the file itself: outside the editor [method ResourceLoader.get_resource_uid]
## answers from the editor's UID cache, which can be missing or out of date.
static func resource_file_uid(path: String) -> int:
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		return ResourceUID.INVALID_ID
	var magic := file.get_buffer(4).get_string_from_ascii()
	if magic == "RSRC":
		return _binary_header_uid(file.get_buffer(1024))
	if magic == "RSCC":
		# Compressed: mode, block size, total size, the size of each block, the blocks.
		# The header sits in the first block.
		var mode := file.get_32()
		var block_size := file.get_32()
		var total := file.get_32()
		if block_size == 0:
			return ResourceUID.INVALID_ID
		@warning_ignore("integer_division")
		var block_count := total / block_size + 1
		var first_block_bytes := file.get_32()
		file.seek(16 + 4 * block_count)
		return _binary_header_uid(file.get_buffer(first_block_bytes).decompress(mini(block_size, total), mode))
	file.seek(0)
	var header := file.get_line()
	if header.begins_with("[gd_scene") or header.begins_with("[gd_resource"):
		var at := header.find("uid=\"")
		if at >= 0:
			return ResourceUID.text_to_id(header.substr(at + 5, header.find("\"", at + 5) - at - 5))
	return ResourceUID.INVALID_ID


## [param header] starts after the file's magic: the byte-order and real-size flags,
## three version numbers, the type name, the import metadata offset, the format flags
## and then the UID.
static func _binary_header_uid(header: PackedByteArray) -> int:
	if header.size() < 24 or header.decode_u32(0) != 0:
		return ResourceUID.INVALID_ID  # Too short, or big-endian.
	var flags_at := 24 + header.decode_u32(20) + 8
	if header.size() < flags_at + 12 or header.decode_u32(flags_at) & 2 == 0:
		return ResourceUID.INVALID_ID  # The file was saved without UID support.
	return header.decode_s64(flags_at + 4)


## Writes every resource to a temporary file, then renames them into place one by one and gives
## each resource its final path. Each file is replaced atomically, but the set is not: a write
## failure removes the temporaries and leaves every target untouched, while a rename failure
## part-way leaves the files renamed before it replaced (the message says how many). Callers
## that need a consistent set publish it through one final file instead (see
## [method save_contribution]).
static func _save_resources(entries: Array) -> Dictionary:
	var temporaries := PackedStringArray()
	for entry in entries:
		var path := String(entry.path)
		var temporary := path.get_basename() + TEMPORARY_SUFFIX
		var error := ResourceSaver.save(entry.resource, temporary, ResourceSaver.FLAG_COMPRESS)
		if error != OK:
			_remove_all(temporaries)
			return _error("Could not write %s (%s); previous file kept" % [path, error_string(error)])
		# Keep the replaced file's UID, so scenes referencing it by UID still resolve.
		var uid := resource_file_uid(path)
		if uid != ResourceUID.INVALID_ID:
			if ResourceSaver.set_uid(ProjectSettings.globalize_path(temporary), uid) != OK or resource_file_uid(temporary) != uid:
				_remove_all(temporaries + PackedStringArray([temporary, temporary + ".uidren"]))
				return _error("Could not preserve resource UID at %s; previous file kept" % path)
		temporaries.append(temporary)
	var saved: Array = []
	for index in range(entries.size()):
		var path := String(entries[index].path)
		var error := DirAccess.rename_absolute(ProjectSettings.globalize_path(temporaries[index]), ProjectSettings.globalize_path(path))
		if error != OK:
			_remove_all(temporaries.slice(index))
			return _error("Could not replace %s (%s); %d files before it were already replaced" % [path, error_string(error), index])
		(entries[index].resource as Resource).take_over_path(path)
		saved.append(path)
	return {"ok": true, "message": "Saved %d files" % saved.size(), "saved": saved}


static func _remove_all(paths: PackedStringArray) -> void:
	for path in paths:
		if FileAccess.file_exists(path):
			DirAccess.remove_absolute(ProjectSettings.globalize_path(path))


static func _ensure_directory(path: String) -> Dictionary:
	if not path.begins_with("res://") and not path.begins_with("user://"):
		return _error("Storage directory must be a res:// or user:// path, not %s" % path)
	var error := DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(path))
	if error != OK:
		return _error("Could not create %s (%s)" % [path, error_string(error)])
	return {"ok": true}


static func _mark_scene_unsaved(terrain: StrataTerrain3D) -> void:
	# The files hold the data, but the scene holds the paths, so it needs saving too.
	if Engine.is_editor_hint() and terrain.is_inside_tree() and terrain.get_tree().edited_scene_root != null:
		var editor := Engine.get_singleton("EditorInterface")
		if editor != null:
			editor.call("mark_scene_as_unsaved")


static func _error(message: String) -> Dictionary:
	return {"ok": false, "message": message, "saved": []}
