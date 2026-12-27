@tool
class_name CopiaMeshShapes
extends Resource
## Convex hulls of meshes, computed once by a tool so that a game does not compute them. A
## [CopiaStore3D] keeps one in its data directory (see [method CopiaStore3D.save_mesh_shapes]) and
## passes it to [method CopiaPhysicsSettings.resolve_shapes]. It holds the hulls' points and makes
## a shape only when one is asked for, so loading it creates nothing in the physics server.
##
## A hull is found by the mesh's resource path, and only while the mesh has the bounds and the
## vertex and index counts it had when the hull was computed. Only an [ArrayMesh] with a resource
## path can have one: other meshes do not tell their counts without generating their geometry.

## [code]{mesh path: {"signature": Array, "convex_simplified": PackedVector3Array,
## "convex_full": PackedVector3Array}}[/code]; a hull that was not needed is absent.
@export_storage var hulls := {}


## The key of a mesh's hull, by [member CopiaPhysicsSettings.simplify_hull].
static func hull_key(simplified: bool) -> String:
	return "convex_simplified" if simplified else "convex_full"


## Whether a hull of [param mesh] can be kept.
static func can_hold(mesh: Mesh) -> bool:
	return mesh is ArrayMesh and not mesh.resource_path.is_empty()


## The points of the hull of [param mesh], or an empty array when there is none that fits.
func hull_points(mesh: Mesh, simplified: bool) -> PackedVector3Array:
	if not can_hold(mesh):
		return PackedVector3Array()
	var entry: Dictionary = hulls.get(mesh.resource_path, {})
	if entry.get("signature") != _signature(mesh):
		return PackedVector3Array()
	return entry.get(hull_key(simplified), PackedVector3Array())


## A new shape with the hull of [param mesh], or null when there is none that fits.
func find_hull(mesh: Mesh, simplified: bool) -> ConvexPolygonShape3D:
	var points := hull_points(mesh, simplified)
	if points.is_empty():
		return null
	var shape := ConvexPolygonShape3D.new()
	shape.points = points
	return shape


## Keeps the hull of [param mesh]: the one in [param previous] when it fits, else a computed one.
## Returns whether it was computed.
func add_hull(mesh: Mesh, simplified: bool, previous: Resource = null) -> bool:
	if not can_hold(mesh) or not hull_points(mesh, simplified).is_empty():
		return false
	var points := PackedVector3Array()
	if previous != null:
		points = previous.hull_points(mesh, simplified)
	var computed := points.is_empty()
	if computed:
		var shape := mesh.create_convex_shape(true, simplified)
		if shape == null or shape.points.is_empty():
			return true
		points = shape.points
	hulls.get_or_add(mesh.resource_path, {"signature": _signature(mesh)})[hull_key(simplified)] = points
	return computed


## The number of hulls kept.
func hull_count() -> int:
	var count := 0
	for path in hulls:
		count += hulls[path].size() - 1
	return count


# Values the mesh keeps in memory: nothing here reads geometry back from the renderer.
static func _signature(mesh: ArrayMesh) -> Array:
	var counts := PackedInt32Array()
	for surface in mesh.get_surface_count():
		counts.append(mesh.surface_get_array_len(surface))
		counts.append(mesh.surface_get_array_index_len(surface))
	return [mesh.get_aabb(), counts]
