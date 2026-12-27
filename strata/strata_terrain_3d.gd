@tool
class_name StrataTerrain3D
extends Node3D
## Finite, deliberately simple ArrayMesh proof of the layered data model.

signal preview_updated
signal authoring_preview_changed
@export_group("Terrain rendering")
@export var render_settings: StrataRenderSettings = StrataRenderSettings.new():
	set(value):
		render_settings = value
		queue_preview_update()
## Actual spacing for the current editor camera. Budget/depth limits can make
## this coarser than the requested spacing. This diagnostic is never saved.
@export var near_displacement_status: String:
	get:
		if not is_instance_valid(editor_renderer): return "Textured editor preview is not active"
		var stats := editor_renderer.get_stats()
		if not stats.get("refinement_active", false): return String(stats.get("refinement_status", "Not configured"))
		var spacing := float(stats.get("refinement_effective_vertex_spacing", 0.0))
		var detail := "%s m; %d extra patches" % [String.num(spacing, 6), int(stats.get("refinement_patch_count", 0))]
		if stats.get("refinement_limited", false):
			return "Limited: %s (requested %s m)" % [detail, String.num(float(stats.get("refinement_requested_vertex_spacing", 0.0)), 6)]
		return detail
## Show the terrain's materials (editor_materials, editor_material_channels) in the editor's region
## preview. The preview shows the height at the region spacing either way; without materials it
## uses one neutral material and composes no material maps.
@export var textured_editor_preview := false:
	set(value):
		textured_editor_preview = value
		queue_preview_update()
@export var editor_materials: Array[StrataMaterial] = []
## Deprecated and unused: the editor preview and the bake compose material IDs and weights
## per region from [member editor_material_channels]. Kept so scenes that saved them still
## load; nothing writes, saves or reads them any more (only the legacy StrataMaterialControls
## helpers and old tests assign them).
@export var editor_control_ids: Image
## Deprecated, see [member editor_control_ids].
@export var editor_control_weights: Image
## Ordered scalar channel names matching editor_materials IDs. The editor preview and the
## bake compose the material maps of every region from the enabled stack through these
## channels, so manual layers above a procedural pass are honoured.
@export var editor_material_channels := PackedStringArray():
	set(value):
		editor_material_channels = value
		queue_preview_update()
## Minimum camera clip distance while viewing this terrain in the editor.
## This changes the editor camera only, not global EditorSettings.
@export_range(100.0, 100000.0, 100.0) var editor_far_clip := 24000.0
## The layer the editor preview stops at while no layer of this terrain is selected (for
## example while a cook node is selected to recook the layer); empty shows the complete stack.
## Selecting a layer still shows the stack through that layer, so its input can be sculpted
## with its own surface in view.
@export var editor_preview_lock: StrataLayer:
	set(value):
		editor_preview_lock = value
		_apply_preview_cutoff()
## Deprecated alias of [member region_spacing] (same storage), kept so existing scenes and
## scripts keep working. It is no longer shown in the inspector.
@export_range(0.25, 8.0, 0.25) var editor_compile_spacing: float:
	get: return region_spacing
	set(value): region_spacing = value
@export_group("Regions")
## Metres between height samples of the editor's region maps. Heights, holes and material
## IDs and weights are composed at this spacing; the macro tint at a quarter of the sample
## density (about 4 m). The same value is the default bake spacing of the island.
@export_range(0.0625, 16.0, 0.0625) var region_spacing := 1.0:
	set(value):
		if is_finite(value) and value > 0.0: region_spacing = value
		queue_preview_update()
## Cells per region side: 0 (the default) chooses automatically, the largest power of two at or
## below 256 and the terrain's side in cells (at least 16), so a 64 m terrain at 1 m gets
## 64-cell regions and large terrains 256. Otherwise a power of two from 16 to 4096. A region is
## the unit the editor composes, uploads and re-composes after a brush dab.
@export_range(0, 4096, 1) var region_cells := 0:
	set(value):
		region_cells = 0 if value <= 0 else clampi(nearest_po2(clampi(value, StrataRegions.MIN_CELLS, StrataRegions.MAX_CELLS)), StrataRegions.MIN_CELLS, StrataRegions.MAX_CELLS)
		queue_preview_update()
@export_group("")
var editor_renderer: StrataRenderer
var editor_preview_bridge: Node
var editor_show_channel := false


@export var base_bounds: Rect2 = Rect2(-32.0, -32.0, 64.0, 64.0):
	set(value):
		base_bounds = value
		queue_preview_update()
@export_range(0.25, 8.0, 0.25) var preview_spacing: float = 1.0:
	set(value):
		preview_spacing = value
		queue_preview_update()

var _preview: MeshInstance3D
var _queued := false
var _triangles := PackedVector3Array()
var _mesh_bounds := AABB()
var _preview_enabled := true
## Editor display/hit testing stops here. Public sampling still defaults to the
## complete stack, so callers explicitly choose their evaluation context.
var preview_through_layer: StrataLayer:
	set(value):
		var changed := preview_through_layer != value
		preview_through_layer = value
		if changed:
			queue_preview_update()
