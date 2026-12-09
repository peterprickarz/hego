@tool
class_name HEGoMeshOutput
extends RefCounted

## Turns the surfaces of a cooked HDA into [MeshInstance3D]s under [code]Outputs/[/code].
##
## Per output mesh the HDA decides, through detail attributes, whether the mesh is kept
## in the scene, saved as an [ArrayMesh] resource, or both, and which collision shape
## (if any) is generated for it.

## Category this file logs under, shown in the session panel filter.
const LOG_CATEGORY := "output"

## Point attributes read for every surface. P always comes along.
const POINT_ATTRIBS := ["N", "Cd", "uv", "uv2", "tangents"]

## Point attributes exported as the custom vertex channels, in order: the attribute at
## index i becomes [constant Mesh.ARRAY_CUSTOM0] + i, packed to RGBA float (a float or int
## of tuple size 1-4; missing components are 0). Shaders read them as CUSTOM0..CUSTOM3.
## A channel whose attribute the cook does not have is left out of the surface.
const CUSTOM_ATTRIBS := ["hego_custom0", "hego_custom1", "hego_custom2", "hego_custom3"]

## Primitive attributes the output is grouped by: one mesh per instance name, one
## surface per material within it.
const MESH_INSTANCE_ATTRIB := "hego_mesh_instance"
const MATERIAL_ATTRIB := "hego_material"

## Primitive attributes this handler reads off each surface.
const SURFACE_ATTRIBS := [
	"hego_lod", "hego_col_type", "hego_col_decomp_settings",
	"hego_storage_mode", "hego_resource_save_path",
]

## Node name used when an HDA does not name its mesh output.
const DEFAULT_MESH_NODE_NAME := "hego_output_mesh_inst"

## hego_storage_mode: keep the mesh in the scene only.
const STORAGE_MODE_INSTANCE := 0
## hego_storage_mode: save the mesh as a resource, do not add it to the scene.
const STORAGE_MODE_RESOURCE := 1
## hego_storage_mode: save the mesh as a resource and add an instance of it to the scene.
const STORAGE_MODE_RESOURCE_AND_INSTANCE := 2

## hego_col_type values.
const COLLISION_NONE := 0
const COLLISION_MULTIPLE_CONVEX := 1
const COLLISION_CONVEX := 2
const COLLISION_TRIMESH := 3

## Properties of [MeshConvexDecompositionSettings] an HDA may override through
## the hego_col_decomp_settings dictionary. Names match the Godot property names.
const DECOMPOSITION_PROPERTIES := [
	"convex_hull_approximation",
	"convex_hull_downsampling",
	"max_concavity",
	"max_convex_hulls",
	"max_num_vertices_per_convex_hull",
	"min_volume_per_convex_hull",
	"mode",
	"normalize_mesh",
	"plane_downsampling",
	"project_hull_vertices",
	"resolution",
	"resolution_axes_clipping_bias",
	"symmetry_planes_clipping_bias",
]


## Name of the cook phase this handler is timed under.
static func output_phase() -> String:
	return "mesh_output"


## Whether the cook produced surfaces worth building.
static func should_handle(summary: Dictionary) -> bool:
	return HEGoNodeUtil.output_has(summary, "has_mesh")


