@tool
class_name CopiaInstanceData
extends Resource
## A snapshot of local instance transforms, object references and optional point attributes.
##
## Assign a new snapshot after generating points. Duplicated nodes may share a snapshot.
## Replace [member points] or call [method Resource.emit_changed] after in-place edits.

## Same columns as CopiaStore3D.write. Set indices are ignored. The transform column
## stores X, Y, Z and origin as four triples per instance, in group-local space.
@export_storage var points: Dictionary = {}:
	set(value):
		points = value
		emit_changed()


## Empty on success. Check the columns before replacing the last accepted output.
func validate() -> String:
	if points.is_empty():
		return ""
	if not points.get("object") is PackedInt32Array or not points.get("object_paths") is PackedStringArray:
		return "Expected object indices and object_paths"
	var count: int = points.object.size()
	for index in points.object:
		if index < 0 or index >= points.object_paths.size() or points.object_paths[index].is_empty():
			return "Invalid Copia object reference"
	for key in ["transform", "color", "custom", "keep"]:
		if key != "transform" and not points.has(key):
			continue
		var width := 12 if key == "transform" else (1 if key == "keep" else 4)
		if not points.get(key) is PackedFloat32Array or points[key].size() != count * width:
			return "Invalid %s column" % key
		if key == "transform" or key == "keep":
			for value in points[key]:
				if not is_finite(value):
					return "Non-finite %s value" % key
	if not points.get("extra", {}) is Dictionary:
		return "Invalid extra columns"
	for key in points.get("extra", {}):
		var values: Variant = points.extra[key]
		if values is PackedFloat32Array and values.size() == 3 * count:
			continue
		if not (values is PackedInt32Array or values is PackedVector3Array or values is PackedFloat32Array) or values.size() != count:
			return "Invalid extra column %s" % key
	return ""


## Origins of the placements in local space, excluding mesh extents.
func placement_bounds() -> AABB:
	var columns: PackedFloat32Array = points.get("transform", PackedFloat32Array())
	var bounds := AABB()
	for i in range(9, columns.size() - 2, 12):
		var origin := Vector3(columns[i], columns[i + 1], columns[i + 2])
		bounds = AABB(origin, Vector3.ZERO) if i == 9 else bounds.expand(origin)
	return bounds