## The layer selected in the editor (set by the Strata plugin, never saved). The preview stops at
## it, or at [member editor_preview_lock] while it is null.
var editor_selected_layer: StrataLayer:
	set(value):
		editor_selected_layer = value
		_apply_preview_cutoff()

## The layer the preview stops at without a selection: [member editor_preview_lock] when it is a
## layer of this terrain, otherwise null (the complete stack).
func locked_preview_layer() -> StrataLayer:
	return editor_preview_lock if is_instance_valid(editor_preview_lock) and editor_preview_lock.get_parent() == self else null

func _apply_preview_cutoff() -> void:
	preview_through_layer = editor_selected_layer if is_instance_valid(editor_selected_layer) and editor_selected_layer.get_parent() == self else locked_preview_layer()
## Coverage is computed from explicit owned samples of the selected layer.
## It is an interpolated display mask, never a second kind of ownership.
@export var show_overrides := false:
	set(value):
		show_overrides = value
		queue_preview_update()
var override_channel: StringName = &"height":
	set(value):
		override_channel = value
		queue_preview_update()

@export_group("Storage")
## Project directory this terrain's data lives in, one file per manual layer, per cooked
## channel and for the bake; see [StrataStorage]. A cook overwrites its layer's files here,
## and the bake is loaded from here rather than stored in the scene. Empty keeps everything
## in the scene, which suits small terrains.
@export_dir var storage_directory := "":
	set(value):
		storage_directory = value
		notify_property_list_changed()
## Writes every layer and the current bake to the storage directory.
@export_tool_button("Save layers to storage", "Save") var save_to_storage_button = save_to_storage
@export_group("")

## Runtime bake of the complete enabled stack, published only by
## StrataBake.bake(). With a storage directory it is saved there; otherwise it is
## stored in the scene.
signal runtime_data_changed
signal runtime_bake_stale_changed(stale: bool)
## A local update ([method update_runtime_regions], [method publish_runtime_changes]) replaced
## [param regions] of the published bake in place (same [member runtime_data] object). [param areas]
## are the changed terrain-local rectangles; [param coarse_changed] whether the coarse maps were
## re-stitched. Followers refresh only what these regions cover: the region streamer rebinds them,
## collision rebuilds its resident chunks over them, navigation rebakes its resident tiles there.
signal runtime_regions_updated(regions: Array[Vector2i], areas: Array, coarse_changed: bool)
@export_group("Runtime")
@export var runtime_data: StrataRuntimeData
@export var runtime_bake_stale := true:
	set(value):
		runtime_bake_stale = value
		_runtime_stale_explicit = value
## Opt-in fast iteration: every contribution commit ([StrataContributions]) is published into the
## runtime bake at once with [method publish_runtime_changes], recomposing only the regions its
## changed tiles reach. Off, the changes are recorded and the bake goes stale until
## [method publish_runtime_changes] or a full bake. A local update that cannot run (for example
## the bake's spec no longer matches the terrain) leaves the bake stale and says why; it never
## falls back to a full bake on its own.
@export var runtime_local_updates := false
## Set by a game before the terrain is ready when it only plays the bake: the saved results of the
## layers then stay in the storage directory, which saves their loading time and memory. Everything
## that reads [member runtime_data] works as usual. The stack itself ([method sample_channel],
## [method sample_height], the preview, a new bake) lacks those results until
## [method StrataStorage.load_layers] loads them. Never saved with the scene.
var playback_only := false
## Bakes the complete enabled stack at the region spacing with holes and navigation
## exclusions, publishes it (and saves it to the storage directory when there is one). Saved
## procedural results are baked as they are, so a reopened scene needs no recook first.
@export_tool_button("Bake runtime data", "Bake") var bake_runtime_button = bake_runtime
## Adds a [StrataCollision] child named Collision that follows this terrain's bake. Without a
## track target it prepares the whole terrain when that fits its chunk budget.
@export_tool_button("Add collision", "CollisionShape3D") var add_collision_button = add_collision
## Adds a [StrataNavigation] child named Navigation that follows this terrain's bake. Without a
## track target it bakes the whole terrain when that fits its tile budget.
@export_tool_button("Add navigation", "NavigationRegion3D") var add_navigation_button = add_navigation
## Adds a [StrataRenderer] child named Renderer and a [StrataRegionStreamer] named Streamer that
## draw the bake in the running game around the current camera. Nothing changes in the editor.
@export_tool_button("Add runtime renderer", "MeshInstance3D") var add_runtime_renderer_button = add_runtime_renderer
@export_group("")
var _runtime_signature: Variant = null
# Explicit/saved staleness is cleared only by a full bake or an explicit assignment. Local
# acknowledgements may clear signature-derived staleness, never this stronger flag.
var _runtime_stale_explicit := true
## Changes recorded since the published bake that a local update can publish: layer instance id ->
## {layer: WeakRef, areas: Array[Rect2], channels: PackedStringArray}. Cleared by a full bake.
var _runtime_dirty: Dictionary = {}
## Result of the last local publication attempt ({} before any).
var last_runtime_update: Dictionary = {}
## Seconds between checks of the procedural layers' [member StrataLayer.source_tokens].
const SOURCE_POLL_INTERVAL := 0.25
var _source_poll_elapsed := 0.0
## Group of every terrain in the tree (not saved with the scene), so editor tools find terrains
## without walking the scene.
const GROUP := &"strata_terrains"