## Fetches the cook's surfaces and groups them the way the HDA asked for.
##
## Returns [code]{ mesh_instance_key: { material_key: surface } }[/code], keyed by the
## hego_mesh_instance and hego_material attributes, with a [code]null[/code] key wherever
## the geometry does not name one. Empty when the fetch failed or produced nothing.
##
## Nothing here touches the scene, so a node that wants to place the result itself can use
## this and [method build_array_mesh] instead of [method handle].
## [param custom_attribs] names the point attributes for the custom channels, see
## [constant CUSTOM_ATTRIBS] (at most four; a blank entry skips that channel).
static func fetch_surface_groups(context: HEGoOutputContext, custom_attribs: PackedStringArray = PackedStringArray(CUSTOM_ATTRIBS)) -> Dictionary:
	var output: HEGoSurfaceOutput = await context.await_task(
		context.asset.get_surface_output(PackedStringArray(POINT_ATTRIBS), PackedStringArray(SURFACE_ATTRIBS + [MESH_INSTANCE_ATTRIB, MATERIAL_ATTRIB]), custom_attribs))
	if output == null or not output.is_valid():
		return {}

	var groups := {}
	var by_instance := output.split_by(MESH_INSTANCE_ATTRIB)
	for mesh_instance_key in by_instance:
		# One surface per material, each assembled only now that we know we want it.
		var by_material: Dictionary = by_instance[mesh_instance_key].split_by(MATERIAL_ATTRIB)
		var surfaces := {}
		for material_key in by_material:
			surfaces[material_key] = by_material[material_key].get_surface(PackedStringArray(SURFACE_ATTRIBS))
		if not surfaces.is_empty():
			groups[mesh_instance_key] = surfaces
	return groups


## One [ArrayMesh] per mesh instance the HDA asked for, without touching the scene.
##
## Returns [code]{ mesh_instance_key: ArrayMesh }[/code]. This is the half of
## [method handle] a custom node usually wants: it builds the meshes and leaves where they
## go, and whether they are saved as resources, to the caller.
static func fetch_meshes(context: HEGoOutputContext, custom_attribs: PackedStringArray = PackedStringArray(CUSTOM_ATTRIBS)) -> Dictionary:
	var groups := await fetch_surface_groups(context, custom_attribs)
	var meshes := {}
	for mesh_instance_key in groups:
		var mesh := build_array_mesh(groups[mesh_instance_key])
		if mesh != null:
			meshes[mesh_instance_key] = mesh
	return meshes


## Fetches the cook's surfaces and builds the mesh output.
static func handle(context: HEGoOutputContext) -> void:
	var output_start_usec := Time.get_ticks_usec()
	var mesh_instance_count := 0
	var surface_count := 0
	var resource_save_count := 0
	var collision_generation_count := 0

	var fetch_start_usec := Time.get_ticks_usec()
	var groups := await fetch_surface_groups(context)
	var fetch_surfaces_msec := HEGoCookTimings.elapsed_msec(fetch_start_usec)
	if groups.is_empty():
		# Either the fetch failed, in which case it has already reported why, or the cook
		# produced no surfaces worth building.
		return

	var processing_start_usec := Time.get_ticks_usec()
	for mesh_instance_key in groups:
		var surfaces: Dictionary = groups[mesh_instance_key]

		var array_mesh := build_array_mesh(surfaces)
		if array_mesh == null:
			continue
		mesh_instance_count += 1
		surface_count += array_mesh.get_surface_count()

		# The output-wide settings are detail attributes, so they are identical on
		# every surface of this mesh; read them off the first one.
		var first_surface: Dictionary = surfaces[surfaces.keys()[0]]
		var storage_mode := int(_first_or_default(first_surface, "hego_storage_mode", STORAGE_MODE_INSTANCE))
		var resource_save_path: Variant = _first_or_default(first_surface, "hego_resource_save_path", null)

		if resource_save_path == null and storage_mode > STORAGE_MODE_INSTANCE:
			HEGoLog.get_singleton().error(LOG_CATEGORY, "Save mode set to resource, but no resource save path specified.")
			HEGoLog.get_singleton().warning(LOG_CATEGORY, "Spawning as mesh instance instead.")
			storage_mode = STORAGE_MODE_INSTANCE

		if storage_mode > STORAGE_MODE_INSTANCE:
			resource_save_count += 1
			var save_result := save_mesh_resource(array_mesh, str(resource_save_path))
			if save_result["ok"]:
				HEGoLog.get_singleton().debug(LOG_CATEGORY, "Successfully saved mesh to " + str(resource_save_path))
			else:
				HEGoLog.get_singleton().warning(LOG_CATEGORY, "%s (error %d)" % [save_result["message"], save_result["error"]])
				if save_result["fallback_to_instance"]:
					HEGoLog.get_singleton().warning(LOG_CATEGORY, "Spawning as mesh instance instead.")
					storage_mode = STORAGE_MODE_INSTANCE

		if storage_mode == STORAGE_MODE_RESOURCE:
			continue

		var mesh_instance := _spawn_mesh_instance(context, mesh_instance_key, array_mesh, storage_mode, resource_save_path)
		if _generate_collision(mesh_instance, first_surface):
			collision_generation_count += 1

	var gds_processing_msec := HEGoCookTimings.elapsed_msec(processing_start_usec)
	HEGoLog.get_singleton().debug(
		LOG_CATEGORY,
		# fetch_and_group covers the HAPI round trip and assembling the surface arrays, both
		# of which fetch_surface_groups does; the rest is mesh building, saving and collision.
		"Mesh output breakdown: fetch_and_group=%.3f ms, gdscript_processing=%.3f ms, total=%.3f ms, mesh_instances=%d, surfaces=%d, saves=%d, collision_generations=%d"
		% [
			fetch_surfaces_msec,
			gds_processing_msec,
			HEGoCookTimings.elapsed_msec(output_start_usec),
			mesh_instance_count,
			surface_count,
			resource_save_count,
			collision_generation_count,
		]
	)


