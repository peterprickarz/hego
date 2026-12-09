## Run with a rendering backend (e.g. xvfb-run godot --rendering-method gl_compatibility),
## because the headless dummy renderer does not retain LOD buffers.
extends SceneTree

var failures := 0

func check(condition: bool, message: String) -> void:
	print("  %s %s" % ["ok" if condition else "FAIL", message])
	if not condition:
		failures += 1

func surface_data(vertex_count := 4) -> Dictionary:
	var vertices := PackedVector3Array([Vector3.ZERO, Vector3.RIGHT, Vector3.UP, Vector3.ONE])
	vertices.resize(vertex_count)
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = vertices
	arrays[Mesh.ARRAY_INDEX] = PackedInt32Array([0, 1, 2, 1, 3, 2, 0, 2, 3])
	return {"surface_array": arrays, "hego_lod": [0.0, 0.0, 8.0]}

func _initialize() -> void:
	var surface := surface_data()
	var original: PackedInt32Array = surface.surface_array[Mesh.ARRAY_INDEX].duplicate()
	var first := HEGoMeshOutput.build_array_mesh({null: surface})
	check(surface.surface_array[Mesh.ARRAY_INDEX] == original, "building preserves the caller's combined indices")
	if surface.surface_array[Mesh.ARRAY_INDEX] == original:
		var second := HEGoMeshOutput.build_array_mesh({null: surface})
		check(first.surface_get_arrays(0) == second.surface_get_arrays(0), "repeated builds produce identical surfaces")
		check(RenderingServer.mesh_get_surface(second.get_rid(), 0).get("lods", []).size() == 1, "repeated builds retain the LOD")
	for count in [4, 65536, 65537]:
		var source := HEGoMeshOutput.build_array_mesh({null: surface_data(count)})
		# Include a high index to detect truncation across the index-width boundary.
		var arrays := source.surface_get_arrays(0)
		source.clear_surfaces()
		source.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays, [], {8.0: PackedInt32Array([0, 2, count - 1]), 20.0: PackedInt32Array([1, 2, count - 1])})
		var expected: Array = source.get("_surfaces")[0].get("lods", [])
		check(expected.size() == 4, "renderer stores both source LODs (%d vertices)" % count)
		var target := ArrayMesh.new()
		HEGoMeshOutput.copy_array_mesh_contents(target, source)
		check(target.get("_surfaces")[0].get("lods", []) == expected, "copy preserves LOD thresholds and index bytes (%d vertices)" % count)
		var path := "user://hego_lod_regression_%d.res" % count
		check(HEGoMeshOutput.save_mesh_resource(source, path).ok, "initial mesh save succeeds")
		check(HEGoMeshOutput.save_mesh_resource(source, path).ok, "mesh overwrite succeeds")
		var saved := HEGoMeshOutput.load_mesh_resource_fresh(path)
		check(saved.get("_surfaces")[0].get("lods", []) == expected, "overwrite retains LODs (%d vertices)" % count)
		DirAccess.remove_absolute(path)
	check(HEGoMeshOutput.build_array_mesh({}) == null, "empty groups produce no mesh")
	for invalid_lods in [[1.0, 1.0, 8.0], [0.0], [0.0, null, 8.0], [0.0, -1.0, 8.0], [0.0, INF, 8.0], [0.0, "bad", 8.0]]:
		var bad := surface_data()
		bad.hego_lod = invalid_lods
		check(HEGoMeshOutput.build_array_mesh({null: bad}) == null, "invalid LODs reject the whole mesh: %s" % [invalid_lods])
	var malformed := surface_data()
	malformed.surface_array[Mesh.ARRAY_INDEX][0] = 99
	check(HEGoMeshOutput.build_array_mesh({null: malformed}) == null, "out of bounds indices are rejected")
	check(HEGoMeshOutput.build_array_mesh({null: surface_data(), "bad": {}}) == null, "a failed later surface rejects a partial mesh")
	check(not HEGoMeshOutput.save_mesh_resource(null, "user://invalid.res").ok, "invalid meshes cannot overwrite resources")
	# Scenes address a saved mesh by its UID; an overwrite from a command-line cook keeps it.
	for extension in ["res", "tres"]:
		var uid_path := "user://hego_mesh_uid_regression.%s" % extension
		check(HEGoMeshOutput.save_mesh_resource(HEGoMeshOutput.build_array_mesh({null: surface_data()}), uid_path).ok, "UID fixture mesh saves (.%s)" % extension)
		var uid := ResourceUID.create_id()
		check(HEGoMeshOutput._restore_file_uid(uid_path, uid) and HEGoMeshOutput._file_uid(uid_path) == uid, "UID fixture file carries a known UID (.%s)" % extension)
		check(HEGoMeshOutput.save_mesh_resource(HEGoMeshOutput.build_array_mesh({null: surface_data(8)}), uid_path).ok, "mesh overwrite succeeds over a file with a UID (.%s)" % extension)
		check(HEGoMeshOutput._file_uid(uid_path) == uid, "mesh overwrite keeps the file's UID (.%s)" % extension)
		check(not FileAccess.file_exists(uid_path + ".uidren"), "UID restore leaves no temporary file (.%s)" % extension)
		DirAccess.remove_absolute(uid_path)
	print("failures: ", failures)
	quit(1 if failures else 0)