func _enter_tree() -> void:
	add_to_group(GROUP)

func _ready() -> void:
	set_notify_transform(true)
	child_order_changed.connect(_children_changed)
	if StrataStorage.has_storage(self):
		if not playback_only:
			StrataStorage.load_layers(self)
		if runtime_data == null:
			runtime_data = StrataStorage.load_runtime_data(self)
	# Saved together with its layers, a fresh bake stays fresh after reload.
	if runtime_data != null and not runtime_bake_stale:
		_runtime_signature = StrataBake.stack_signature(self)
	queue_preview_update()

func save_to_storage() -> void:
	var result := StrataStorage.save_all(self)
	if result.ok:
		print("Strata: ", result.message)
	else:
		push_error("Strata: " + String(result.message))

## The inspector's "Add collision": the existing Collision child, or a new [StrataCollision]
## owned by the edited scene.
func add_collision() -> StrataCollision:
	var existing := get_node_or_null("Collision") as StrataCollision
	if existing != null: return existing
	var collision := StrataCollision.new()
	collision.name = "Collision"
	_adopt_runtime_child(collision)
	return collision

## The inspector's "Add navigation": the existing Navigation child, or a new [StrataNavigation].
func add_navigation() -> StrataNavigation:
	var existing := get_node_or_null("Navigation") as StrataNavigation
	if existing != null: return existing
	var navigation := StrataNavigation.new()
	navigation.name = "Navigation"
	_adopt_runtime_child(navigation)
	return navigation

## The inspector's "Add runtime renderer": a Renderer ([StrataRenderer]) and a Streamer
## ([StrataRegionStreamer] pointing at it) as children; existing ones are kept.
func add_runtime_renderer() -> StrataRenderer:
	var renderer := get_node_or_null("Renderer") as StrataRenderer
	if renderer == null:
		renderer = StrataRenderer.new()
		renderer.name = "Renderer"
		_adopt_runtime_child(renderer)
	if get_node_or_null("Streamer") == null:
		var streamer := StrataRegionStreamer.new()
		streamer.name = "Streamer"
		_adopt_runtime_child(streamer)
		streamer.renderer = renderer
	return renderer

## Adds a node as a child that the edited scene owns (so it is saved with it) and marks the
## scene unsaved in the editor.
func _adopt_runtime_child(node: Node) -> void:
	add_child(node)
	var root: Node = get_tree().edited_scene_root if Engine.is_editor_hint() and is_inside_tree() else null
	if root == null: root = owner if owner != null else self
	node.owner = root
	StrataStorage._mark_scene_unsaved(self)

## The inspector's bake: [method StrataBake.bake] with cell masks and the saved procedural
## results, reported to the output. Returns the bake result ({ok, message, data, report}).
func bake_runtime(options: Dictionary = {}) -> Dictionary:
	var merged := {"cell_masks": true, "allow_stale_procedural": true}
	merged.merge(options, true)
	var started := Time.get_ticks_msec()
	var result := StrataBake.bake(self, merged)
	if result.get("ok", false):
		var report: Dictionary = result.report
		print("Strata: baked %s regions of %d cells at %s m in %.1f s%s" % [report.grid, int(report.cells), str(report.spacing), (Time.get_ticks_msec() - started) / 1000.0, " to " + String(report.region_directory) if not String(report.get("region_directory", "")).is_empty() else ""])
	else:
		push_error("Strata: bake failed: " + String(result.get("message", "")))
	return result

func _children_changed() -> void:
	_sanitize_preview_layer()
	queue_preview_update()

func _sanitize_preview_layer() -> void:
	if is_instance_valid(editor_selected_layer) and editor_selected_layer.get_parent() != self: editor_selected_layer = null
	if not is_instance_valid(preview_through_layer) or preview_through_layer.get_parent() != self:
		preview_through_layer = editor_selected_layer if is_instance_valid(editor_selected_layer) else locked_preview_layer()

func is_transform_valid() -> bool:
	var basis := global_transform.basis
	return basis.y.is_equal_approx(Vector3.UP) and is_equal_approx(basis.x.length(), 1.0) and is_equal_approx(basis.z.length(), 1.0) and is_equal_approx(basis.determinant(), 1.0)