## Builds one [ArrayMesh] from a { material path: surface data } dictionary,
## adding a surface per material and wiring up LODs and materials.
## Returns null if empty or any surface is invalid; partial meshes are never published.
static func build_array_mesh(surfaces: Dictionary) -> ArrayMesh:
	if surfaces.is_empty():
		return null
	var array_mesh := ArrayMesh.new()
	var surface_id := 0
	for material_key in surfaces:
		if not surfaces[material_key] is Dictionary:
			return _invalid_surface(material_key, "expected a surface dictionary")
		var surface: Dictionary = surfaces[material_key]
		if not surface.get("surface_array") is Array or surface["surface_array"].size() != Mesh.ARRAY_MAX:
			return _invalid_surface(material_key, "invalid surface array")
		var surface_array: Array = surface["surface_array"].duplicate()
		var vertices = surface_array[Mesh.ARRAY_VERTEX]
		if not vertices is PackedVector3Array or vertices.is_empty():
			return _invalid_surface(material_key, "no 3D vertices")
		var indices = surface_array[Mesh.ARRAY_INDEX]
		if indices != null:
			if not indices is PackedInt32Array or indices.size() % 3 != 0:
				return _invalid_surface(material_key, "invalid triangle indices")
			for index in indices:
				if index < 0 or index >= vertices.size():
					return _invalid_surface(material_key, "index outside the vertex array")
		if (indices == null or indices.is_empty()) and vertices.size() % 3 != 0:
			return _invalid_surface(material_key, "incomplete unindexed triangles")

		# An HDA that sets no LOD attribute simply has no such key here.
		if not surface.get("hego_lod", []) is Array:
			return _invalid_surface(material_key, "invalid LOD attribute")
		var hego_lod_array: Array = surface.get("hego_lod", [])
		# Custom channels need their format named when the surface is added.
		var custom_flags := int(surface.get("custom_format_flags", 0))

		if not hego_lod_array.is_empty():
			# hego_lod holds one screen-space distance per LOD, and the index array
			# holds the triangles of all LODs back to back. Group the triangles by
			# distance; distance 0.0 is the base surface, the rest become Godot LODs.
			if indices == null or indices.is_empty():
				return _invalid_surface(material_key, "LODs require triangle indices")
			var lod_dict := _group_indices_by_lod_distance(hego_lod_array, surface_array[Mesh.ARRAY_INDEX])
			if not lod_dict.has(0.0):
				return _invalid_surface(material_key, "LOD counts/distances are invalid or base LOD 0.0 is missing")
			surface_array[Mesh.ARRAY_INDEX] = lod_dict[0.0]
			lod_dict.erase(0.0)
			# LODs are index lists over the same vertices, so they keep the custom channels.
			array_mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, surface_array, [], lod_dict, custom_flags)
		else:
			array_mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, surface_array, [], {}, custom_flags)

		if array_mesh.get_surface_count() != surface_id + 1:
			return _invalid_surface(material_key, "Godot rejected the surface arrays")

		if material_key != null:
			var material: Resource = load(material_key)
			if material is Material:
				array_mesh.surface_set_material(surface_id, material)
		surface_id += 1
	return array_mesh