func _get_configuration_warnings() -> PackedStringArray:
	var warnings := PackedStringArray()
	if is_inside_tree() and not is_transform_valid():
		warnings.append("Terrain supports translation and yaw with unit scale, including its parents. Sculpting is disabled for pitch, roll, shear or scale.")
	var extent := float(effective_region_cells()) * region_spacing
	var regions_across := base_bounds.size / extent
	if base_bounds.size.x > 0.0 and base_bounds.size.y > 0.0 and (absf(regions_across.x - roundf(regions_across.x)) > 1e-6 or absf(regions_across.y - roundf(regions_across.y)) > 1e-6):
		warnings.append("The bounds are not a multiple of the region extent (%s m = region_cells x region_spacing); the last regions extend past the bounds, where they compose to the channel defaults." % String.num(extent, 4))
	var checked := StrataRegions.validate_spec(region_spec())
	if not checked.ok: warnings.append("Region settings are invalid: " + String(checked.message))
	return warnings

## The cells per region side in effect: [member region_cells], or the automatic size when it is 0.
func effective_region_cells() -> int:
	return StrataRegions.resolve_cells(region_cells, base_bounds, region_spacing)

## The region spec the editor preview composes and a bake of the same settings would use:
## [method StrataRegions.standard_spec] over the bounds with [member region_spacing] and
## [member region_cells]. Material ids and weights are present only when
## [member editor_material_channels] is not empty and the macro map only when an enabled
## layer owns a tint or AO channel (as StrataBake decides). The editor always keeps the
## holes map, and its macro map has the scale that comes closest to 4 m.
func region_spec() -> Dictionary:
	var spec := StrataRegions.standard_spec(base_bounds, region_spacing, effective_region_cells())
	var maps: Dictionary = spec.maps
	if editor_material_channels.is_empty():
		maps.erase(StrataRegions.MAP_MATERIAL_IDS)
		maps.erase(StrataRegions.MAP_MATERIAL_WEIGHTS)
	if StrataMacro.has_macro_channels(self):
		var scale := 1 << clampi(roundi(log(StrataMacro.DEFAULT_SPACING / region_spacing) / log(2.0)), 0, 5)
		maps[StrataRegions.MAP_MACRO] = StrataRegions.map(Image.FORMAT_RGBAH, StrataRegions.KIND_SAMPLE, scale, 1)
	else:
		maps.erase(StrataRegions.MAP_MACRO)
	return spec

func _notification(what: int) -> void:
	if what == NOTIFICATION_TRANSFORM_CHANGED and Engine.is_editor_hint():
		update_configuration_warnings()

func contains_position(position: Vector2) -> bool:
	return position.x >= base_bounds.position.x and position.y >= base_bounds.position.y and position.x <= base_bounds.end.x and position.y <= base_bounds.end.y

func get_layers() -> Array[StrataLayer]:
	var layers: Array[StrataLayer] = []
	for child in get_children():
		if child is StrataLayer:
			layers.append(child)
	return layers

func sample_channel(channel: StringName, position: Vector2, through_layer: Variant = null) -> float:
	if typeof(through_layer) != TYPE_NIL:
		if typeof(through_layer) != TYPE_OBJECT or not is_instance_valid(through_layer) or not through_layer is StrataLayer or through_layer.get_parent() != self:
			push_warning("Terrain sample cutoff must be a live direct child layer; returning NAN for invalid cutoff.")
			return NAN
	if not contains_position(position):
		return channel_default(channel)
	var result := channel_default(channel)
	for layer in get_layers():
		if layer.enabled:
			var sampled: Dictionary = layer.sample_channel(channel, position)
			var coverage := clampf(float(sampled.get("coverage", 0.0)), 0.0, 1.0)
			var value := float(sampled.get("value", 0.0))
			if layer.get_composition(channel) == StrataLayer.Composition.ADD:
				result += value * coverage
			else:
				result = lerpf(result, value, coverage)
		if layer == through_layer:
			break
	return result

static func channel_default(channel: StringName) -> float:
	return 1.0 if channel in [&"terrain_tint_r", &"terrain_tint_g", &"terrain_tint_b", &"terrain_ao"] else 0.0

func sample_height(position: Vector2, through_layer: Variant = null) -> float:
	return sample_channel(&"height", position, through_layer)

## Coverage of the composed channel's explicit sample support. The finite flat
## height base is defined; other channels start undefined until a layer owns them.
func sample_channel_coverage(channel: StringName, position: Vector2, through_layer: StrataLayer = null) -> Dictionary:
	if not contains_position(position): return {"value": channel_default(channel), "coverage": 0.0}
	var coverage := 1.0 if channel == &"height" or channel_default(channel) == 1.0 else 0.0
	for layer in get_layers():
		if layer.enabled:
			var upper := clampf(float(layer.sample_channel(channel, position).coverage), 0.0, 1.0)
			coverage = upper + coverage * (1.0 - upper)
		if layer == through_layer: break
	return {"value": sample_channel(channel, position, through_layer), "coverage": coverage}

func sample_below(channel: StringName, position: Vector2, layer: StrataLayer) -> float:
	var previous: StrataLayer = null
	for entry in get_layers():
		if entry == layer:
			return sample_channel(channel, position, previous) if previous != null else channel_default(channel)
		previous = entry
	return channel_default(channel)

func queue_preview_update() -> void:
	_check_runtime_bake()
	if is_inside_tree(): authoring_preview_changed.emit()
	if not _preview_enabled or not is_inside_tree() or _queued:
		return
	_queued = true
	_rebuild_deferred.call_deferred()

func _rebuild_deferred() -> void:
	_queued = false
	rebuild_preview()

func rebuild_preview() -> void:
	if not _preview_enabled or not is_inside_tree():
		return
	_sanitize_preview_layer()
	if not is_instance_valid(_preview):
		_preview = MeshInstance3D.new()
		_preview.name = "TerrainPreview"
		add_child(_preview, false, Node.INTERNAL_MODE_BACK)
		var material := StandardMaterial3D.new()
		material.vertex_color_use_as_albedo = true
		material.roughness = 0.94
		_preview.material_override = material
	_triangles.clear()
	if base_bounds.size.x <= 0.0 or base_bounds.size.y <= 0.0:
		_preview.mesh = null
		return
	# This is a bounded prototype preview, not production terrain LOD.
	var nx := clampi(ceili(base_bounds.size.x / maxf(preview_spacing, 0.25)), 1, 192)
	var nz := clampi(ceili(base_bounds.size.y / maxf(preview_spacing, 0.25)), 1, 192)
	var step := base_bounds.size / Vector2(nx, nz)
	var composed := StrataLayerData.compose_dense(
			StrataProcedural._capture_layers(self, &"height", preview_through_layer), &"height",
			Vector3(base_bounds.position.x, 0.0, base_bounds.position.y),
			Vector3(step.x, 0.0, 0.0), Vector3(0.0, 0.0, step.y),
			Vector2i(nx + 1, nz + 1), base_bounds, false, 0.0)
	var heights: Image = composed.get("image")
	# Fractional spacings can round the last native sample just outside the terrain.
	var native_end := base_bounds.position + step * Vector2(nx, nz)
	var vertices := PackedVector3Array()
	var colors := PackedColorArray()
	var normals := PackedVector3Array()
	var indices := PackedInt32Array()
	for z in range(nz + 1):
		for x in range(nx + 1):
			var p := base_bounds.position + step * Vector2(x, z)
			if x == nx: p.x = base_bounds.end.x
			if z == nz: p.y = base_bounds.end.y
			var h: float
			if heights == null or (x == nx and native_end.x != p.x) or (z == nz and native_end.y != p.y):
				h = sample_height(p, preview_through_layer)
			else:
				h = heights.get_pixel(x, z).r
			vertices.append(Vector3(p.x, h, p.y))
			var color := Color("18382d").lerp(Color("4c6244"), clampf((h + 3.0) / 12.0, 0.0, 1.0))
			if show_overrides and is_instance_valid(preview_through_layer):
				var coverage := float(preview_through_layer.sample_channel(override_channel, p).get("coverage", 0.0))
				color = color.lerp(Color("c65c32"), clampf(coverage, 0.0, 1.0) * 0.88)
			colors.append(color)
			normals.append(Vector3.ZERO)
	for z in range(nz):
		for x in range(nx):
			var a := z * (nx + 1) + x
			for triangle in [[a, a + 1, a + nx + 1], [a + 1, a + nx + 2, a + nx + 1]]:
				var normal: Vector3 = (vertices[triangle[2]] - vertices[triangle[0]]).cross(vertices[triangle[1]] - vertices[triangle[0]]).normalized()
				for index in triangle:
					indices.append(index)
					_triangles.append(vertices[index])
					normals[index] += normal
	for index in range(normals.size()):
		normals[index] = normals[index].normalized()
	var arrays := []
	arrays.resize(Mesh.ARRAY_MAX)
	arrays[Mesh.ARRAY_VERTEX] = vertices
	arrays[Mesh.ARRAY_NORMAL] = normals
	arrays[Mesh.ARRAY_COLOR] = colors
	arrays[Mesh.ARRAY_INDEX] = indices
	var mesh := ArrayMesh.new()
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arrays)
	_preview.mesh = mesh
	_mesh_bounds = mesh.get_aabb()
	preview_updated.emit()

func get_preview_mesh() -> ArrayMesh:
	return _preview.mesh as ArrayMesh if is_instance_valid(_preview) else null

func set_preview_enabled(enabled: bool) -> void:
	_preview_enabled = enabled
	if is_instance_valid(_preview):
		_preview.visible = enabled
	if enabled:
		queue_preview_update()