static func _invalid_surface(material_key: Variant, reason: String) -> ArrayMesh:
	HEGoLog.get_singleton().warning(LOG_CATEGORY, "Mesh rejected: surface %s: %s." % [str(material_key), reason])
	return null


## Adds the mesh to the scene at the path the HDA asked for and returns the instance.
static func _spawn_mesh_instance(context: HEGoOutputContext, mesh_instance_key: Variant, array_mesh: ArrayMesh, storage_mode: int, resource_save_path: Variant) -> MeshInstance3D:
	var node_path := DEFAULT_MESH_NODE_NAME
	if mesh_instance_key != null:
		node_path = str(mesh_instance_key)

	var mesh_instance := context.place(node_path, DEFAULT_MESH_NODE_NAME, MeshInstance3D.new) as MeshInstance3D

	if storage_mode == STORAGE_MODE_INSTANCE:
		mesh_instance.mesh = array_mesh
	else:
		# Instance the resource that was just written, so the scene references the
		# saved file rather than an identical in-memory copy of it.
		var saved_mesh := load_mesh_resource_fresh(str(resource_save_path))
		mesh_instance.mesh = saved_mesh if saved_mesh != null else array_mesh
	return mesh_instance


## Generates the collision shape the HDA asked for. Returns true if one was generated.
static func _generate_collision(mesh_instance: MeshInstance3D, surface_data: Dictionary) -> bool:
	var collision_type: int = _first_or_default(surface_data, "hego_col_type", COLLISION_NONE)
	match collision_type:
		COLLISION_MULTIPLE_CONVEX:
			var decomp_settings := MeshConvexDecompositionSettings.new()
			var overrides: Variant = _first_or_default(surface_data, "hego_col_decomp_settings", null)
			if overrides is Dictionary:
				for property_name in DECOMPOSITION_PROPERTIES:
					if overrides.has(property_name):
						decomp_settings.set(property_name, overrides[property_name])
			mesh_instance.create_multiple_convex_collisions(decomp_settings)
			return true
		COLLISION_CONVEX:
			mesh_instance.create_convex_collision()
			return true
		COLLISION_TRIMESH:
			mesh_instance.create_trimesh_collision()
			return true
	return false


## Reads a detail attribute that arrives as a single element array,
## returning [param fallback] when it is missing or null.
static func _first_or_default(surface_data: Dictionary, attr_name: String, fallback: Variant) -> Variant:
	if not surface_data.has(attr_name) or not surface_data[attr_name] is Array:
		return fallback
	var values: Array = surface_data[attr_name]
	if values.is_empty() or values[0] == null:
		return fallback
	return values[0]


## Groups triangle indices by their LOD distance.
##
## Returns { distance: PackedInt32Array }, the shape [method ArrayMesh.add_surface_from_arrays]
## expects for its lods argument. Returns an empty dictionary if the arrays do not line up.
static func _group_indices_by_lod_distance(lod_distances: Array, indices: Array) -> Dictionary:
	var result: Dictionary = {}
	if indices.size() != 3 * lod_distances.size():
		return result

	for i in range(lod_distances.size()):
		var value = lod_distances[i]
		if not (value is float or value is int) or not is_finite(float(value)) or float(value) < 0.0:
			return {}
		var distance: float = value
		var triangle: PackedInt32Array = [indices[3 * i], indices[3 * i + 1], indices[3 * i + 2]]
		if result.has(distance):
			result[distance].append_array(triangle)
		else:
			result[distance] = triangle
	return result