func is_preview_enabled() -> bool:
	return _preview_enabled

## Intersects the actual preview triangles, including sculpted hills and slopes.
func raycast_surface(origin: Vector3, direction: Vector3, max_distance: float = 8000.0) -> Dictionary:
	if is_instance_valid(editor_renderer): return editor_renderer.raycast_heightfield(origin, direction, max_distance)
	if not _preview_enabled or _triangles.is_empty() or not is_transform_valid():
		return {}
	var local_origin := to_local(origin)
	var local_direction := (global_transform.basis.inverse() * direction).normalized()
	if _mesh_bounds.grow(0.01).intersects_ray(local_origin, local_direction) == null:
		return {}
	var closest := max_distance
	var result: Dictionary = {}
	for i in range(0, _triangles.size(), 3):
		var hit: Variant = Geometry3D.ray_intersects_triangle(local_origin, local_direction, _triangles[i], _triangles[i + 1], _triangles[i + 2])
		if hit != null:
			var world_hit := to_global(hit)
			var distance := origin.distance_to(world_hit)
			if distance < closest:
				closest = distance
				result = {"position": world_hit, "local_position": Vector2(hit.x, hit.z), "distance": distance}
	return result

func _process(delta: float) -> void:
	_source_poll_elapsed += delta
	if _source_poll_elapsed < SOURCE_POLL_INTERVAL: return
	_source_poll_elapsed = 0.0
	check_procedural_sources()

## Marks every current procedural layer stale whose result was built from an input that
## has changed since (see [member StrataLayer.source_tokens]). Runs a few times a second in
## the editor and at runtime alike; call it directly to check at once.
func check_procedural_sources() -> void:
	for layer in get_layers():
		if layer.is_contribution_layer():
			StrataContributions.check_sources(layer)
			continue
		if layer.procedural and not layer.procedural_stale and not layer.source_tokens.is_empty() and not layer.sources_current():
			layer.mark_stale("An input layer changed since this result was cooked; explicit recook required")

## Runtime bake state. Layer edits, enable/composition changes, reordering and
## bounds changes reach queue_preview_update(); preview cutoff and overlay
## settings do not change the signature, so they never stale the bake.
func _check_runtime_bake() -> void:
	if _runtime_signature == null or runtime_bake_stale:
		return
	if StrataBake.stack_signature(self) != _runtime_signature:
		_set_runtime_signature_stale(true)

func _set_runtime_signature_stale(stale: bool) -> void:
	var value := stale or _runtime_stale_explicit
	if value == runtime_bake_stale: return
	var explicit := _runtime_stale_explicit
	runtime_bake_stale = value
	_runtime_stale_explicit = explicit
	runtime_bake_stale_changed.emit(value)

## A bake from before coarse maps existed (Phase B) is stale as well: the streamer's horizon
## tier needs them, and every bake since writes them.
func is_runtime_bake_stale() -> bool:
	_check_runtime_bake()
	return runtime_data == null or runtime_bake_stale or not runtime_data.has_coarse_maps()

## Called by StrataBake.bake() after the complete result validated. With a storage
## directory the bake is also written to its fixed file there.
func publish_runtime_data(data: StrataRuntimeData, signature: Array) -> Dictionary:
	data.bake_revision = (runtime_data.bake_revision if runtime_data != null else 0) + 1
	if StrataStorage.has_storage(self):
		var saved := StrataStorage.save_runtime_data(self, false, data)
		if not saved.ok:
			return {"ok": false, "message": "Could not publish the runtime manifest; previous bake kept: " + String(saved.message)}
	var was_stale := runtime_bake_stale
	var previous := runtime_data
	runtime_data = data
	# Saving takes over the file's path from the previous bake. In the editor, children
	# (collision) still holding it would then be saved into the scene as an embedded,
	# outdated copy that no longer matches the region files; hand them the new bake.
	if Engine.is_editor_hint() and previous != null:
		for child in get_children():
			if child.get(&"data") == previous:
				child.set(&"data", data)
	_runtime_signature = signature
	runtime_bake_stale = false
	_runtime_dirty = {}
	runtime_data_changed.emit()
	if was_stale:
		runtime_bake_stale_changed.emit(false)
	return {"ok": true}

# Local runtime updates ----------------------------------------------------------

## Records that [param layer] changed only inside [param areas] (terrain-local, already grown by
## the change's sample reach) in [param channels], for a later local publication. Called by
## [StrataContributions] for every commit; with [member runtime_local_updates] it publishes at once.
func note_runtime_change(layer: StrataLayer, areas: Array, channels: PackedStringArray) -> void:
	if not is_instance_valid(layer) or areas.is_empty(): return
	var entry: Dictionary = _runtime_dirty.get(layer.get_instance_id(), {"layer": weakref(layer), "areas": [], "channels": PackedStringArray()})
	(entry.areas as Array).append_array(areas)
	for channel in channels:
		if not (entry.channels as PackedStringArray).has(channel): (entry.channels as PackedStringArray).append(channel)
	_runtime_dirty[layer.get_instance_id()] = entry
	if runtime_local_updates and runtime_data != null:
		var published := publish_runtime_changes()
		if not published.get("ok", false):
			push_warning("Strata: %s: local runtime update not applied, the bake stays stale: %s" % [name, published.get("message", "")])

## Layers with recorded changes not yet in the published bake, and how many areas they hold.
func pending_runtime_changes() -> Dictionary:
	var layers := PackedStringArray()
	var areas := 0
	for id in _runtime_dirty:
		var layer: StrataLayer = (_runtime_dirty[id].layer as WeakRef).get_ref()
		if is_instance_valid(layer): layers.append(String(layer.name))
		areas += (_runtime_dirty[id].areas as Array).size()
	return {"layers": layers, "areas": areas}

## Publishes every recorded change ([method note_runtime_change]) into the published bake with
## [method StrataBake.update_regions], claiming the recorded layers: when nothing else changed
## since the bake, it is current afterwards. [param options] go to update_regions (max_regions,
## allow_stale_procedural). The record is kept when the update fails.
func publish_runtime_changes(options: Dictionary = {}) -> Dictionary:
	if _runtime_dirty.is_empty():
		last_runtime_update = {"ok": true, "message": "No recorded changes", "report": {"regions": [], "region_count": 0}}
		return last_runtime_update
	var areas: Array = []
	var layers: Array = []
	for id in _runtime_dirty:
		var layer: StrataLayer = (_runtime_dirty[id].layer as WeakRef).get_ref()
		if is_instance_valid(layer): layers.append(layer)
		areas.append_array(_runtime_dirty[id].areas)
	var request := options.duplicate()
	request["claim_layers"] = layers
	last_runtime_update = StrataBake.update_regions(self, areas, request)
	return last_runtime_update

## Recomposes and publishes the regions of the published bake that changes inside [param areas]
## can reach (see [method StrataBake.update_regions]). Claims no layer unless
## [code]options.claim_layers[/code] says so, so the bake stays stale until then.
func update_runtime_regions(areas: Array, options: Dictionary = {}) -> Dictionary:
	last_runtime_update = StrataBake.update_regions(self, areas, options)
	return last_runtime_update

## Called by StrataBake.update_regions after a local update is published in memory: takes the
## claimed layers' state as published, forgets their recorded changes and notifies followers.
func runtime_regions_published(regions: Array[Vector2i], areas: Array, coarse_changed: bool, claimed: Array) -> void:
	for layer in claimed:
		if is_instance_valid(layer): _runtime_dirty.erase((layer as StrataLayer).get_instance_id())
	_claim_runtime_layers(claimed)
	runtime_regions_updated.emit(regions, areas, coarse_changed)

## The published signature takes the current entries of the claimed layers when the stack's
## structure (bounds, layer order) and their enable flag, manual data and procedural flag are
## unchanged; every other entry keeps the published state, so unrelated edits keep the bake stale.
func _claim_runtime_layers(claimed: Array) -> void:
	if _runtime_signature == null: return
	var current := StrataBake.stack_signature(self)
	var published: Array = _runtime_signature
	if current.size() != published.size() or current[0] != published[0]: return
	var ids := {}
	for layer in claimed:
		if is_instance_valid(layer): ids[(layer as StrataLayer).get_instance_id()] = true
	var merged := published.duplicate()
	for index in range(1, current.size()):
		var now: Array = current[index]
		var then: Array = published[index]
		if now[0] != then[0]: return
		if ids.has(now[0]) and now[1] == then[1] and now[3] == then[3] and now[4] == then[4] and now[5] == then[5]:
			merged[index] = now
	_runtime_signature = merged
	_set_runtime_signature_stale(current != merged)

## A native contribution merge found no changed samples. Acknowledge only cook/freshness
## metadata when the live field and all composition/manual state still match the published
## layer. An earlier unpublished change, including a failed local publication, must stay dirty.
func runtime_contribution_unchanged(layer: StrataLayer) -> void:
	if _runtime_signature == null or runtime_data == null or not is_instance_valid(layer): return
	if layer.get_parent() != self or not layer.is_contribution_layer() or layer.procedural_stale or not layer.contribution_load_error.is_empty(): return
	if _runtime_dirty.has(layer.get_instance_id()): return
	var now := StrataBake.layer_signature(layer)
	for index in range(1, _runtime_signature.size()):
		var then: Array = _runtime_signature[index]
		if then[0] != now[0]: continue
		for part in [0, 1, 2, 3, 4, 5, 8, 10]:
			if now[part] != then[part]: return
		_claim_runtime_layers([layer])
		return