## Writes [param mesh] to [param save_path], overwriting an existing [ArrayMesh] in place
## so that scenes already referencing it pick up the new geometry.
##
## Returns { ok, error, fallback_to_instance, message }; [code]message[/code] and
## [code]error[/code] only carry meaning when [code]ok[/code] is false.
static func save_mesh_resource(mesh: ArrayMesh, save_path: String) -> Dictionary:
	if mesh == null or mesh.get_surface_count() == 0:
		return {
			"ok": false,
			"error": ERR_INVALID_DATA,
			"fallback_to_instance": false,
			"message": "Cannot save an empty or invalid mesh.",
		}
	if save_path.is_empty():
		return {
			"ok": false,
			"error": ERR_INVALID_PARAMETER,
			"fallback_to_instance": true,
			"message": "Empty resource save path.",
		}

	# Ensure save directory exists before writing.
	var save_dir := save_path.get_base_dir()
	if not save_dir.is_empty() and not DirAccess.dir_exists_absolute(save_dir):
		var mkdir_result := DirAccess.make_dir_recursive_absolute(save_dir)
		if mkdir_result != OK:
			return {
				"ok": false,
				"error": mkdir_result,
				"fallback_to_instance": true,
				"message": "Could not create resource directory: %s" % save_dir,
			}

	if ResourceLoader.exists(save_path):
		var existing_resource := ResourceLoader.load(save_path, "", ResourceLoader.CACHE_MODE_REPLACE)
		if existing_resource == null:
			return {
				"ok": false,
				"error": ERR_FILE_CANT_OPEN,
				"fallback_to_instance": true,
				"message": "Existing resource could not be loaded: %s" % save_path,
			}

		if not existing_resource is ArrayMesh:
			return {
				"ok": false,
				"error": ERR_FILE_CANT_WRITE,
				"fallback_to_instance": true,
				"message": "Existing resource at %s is %s, expected ArrayMesh. Save aborted." % [save_path, existing_resource.get_class()],
			}

		# Only the editor keeps a file's UID when it saves over it. A cook started from
		# the command line writes the mesh without one, and every scene that addresses
		# the mesh by UID stops resolving it once the editor rescans. Read the UID from
		# the file and put it back if the save changed or dropped it.
		var existing_uid := _file_uid(save_path)
		copy_array_mesh_contents(existing_resource, mesh)
		var overwrite_result := ResourceSaver.save(existing_resource, save_path)
		if overwrite_result == OK and existing_uid != ResourceUID.INVALID_ID and _file_uid(save_path) != existing_uid:
			if not _restore_file_uid(save_path, existing_uid):
				# The mesh is saved, so no instance fallback: report the lost UID.
				return {
					"ok": false,
					"error": ERR_FILE_CANT_WRITE,
					"fallback_to_instance": false,
					"message": "Saved the ArrayMesh at %s, but could not restore its UID." % save_path,
				}
		return {
			"ok": overwrite_result == OK,
			"error": overwrite_result,
			"fallback_to_instance": overwrite_result != OK,
			"message": "Failed to overwrite existing ArrayMesh at %s." % save_path,
		}

	var create_result := ResourceSaver.save(mesh, save_path)
	return {
		"ok": create_result == OK,
		"error": create_result,
		"fallback_to_instance": create_result != OK,
		"message": "Failed to create mesh resource at %s." % save_path,
	}


## The UID stored in the resource file at [param path] (text, binary or compressed
## binary), or [constant ResourceUID.INVALID_ID].
##
## Reads the file itself: outside the editor [method ResourceLoader.get_resource_uid]
## answers from the editor's UID cache, which can be missing or out of date.
static func _file_uid(path: String) -> int:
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


## Writes [param uid] into the resource file at [param path]. Returns false on failure.
static func _restore_file_uid(path: String, uid: int) -> bool:
	# An absolute path: set_uid() moves the files with a res:// DirAccess, which cannot reach
	# user:// paths.
	var file := ProjectSettings.globalize_path(path)
	var result := ResourceSaver.set_uid(file, uid)
	# set_uid() writes <path>.uidren, removes the file and moves the new one into place,
	# and reports OK even when a step failed (the file was held open or read-only).
	# The leftover file shows it.
	var leftover := file + ".uidren"
	if not FileAccess.file_exists(leftover):
		return result == OK
	if FileAccess.file_exists(file):
		DirAccess.remove_absolute(leftover)
		return false
	# The old file is gone and the new one was not moved in: finish the move.
	return DirAccess.rename_absolute(leftover, file) == OK


## Replaces the surfaces of [param target_mesh] with those of [param source_mesh].
##
## Used instead of saving a new resource so the existing [ArrayMesh] object keeps its
## identity, and everything already pointing at it sees the update.
static func copy_array_mesh_contents(target_mesh: ArrayMesh, source_mesh: ArrayMesh) -> void:
	target_mesh.clear_surfaces()
	for surface_index in range(source_mesh.get_surface_count()):
		var primitive_type := source_mesh.surface_get_primitive_type(surface_index)
		var arrays := source_mesh.surface_get_arrays(surface_index)
		var blend_shape_arrays := []
		if source_mesh.has_method("surface_get_blend_shape_arrays"):
			blend_shape_arrays = source_mesh.surface_get_blend_shape_arrays(surface_index)
		var lods := _surface_lods(source_mesh, surface_index, arrays)
		var custom_flags := custom_format_flags(source_mesh.surface_get_format(surface_index))
		target_mesh.add_surface_from_arrays(primitive_type, arrays, blend_shape_arrays, lods, custom_flags)
		var surface_material := source_mesh.surface_get_material(surface_index)
		if surface_material != null:
			target_mesh.surface_set_material(surface_index, surface_material)


## The custom channel format bits of a surface format, which
## [method ArrayMesh.add_surface_from_arrays] needs again to rebuild that surface.
static func custom_format_flags(format: int) -> int:
	var flags := 0
	for channel in 4:
		var shift: int = Mesh.ARRAY_FORMAT_CUSTOM_BASE + channel * Mesh.ARRAY_FORMAT_CUSTOM_BITS
		flags |= format & (Mesh.ARRAY_FORMAT_CUSTOM_MASK << shift)
	return flags


## The LODs of one surface of [param mesh], keyed by edge length, from the public getter
## where it exists. Godot (through 4.7) has none, and RenderingServer.mesh_get_surface returns broken
## LOD arrays there, so the resource serialization is read instead: it alternates edge
## length and packed index bytes, with the index width of the base surface.
static func _surface_lods(mesh: ArrayMesh, surface_index: int, arrays: Array) -> Dictionary:
	if mesh.has_method("surface_get_lods"):
		return mesh.surface_get_lods(surface_index)
	var stored_surface: Dictionary = mesh.get("_surfaces")[surface_index]
	var stored_lods: Array = stored_surface.get("lods", [])
	var vertex_count: int = arrays[Mesh.ARRAY_VERTEX].size()
	var stride := 2 if vertex_count <= 65536 else 4
	var lods := {}
	for lod_index in range(0, stored_lods.size(), 2):
		var bytes: PackedByteArray = stored_lods[lod_index + 1]
		var indices := PackedInt32Array()
		indices.resize(bytes.size() / stride)
		for i in range(indices.size()):
			indices[i] = bytes.decode_u16(i * stride) if stride == 2 else bytes.decode_u32(i * stride)
		lods[float(stored_lods[lod_index])] = indices
	return lods


## Loads a saved mesh bypassing the resource cache, so the instance in the scene
## reflects what was just written to disk.
static func load_mesh_resource_fresh(save_path: String) -> Mesh:
	if save_path.is_empty() or not ResourceLoader.exists(save_path):
		return null
	return ResourceLoader.load(save_path, "Mesh", ResourceLoader.CACHE_MODE_REPLACE) as Mesh