## Trusted stored-field restoration, not an edit: call immediately after a complete successful
## restore with layer_signature captured immediately before it. This fills only an initially
## empty field entry in the saved-scene baseline. It assumes the restored saved sources belong
## to that bake, exactly as normal scene loading does; it cannot verify external file contents.
## No eager load is needed for baked playback. Pending edits, non-field changes, already loaded
## fields and unrelated layer state are never absorbed; this method never clears a stale flag.
func runtime_layer_fields_restored(layer: StrataLayer, before: Array) -> void:
	if _runtime_signature == null or runtime_data == null or not is_instance_valid(layer): return
	if layer.get_parent() != self or before.size() != 11 or not (before[10] as Dictionary).is_empty(): return
	if _runtime_dirty.has(layer.get_instance_id()): return
	var current := StrataBake.stack_signature(self)
	var published: Array = _runtime_signature
	if current.size() != published.size() or current[0] != published[0]: return
	for index in range(1, current.size()):
		if current[index][0] != published[index][0]: return
	for index in range(1, current.size()):
		var now: Array = current[index]
		if now[0] != layer.get_instance_id(): continue
		if published[index] != before or now.slice(0, 10) != before.slice(0, 10): return
		var merged := published.duplicate()
		merged[index] = now
		_runtime_signature = merged
		_check_runtime_bake()
		return

## Read-only CPU queries of the published bake ({status, value}; see
## StrataRuntimeData.Status). They never compose layers or read the GPU.
func sample_runtime_height(local_position: Vector2) -> Dictionary:
	if runtime_data == null:
		return {"status": StrataRuntimeData.Status.NOT_RESIDENT, "value": NAN}
	return runtime_data.sample_height(local_position)

func sample_runtime_height_world(world_position: Vector3) -> Dictionary:
	if runtime_data == null:
		return {"status": StrataRuntimeData.Status.NOT_RESIDENT, "value": NAN}
	return runtime_data.sample_height_world(world_position, global_transform)

## A retained channel of the published bake at a world position ({ok, status,
## value, coverage}; see StrataRuntimeData.sample_channel()).
func sample_runtime_channel(name: StringName, world_position: Vector3, interpolation: int = StrataRuntimeData.Interpolation.BILINEAR) -> Dictionary:
	if runtime_data == null:
		return {"ok": false, "status": StrataRuntimeData.Status.NOT_RESIDENT, "value": NAN, "coverage": 0.0}
	return runtime_data.sample_channel_world(name, world_position, global_transform, interpolation)

## The blended materials of the published bake at a world position: the result of
## StrataRuntimeData.sample_materials() ({ok, status, ids, weights, channels, dominant,
## coverage}) plus materials (the StrataMaterial of each id from [member editor_materials],
## null when the list is shorter), material (the dominant one or null) and surface_type (its
## StrataMaterial.surface_type, empty when unresolved or untagged).
func sample_runtime_materials(world_position: Vector3, interpolation: int = StrataRuntimeData.Interpolation.BILINEAR) -> Dictionary:
	var result := {"ok": false, "status": StrataRuntimeData.Status.NOT_RESIDENT, "ids": PackedInt32Array(), "weights": PackedFloat32Array(), "channels": PackedStringArray(), "dominant": -1, "coverage": 0.0}
	if runtime_data != null:
		result = runtime_data.sample_materials_world(world_position, global_transform, interpolation)
	var materials: Array[StrataMaterial] = []
	for id in result.ids:
		materials.append(editor_materials[id] if id >= 0 and id < editor_materials.size() else null)
	var dominant: StrataMaterial = materials[0] if not materials.is_empty() else null
	result["materials"] = materials
	result["material"] = dominant
	result["surface_type"] = dominant.surface_type if dominant != null else &""
	return result

## The StrataMaterial.surface_type under a world position, for footsteps, impacts and
## similar effects. Empty without a bake, where it is not resident, outside the terrain, where
## no material is assigned, or when the dominant material carries no tag.
func runtime_surface_type(world_position: Vector3) -> StringName:
	return sample_runtime_materials(world_position).surface_type

func _validate_property(property: Dictionary) -> void:
	if property.name == "editor_compile_spacing":
		property.usage = PROPERTY_USAGE_STORAGE
	if property.name in ["runtime_data", "runtime_bake_stale"]:
		property.usage |= PROPERTY_USAGE_READ_ONLY
	# With a storage directory the bake lives in its files, not in the scene.
	if property.name == "runtime_data" and not storage_directory.strip_edges().is_empty():
		property.usage &= ~PROPERTY_USAGE_STORAGE
	# Deprecated control maps: still loaded from old scenes, hidden from the inspector, and
	# never kept beside a storage directory (nothing saves them there any more).
	if property.name in ["editor_control_ids", "editor_control_weights"]:
		property.usage = PROPERTY_USAGE_NONE if not storage_directory.strip_edges().is_empty() else PROPERTY_USAGE_STORAGE
	if property.name == "near_displacement_status":
		property.usage = (property.usage | PROPERTY_USAGE_READ_ONLY) & ~PROPERTY_USAGE_STORAGE
