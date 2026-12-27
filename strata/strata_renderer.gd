@tool
class_name StrataRenderer
extends Node3D
## Forward+ experiment: bounded native quadtree geometry, individual source
## textures, and a global shader heightfield. No paging or collision backend.

@export_range(4, 64, 2) var cells_per_patch := 64
## Optional persisted quality settings, shared by editor and play mode.
@export var render_settings: StrataRenderSettings:
	set(value):
		if render_settings == value: return
		if render_settings != null and render_settings.changed.is_connected(_quality_changed): render_settings.changed.disconnect(_quality_changed)
		render_settings = value
		if render_settings != null: render_settings.changed.connect(_quality_changed)
		_quality_changed()
@export var min_patch_size := 8.0
@export var split_ratio := 3.0
@export var max_patches := 1024
## Lighting normals use the continuous field; geometry/collision keep their
## canonical triangle interpolation. False retains the previous faceted shading.
@export var smooth_shading := true:
	set(value):
		smooth_shading = value
		_update_material_settings()
## 180 disables crease processing. Lower angles preserve discontinuities between
## adjacent canonical field triangles; the threshold is unrelated to slope.
@export_range(0.0, 180.0, 1.0) var crease_angle_degrees := 180.0:
	set(value):
		if not is_finite(value) or value < 0.0 or value > 180.0:
			push_warning("Crease angle must be finite and within 0..180 degrees; previous value retained.")
			return
		crease_angle_degrees = value
		_update_material_settings()
@export var debug_shading_normals := false:
	set(value):
		debug_shading_normals = value
		_update_material_settings()
## ORMH alpha redistributes existing painted material contributions only.
@export var height_blend_enabled := true:
	set(value):
		height_blend_enabled = value
		_update_material_settings()
## Optional distance-dependent texture scaling; disabled keeps physical UV size.
@export var distance_uv_enabled := false:
	set(value):
		distance_uv_enabled = value
		_update_material_settings()
@export_range(0.01, 1.0, 0.01) var far_uv_factor := 0.125:
	set(value):
		if not is_finite(value) or value <= 0.0 or value > 1.0: return
		far_uv_factor = value
		_update_material_settings()
@export var uv_near_distance := 16.0:
	set(value):
		if not is_finite(value) or value < 0.0: return
		uv_near_distance = value
		_update_material_settings()
@export var uv_far_distance := 128.0:
	set(value):
		if not is_finite(value) or value <= 0.0: return
		uv_far_distance = value
		_update_material_settings()
@export_group("Near displacement geometry")
@export var displacement_refinement_enabled := true:
	set(value):
		if displacement_refinement_enabled == value: return
		displacement_refinement_enabled = value
		_invalidate_geometry_lod()
		_update_material_settings()
@export_range(0.001, 8.0, 0.001, "or_greater") var displacement_vertex_spacing := 0.0625:
	set(value):
		if not is_finite(value) or value <= 0.0: return
		if displacement_vertex_spacing == value: return
		displacement_vertex_spacing = value
		_invalidate_geometry_lod()
@export_range(0.0, 512.0, 1.0, "or_greater") var displacement_refinement_radius := 32.0:
	set(value):
		if not is_finite(value) or value < 0.0: return
		if displacement_refinement_radius == value: return
		displacement_refinement_radius = value
		_invalidate_geometry_lod()
		_update_material_settings()
@export_range(0, 4096, 16) var displacement_refinement_budget := 1024:
	set(value):
		if value < 0 or value > 4096: return
		if displacement_refinement_budget == value: return
		displacement_refinement_budget = value
		_invalidate_geometry_lod()
@export_group("Visual displacement")
@export var displacement_enabled := true:
	set(value):
		if displacement_enabled == value: return
		displacement_enabled = value
		_invalidate_geometry_lod()
		_update_material_settings()
## Compatibility alias: this is the same visual/geometry radius, not a second
## fade zone. Toggling subdivision never changes the displacement appearance.
@export var displacement_radius: float = 32.0:
	get: return displacement_refinement_radius
	set(value):
		if not is_finite(value) or value < 0.0:
			push_warning("Displacement radius must be finite and nonnegative; previous value retained.")
			return
		displacement_refinement_radius = value
		if render_settings != null: render_settings.displacement_refinement_radius = value
@export var displacement_strength := 0.2:
	set(value):
		if not is_finite(value) or value < 0.0:
			push_warning("Displacement strength must be finite and nonnegative; previous value retained.")
			return
		displacement_strength = value
		_update_material_settings()
@export var debug_lod := false:
	set(value):
		debug_lod = value
		_update_material_settings()
@export var debug_discarded := false:
	set(value):
		debug_discarded = value
		_update_material_settings()
@export var wireframe := false:
	set(value):
		wireframe = value
		if is_inside_tree():
			_apply_wireframe_state()

const SURFACE_SHADER_PATH := "res://addons/strata/shaders/terrain_surface.gdshader"
## Preloaded so the renderer does not depend on the global class cache listing StrataSurfaceCache.
const _SurfaceCache := preload("res://addons/strata/strata_surface_cache.gd")
const _SurfaceCachePages := preload("res://addons/strata/strata_surface_cache_pages.gd")
const _VirtualTextureFeedback := preload("res://addons/strata/strata_virtual_texture_feedback.gd")
const _WriterPass := preload("res://addons/strata/strata_surface_writer_pass.gd")
## Terrain material uniforms copied into StrataSurfaceWriter materials that use the terrain
## material helper (STRATA_WRITER_TERRAIN_MATERIALS in strata_surface_writer.gdshaderinc).
const _WRITER_MATERIAL_UNIFORMS := ["color_maps", "normal_maps", "ormh_maps", "uv_scales", "top_texture_slots", "top_uv_scales", "material_displacement", "top_material_displacement", "material_roughness_scales", "material_roughness_biases"]
const _HOOK_MARKER := "STRATA_MATERIAL_HOOK_FUNCTIONS"
const _LIGHT_MARKER := "STRATA_CUSTOM_LIGHT_INCLUDE"
## Seconds of editor idle time after an edit of a material's custom_fragment_code
## or of the render settings' custom_light_include before the shader is
## regenerated, so typing does not compile every keystroke. Outside the editor
## both apply at once.
const _HOOK_REBUILD_DELAY := 0.5
const _RESERVED_HOOK_NAMES := ["s", "c", "bool", "int", "uint", "float", "vec2", "vec3", "vec4", "ivec2", "ivec3", "ivec4", "uvec2", "uvec3", "uvec4", "bvec2", "bvec3", "bvec4", "mat2", "mat3", "mat4", "void", "true", "false", "if", "else", "for", "while", "do", "switch", "case", "default", "break", "continue", "return", "discard", "in", "out", "inout", "const", "uniform", "varying", "struct", "flat", "smooth", "lowp", "mediump", "highp", "instance", "global", "precision"]
# Generated surface shaders by complete source, shared by every renderer
# (editor preview and runtime) so a reconfigure never recompiles known code.
# A null value records source that failed to compile.
static var _generated_shaders := {}
static var _hook_name_pattern: RegEx

var _source: Node3D
var _runtime_bounds := Rect2()
var _runtime_mode := false
var _camera: Camera3D
var _parallax_sun: DirectionalLight3D
var _mesher: RefCounted
var _shader_material: ShaderMaterial
## Rain wetness 0-1 for the terrain shader's surface_wetness uniform (darker, smoother
## ground). Runtime state, not saved; kept when the material is rebuilt.
var _last_writer_wetness := 0.0
var surface_wetness := 0.0:
	set(value):
		var clamped := clampf(value, 0.0, 1.0)
		if is_equal_approx(surface_wetness, clamped): return
		surface_wetness = clamped
		if _shader_material != null: _shader_material.set_shader_parameter("surface_wetness", surface_wetness)
		if _surface_cache != null and (absf(surface_wetness - _last_writer_wetness) >= 0.02 or surface_wetness == 0.0 or surface_wetness == 1.0):
			_last_writer_wetness = surface_wetness
			_surface_cache.request_writer_refresh()
# World-space AO overlay (set_ao_overlay): runtime state, not saved; empty = off.
var _ao_overlay := {}
var _variant_shaders := {}
var pixel_sampling := false
var _active_crease_variant := false
## StrataSurfaceCache while StrataRenderSettings.surface_cache_enabled (Forward+/Mobile only).
var _surface_cache: _SurfaceCache
## Base height and relief: a second cache over the same page layout (see _update_surface_cache()).
var _height_cache: _SurfaceCache
var _height_writer_pass: Node
var _surface_cache_variant := false
## Per-slot state and age for the surface cache debug views (surface_cache_debug_view).
var _cache_debug_texture: ImageTexture
# The feedback effect, the first compositor it was added to and the camera it follows.
var _vt_feedback: _VirtualTextureFeedback
var _feedback_host: Compositor
var _feedback_camera: Camera3D
## Per camera the effect is on: [camera, the compositor holding it, the camera's compositor before].
var _feedback_hosts: Array = []
var _feedback_checked := 0
## Draws StrataSurfaceWriter meshes for the cache (internal child while the cache runs).
var _writer_pass: Node
# "smooth|" or "creases|" plus the applied custom-code key: the shader in use.
var _active_shader_key := ""
# Custom fragment code requested by the materials, the request the shader was
# last generated for, and the entries that compiled into the current shader.
var _hook_spec_pending: Array = []
var _hook_key_pending := ""
var _hook_spec_applied: Array = []
var _hook_key_applied := ""
var _hook_spec_bound: Array = []
## The bound custom fragment code as GLSL for the surface cache fill, and its parameter values.
var _cache_hooks := ""
var _cache_hook_parameters := PackedFloat32Array()
var _hook_rebuild_serial := 0
# StrataRenderSettings.custom_light_include code that shaders are generated from ("" for
# none), whether or not it compiled. It follows the include at configuration and, in the
# editor, _HOOK_REBUILD_DELAY after an edit (_schedule_light_rebuild), so a variant change
# in between never picks up half-typed code.
var _light_code_applied := ""
var _light_rebuild_serial := 0
var _materials: Array[StrataMaterial] = []
var _watched_materials: Array[StrataMaterial] = []
var _material_refresh_queued := false
var _patches: Dictionary = {}
var _mesh_cache: Dictionary = {}
var _mesh_triangles: Dictionary = {}
var _patch_state: Dictionary = {}
var _patch_pool: Array[MeshInstance3D] = []
# Region state: the spec in effect, the CPU region of every grid index, one Texture2DArray
# per map (a layer per grid index) and the table texel per region. See set_regions().
var _region_spec: Dictionary = {}
var _regions: Dictionary = {}
var _region_layers: Dictionary = {}
var _region_arrays: Dictionary = {}
var _region_table_image: Image
var _region_table_texture: ImageTexture
# Residency (Phase B). _region_layers is the near slot of every region that owns one (all
# grid regions in the Phase A layout, only the bound ones with residency); _far_layers the far
# slot of the regions bound at far_level; _regions the CPU data of every bound region.
var _far_layers: Dictionary = {}
var _far_arrays: Dictionary = {}
## Runtime data configure_runtime bound and the bake revision shown (see is_runtime_current).
var _runtime_data: StrataRuntimeData
var _runtime_revision := -1
## Baked pages of the surface cache's coarse mips
## (StrataRenderSettings.surface_cache_baked_pages) and the path they were looked for at.
var _baked_pages: _SurfaceCachePages
var _baked_path := "?"
## Set while StrataSurfaceCacheBaker bakes: the cache then fills every page itself.
var surface_cache_baking := false:
	set(value):
		surface_cache_baking = value
		_baked_path = "?"
var _coarse_textures: Dictionary = {}
var _coarse_images: Dictionary = {}
var _coarse_extrema: Dictionary = {}
var _coarse_range := Vector2(INF, -INF)
var _residency: Dictionary = {}
var _near_free: Array[int] = []
var _far_free: Array[int] = []
var _window_cache: Dictionary = {}
# Aliases of the region arrays, kept for tests and tools that compare texture identity.
var _height_texture: Texture2DArray
var _control_ids_texture: Texture2DArray
var _control_weights_texture: Texture2DArray
var _hole_texture: Texture2DArray
var _macro_texture: Texture2DArray
# Transitional whole-terrain inputs of the image adapters (set_compiled_field, set_control_maps,
# set_hole_image, set_macro_map); regions are sliced from them. Null after set_regions().
var _height_image: Image
var _compiled_input: Dictionary = {}
var _hole_image: Image
var _control_ids: Image
var _control_weights: Image
var _macro_image: Image
var _macro_bounds := Rect2()
var _controls_resampled := false
var _holes_enabled := false
# Regions whose hole map has a hole cell, and whether the coarse hole map has one: the vertex
# shader looks holes up (has_holes) only while either does (_holes_present).
var _hole_regions: Dictionary = {}
var _coarse_holes := false
var _holes_present := true
var _macro_enabled := false
var _ownership_texture: ImageTexture
var _channel_preview_texture: ImageTexture
var _triangle_height_sampling := false
var _height_spacing := 1.0
var _render_bounds := Rect2()
var _height_min := 0.0
var _height_max := 0.0
var _bound_displacement_multiplier := 1.0
var _last_camera := Vector2(INF, INF)
var _last_projection_scale := -1.0
var _pixel_angle := -1.0
var _last_refinement_active := false
var _refinement_warning_emitted := false
var _lod_settings_dirty := false
var _pending_plan_stats: Dictionary = {}
var _owns_preview_disable := false
var _owns_wireframe := false
var _previous_debug_draw := Viewport.DEBUG_DRAW_DISABLED
var _stats := {"patches": 0, "triangles": 0, "mesh_cache_entries": 0, "lod_updates": 0, "last_lod_cpu_ms": 0.0, "process_cpu_ms": 0.0, "lod_updated_this_frame": false, "height_refresh_cpu_ms": 0.0, "height_resolution": Vector2i.ZERO, "material_count": 0, "binding_backend": "direct Texture2D[32]", "control_resolution": Vector2i.ZERO, "max_discarded_weight": 0.0, "discarded_diagnostic": "sampled control-cell midpoints; not a worst-case bound", "base_patch_count": 0, "refinement_patch_count": 0, "refinement_supported": false, "refinement_active": false, "refinement_limited": false, "refinement_effective_vertex_spacing": 0.0, "refinement_requested_vertex_spacing": 0.0625, "refinement_selection_radius": 0.0, "refinement_guard_band": 0.0, "refinement_status": "Not configured"}

func configure(source: StrataTerrain3D, materials: Array[StrataMaterial], height_spacing: float = 1.0, compiled: Dictionary = {}) -> bool:
	return _configure(source, materials, height_spacing, compiled, source.base_bounds if is_instance_valid(source) else Rect2(), false)

## Compiled-only runtime path: no authoring layers or Houdini session required. Without
## [param residency] every region of [param data] is loaded and bound (Phase A). With
## {near_slots, far_slots, far_level} no region is bound: the manifest's coarse maps
## (data.coarse_level, data.coarse_maps: map name -> PackedByteArray in the map's format) are
## bound and the regions are supplied afterwards with set_region_level(), normally by a
## StrataRegionStreamer. Slot counts are capped at the number of regions.
## Configures the renderer from published runtime [param data]. Without [param residency] every
## region is bound at level 0 (Phase A); the renderer then follows local updates of that data
## itself: when [param source] emits runtime_regions_updated (StrataTerrain3D local publication)
## for the data it shows, the updated regions are rebound and the coarse maps updated locally.
## With a residency a StrataRegionStreamer drives the renderer and refreshes it the same way.
## [method is_runtime_current] tells whether the renderer shows the data's current bake revision.
func configure_runtime(source: Node3D, data: StrataRuntimeData, materials: Array[StrataMaterial], residency: Dictionary = {}) -> bool:
	if not _configure_runtime_regions(source, data, materials, residency): return false
	_runtime_data = data
	_runtime_revision = data.bake_revision
	if source.has_signal(&"runtime_regions_updated") and not source.is_connected(&"runtime_regions_updated", _on_runtime_regions):
		source.connect(&"runtime_regions_updated", _on_runtime_regions)
	return true

## Whether this renderer was configured from runtime data and shows that data's current bake
## revision: false after a local update it could not apply (or one a streamer has not applied).
## Callers that report gameplay as fresh check it.
func is_runtime_current() -> bool:
	return _runtime_data != null and _runtime_revision == _runtime_data.bake_revision

## The runtime data configure_runtime bound (null for authoring or region configurations).
func get_runtime_data() -> StrataRuntimeData:
	return _runtime_data

## Records that the regions and coarse maps of the bound runtime data's [param revision] are
## shown (a streamer calls it after refreshing this renderer).
func mark_runtime_revision(revision: int) -> void:
	if _runtime_data != null: _runtime_revision = revision

func _on_runtime_regions(regions: Array, _areas: Array, coarse_changed: bool) -> void:
	if _runtime_data == null or not is_instance_valid(_source) or _source.get(&"runtime_data") != _runtime_data: return
	# A residency (streamer) layout is refreshed by its StrataRegionStreamer.
	if bool(_residency.get("active", false)): return
	var refreshed := refresh_runtime_regions(regions, coarse_changed)
	if not refreshed.ok: push_warning("StrataRenderer: local runtime update not shown: " + String(refreshed.message))

## Rebinds [param regions] of the bound runtime data that this renderer holds and, with
## [param coarse_changed], updates its coarse maps over those regions only (see
## [method update_coarse_maps]). On success the renderer is current for the data's revision;
## on failure some regions may already be rebound, and [method is_runtime_current] stays false.
func refresh_runtime_regions(regions: Array, coarse_changed: bool) -> Dictionary:
	if _runtime_data == null: return {"ok": false, "message": "The renderer was not configured from runtime data"}
	var rebound := 0
	for xy: Vector2i in regions:
		if not _regions.has(xy): continue
		var level := region_level(xy)
		var region := _runtime_data.get_region(xy, level)
		if region == null or not _bind_region(xy, region, level):
			return {"ok": false, "message": "Region %s could not be rebound" % xy, "rebound": rebound}
		rebound += 1
	if coarse_changed and not _coarse_images.is_empty():
		var images := {}
		for name in _coarse_images:
			var image := _runtime_data.coarse_image(name)
			if image == null: return {"ok": false, "message": "Coarse map %s is unavailable" % name, "rebound": rebound}
			images[name] = image
		var areas: Array[Rect2] = []
		for xy: Vector2i in regions: areas.append(StrataRegions.region_bounds(_region_spec, xy))
		if not update_coarse_maps(_runtime_data.coarse_level, images, areas):
			return {"ok": false, "message": "The coarse maps could not be updated", "rebound": rebound}
	_runtime_revision = _runtime_data.bake_revision
	return {"ok": true, "message": "", "rebound": rebound}

func _configure_runtime_regions(source: Node3D, data: StrataRuntimeData, materials: Array[StrataMaterial], residency: Dictionary = {}) -> bool:
	if data == null or not data.validate().get("ok", false) or not data.is_resident(): return false
	if render_settings == null: render_settings = data.get("render_settings") if data.get("render_settings") != null else StrataRenderSettings.new()
	var regions := {}
	var grid := data.grid
	if residency.is_empty():
		for y in range(grid.y):
			for x in range(grid.x):
				var region := data.get_region(Vector2i(x, y))
				if region == null:
					push_warning("Runtime region (%d, %d) is unavailable; renderer not configured." % [x, y])
					return false
				regions[Vector2i(x, y)] = region
		return configure_regions(source, materials, data.get_spec(), regions)
	var spec := data.get_spec()
	var count := grid.x * grid.y
	var plan := {"near_slots": mini(int(residency.get("near_slots", 25)), count), "far_slots": mini(int(residency.get("far_slots", 256)), count), "far_level": int(residency.get("far_level", 2))}
	var coarse_bytes: Variant = data.get("coarse_maps")
	if coarse_bytes is Dictionary and not (coarse_bytes as Dictionary).is_empty():
		var level := int(data.get("coarse_level"))
		var images := {}
		for name in spec.maps:
			if not _SHADER_MAPS.has(name): continue
			if not (coarse_bytes as Dictionary).has(name):
				push_warning("Runtime coarse maps lack %s; renderer not configured." % name)
				return false
			var description: Dictionary = spec.maps[name]
			var size := StrataRegions.coarse_map_size(spec, description, level)
			var bytes: PackedByteArray = coarse_bytes[name]
			if bytes.size() != size.x * size.y * StrataRegions.bytes_per_texel(int(description.format)):
				push_warning("Runtime coarse map %s has %d bytes, expected %d; renderer not configured." % [name, bytes.size(), size.x * size.y * StrataRegions.bytes_per_texel(int(description.format))])
				return false
			images[name] = Image.create_from_data(size.x, size.y, false, int(description.format), bytes)
		plan.coarse_level = level
		plan.coarse_maps = images
	return configure_regions(source, materials, spec, regions, plan)

## Configures the renderer straight from regions: [param spec] is a StrataRegions spec (its
## bounds and spacing become the renderer's), [param regions] maps Vector2i to the
## StrataRegionData of the resident regions (may be empty or partial; missing regions render as
## nothing until set_regions / update_region supplies them). Maps the shader does not read are
## ignored. [param source] is the terrain the renderer is a child of: with a StrataTerrain3D the
## renderer follows its authoring layers (runtime_mode false, the spec bounds must equal its
## base_bounds), with any other Node3D it is a runtime renderer. Transactional like configure():
## false leaves the previous configuration and regions untouched.
## [param residency] (empty: the Phase A layout, every grid region owns a near layer, no far
## tier, no coarse maps) is {near_slots, far_slots, far_level, coarse_level, coarse_maps}; see
## set_regions().
func configure_regions(source: Node3D, materials: Array[StrataMaterial], spec: Dictionary, regions: Dictionary, residency: Dictionary = {}) -> bool:
	if not is_instance_valid(source):
		push_error("Renderer must be an identity child of a terrain with translation/yaw and unit scale.")
		return false
	var input := _region_input(spec, regions, materials.size(), residency)
	if input.is_empty(): return false
	if render_settings == null: render_settings = source.render_settings if source is StrataTerrain3D else StrataRenderSettings.new()
	if not _configure(source, materials, float(spec.spacing), {}, spec.bounds, not source is StrataTerrain3D, input): return false
	# A new configuration shows no runtime data until configure_runtime says so.
	_runtime_data = null
	return true

## The spec cut down to the maps the shader reads and the region set, with the material ids
## checked against the pool size, or {} after a warning.
func _region_input(spec: Dictionary, regions: Dictionary, material_count: int, residency: Dictionary = {}) -> Dictionary:
	var checked := StrataRegions.validate_spec(spec)
	if not checked.ok:
		push_warning("Region set rejected: " + String(checked.message))
		return {}
	var shader_spec := spec.duplicate(true)
	var maps := {}
	for name in shader_spec.maps:
		if _SHADER_MAPS.has(name): maps[name] = shader_spec.maps[name]
	shader_spec.maps = maps
	if maps.has(StrataRegions.MAP_MATERIAL_IDS) and maps.has(StrataRegions.MAP_MATERIAL_WEIGHTS):
		var native := ClassDB.class_has_method(&"StrataLayerData", &"prepare_control_maps")
		for key in regions:
			var region := regions[key] as StrataRegionData
			if region == null: continue
			var ids := region.get_image(StrataRegions.MAP_MATERIAL_IDS, 0)
			var weights := region.get_image(StrataRegions.MAP_MATERIAL_WEIGHTS, 0)
			if ids == null or weights == null: return {}
			if native:
				var result: Dictionary = ClassDB.class_call_static(&"StrataLayerData", &"prepare_control_maps", ids, weights, material_count)
				if not result.get("ok", false):
					push_warning("Region %s: %s" % [region.region, result.get("message", "invalid material controls")])
					return {}
			elif not _validate_control_images(ids, weights, material_count):
				return {}
	return {"spec": shader_spec, "regions": regions, "residency": residency}

func _bounds_for_source() -> Rect2:
	return _runtime_bounds if _runtime_mode else (_source as StrataTerrain3D).base_bounds

static func _valid_transform(source: Node3D) -> bool:
	var basis := source.global_basis
	return source.global_transform.is_finite() and basis.x.is_equal_approx(Vector3(basis.x.x, 0.0, basis.x.z).normalized()) and basis.y.is_equal_approx(Vector3.UP) and basis.z.is_equal_approx(Vector3(basis.z.x, 0.0, basis.z.z).normalized()) and absf(basis.determinant() - 1.0) < 0.0001

## [param region_input] ({spec, regions}) binds a region set instead of a heightfield.
func _configure(source: Node3D, materials: Array[StrataMaterial], height_spacing: float, compiled: Dictionary, bounds: Rect2, runtime_mode: bool, region_input: Dictionary = {}) -> bool:
	var device := RenderingServer.get_rendering_device()
	if device == null or RenderingServer.get_current_rendering_method() != "forward_plus":
		push_error("Terrain renderer experiment requires a real Forward+ RenderingDevice.")
		return false
	var texture_limit := device.limit_get(RenderingDevice.LIMIT_MAX_TEXTURES_PER_SHADER_STAGE)
	var sampler_limit := device.limit_get(RenderingDevice.LIMIT_MAX_SAMPLERS_PER_SHADER_STAGE)
	if texture_limit < 256 or sampler_limit < 256:
		push_error("Prototype direct-material backend conservatively requires 256 per-stage texture/sampler bindings, reserving room for engine bindings; device reports %d/%d. No alternate texture layout is selected automatically." % [texture_limit, sampler_limit])
		return false
	_stats.texture_limit_per_stage = texture_limit
	_stats.sampler_limit_per_stage = sampler_limit
	if not is_instance_valid(source) or get_parent() != source or not _valid_transform(source):
		push_error("Renderer must be an identity child of a terrain with translation/yaw and unit scale.")
		return false
	if not transform.is_equal_approx(Transform3D.IDENTITY):
		push_error("Terrain renderer requires identity local transform.")
		return false
	if not is_finite(height_spacing) or height_spacing <= 0.0 or materials.is_empty() or materials.size() > 32:
		push_error("Renderer requires positive height spacing and one to 32 materials.")
		return false
	if not _validate_lod_parameters(bounds) or region_input.is_empty() and _height_dimensions(bounds, height_spacing) == Vector2i.ZERO:
		return false
	for material in materials:
		if not _valid_material(material):
			push_error("Terrain material UV/triplanar/displacement/height-blend parameters are invalid.")
			return false
	if region_input.is_empty() and _control_ids != null and not _validate_control_images(_control_ids, _control_weights, materials.size()):
		return false
	if not ClassDB.class_exists("StrataMesher"):
		push_error("Native StrataMesher is unavailable; rebuild the standalone extension.")
		return false
	var candidate_mesher: RefCounted = ClassDB.instantiate("StrataMesher")
	if _refinement_requested() and not candidate_mesher.has_method("select_refined_patches"):
		_stats.refinement_supported = false
		_stats.refinement_status = "Native refinement unavailable: rebuild the terrain extension or disable Displacement Refinement Enabled."
		push_error(_stats.refinement_status)
		return false
	var previous := {"active_crease_variant": _active_crease_variant, "active_shader_key": _active_shader_key, "hook_spec_applied": _hook_spec_applied, "hook_key_applied": _hook_key_applied, "hook_spec_bound": _hook_spec_bound, "light_code_applied": _light_code_applied, "source": _source, "runtime_mode": _runtime_mode, "runtime_bounds": _runtime_bounds, "spacing": _height_spacing, "materials": _materials, "mesher": _mesher, "shader": _shader_material, "bound_multiplier": _bound_displacement_multiplier, "compiled": _compiled_input, "stats": _stats.duplicate(true), "hole_image": _hole_image, "macro_image": _macro_image, "macro_bounds": _macro_bounds, "holes_enabled": _holes_enabled, "macro_enabled": _macro_enabled, "control_ids": _control_ids, "control_weights": _control_weights}
	_drop_lod_update()  # it uses _mesher
	_source = source
	_runtime_mode = runtime_mode
	_runtime_bounds = bounds
	_height_spacing = height_spacing
	_compiled_input = compiled
	_materials = materials.duplicate()
	_mesher = candidate_mesher
	_shader_material = ShaderMaterial.new()
	_shader_material.shader = load(SURFACE_SHADER_PATH)
	_active_crease_variant = false
	_active_shader_key = "smooth|"
	_hook_spec_bound = []
	# The first shader of a configuration already has the include, without the edit delay.
	_light_code_applied = _custom_light_code()
	_shader_material.set_shader_parameter("field_origin", bounds.position)
	_shader_material.set_shader_parameter("field_size", bounds.size)
	# A new material starts without holes or terrain macro; the maps are set again after it.
	_hole_image = null; _macro_image = null; _holes_enabled = false; _macro_enabled = false
	_bind_region_uniforms()
	_bind_material_pool()
	_apply_hook_spec()
	_update_material_settings()
	var empty_ownership := Image.create(1, 1, false, Image.FORMAT_RF)
	_ownership_texture = ImageTexture.create_from_image(empty_ownership)
	_shader_material.set_shader_parameter("ownership_field", _ownership_texture)
	_shader_material.set_shader_parameter("show_ownership", false)
	_triangle_height_sampling = not compiled.is_empty() or not region_input.is_empty()
	_shader_material.set_shader_parameter("triangle_height_sampling", _triangle_height_sampling)
	if not region_input.is_empty():
		_control_ids = null; _control_weights = null
	elif _control_ids == null:
		_make_control_fixture()
	if not (set_regions(region_input.spec, region_input.regions, region_input.get("residency", {})) if not region_input.is_empty() else refresh_heightfield()):
		_source = previous.source
		_runtime_mode = previous.runtime_mode
		_runtime_bounds = previous.runtime_bounds
		_height_spacing = previous.spacing
		_materials = previous.materials
		_mesher = previous.mesher
		_shader_material = previous.shader
		_active_crease_variant = previous.active_crease_variant
		_active_shader_key = previous.active_shader_key
		_hook_spec_applied = previous.hook_spec_applied
		_hook_key_applied = previous.hook_key_applied
		_hook_spec_bound = previous.hook_spec_bound
		_light_code_applied = previous.light_code_applied
		_bound_displacement_multiplier = previous.bound_multiplier
		_compiled_input = previous.compiled
		_stats = previous.stats
		_hole_image = previous.hole_image; _macro_image = previous.macro_image; _macro_bounds = previous.macro_bounds
		_holes_enabled = previous.holes_enabled; _macro_enabled = previous.macro_enabled
		_control_ids = previous.control_ids; _control_weights = previous.control_weights
		_bind_region_uniforms()
		_update_material_settings()
		return false
	var old_source: Node = previous.source
	if is_instance_valid(old_source) and old_source.has_signal(&"runtime_regions_updated") and old_source.is_connected(&"runtime_regions_updated", _on_runtime_regions):
		old_source.disconnect(&"runtime_regions_updated", _on_runtime_regions)
	_runtime_data = null
	_runtime_revision = -1
	if not _runtime_mode:
		_owns_preview_disable = _owns_preview_disable or (_source as StrataTerrain3D).is_preview_enabled()
		(_source as StrataTerrain3D).set_preview_enabled(false)
	_watch_materials()
	set_process(true)
	return true

## Bind an already compiled native/baked RF field without scanning millions of
## pixels in GDScript. The compiler owns finite-value/extrema validation.
func configure_compiled_field(source: StrataTerrain3D, materials: Array[StrataMaterial], compiled: Dictionary) -> bool:
	if render_settings == null and is_instance_valid(source): render_settings = source.render_settings
	var resolution: Vector2i = compiled.get("resolution", Vector2i.ZERO)
	var spacing := float(compiled.get("sample_step_x", Vector3.RIGHT).length())
	if resolution.x < 2 or resolution.y < 2: return false
	return configure(source, materials, spacing, compiled)

func _ready() -> void:
	if wireframe:
		_apply_wireframe_state()

func _enter_tree() -> void:
	if _shader_material != null:
		_watch_materials()
		_material_changed()
	if not _runtime_mode and _shader_material != null and is_instance_valid(_source) and get_parent() == _source:
		_owns_preview_disable = (_source as StrataTerrain3D).is_preview_enabled()
		(_source as StrataTerrain3D).set_preview_enabled(false)
	if wireframe:
		_apply_wireframe_state()

## Another configured editor renderer of the same terrain that is in the tree, or null.
func _drawing_sibling() -> StrataRenderer:
	for child in _source.get_children(true):
		if child != self and child is StrataRenderer and child.is_inside_tree() and not child.is_queued_for_deletion() and not child._runtime_mode and child._shader_material != null and child._source == _source:
			return child
	return null

func _apply_wireframe_state() -> void:
	if wireframe:
		if not _owns_wireframe:
			_previous_debug_draw = get_viewport().debug_draw
			_owns_wireframe = true
		get_viewport().debug_draw = Viewport.DEBUG_DRAW_WIREFRAME
	elif _owns_wireframe:
		if get_viewport().debug_draw == Viewport.DEBUG_DRAW_WIREFRAME:
			get_viewport().debug_draw = _previous_debug_draw
		_owns_wireframe = false

func _exit_tree() -> void:
	_drop_lod_update()
	_unwatch_materials()
	_release_surface_cache()
	if _owns_preview_disable and is_instance_valid(_source) and not (_source as StrataTerrain3D).is_preview_enabled():
		# Another renderer still drawing the terrain takes the preview over; turning the
		# prototype preview back on under it would rebuild that mesh after every edit.
		var successor := _drawing_sibling()
		if successor != null: successor._owns_preview_disable = true
		else: (_source as StrataTerrain3D).set_preview_enabled(true)
	if _owns_wireframe and get_viewport().debug_draw == Viewport.DEBUG_DRAW_WIREFRAME:
		get_viewport().debug_draw = _previous_debug_draw
	_owns_preview_disable = false
	_owns_wireframe = false

func set_camera(camera: Camera3D) -> void:
	if _camera == camera: return
	_camera = camera
	_last_camera = Vector2(INF, INF)
	if _shader_material != null:
		force_lod_update()

func _process(_delta: float) -> void:
	var started := Time.get_ticks_usec()
	_stats.lod_updated_this_frame = false
	_stats.process_cpu_ms = 0.0
	if not is_instance_valid(_source) or not is_instance_valid(_camera) or _shader_material == null:
		return
	var local_camera := _source.to_local(_camera.global_position)
	if not local_camera.is_finite():
		return
	_shader_material.set_shader_parameter("camera_position", local_camera)
	if render_settings != null and render_settings.parallax_mode == 3 and render_settings.parallax_sun_shadow_enabled:
		var to_sun := Vector3.ZERO
		if is_instance_valid(_parallax_sun) and _parallax_sun.is_visible_in_tree():
			to_sun = _parallax_sun.global_basis.z.normalized()
		_shader_material.set_shader_parameter("parallax_sun_direction", to_sun)
	_update_pixel_angle()
	_update_surface_cache(local_camera)
	if _refinement_requested() and _mesher != null and not _mesher.has_method("select_refined_patches") and _refinement_warning_emitted and not _lod_settings_dirty: return
	_stats.lod_updated_this_frame = _finish_lod_update()
	var threshold := _camera_update_threshold(_render_bounds)
	var travelled := _last_camera.distance_to(Vector2(local_camera.x, local_camera.z)) if _last_camera.is_finite() else INF
	if _lod_settings_dirty or travelled >= threshold * 4.0 or Engine.is_editor_hint() and travelled >= threshold:
		_stats.lod_updated_this_frame = force_lod_update()
	elif travelled >= threshold * 0.8 or _last_refinement_active != _refinement_zone_active() or not is_equal_approx(_last_projection_scale, _projection_scale()):
		# A little early, for the frames the selection takes on its thread.
		_begin_lod_update()
	_stats.process_cpu_ms = (Time.get_ticks_usec() - started) / 1000.0

# ─────────────────────────────────────────────
# Surface cache
# ─────────────────────────────────────────────

## True when the settings ask for the cache and this renderer can run it.
func _surface_cache_wanted() -> bool:
	return render_settings != null and render_settings.surface_cache_enabled and _SurfaceCache.available()

## True when the terrain shader should read near displacement from the cache.
func _surface_cache_displacement_wanted() -> bool:
	return _surface_cache_wanted() and render_settings.surface_cache_displacement

## The cache mip whose cells match the near displacement vertex spacing.
func _surface_cache_relief_level() -> int:
	if _surface_cache == null: return -1
	var level := roundi(log(maxf(displacement_vertex_spacing, 0.0001) / _surface_cache.texel) / log(2.0))
	# The height cache holds nothing finer than its min mip: finer vertices interpolate.
	var lowest := mini(_height_cache.min_mip, _surface_cache.top_mip) if _height_cache != null else 0
	return clampi(level, lowest, _surface_cache.top_mip)

## Re-evaluates terrain-local [param rect] (everything when empty) in the surface cache.
func _on_writers_changed(local_rect: Rect2) -> void:
	if _surface_cache != null: _surface_cache.invalidate_writers(local_rect)
	if _height_cache != null: _height_cache.invalidate_writers(local_rect)

func _ensure_writer_pass() -> void:
	# The height cache draws its own writer tiles (a pass serves one cache); writer changes
	# reach both caches through the first pass's signal.
	if _height_writer_pass == null or not is_instance_valid(_height_writer_pass):
		_height_writer_pass = _WriterPass.new()
		_height_writer_pass.name = "StrataHeightWriterPass"
		add_child(_height_writer_pass, false, Node.INTERNAL_MODE_BACK)
	if _writer_pass != null and is_instance_valid(_writer_pass): return
	_writer_pass = _WriterPass.new()
	_writer_pass.name = "StrataSurfaceWriterPass"
	_writer_pass.writers_changed.connect(_on_writers_changed)
	add_child(_writer_pass, false, Node.INTERNAL_MODE_BACK)
	var registry: StrataSurfaceWriterRegistry = _writer_pass.registry
	if not registry.materials_changed.is_connected(_bind_writer_materials): registry.materials_changed.connect(_bind_writer_materials)
	_bind_writer_materials()

func _release_writer_pass() -> void:
	if _height_writer_pass != null:
		if is_instance_valid(_height_writer_pass): _height_writer_pass.queue_free()
		_height_writer_pass = null
	if _writer_pass == null: return
	if is_instance_valid(_writer_pass):
		var registry: StrataSurfaceWriterRegistry = _writer_pass.registry
		if registry != null and registry.materials_changed.is_connected(_bind_writer_materials): registry.materials_changed.disconnect(_bind_writer_materials)
		_writer_pass.queue_free()
	_writer_pass = null

## Copies the terrain material uniforms into writer materials that sample terrain materials,
## on the RenderingServer only (the writer material resources are not modified or saved).
## A writer material's metadata "strata_terrain_materials" (Dictionary: int uniform name ->
## terrain material channel name, as in StrataTerrain3D.editor_material_channels) sets those
## uniforms to the channels' material ids in this terrain (-1 when it has no such channel).
func _bind_writer_materials() -> void:
	if _shader_material == null or _writer_pass == null or not is_instance_valid(_writer_pass): return
	var registry: StrataSurfaceWriterRegistry = _writer_pass.registry
	var values := {}
	for name: String in _WRITER_MATERIAL_UNIFORMS:
		var value: Variant = _shader_material.get_shader_parameter(name)
		if value is Array:
			var rids := []
			for texture: Variant in value: rids.append((texture as Texture).get_rid() if texture is Texture else RID())
			value = rids
		values[name] = value
	for material: Material in registry.materials():
		var shader_material := material as ShaderMaterial
		if shader_material == null or shader_material.shader == null: continue
		var names := {}
		for uniform in shader_material.shader.get_shader_uniform_list(): names[uniform.name] = true
		if names.has("color_maps"):
			for name: String in values:
				if names.has(name) and values[name] != null: RenderingServer.material_set_param(material.get_rid(), name, values[name])
		var by_channel: Variant = material.get_meta(&"strata_terrain_materials") if material.has_meta(&"strata_terrain_materials") else null
		if by_channel is Dictionary and is_instance_valid(_source):
			var channels: Variant = _source.get("editor_material_channels")
			for uniform_name: Variant in by_channel:
				var id := (channels as PackedStringArray).find(String(by_channel[uniform_name])) if channels is PackedStringArray else -1
				if names.has(String(uniform_name)): RenderingServer.material_set_param(material.get_rid(), StringName(uniform_name), id)

func _invalidate_surface_cache(rect := Rect2()) -> void:
	if _surface_cache == null: return
	_surface_cache.invalidate(rect)
	_surface_cache.mark_material_dirty()
	if _height_cache != null:
		_height_cache.invalidate(rect)
		_height_cache.mark_material_dirty()

## The terrain material's uniforms changed: the cache re-reads them on its next update.
func _mark_cache_material_dirty() -> void:
	if _surface_cache != null: _surface_cache.mark_material_dirty()
	if _height_cache != null: _height_cache.mark_material_dirty()

## The WorldEnvironment of a camera's world: Godot keeps them in a group per scenario.
func _world_environment(camera: Camera3D) -> WorldEnvironment:
	var world := camera.get_world_3d()
	if world == null or not is_inside_tree(): return null
	var nodes := get_tree().get_nodes_in_group("_world_environment_%d" % world.scenario.get_id())
	return nodes[0] as WorldEnvironment if not nodes.is_empty() else null

## The compositor a camera renders with: its own, or its world's.
func _effective_compositor(camera: Camera3D) -> Compositor:
	if camera.compositor != null: return camera.compositor
	var world_environment := _world_environment(camera)
	return world_environment.compositor if world_environment != null else null

## The cameras whose view requests pages: _camera and, in the editor, the camera of every 3D
## viewport showing the same world (split views).
func _feedback_cameras() -> Array[Camera3D]:
	var cameras: Array[Camera3D] = [_camera]
	if Engine.is_editor_hint() and Engine.has_singleton(&"EditorInterface"):
		var editor := Engine.get_singleton(&"EditorInterface")
		for index in 4:
			var viewport := editor.call(&"get_editor_viewport_3d", index) as SubViewport
			var camera := viewport.get_camera_3d() if viewport != null else null
			if camera != null and not cameras.has(camera) and camera.get_world_3d() == _camera.get_world_3d(): cameras.append(camera)
	return cameras

## Keeps the feedback effect on the compositors the feedback cameras render with. At runtime it
## joins the compositor in effect (the camera's, else the WorldEnvironment's, created when there
## is none). An editor camera is never saved, so it gets a compositor of its own holding the
## scene's effects and the feedback; the scene's WorldEnvironment is not touched.
func _sync_feedback() -> void:
	if _vt_feedback == null: _vt_feedback = _VirtualTextureFeedback.new()
	if not is_instance_valid(_camera):
		_remove_feedback()
		return
	_feedback_checked += 1
	if _feedback_camera == _camera and not _feedback_hosts.is_empty() and _feedback_checked % 30 != 0: return
	var cameras := _feedback_cameras()
	var current := _feedback_camera == _camera and cameras.size() == _feedback_hosts.size()
	if current:
		for index in cameras.size():
			var entry: Array = _feedback_hosts[index]
			if entry[0] != cameras[index] or _effective_compositor(cameras[index]) != entry[1] or not (entry[1] as Compositor).compositor_effects.has(_vt_feedback): current = false
	if current: return
	_remove_feedback()
	for camera in cameras:
		var effects: Array[CompositorEffect] = []
		var previous: Compositor = null
		var host: Compositor
		if Engine.is_editor_hint():
			previous = camera.compositor
			var source := _effective_compositor(camera)
			if source != null: effects.assign(source.compositor_effects)
			effects.erase(_vt_feedback)
			effects.append(_vt_feedback)
			host = Compositor.new()
			host.compositor_effects = effects
			camera.compositor = host
		else:
			host = _effective_compositor(camera)
			if host == null:
				host = Compositor.new()
				var world_environment := _world_environment(camera)
				if world_environment != null: world_environment.compositor = host
				else: camera.compositor = host
			effects.assign(host.compositor_effects)
			effects.erase(_vt_feedback)
			effects.append(_vt_feedback)
			host.compositor_effects = effects
		_feedback_hosts.append([camera, host, previous])
	_feedback_camera = _camera
	_feedback_host = _feedback_hosts[0][1]

## Takes the feedback effect off its compositors and gives editor cameras their compositor back.
func _remove_feedback() -> void:
	for entry: Array in _feedback_hosts:
		var host: Compositor = entry[1]
		if host == null or _vt_feedback == null: continue
		if Engine.is_editor_hint():
			var camera: Camera3D = entry[0] if is_instance_valid(entry[0]) else null
			if camera != null and camera.compositor == host: camera.compositor = entry[2]
		else:
			var effects: Array[CompositorEffect] = []
			effects.assign(host.compositor_effects)
			effects.erase(_vt_feedback)
			host.compositor_effects = effects
	_feedback_hosts.clear()
	_feedback_host = null
	_feedback_camera = null

func _release_feedback() -> void:
	_remove_feedback()
	if _vt_feedback == null: return
	_vt_feedback.release()
	_vt_feedback = null
	_stats.erase("surface_cache_feedback")

## Turns every frame: the height cache takes new requests every second one.
var _covering_turn := false

## The surface cache (StrataRenderSettings.surface_cache_enabled): created, configured over the
## terrain bounds, updated for what the screen reads, published and bound to the terrain shader.
func _update_surface_cache(local_camera: Vector3) -> void:
	if not _surface_cache_wanted():
		if _surface_cache != null: _release_surface_cache()
		return
	if _surface_cache == null:
		_surface_cache = _SurfaceCache.new()
		_surface_cache.mark_material_dirty()
	if _height_cache == null:
		_height_cache = _SurfaceCache.new()
		_height_cache.content = _SurfaceCache.Content.HEIGHTS
		_height_cache.mark_material_dirty()
	_height_cache.min_mip = render_settings.surface_cache_height_min_mip
	for cache: _SurfaceCache in [_surface_cache, _height_cache]:
		cache.page_fills_per_frame = render_settings.surface_cache_page_fills_per_frame
		cache.refresh_pages_per_frame = render_settings.surface_cache_refresh_pages_per_frame
		cache.refresh_continuous = Engine.is_editor_hint()
		cache.publish_globals = render_settings.surface_cache_publish_globals
	_height_cache.filter_relief = render_settings.parallax_mode == 3
	_surface_cache.set_material_hooks(_cache_hooks, _cache_hook_parameters)
	var configured := _surface_cache.configure(_render_bounds, render_settings.surface_cache_texels_per_metre, render_settings.surface_cache_page_size, render_settings.surface_cache_pool_pages, render_settings.surface_cache_compression)
	# The same layout: a page key names the same ground in both caches.
	configured = _height_cache.configure(_render_bounds, render_settings.surface_cache_texels_per_metre, render_settings.surface_cache_page_size, render_settings.surface_cache_height_pool_pages, false) and configured
	_surface_cache.set_height_range(_height_min, _height_max)
	_height_cache.set_height_range(_height_min, _height_max)
	var baked_path := surface_cache_baked_path() if render_settings.surface_cache_baked_pages and not surface_cache_baking else ""
	if baked_path != _baked_path:
		_baked_path = baked_path
		_baked_pages = (_SurfaceCachePages.open(baked_path) as _SurfaceCachePages) if not baked_path.is_empty() else null
	_surface_cache.baked_pages = _baked_pages
	_surface_cache.content_revision = str(_runtime_revision)
	_stats.surface_cache = _surface_cache.stats
	_stats.surface_cache_heights = _height_cache.stats
	if not configured:
		# The page table would be too large (stats.surface_cache.status says so): no cache.
		_release_feedback()
		_surface_cache.unpublish()
		_height_cache.unpublish()
		if _shader_material.get_shader_parameter("vt_params") != Vector4.ZERO: _shader_material.set_shader_parameter("vt_params", Vector4.ZERO)
		return
	_ensure_writer_pass()
	_writer_pass.terrain_transform = _source.global_transform
	_writer_pass.texel = _surface_cache.texel
	_writer_pass.measure = _surface_cache.measure_gpu
	_height_writer_pass.terrain_transform = _source.global_transform
	_height_writer_pass.texel = _height_cache.texel
	if render_settings.surface_cache_feedback: _sync_feedback()
	else: _release_feedback()
	var filter: int = render_settings.surface_cache_filter if render_settings.surface_cache_shading else 0
	_surface_cache.lod_bias = render_settings.surface_cache_shading_lod_bias
	var lod_bias := _surface_cache.effective_lod_bias()
	var anisotropy := minf(float(render_settings.surface_cache_anisotropy), 2.0 * _SurfaceCache.BORDER) if filter == 3 else 1.0
	_surface_cache.feedback_active = _vt_feedback != null and _feedback_host != null
	if _surface_cache.feedback_active:
		var layout := _surface_cache.lookup_layout()
		_vt_feedback.set_lookup(_source.global_transform.affine_inverse(), _surface_cache.texel, _surface_cache.page_size, _surface_cache.top_mip, lod_bias, anisotropy, Vector2i(layout.x, layout.y), layout.z, _render_bounds)
		_vt_feedback.set_ground(_height_cache.page_table_texture, _height_cache.height_texture, _height_cache.lookup_layout().w, _SurfaceCache.BORDER, _height_cache.height_decode(), _height_cache.table_first_mip())
		_surface_cache.feedback_keys = _vt_feedback.take_requests()
		_stats.surface_cache_feedback = _vt_feedback.get_stats()
	# Other shaders read the displaced ground, whether or not the terrain takes its relief here.
	var vertex_displacement := displacement_enabled and displacement_refinement_radius > 0.0
	for cache: _SurfaceCache in [_surface_cache, _height_cache]:
		cache.relief_mip = _surface_cache_relief_level() if vertex_displacement else -1
		cache.relief_radius = displacement_refinement_radius * 1.25 + 4.0 if vertex_displacement else 0.0
	_surface_cache.bilinear_readers = filter != 0
	var creases := smooth_shading and crease_angle_degrees < 180.0
	_surface_cache.update(_shader_material, _variant_defines(creases, pixel_sampling), local_camera, _writer_pass)
	_surface_cache.publish(_source.global_transform, local_camera, displacement_refinement_radius if vertex_displacement else 0.0, displacement_strength, render_settings.terrain_specular)
	# Heights for the surface pages the screen asked for: at the pixel footprint where the
	# parallax ray or the displaced mesh reads relief, coarse beyond (cells no finer than half
	# the terrain's height lattice, which is all the base height holds).
	_height_cache.feedback_active = _surface_cache.feedback_active
	if _height_cache.feedback_active:
		var near_radius := render_settings.parallax_radius if render_settings.parallax_mode != 0 else 0.0
		if vertex_displacement: near_radius = maxf(near_radius, _height_cache.relief_radius)
		var lattice := float(_region_spec.get("spacing", 1.0)) if _region_spec is Dictionary else 1.0
		var far_mip := clampi(floori(log(maxf(lattice * 0.5, _height_cache.texel) / _height_cache.texel) / log(2.0)), 0, _height_cache.top_mip)
		# The requested pages change little from one frame to the next: every second frame will do in the game.
		_covering_turn = not _covering_turn
		if _covering_turn or Engine.is_editor_hint():
			_height_cache.set_requests(_height_cache.pages_covering(_surface_cache.requested_pages, local_camera, near_radius, far_mip))
	_height_cache.update(_shader_material, _variant_defines(creases, pixel_sampling), local_camera, _height_writer_pass)
	_height_cache.publish(_source.global_transform, local_camera, 0.0, displacement_strength, render_settings.terrain_specular)
	if _surface_cache_variant:
		var relief_mip := _surface_cache.relief_mip if render_settings.surface_cache_displacement else -1
		# Set on change only: a texture parameter rebuilds the material's uniform set.
		for pair: Array in [["vt_page_table", _surface_cache.page_table_texture], ["vt_albedo", _surface_cache.albedo_texture], ["vt_albedo_linear", _surface_cache.albedo_texture], ["vt_albedo_anisotropic", _surface_cache.albedo_texture], ["vt_normal", _surface_cache.normal_texture], ["vt_normal_linear", _surface_cache.normal_texture], ["vt_normal_anisotropic", _surface_cache.normal_texture], ["vt_height", _height_cache.height_texture], ["vt_height_linear", _height_cache.height_texture], ["vt_height_table", _height_cache.page_table_texture], ["vt_height_layout", Vector4i(_height_cache.lookup_layout().w, _height_cache.table_first_mip(), 0, 0)], ["vt_params", _surface_cache.lookup_params()], ["vt_layout", _surface_cache.lookup_layout()], ["vt_relief_mip", relief_mip], ["surface_cache_filter", filter], ["surface_cache_anisotropy", maxf(anisotropy, 1.0)], ["surface_cache_lod_bias", lod_bias]]:
			if _shader_material.get_shader_parameter(pair[0]) != pair[1]:
				_shader_material.set_shader_parameter(pair[0], pair[1])
		_update_cache_debug_view()
	_stats.surface_writers = _writer_pass.stats.merged({"writers": _writer_pass.registry.entry_count()})

## The cache debug views read each slot's state and age from a small texture, filled per frame
## while a view is on.
func _update_cache_debug_view() -> void:
	var view := int(render_settings.surface_cache_debug_view)
	if _shader_material.get_shader_parameter("surface_cache_debug_view") != view:
		_shader_material.set_shader_parameter("surface_cache_debug_view", view)
	if view < 2:
		if _cache_debug_texture != null:
			_cache_debug_texture = null
			_shader_material.set_shader_parameter("surface_cache_debug_slots", null)
		return
	var image: Image = _surface_cache.debug_slot_image(render_settings.surface_cache_debug_age_seconds)
	if _cache_debug_texture != null and _cache_debug_texture.get_size() == Vector2(image.get_size()):
		_cache_debug_texture.update(image)
	else:
		_cache_debug_texture = ImageTexture.create_from_image(image)
		_shader_material.set_shader_parameter("surface_cache_debug_slots", _cache_debug_texture)

func _release_surface_cache() -> void:
	_release_feedback()
	_release_writer_pass()
	_stats.erase("surface_writers")
	_stats.erase("surface_cache_feedback")
	if _surface_cache == null: return
	# Clear RD texture parameters back to Godot's typed defaults before _surface_cache.release()
	# resets texture_rd_rid on its Texture2DArrayRD/Texture2DRD wrappers (prevents 2DArray/2D
	# mismatch errors and teardown crashes in Godot 4.8).
	if _shader_material != null:
		for param: String in ["vt_page_table", "vt_albedo", "vt_albedo_linear", "vt_albedo_anisotropic",
				"vt_normal", "vt_normal_linear", "vt_normal_anisotropic",
				"vt_height", "vt_height_linear", "vt_height_table"]:
			_shader_material.set_shader_parameter(param, null)
		_shader_material.set_shader_parameter("vt_params", Vector4.ZERO)
	_surface_cache.release()
	_surface_cache = null
	if _height_cache != null:
		_height_cache.release()
		_height_cache = null
	_stats.erase("surface_cache")
	_stats.erase("surface_cache_heights")
	_cache_debug_texture = null

## Where the baked pages of the surface cache's coarse mips are read from
## (StrataRenderSettings.surface_cache_baked_path, or surface_cache_pages.bin beside the
## runtime data). Empty without runtime data.
func surface_cache_baked_path() -> String:
	if render_settings != null and not render_settings.surface_cache_baked_path.is_empty(): return render_settings.surface_cache_baked_path
	if _runtime_data == null or _runtime_data.resource_path.is_empty(): return ""
	return _runtime_data.resource_path.get_base_dir().path_join("surface_cache_pages.bin")

## Opens the baked pages file again (after it was written).
func reload_surface_cache_baked_pages() -> void:
	_baked_path = "?"

## The surface cache of this renderer, or null while it is disabled.
func get_surface_cache() -> RefCounted:
	return _surface_cache

## The cache of base heights and relief that goes with it, or null while it is disabled.
func get_height_cache() -> RefCounted:
	return _height_cache

static func _valid_material(material: StrataMaterial) -> bool:
	return material != null and is_finite(material.uv_scale) and material.uv_scale > 0.0 and is_finite(material.triplanar_sharpness) and material.triplanar_sharpness >= 1.0 and material.triplanar_sharpness <= 64.0 and is_finite(material.displacement_strength) and material.displacement_strength >= 0.0 and is_finite(material.height_blend_contrast) and material.height_blend_contrast >= 0.0 and material.height_blend_contrast <= 16.0 and is_finite(material.height_blend_bias) and material.height_blend_bias >= -0.5 and material.height_blend_bias <= 0.5

func _unwatch_materials() -> void:
	for material in _watched_materials:
		if material.changed.is_connected(_material_changed): material.changed.disconnect(_material_changed)
	_watched_materials.clear()

func _watch_materials() -> void:
	_unwatch_materials()
	for material in _materials:
		if material != null and not _watched_materials.has(material):
			_watched_materials.append(material)
			material.changed.connect(_material_changed)

func _material_changed() -> void:
	if _material_refresh_queued: return
	_material_refresh_queued = true
	_refresh_materials_deferred.call_deferred()

func _refresh_materials_deferred() -> void:
	_material_refresh_queued = false
	if not is_inside_tree() or _shader_material == null: return
	for material in _materials:
		if not _valid_material(material):
			push_warning("Invalid material edit; previous terrain bindings retained.")
			return
	_bind_material_pool()
	if _hook_key_pending != _hook_key_applied:
		if Engine.is_editor_hint(): _schedule_hook_rebuild()
		else: _apply_hook_spec()
	_update_material_settings()
	_stats.material_binding_updates = int(_stats.get("material_binding_updates", 0)) + 1

func _bind_material_pool() -> void:
	var colors: Array[Texture2D] = []
	var normals: Array[Texture2D] = []
	var packed: Array[Texture2D] = []
	var scales := PackedFloat32Array()
	var sharpnesses := PackedFloat32Array()
	var projections := PackedInt32Array()
	var displacements := PackedFloat32Array()
	var contrasts := PackedFloat32Array()
	var biases := PackedFloat32Array()
	var roughness_scales := PackedFloat32Array()
	var roughness_biases := PackedFloat32Array()
	_bound_displacement_multiplier = 1.0
	var default_color := _solid_texture(Color(0.25, 0.35, 0.18, 1.0))
	var default_normal := _solid_texture(Color(0.5, 0.5, 1.0, 1.0))
	var default_ormh := _solid_texture(Color(1.0, 0.85, 0.0, 0.5))
	for index in range(32):
		var source := _materials[index] if index < _materials.size() and _materials[index] != null else StrataMaterial.new()
		colors.append(source.color_texture if source.color_texture != null else default_color)
		normals.append(source.normal_texture if source.normal_texture != null else default_normal)
		packed.append(source.ormh_texture if source.ormh_texture != null else default_ormh)
		scales.append(maxf(0.001, source.uv_scale))
		sharpnesses.append(source.triplanar_sharpness)
		projections.append(clampi(int(source.projection), 1, 3))
		displacements.append(maxf(0.0, source.displacement_strength))
		contrasts.append(source.height_blend_contrast)
		biases.append(source.height_blend_bias)
		roughness_scales.append(float(source.get("roughness_scale")) if "roughness_scale" in source else 1.0)
		roughness_biases.append(float(source.get("roughness_bias")) if "roughness_bias" in source else 0.0)
		_bound_displacement_multiplier = maxf(_bound_displacement_multiplier, displacements[-1])
	# Top layer sets (StrataMaterial.top_*) take free texture slots from the end of the
	# pool, after the materials; top_texture_slots holds slot + 1 per material (0: none,
	# so a not yet bound int array means no top layer).
	var top_slots := PackedInt32Array()
	top_slots.resize(32)
	var top_scales := PackedFloat32Array()
	top_scales.resize(32)
	# Displacement of each material's top set (its own displacement when it has none).
	var top_displacements := displacements.duplicate()
	# Each material's texture bombing mode (StrataMaterial.cell_bombing_mode: 0 off, 1 offsets,
	# 2 offsets and turns).
	var bombing_modes := PackedFloat32Array()
	bombing_modes.resize(32)
	for index in range(mini(_materials.size(), 32)):
		var material := _materials[index]
		var mode: Variant = material.get(&"cell_bombing_mode") if material != null else 0
		bombing_modes[index] = float(mode) if mode != null else 1.0
	var next_free := 31
	for index in range(mini(_materials.size(), 32)):
		var source := _materials[index]
		if source == null or not source.has_top_textures(): continue
		if next_free < _materials.size():
			push_warning("Strata: no free texture slot for the top layer of material %d; it renders without one." % index)
			continue
		colors[next_free] = source.top_color_texture
		normals[next_free] = source.top_normal_texture if source.top_normal_texture != null else default_normal
		packed[next_free] = source.top_ormh_texture if source.top_ormh_texture != null else default_ormh
		top_slots[index] = next_free + 1
		top_scales[index] = maxf(0.001, source.top_uv_scale if source.top_uv_scale > 0.0 else source.uv_scale)
		var top_strength := maxf(0.0, source.top_displacement())
		top_displacements[index] = top_strength
		_bound_displacement_multiplier = maxf(_bound_displacement_multiplier, top_strength)
		next_free -= 1
	_shader_material.set_shader_parameter("top_texture_slots", top_slots)
	_shader_material.set_shader_parameter("top_uv_scales", top_scales)
	_shader_material.set_shader_parameter("color_maps", colors)
	_shader_material.set_shader_parameter("normal_maps", normals)
	_shader_material.set_shader_parameter("ormh_maps", packed)
	_shader_material.set_shader_parameter("uv_scales", scales)
	_shader_material.set_shader_parameter("triplanar_sharpnesses", sharpnesses)
	_shader_material.set_shader_parameter("projection_modes", projections)
	_shader_material.set_shader_parameter("material_displacement", displacements)
	_shader_material.set_shader_parameter("top_material_displacement", top_displacements)
	_shader_material.set_shader_parameter("material_bombing", bombing_modes)
	_shader_material.set_shader_parameter("height_blend_contrasts", contrasts)
	_shader_material.set_shader_parameter("height_blend_biases", biases)
	_shader_material.set_shader_parameter("material_roughness_scales", roughness_scales)
	_shader_material.set_shader_parameter("material_roughness_biases", roughness_biases)
	_bind_writer_materials()
	_stats.material_count = _materials.size()
	_mark_cache_material_dirty()
	_hook_spec_pending = _material_hook_spec()
	_hook_key_pending = "" if _hook_spec_pending.is_empty() else var_to_str(_hook_spec_pending.map(func(entry: Dictionary) -> Array: return [entry.id, entry.code, entry.parameters.map(func(parameter: Dictionary) -> Array: return [parameter.name, parameter.type])]))
	_bind_hook_parameters()

static func _solid_texture(color: Color) -> ImageTexture:
	var image := Image.create(2, 2, false, Image.FORMAT_RGBA8)
	image.fill(color)
	return ImageTexture.create_from_image(image)

func _update_shading_variant() -> void:
	var wants_creases := smooth_shading and crease_angle_degrees < 180.0
	var wants_cache := _surface_cache_wanted()
	var light := _light_code_applied
	var key := ("creases|" if wants_creases else "smooth|") + ("pixel|" if pixel_sampling else "") + ("cache|" if wants_cache else "") + _relief_defines(wants_cache) + ("" if light.is_empty() else "light%x|" % light.hash()) + _hook_key_applied
	if key == _active_shader_key: return
	var target := _surface_shader(wants_creases)
	# Rebinding happens only on explicit variant or custom-code changes, never
	# per frame. Uniforms the target lacks (removed custom parameters) are dropped.
	var target_names := {}
	for uniform in target.get_shader_uniform_list(): target_names[uniform.name] = true
	var parameters := {}
	var dropped: Array[String] = []
	for uniform in _shader_material.shader.get_shader_uniform_list():
		if target_names.has(uniform.name): parameters[uniform.name] = _shader_material.get_shader_parameter(uniform.name)
		elif String(uniform.name).begins_with("strata_material_"): dropped.append(uniform.name)
	_shader_material.shader = target
	for name in parameters: _shader_material.set_shader_parameter(name, parameters[name])
	for name in dropped: _shader_material.set_shader_parameter(name, null)
	_active_crease_variant = wants_creases
	_surface_cache_variant = wants_cache
	_active_shader_key = key
	_bind_hook_parameters()
	# direct_bombing depends on whether this variant has the cache.
	_update_cache_shading_settings()

## The plain shader file, its cached crease variant, or a shader generated for
## the applied custom fragment code and custom light include. Fragment code that
## does not compile is reported per material and left out; if nothing compiles
## the plain shader is used. A light include that does not compile is reported
## and left out, so the terrain keeps Godot's built-in light model.
func _surface_shader(creases: bool) -> Shader:
	_hook_spec_bound = []
	var failed_ids := PackedInt32Array()
	_stats.custom_shader_material_ids = PackedInt32Array()
	_stats.custom_shader_failed_ids = failed_ids
	_stats.custom_light_active = false
	_stats.custom_light_failed = false
	var light := _light_code_applied
	var cache := _surface_cache_wanted()
	var relief := _relief_defines(cache)
	# The light include is first compiled without material hooks, in the variant used then.
	var light_shader: Shader = null
	if not light.is_empty():
		light_shader = _compiled_shader(_with_custom_light(relief + _variant_defines(creases, pixel_sampling, cache) + _plain_shader_code(), light))
		if light_shader == null:
			push_error("custom_light_include does not compile, so the terrain uses Godot's built-in light model. The SHADER ERROR printed above (when this code was first compiled) gives the reason.")
			_stats.custom_light_failed = true
			light = ""
	if not _hook_spec_applied.is_empty():
		var entries := _hook_spec_applied
		var shader := _compiled_shader(relief + _hook_shader_code(entries, creases, pixel_sampling, cache, light))
		if shader == null:
			entries = []
			for entry: Dictionary in _hook_spec_applied:
				if _compiled_shader(relief + _hook_shader_code([entry], creases, pixel_sampling, cache, light)) != null:
					entries.append(entry)
				else:
					failed_ids.append(entry.id)
					push_error("%s: custom_fragment_code does not compile, so this material renders without it. The SHADER ERROR printed above (when this code was first compiled) gives the reason." % entry.label)
			_stats.custom_shader_failed_ids = failed_ids
			if not entries.is_empty():
				shader = _compiled_shader(relief + _hook_shader_code(entries, creases, pixel_sampling, cache, light))
				if shader == null:
					push_error("The custom_fragment_code of materials %s compiles separately but not together; the terrain uses its plain shader." % ", ".join(entries.map(func(entry: Dictionary) -> String: return entry.label)))
		if shader != null:
			_hook_spec_bound = entries
			_stats.custom_shader_material_ids = PackedInt32Array(entries.map(func(entry: Dictionary) -> int: return entry.id))
			_stats.custom_light_active = not light.is_empty()
			return shader
	# The light variant stays in the size-limited _generated_shaders cache, so edits of
	# the include do not accumulate shaders in _variant_shaders.
	if not light.is_empty():
		_stats.custom_light_active = true
		return light_shader
	if not creases and not pixel_sampling and not cache:
		return load(SURFACE_SHADER_PATH)
	var defines := relief + _variant_defines(creases, pixel_sampling, cache)
	if not _variant_shaders.has(defines):
		var variant := Shader.new()
		variant.code = defines + _plain_shader_code()
		_variant_shaders[defines] = variant
	return _variant_shaders[defines]

## The plain shader source with absolute include paths, which a generated shader
## needs because it has no source file of its own. Code inserted afterwards (the
## custom light include) is not rewritten.
static func _plain_shader_code() -> String:
	var base_shader: Shader = load(SURFACE_SHADER_PATH)
	return base_shader.code.replace("\r\n", "\n").replace('#include "', '#include "res://addons/strata/shaders/')

## The current code of StrataRenderSettings.custom_light_include, or "" when there is
## none. Shaders are generated from _light_code_applied, which follows it.
func _custom_light_code() -> String:
	if render_settings == null or render_settings.custom_light_include == null: return ""
	return render_settings.custom_light_include.code.strip_edges()

## [param code] with STRATA_CUSTOM_LIGHT defined and its marker line replaced by
## [param light]; unchanged when [param light] is empty.
static func _with_custom_light(code: String, light: String) -> String:
	if light.is_empty() or code.is_empty(): return code
	var marker := code.find("\n" + _LIGHT_MARKER + "\n")
	if marker < 0:
		push_error("terrain_surface.gdshader has no %s line; custom_light_include is ignored." % _LIGHT_MARKER)
		return code
	code = code.substr(0, marker + 1) + "// StrataRenderSettings.custom_light_include\n" + light + code.substr(marker + 1 + _LIGHT_MARKER.length())
	return "#define STRATA_CUSTOM_LIGHT\n" + code

## Compile-time switches in front of the shader source. Pixel sampling changes
## sampler filter hints, which cannot be toggled by a uniform; the surface cache variant adds
## the cache's relief texture to the vertex shader.
static func _variant_defines(creases: bool, pixel: bool, cache := false) -> String:
	return ("#define STRATA_PIXEL_SAMPLING\n" if pixel else "") + ("#define HEGO_TERRAIN_CREASES\n" if creases else "") + ("#define STRATA_SURFACE_CACHE\n" if cache else "")

func _relief_defines(cache: bool) -> String:
	if not cache or render_settings.parallax_mode != 3: return ""
	var defines := ""
	if render_settings.parallax_sun_shadow_enabled: defines += "#define STRATA_RELIEF_SUN_SHADOW\n"
	if render_settings.parallax_depth_write_enabled: defines += "#define STRATA_RELIEF_DEPTH\n"
	return defines

static func _compiled_shader(code: String) -> Shader:
	if _generated_shaders.has(code): return _generated_shaders[code]
	var shader := Shader.new()
	shader.code = code
	# Godot reports no compile status; a failed spatial shader has no uniforms,
	# while every terrain shader declares many.
	var compiled: Shader = shader if not code.is_empty() and not shader.get_shader_uniform_list().is_empty() else null
	if _generated_shaders.size() >= 32: _generated_shaders.erase(_generated_shaders.keys()[0])
	_generated_shaders[code] = compiled
	return compiled

## The plain shader source with STRATA_MATERIAL_HOOKS defined and its marker
## replaced by one function per material plus constant-ID dispatch, in the
## style of terrain_texture_dispatch.gdshaderinc. A non-empty [param light] is
## inserted as the custom light include (_with_custom_light).
static func _hook_shader_code(entries: Array, creases: bool, pixel := false, cache := false, light := "") -> String:
	var code := _plain_shader_code()
	var marker := code.find("\n" + _HOOK_MARKER + "\n")
	if marker < 0:
		push_error("terrain_surface.gdshader has no %s line; custom fragment code is ignored." % _HOOK_MARKER)
		return ""
	var block := PackedStringArray(['#include "res://addons/strata/shaders/terrain_material_hooks.gdshaderinc"'])
	var has_cases := ""
	var call_cases := ""
	for entry: Dictionary in entries:
		for parameter: Dictionary in entry.parameters:
			block.append("uniform %s %s%s;" % [parameter.glsl, parameter.uniform, " : source_color" if parameter.type == "color" else ""])
		block.append("// custom_fragment_code of material ID %d" % entry.id)
		block.append("void strata_material_%d(inout StrataSurface s, in StrataContext c) {" % entry.id)
		for parameter: Dictionary in entry.parameters:
			block.append("\t%s %s = %s;" % [parameter.glsl, parameter.name, parameter.uniform])
		block.append(entry.code)
		block.append("}")
		has_cases += "\t\tcase %d: return true;\n" % entry.id
		call_cases += "\t\tcase %d: strata_material_%d(s, c); break;\n" % [entry.id, entry.id]
	block.append("bool strata_material_has_hook(int id) {\n\tswitch (id) {\n%s\t}\n\treturn false;\n}" % has_cases)
	block.append("void strata_material_hook(int id, inout StrataSurface s, in StrataContext c) {\n\tswitch (id) {\n%s\t}\n}" % call_cases)
	code = code.substr(0, marker + 1) + "\n".join(block) + code.substr(marker + 1 + _HOOK_MARKER.length())
	return _with_custom_light("#define STRATA_MATERIAL_HOOKS\n" + _variant_defines(creases, pixel, cache) + code, light)

## The custom fragment code of [param entries] for the surface cache fill (GLSL, see
## StrataSurfaceCache.set_material_hooks()): one function per material whose parameters read
## the fill's hook_values[] in the order _cache_hook_values() writes them, and the dispatch.
static func _cache_hook_code(entries: Array) -> String:
	if entries.is_empty(): return ""
	var block := PackedStringArray()
	var has_cases := ""
	var call_cases := ""
	var at := 0
	for entry: Dictionary in entries:
		block.append("// custom_fragment_code of material ID %d" % entry.id)
		block.append("void strata_material_%d(inout StrataSurface s, in StrataContext c) {" % entry.id)
		for parameter: Dictionary in entry.parameters:
			var name: String = parameter.name
			match String(parameter.type):
				"float": block.append("\tfloat %s = hook_values[%d];" % [name, at]); at += 1
				"int": block.append("\tint %s = int(hook_values[%d]);" % [name, at]); at += 1
				"bool": block.append("\tbool %s = hook_values[%d] > 0.5;" % [name, at]); at += 1
				"vec2": block.append("\tvec2 %s = vec2(hook_values[%d], hook_values[%d]);" % [name, at, at + 1]); at += 2
				"vec3": block.append("\tvec3 %s = vec3(hook_values[%d], hook_values[%d], hook_values[%d]);" % [name, at, at + 1, at + 2]); at += 3
				_: block.append("\tvec4 %s = vec4(hook_values[%d], hook_values[%d], hook_values[%d], hook_values[%d]);" % [name, at, at + 1, at + 2, at + 3]); at += 4
		block.append(entry.code)
		block.append("}")
		has_cases += "\t\tcase %d: return true;\n" % entry.id
		call_cases += "\t\tcase %d: strata_material_%d(s, c); break;\n" % [entry.id, entry.id]
	if at > _SurfaceCache.HOOK_VALUES:
		push_warning("Strata: the materials' custom fragment parameters take %d values, more than the %d the surface cache holds; the cache holds the materials without their custom code." % [at, _SurfaceCache.HOOK_VALUES])
		return ""
	block.append("bool strata_material_has_hook(int id) {\n\tswitch (id) {\n%s\t}\n\treturn false;\n}" % has_cases)
	block.append("void strata_material_hook(int id, inout StrataSurface s, in StrataContext c) {\n\tswitch (id) {\n%s\t}\n}" % call_cases)
	return "\n".join(block)

## The parameter values of [param entries] for _cache_hook_code(), colours in linear space (as
## the terrain shader's source_color uniforms deliver them).
func _cache_hook_values(entries: Array) -> PackedFloat32Array:
	var values := PackedFloat32Array()
	for entry: Dictionary in entries:
		var id: int = entry.id
		var source: Dictionary = _materials[id].custom_fragment_parameters if id < _materials.size() and _materials[id] != null else {}
		for parameter: Dictionary in entry.parameters:
			var value: Variant = source.get(parameter.key)
			if value == null or _hook_parameter_type(value) != parameter.type: value = null
			match String(parameter.type):
				"float", "int": values.append(float(value) if value != null else 0.0)
				"bool": values.append(1.0 if value == true else 0.0)
				"vec2":
					var v: Vector2 = value if value != null else Vector2.ZERO
					values.append_array([v.x, v.y])
				"vec3":
					var v: Vector3 = value if value != null else Vector3.ZERO
					values.append_array([v.x, v.y, v.z])
				"vec4":
					var v: Vector4 = value if value != null else Vector4.ZERO
					values.append_array([v.x, v.y, v.z, v.w])
				_:
					var c: Color = (value as Color).srgb_to_linear() if value != null else Color(0, 0, 0, 0)
					values.append_array([c.r, c.g, c.b, c.a])
	return values

## The custom fragment code of the current materials, by material ID. Invalid
## parameter entries are reported and left out.
func _material_hook_spec() -> Array:
	var spec := []
	for id in range(_materials.size()):
		var material := _materials[id]
		if material == null or material.custom_fragment_code.strip_edges().is_empty(): continue
		var label := "%s (material ID %d)" % [material.resource_path if not material.resource_path.is_empty() else "Unsaved StrataMaterial", id]
		var keys := material.custom_fragment_parameters.keys()
		keys.sort_custom(func(a: Variant, b: Variant) -> bool: return str(a) < str(b))
		var parameters := []
		var seen := {}
		for key: Variant in keys:
			var name := str(key)
			var type := _hook_parameter_type(material.custom_fragment_parameters[key])
			if type.is_empty() or not _valid_hook_parameter_name(name) or seen.has(name):
				push_warning("%s: custom fragment parameter \"%s\" is ignored. Names are unique snake_case GLSL identifiers other than s, c, keywords and strata_*; values are float, int, bool, Vector2, Vector3, Vector4 or Color." % [label, name])
				continue
			seen[name] = true
			# The material ID prefix keeps every name distinct from the plain
			# shader's uniforms (none start with strata_) and from other materials.
			parameters.append({"name": name, "key": key, "type": type, "glsl": "vec4" if type == "color" else type, "uniform": "strata_material_%d_%s" % [id, name]})
		spec.append({"id": id, "code": material.custom_fragment_code, "parameters": parameters, "label": label})
	return spec

static func _hook_parameter_type(value: Variant) -> String:
	match typeof(value):
		TYPE_BOOL: return "bool"
		TYPE_INT: return "int"
		TYPE_FLOAT: return "float"
		TYPE_VECTOR2: return "vec2"
		TYPE_VECTOR3: return "vec3"
		TYPE_VECTOR4: return "vec4"
		TYPE_COLOR: return "color"
	return ""

static func _valid_hook_parameter_name(name: String) -> bool:
	if _hook_name_pattern == null:
		_hook_name_pattern = RegEx.create_from_string("^[a-z][a-z0-9_]*$")
	return _hook_name_pattern.search(name) != null and not name.begins_with("strata_") and not name.begins_with("gl_") and not _RESERVED_HOOK_NAMES.has(name)

func _apply_hook_spec() -> void:
	_hook_spec_applied = _hook_spec_pending
	_hook_key_applied = _hook_key_pending

func _schedule_hook_rebuild() -> void:
	_hook_rebuild_serial += 1
	if is_inside_tree():
		get_tree().create_timer(_HOOK_REBUILD_DELAY).timeout.connect(_rebuild_hooks_after_edit.bind(_hook_rebuild_serial))

func _rebuild_hooks_after_edit(serial: int) -> void:
	if serial != _hook_rebuild_serial or _shader_material == null: return
	_apply_hook_spec()
	_update_material_settings()

## Regenerates the shader for an edited custom light include: in the editor after
## _HOOK_REBUILD_DELAY without further edits, otherwise (or outside the tree, where
## no timer can run) at once.
func _schedule_light_rebuild() -> void:
	_light_rebuild_serial += 1
	if Engine.is_editor_hint() and is_inside_tree():
		get_tree().create_timer(_HOOK_REBUILD_DELAY).timeout.connect(_rebuild_light_after_edit.bind(_light_rebuild_serial))
	else:
		_rebuild_light_after_edit(_light_rebuild_serial)

func _rebuild_light_after_edit(serial: int) -> void:
	if serial != _light_rebuild_serial or _shader_material == null: return
	_light_code_applied = _custom_light_code()
	_update_shading_variant()

## Uploads custom parameter values for the code compiled into the current
## shader. A value whose type changed waits for the regenerated shader.
func _bind_hook_parameters() -> void:
	if _shader_material == null: return
	for entry: Dictionary in _hook_spec_bound:
		var id: int = entry.id
		if id >= _materials.size() or _materials[id] == null: continue
		var values := _materials[id].custom_fragment_parameters
		for parameter: Dictionary in entry.parameters:
			var value: Variant = values.get(parameter.key)
			if value != null and _hook_parameter_type(value) == parameter.type:
				_shader_material.set_shader_parameter(parameter.uniform, value)
	# The surface cache evaluates the same code in its fill.
	_cache_hooks = _cache_hook_code(_hook_spec_bound)
	_cache_hook_parameters = _cache_hook_values(_hook_spec_bound) if not _cache_hooks.is_empty() else PackedFloat32Array()

func _update_material_settings() -> void:
	if _shader_material == null:
		return
	_update_shading_variant()
	_shader_material.set_shader_parameter("smooth_shading", smooth_shading)
	_shader_material.set_shader_parameter("crease_cosine", cos(deg_to_rad(crease_angle_degrees)))
	_shader_material.set_shader_parameter("debug_shading_normals", debug_shading_normals)
	_shader_material.set_shader_parameter("height_blend_enabled", height_blend_enabled)
	_shader_material.set_shader_parameter("terrain_tint_strength", render_settings.terrain_tint_strength if render_settings != null else 1.0)
	_shader_material.set_shader_parameter("terrain_ao_strength", render_settings.terrain_ao_strength if render_settings != null else 1.0)
	_shader_material.set_shader_parameter("terrain_specular", render_settings.terrain_specular if render_settings != null else 0.5)
	_shader_material.set_shader_parameter("surface_wetness", surface_wetness)
	_shader_material.set_shader_parameter("distance_uv_enabled", distance_uv_enabled)
	_shader_material.set_shader_parameter("far_uv_factor", far_uv_factor)
	_shader_material.set_shader_parameter("cell_bombing", render_settings.cell_bombing if render_settings != null else false)
	_shader_material.set_shader_parameter("cell_bombing_size", render_settings.cell_bombing_size if render_settings != null else 1.0)
	_shader_material.set_shader_parameter("uv_near_distance", uv_near_distance)
	_shader_material.set_shader_parameter("uv_far_distance", maxf(uv_far_distance, uv_near_distance + 0.01))
	_shader_material.set_shader_parameter("displacement_enabled", displacement_enabled and displacement_refinement_radius > 0.0)
	_shader_material.set_shader_parameter("displacement_radius", maxf(displacement_refinement_radius, 0.0001))
	_shader_material.set_shader_parameter("displacement_strength", maxf(displacement_strength, 0.0))
	_shader_material.set_shader_parameter("debug_lod", debug_lod)
	_shader_material.set_shader_parameter("debug_discarded", debug_discarded)
	_update_parallax_settings()
	_update_cache_shading_settings()
	_mark_cache_material_dirty()
	_apply_ao_overlay()
	for patch in _patches.values():
		_update_patch_bounds(patch)

func _update_parallax_settings() -> void:
	if _shader_material == null or render_settings == null: return
	_parallax_sun = null
	if render_settings.parallax_sun_shadow_enabled and is_instance_valid(_source) and not render_settings.parallax_sun_path.is_empty():
		_parallax_sun = _source.get_node_or_null(render_settings.parallax_sun_path) as DirectionalLight3D
	_shader_material.set_shader_parameter("parallax_mode", render_settings.parallax_mode)
	_shader_material.set_shader_parameter("parallax_radius", maxf(render_settings.parallax_radius, 0.0001))
	_shader_material.set_shader_parameter("parallax_depth", render_settings.parallax_depth)
	_shader_material.set_shader_parameter("parallax_strength", render_settings.parallax_strength)
	_shader_material.set_shader_parameter("parallax_min_level", render_settings.parallax_min_level)
	_shader_material.set_shader_parameter("parallax_steps", render_settings.parallax_steps)
	_shader_material.set_shader_parameter("parallax_wall_shade", render_settings.parallax_wall_shade)
	_shader_material.set_shader_parameter("parallax_debug", render_settings.parallax_debug)

## Shading from the cache (prototype) reads only fragment shader uniforms.
func _update_cache_shading_settings() -> void:
	if _shader_material == null or render_settings == null: return
	_shader_material.set_shader_parameter("surface_cache_shading", render_settings.get(&"surface_cache_shading") == true)
	var lod_bias: Variant = render_settings.get(&"surface_cache_shading_lod_bias")
	_shader_material.set_shader_parameter("surface_cache_bake_lod_bias", float(lod_bias) if lod_bias != null else -1.0)
	var eye_height: Variant = render_settings.get(&"surface_cache_shading_eye_height")
	_shader_material.set_shader_parameter("surface_cache_shading_eye_height", float(eye_height) if eye_height != null else 1.7)
	var cache_shades: bool = _surface_cache_variant and render_settings.get(&"surface_cache_shading") == true
	_shader_material.set_shader_parameter("direct_bombing", not cache_shades or render_settings.get(&"cell_bombing_outside_cache") == true)

func refresh_heightfield() -> bool:
	if not is_instance_valid(_source) or _shader_material == null:
		return false
	if not _compiled_input.is_empty():
		return set_compiled_field(_compiled_input)
	var started := Time.get_ticks_usec()
	var bounds := _bounds_for_source()
	var dimensions := _height_dimensions(bounds, _height_spacing)
	if dimensions.x > 2049 or dimensions.y > 2049:
		push_warning("Large terrain fields must use configure_compiled_field() with the native compiler; GDScript fallback is capped at 2049 per axis.")
		return false
	if dimensions == Vector2i.ZERO or not _validate_lod_parameters(bounds):
		return false
	var camera_position := _source.to_local(_camera.global_position) if is_instance_valid(_camera) else Vector3.ZERO
	var image := Image.create(dimensions.x, dimensions.y, false, Image.FORMAT_RF)
	var minimum := INF
	var maximum := -INF
	for z in range(dimensions.y):
		for x in range(dimensions.x):
			var point := bounds.position + bounds.size * Vector2(float(x) / (dimensions.x - 1), float(z) / (dimensions.y - 1))
			var height := (_source as StrataTerrain3D).sample_height(point)
			# RF and Color store float32, while composition returns a float64.
			var stored_height := float(Color(height, 0.0, 0.0, 1.0).r)
			if not is_finite(stored_height):
				push_warning("Invalid source height; previous heightfield and patch set retained.")
				return false
			minimum = minf(minimum, stored_height)
			maximum = maxf(maximum, stored_height)
			image.set_pixel(x, z, Color(stored_height, 0.0, 0.0, 1.0))
	_drop_lod_update()
	var plan := _select_patch_plan(bounds, Vector2(camera_position.x, camera_position.z), Vector2(minimum, maximum))
	if plan.is_empty() or not _prepare_patch_meshes(plan): return false
	if not _install_height_image(image, bounds, _compiled_input): return false
	_shader_material.set_shader_parameter("camera_position", camera_position)
	_apply_patch_plan(plan, true)
	_stats.height_refresh_cpu_ms = (Time.get_ticks_usec() - started) / 1000.0
	return true

## Transitional adapter: binds a whole-terrain RF image by slicing it into regions. The
## image is kept as the CPU reference of the adapters (update_compiled_region, tests).
func set_compiled_field(compiled: Dictionary) -> bool:
	if _shader_material == null or not is_instance_valid(_source): return false
	var started := Time.get_ticks_usec()
	var image: Image = compiled.get("image")
	var bounds: Rect2 = compiled.get("bounds", Rect2())
	var minimum := float(compiled.get("min", NAN))
	var maximum := float(compiled.get("max", NAN))
	if not compiled.get("ok", false) or image == null or image.get_format() != Image.FORMAT_RF or image.get_width() < 2 or image.get_height() < 2 or image.get_width() > 4097 or image.get_height() > 4097 or bounds != _bounds_for_source() or not is_finite(minimum) or not is_finite(maximum) or maximum < minimum:
		push_warning("Invalid compiled RF terrain contract; previous renderer field retained.")
		return false
	var validation: Dictionary = StrataLayerData.validate_dense(image)
	if not validation.get("ok", false): return false
	minimum = float(validation.min); maximum = float(validation.max)
	_drop_lod_update()
	var camera_position := _source.to_local(_camera.global_position) if is_instance_valid(_camera) else Vector3.ZERO
	var plan := _select_patch_plan(bounds, Vector2(camera_position.x, camera_position.z), Vector2(minimum, maximum))
	if plan.is_empty() or not _prepare_patch_meshes(plan): return false
	if not _install_height_image(image, bounds, compiled): return false
	_shader_material.set_shader_parameter("camera_position", camera_position)
	_apply_patch_plan(plan, true)
	_stats.height_refresh_cpu_ms = (Time.get_ticks_usec() - started) / 1000.0
	return true

## Swaps in a whole-terrain height image: restores the previous image, bounds and input when
## the region build fails, so a rejected field changes nothing.
func _install_height_image(image: Image, bounds: Rect2, compiled: Dictionary) -> bool:
	_invalidate_surface_cache()
	var previous_image := _height_image
	var previous_bounds := _render_bounds
	var previous_input := _compiled_input
	_height_image = image
	_render_bounds = bounds
	_compiled_input = compiled
	if not _sync_regions(["height"]):
		_height_image = previous_image
		_render_bounds = previous_bounds
		_compiled_input = previous_input
		return false
	_shader_material.set_shader_parameter("field_origin", bounds.position)
	_shader_material.set_shader_parameter("field_size", bounds.size)
	return true

## A brush can compile only its affected rectangle. The RF CPU image is patched natively and
## only the regions the rectangle touches (their aprons included) are uploaded, layer by layer.
func update_compiled_region(compiled: Dictionary) -> bool:
	_invalidate_surface_cache()
	if _height_image == null or not compiled.get("ok", false) or _region_spec.is_empty(): return false
	var patch: Image = compiled.get("image")
	if patch == null or patch.get_format() != Image.FORMAT_RF: return false
	var bounds: Rect2 = compiled.get("bounds", Rect2())
	var step := _render_bounds.size / Vector2(_height_image.get_size() - Vector2i.ONE)
	var offset := (bounds.position - _render_bounds.position) / step
	var destination := Vector2i(roundi(offset.x), roundi(offset.y))
	if not offset.is_equal_approx(Vector2(destination)) or destination.x < 0 or destination.y < 0 or destination.x + patch.get_width() > _height_image.get_width() or destination.y + patch.get_height() > _height_image.get_height(): return false
	var expected := Vector2(patch.get_size() - Vector2i.ONE) * step
	if not bounds.size.is_equal_approx(expected): return false
	var validation: Dictionary = StrataLayerData.validate_dense(patch)
	if not validation.get("ok", false): return false
	var height_description: Dictionary = _region_spec.maps.get(StrataRegions.MAP_HEIGHT, {})
	var scale := int(height_description.get("scale", 1))
	if scale != 1: return _sync_regions_after_height_patch(patch, destination)
	if not _blit_lattice_patch(StrataRegions.MAP_HEIGHT, patch, destination): return false
	var was_active := _refinement_zone_active()
	_height_image.blit_rect(patch, Rect2i(Vector2i.ZERO, patch.get_size()), destination)
	_after_height_change(was_active)
	return true

func _sync_regions_after_height_patch(patch: Image, destination: Vector2i) -> bool:
	var was_active := _refinement_zone_active()
	_height_image.blit_rect(patch, Rect2i(Vector2i.ZERO, patch.get_size()), destination)
	if not _sync_regions(["height"]): return false
	_after_height_change(was_active)
	return true

func _after_height_change(was_active: bool) -> void:
	_refresh_height_extrema()
	if not _compiled_input.is_empty(): _compiled_input.min = _height_min; _compiled_input.max = _height_max
	if was_active != _refinement_zone_active(): _invalidate_geometry_lod()
	for instance in _patches.values(): _update_patch_bounds(instance)

func set_ownership_overlay(layer: StrataLayer, channel: StringName = &"height", enabled: bool = true) -> bool:
	if _shader_material == null: return false
	_shader_material.set_shader_parameter("show_ownership", enabled)
	if not enabled: return true
	var snapshot := StrataProcedural.create_snapshot(layer, "raw", {"channels": PackedStringArray([String(channel)]), "max_samples": 40 * 1024 * 1024, "compact_empty": true})
	if not snapshot.get("ok", false):
		_shader_material.set_shader_parameter("show_ownership", false)
		return false
	var value: Dictionary = snapshot.fields[0]
	var mask: Image = snapshot.fields[1].image
	# Zero padding reproduces ownership-weighted bilinear edge support.
	var padded := Image.create(mask.get_width() + 2, mask.get_height() + 2, false, Image.FORMAT_RF)
	padded.blit_rect(mask, Rect2i(Vector2i.ZERO, mask.get_size()), Vector2i.ONE)
	_ownership_texture = ImageTexture.create_from_image(padded)
	var origin: Vector3 = value.sample_origin - value.sample_step_x - value.sample_step_y
	_shader_material.set_shader_parameter("ownership_field", _ownership_texture)
	_shader_material.set_shader_parameter("ownership_origin", Vector2(origin.x, origin.z))
	_shader_material.set_shader_parameter("ownership_step_x", Vector2(value.sample_step_x.x, value.sample_step_x.z))
	_shader_material.set_shader_parameter("ownership_step_y", Vector2(value.sample_step_y.x, value.sample_step_y.z))
	return true

## Transitional adapter: an independent endpoint-aligned terrain-local XZ image. It is
## resampled onto the region macro lattice (a straight copy when it already matches), so
## the shader addresses it through the regions like every other map.
func set_macro_map(image: Image, bounds: Rect2) -> bool:
	_invalidate_surface_cache()
	if _shader_material == null: return false
	if image == null:
		_macro_image = null
		_shader_material.set_shader_parameter("has_terrain_macro_map", false)
		return true
	if image.get_format() != Image.FORMAT_RGBAH or image.get_width() < 2 or image.get_height() < 2 or image.get_width() > 4097 or image.get_height() > 4097 or not bounds.position.is_finite() or not bounds.size.is_finite() or bounds.size.x <= 0.0 or bounds.size.y <= 0.0: return false
	var previous_image := _macro_image
	var previous_bounds := _macro_bounds
	_macro_image = image
	_macro_bounds = bounds
	if not _sync_regions(["macro"]):
		_macro_image = previous_image
		_macro_bounds = previous_bounds
		return false
	_bind_region_flags()
	return true

## Optional world-space AO overlay, off by default and not saved (a game script sets it at
## run time). World XZ is split into tiles of [param tile_size] metres from [param origin];
## [param table] has one texel per tile holding the tile's layer of
## [param layers] + 1 as an R8 value (0: no map, the overlay is 1 there). A layer is a
## single-channel occlusion map over its tile (1 = unoccluded, texel centres at
## (i + 0.5) / width), sampled with linear filtering and mipmaps. The terrain's AO is
## multiplied by mix(1, overlay, ao_strength) and its albedo by mix(1, overlay,
## albedo_strength), and its roughness moves towards 1 by (1 - overlay) * roughness_strength;
## the overlay fades to 1 between fade_start and fade_end metres from the camera.
## [param settings]: ao_strength (default 1), albedo_strength (0), roughness_strength (0),
## fade_start (40), fade_end (60), mip_scale (1: the overlay's texture gradients are multiplied
## by it, so 2, 4 or 8 sample one, two or three mip levels coarser, to judge a lower bake
## resolution without rebaking). [param layers] is any 2D-array TextureLayered: a
## Texture2DArray, or a Texture2DArrayRD filled on the GPU. Update the textures in place
## (Texture2DArray.update_layer, ImageTexture.update) to stream tiles; call again only to
## replace them or change the settings. Returns false, leaving the overlay off, for invalid
## arguments.
func set_ao_overlay(layers: TextureLayered, table: Texture2D, origin: Vector2, tile_size: Vector2, settings := {}) -> bool:
	var fade_start := float(settings.get("fade_start", 40.0))
	var fade_end := float(settings.get("fade_end", 60.0))
	if layers == null or layers.get_layered_type() != TextureLayered.LAYERED_TYPE_2D_ARRAY or table == null or not origin.is_finite() or not tile_size.is_finite() or tile_size.x <= 0.0 or tile_size.y <= 0.0 or not is_finite(fade_start) or not is_finite(fade_end):
		push_warning("Invalid AO overlay; the overlay is off.")
		clear_ao_overlay()
		return false
	_ao_overlay = {"layers": layers, "table": table, "origin": origin, "tile_size": tile_size,
		"ao_strength": clampf(float(settings.get("ao_strength", 1.0)), 0.0, 1.0),
		"albedo_strength": clampf(float(settings.get("albedo_strength", 0.0)), 0.0, 1.0),
		"roughness_strength": clampf(float(settings.get("roughness_strength", 0.0)), 0.0, 1.0),
		"fade_start": maxf(fade_start, 0.0), "fade_end": maxf(fade_end, maxf(fade_start, 0.0) + 0.01),
		"mip_scale": maxf(float(settings.get("mip_scale", 1.0)), 1.0)}
	_apply_ao_overlay()
	return true

func clear_ao_overlay() -> void:
	_ao_overlay = {}
	_apply_ao_overlay()

## The overlay set with set_ao_overlay() (its textures and settings), empty when off.
func get_ao_overlay() -> Dictionary:
	return _ao_overlay.duplicate()

func _apply_ao_overlay() -> void:
	if _shader_material == null: return
	var enabled := not _ao_overlay.is_empty()
	_shader_material.set_shader_parameter("ao_overlay_enabled", enabled)
	_shader_material.set_shader_parameter("ao_overlay_layers", _ao_overlay.get("layers"))
	_shader_material.set_shader_parameter("ao_overlay_table", _ao_overlay.get("table"))
	if not enabled: return
	_shader_material.set_shader_parameter("ao_overlay_origin", _ao_overlay.origin)
	_shader_material.set_shader_parameter("ao_overlay_tile_size", _ao_overlay.tile_size)
	_shader_material.set_shader_parameter("ao_overlay_ao_strength", _ao_overlay.ao_strength)
	_shader_material.set_shader_parameter("ao_overlay_albedo_strength", _ao_overlay.albedo_strength)
	_shader_material.set_shader_parameter("ao_overlay_roughness_strength", _ao_overlay.roughness_strength)
	_shader_material.set_shader_parameter("ao_overlay_fade_start", _ao_overlay.fade_start)
	_shader_material.set_shader_parameter("ao_overlay_fade_end", _ao_overlay.fade_end)
	_shader_material.set_shader_parameter("ao_overlay_mip_scale", _ao_overlay.get("mip_scale", 1.0))

func set_channel_preview(image: Image, bounds: Rect2, enabled: bool) -> bool:
	if _shader_material == null: return false
	if enabled:
		if image == null or image.get_format() != Image.FORMAT_RF: return false
		_channel_preview_texture = ImageTexture.create_from_image(image)
		_shader_material.set_shader_parameter("channel_preview_field", _channel_preview_texture)
		_shader_material.set_shader_parameter("channel_preview_origin", bounds.position)
		_shader_material.set_shader_parameter("channel_preview_size", bounds.size)
	_shader_material.set_shader_parameter("show_channel_preview", enabled)
	return true

## Transitional adapter: one L8 texel per cell of the height lattice.
func set_hole_image(image: Image) -> bool:
	_invalidate_surface_cache()
	if _shader_material == null: return false
	if image == null:
		_hole_image = null
		_bind_region_flags()
		return true
	if _height_image == null or image.get_format() != Image.FORMAT_L8 or image.get_size() != _height_image.get_size() - Vector2i.ONE: return false
	var previous := _hole_image
	_hole_image = image
	if not _sync_regions(["holes"]):
		_hole_image = previous
		return false
	_bind_region_flags()
	return true

func sample_render_height(position: Vector2) -> float:
	if _region_spec.is_empty() or position.x < _render_bounds.position.x or position.y < _render_bounds.position.y or position.x > _render_bounds.end.x or position.y > _render_bounds.end.y: return 0.0
	var description: Dictionary = _region_spec.maps[StrataRegions.MAP_HEIGHT]
	var step := StrataRegions.texel_step(_region_spec, description, 0)
	var lattice_max := _lattice_max(StrataRegions.MAP_HEIGHT)
	var grid := ((position - _render_bounds.position) / step).clamp(Vector2.ZERO, Vector2(lattice_max))
	var first := Vector2i(floor(grid.x), floor(grid.y))
	var last := (first + Vector2i.ONE).min(lattice_max)
	var fraction := grid - Vector2(first)
	if _triangle_height_sampling:
		var a := _lattice_height(first)
		var b := _lattice_height(Vector2i(last.x, first.y))
		var c := _lattice_height(Vector2i(first.x, last.y))
		var d := _lattice_height(last)
		return a + (b - a) * fraction.x + (c - a) * fraction.y if fraction.x + fraction.y <= 1.0 else d + (c - d) * (1.0 - fraction.x) + (b - d) * (1.0 - fraction.y)
	return lerpf(lerpf(_lattice_height(first), _lattice_height(Vector2i(last.x, first.y)), fraction.x), lerpf(_lattice_height(Vector2i(first.x, last.y)), _lattice_height(last), fraction.x), fraction.y)

func raycast_heightfield(origin: Vector3, direction: Vector3, max_distance: float = 8000.0) -> Dictionary:
	if _region_spec.is_empty() or not is_instance_valid(_source): return {}
	var local_origin := _source.to_local(origin)
	var local_direction := (_source.global_basis.inverse() * direction).normalized()
	var box := AABB(Vector3(_render_bounds.position.x, _height_min - 1.0, _render_bounds.position.y), Vector3(_render_bounds.size.x, _height_max - _height_min + 2.0, _render_bounds.size.y))
	var entry: Variant = box.intersects_ray(local_origin, local_direction)
	if entry == null: return {}
	var distance := maxf(0.0, local_origin.distance_to(entry) - 2.0)
	var previous := distance
	for iteration in range(4096):
		var point := local_origin + local_direction * distance
		var xz := Vector2(point.x, point.z)
		if distance > max_distance: break
		if _render_bounds.has_point(xz) and point.y <= sample_render_height(xz):
			var low := previous; var high := distance
			for refine in range(16):
				var middle := (low + high) * 0.5
				var probe := local_origin + local_direction * middle
				if probe.y > sample_render_height(Vector2(probe.x, probe.z)): low = middle
				else: high = middle
			var hit := local_origin + local_direction * high
			if _holes_enabled and _cell_is_hole(Vector2(hit.x, hit.z)): return {}
			return {"position": _source.to_global(hit), "local_position": Vector2(hit.x, hit.z), "distance": high}
		previous = distance
		distance += 2.0
	return {}

static func _height_dimensions(bounds: Rect2, spacing: float) -> Vector2i:
	if not bounds.size.is_finite() or not is_finite(spacing) or spacing <= 0.0 or bounds.size.x <= 0.0 or bounds.size.y <= 0.0 or bounds.size.x / spacing > 4096.0 or bounds.size.y / spacing > 4096.0:
		push_warning("Prototype height texture requires finite positive bounds/spacing and at most 4097 samples per axis; previous field retained.")
		return Vector2i.ZERO
	return Vector2i(ceili(bounds.size.x / spacing) + 1, ceili(bounds.size.y / spacing) + 1)

## IDs: RGBA8, one byte per categorical ID 0..31. Weights: RGBAF/RGBAH.
## Transitional adapter: the lattice covers the complete source bounds including both
## endpoints. When its step is the region spacing times a power of two it becomes a region
## map of that scale (a straight slice); otherwise it is resampled, see [method _adapter_plan].
func set_control_maps(ids: Image, weights: Image) -> bool:
	_invalidate_surface_cache()
	var previous_ids := _control_ids
	var previous_weights := _control_weights
	if not _store_control_maps(ids, weights): return false
	if not _sync_regions(["material_ids", "material_weights"]):
		_control_ids = previous_ids
		_control_weights = previous_weights
		return false
	_update_discarded_diagnostic()
	return true

func _store_control_maps(ids: Image, weights: Image) -> bool:
	if ids == null or weights == null or ids.get_size() != weights.get_size() or ids.get_width() < 2 or ids.get_height() < 2 or ids.get_width() > 1025 or ids.get_height() > 1025:
		push_warning("Control maps need matching 2..1025 dimensions; previous maps retained.")
		return false
	var prepared := _prepare_control_weights(ids, weights, _materials.size() if not _materials.is_empty() else 32)
	if prepared == null:
		return false
	_control_ids = ids.duplicate()
	_control_ids.convert(Image.FORMAT_RGBA8)
	_control_weights = prepared
	return true

## Replaces the texel rectangle at [param origin] of the maps [method set_control_maps]
## accepted with [param ids]/[param weights], a region of complete maps in the same
## formats. Only the region is validated and normalized, as set_control_maps does for every
## texel, so a brush dab costs its rectangle rather than the whole lattice. Only the region
## layers it touches are updated. False (previous maps retained) for an invalid or
## out-of-range region.
func update_control_region(ids: Image, weights: Image, origin: Vector2i) -> bool:
	_invalidate_surface_cache()
	if _control_ids == null or _control_weights == null: return false
	if ids == null or weights == null or ids.get_size() != weights.get_size() or ids.get_width() < 1 or ids.get_height() < 1: return false
	if origin.x < 0 or origin.y < 0 or origin.x + ids.get_width() > _control_ids.get_width() or origin.y + ids.get_height() > _control_ids.get_height(): return false
	var region_weights := _prepare_control_weights(ids, weights, _materials.size() if not _materials.is_empty() else 32)
	if region_weights == null:
		return false
	var region_ids := ids.duplicate()
	region_ids.convert(Image.FORMAT_RGBA8)
	# Before the first region build (an unconfigured renderer) only the images exist.
	if not _region_spec.get("maps", {}).has(StrataRegions.MAP_MATERIAL_IDS):
		_control_ids.blit_rect(region_ids, Rect2i(Vector2i.ZERO, ids.get_size()), origin)
		_control_weights.blit_rect(region_weights, Rect2i(Vector2i.ZERO, ids.get_size()), origin)
		return true
	# The adapter lattice of the stored images may differ from the region lattice (resampled
	# controls); those fall back to a whole-map refresh.
	if _controls_resampled:
		_control_ids.blit_rect(region_ids, Rect2i(Vector2i.ZERO, ids.get_size()), origin)
		_control_weights.blit_rect(region_weights, Rect2i(Vector2i.ZERO, ids.get_size()), origin)
		return _sync_regions(["material_ids", "material_weights"])
	if not _blit_lattice_patch(StrataRegions.MAP_MATERIAL_IDS, region_ids, origin): return false
	_blit_lattice_patch(StrataRegions.MAP_MATERIAL_WEIGHTS, region_weights, origin)
	_control_ids.blit_rect(region_ids, Rect2i(Vector2i.ZERO, ids.get_size()), origin)
	_control_weights.blit_rect(region_weights, Rect2i(Vector2i.ZERO, ids.get_size()), origin)
	return true

## Validates a control-map pair and returns its weights as RGBAF with every texel that has a
## positive sum divided by that sum (zero-sum texels untouched), or null after a warning.
## Normalization runs in double precision so finite large inputs cannot overflow the shader's
## float sum; the shader repeats it after gathering. The native StrataLayerData.prepare_control_maps
## does this in one pass; builds without it use the equivalent per-texel GDScript below.
static func _prepare_control_weights(ids: Image, weights: Image, material_count: int) -> Image:
	if ClassDB.class_has_method(&"StrataLayerData", &"prepare_control_maps"):
		var result: Dictionary = ClassDB.class_call_static(&"StrataLayerData", &"prepare_control_maps", ids, weights, material_count)
		if not result.get("ok", false):
			push_warning(String(result.get("message", "Control maps rejected; previous maps retained.")))
			return null
		return result.weights
	return _prepare_control_weights_script(ids, weights, material_count)

static func _prepare_control_weights_script(ids: Image, weights: Image, material_count: int) -> Image:
	if not _validate_control_images(ids, weights, material_count):
		return null
	var result: Image = weights.duplicate()
	result.convert(Image.FORMAT_RGBAF)
	for z in range(result.get_height()):
		for x in range(result.get_width()):
			var value := result.get_pixel(x, z)
			var total := float(value.r) + float(value.g) + float(value.b) + float(value.a)
			if total > 0.0:
				result.set_pixel(x, z, Color(value.r / total, value.g / total, value.b / total, value.a / total))
	return result

static func _validate_control_images(ids: Image, weights: Image, material_count: int) -> bool:
	if ids.get_format() != Image.FORMAT_RGBA8:
		push_warning("Control IDs must use categorical RGBA8 bytes; previous maps retained.")
		return false
	for z in range(ids.get_height()):
		for x in range(ids.get_width()):
			var pixel_ids := ids.get_pixel(x, z)
			var pixel_weights := weights.get_pixel(x, z)
			for slot in range(4):
				var id := roundi(pixel_ids[slot] * 255.0)
				if id < 0 or id >= material_count or not is_finite(pixel_weights[slot]) or pixel_weights[slot] < 0.0:
					push_warning("Control maps require valid pool IDs and finite nonnegative weights; previous maps retained.")
					return false
	return true

## Synthetic palette fixture only (a renderer configured without control maps); authoring
## layers do not yet store these maps. Each texel owns one categorical ID, so ordinary cell
## interpolation has <=4. Stored before the first region build, which slices it.
func _make_control_fixture() -> void:
	var ids := Image.create(65, 65, false, Image.FORMAT_RGBA8)
	var weights := Image.create(65, 65, false, Image.FORMAT_RGBAF)
	weights.fill(Color(1.0, 0.0, 0.0, 0.0))
	for z in range(65):
		for x in range(65):
			var id := (mini(7, x / 8) + mini(3, z / 16) * 8) % _materials.size()
			ids.set_pixel(x, z, Color(float(id) / 255.0, 0.0, 0.0, 0.0))
	_store_control_maps(ids, weights)

func _validate_lod_parameters(bounds: Rect2) -> bool:
	if not bounds.position.is_finite() or not bounds.size.is_finite() or not bounds.end.is_finite() or bounds.size.x <= 0.0 or bounds.size.x != bounds.size.y:
		push_warning("Renderer requires finite positive square bounds; previous patches retained.")
		return false
	if cells_per_patch < 4 or cells_per_patch > 64 or (cells_per_patch & (cells_per_patch - 1)) != 0 or not is_finite(min_patch_size) or min_patch_size <= 0.0 or not is_finite(split_ratio) or split_ratio <= 0.0 or max_patches < 1 or max_patches > 4096:
		push_warning("Renderer requires power-of-two patch cells 4..64, positive finite LOD sizes/ratio, and budget 1..4096; previous patches retained.")
		return false
	var ratio := bounds.size.x / min_patch_size
	if not is_finite(ratio) or ratio < 1.0 or ratio > 4096.0 or absf(log(ratio) / log(2.0) - round(log(ratio) / log(2.0))) > 0.000001:
		push_warning("Terrain size/minimum patch size must be a power of two with depth at most twelve; previous patches retained.")
		return false
	# Godot's default single-precision Vector/vertex/uniform fields use float32. Dyadic
	# reconstruction removes cracks, but cannot recover collapsed local vertices.
	var minimum_vertex_step := min_patch_size / float(cells_per_patch)
	if not vertex_spacing_is_representable(bounds, minimum_vertex_step):
		push_warning("Terrain-local coordinates exceed float32 vertex precision at this resolution; use a local origin or coarser patches. Previous patches retained.")
		return false
	return true

func _quality_changed() -> void:
	if render_settings == null:
		# Clearing the settings removes an applied custom light include as well.
		if _shader_material != null and _custom_light_code() != _light_code_applied: _schedule_light_rebuild()
		return
	var values := render_settings.parameters()
	var requested_cells := int(values.cells)
	if requested_cells < 4 or requested_cells > 64 or (requested_cells & (requested_cells - 1)) != 0 or not is_finite(float(values.minimum)) or float(values.minimum) <= 0 or not is_finite(float(values.ratio)) or float(values.ratio) <= 0 or int(values.budget) < 1 or int(values.budget) > 4096:
		push_warning("Invalid custom render quality; previous renderer settings retained.")
		return
	var previous: Array = [cells_per_patch, min_patch_size, split_ratio, max_patches]
	cells_per_patch = int(values.cells)
	min_patch_size = float(values.minimum)
	split_ratio = float(values.ratio)
	max_patches = int(values.budget)
	if is_instance_valid(_source) and not _validate_lod_parameters(_bounds_for_source()):
		cells_per_patch = previous[0]; min_patch_size = previous[1]; split_ratio = previous[2]; max_patches = previous[3]
		return
	distance_uv_enabled = render_settings.distance_uv_enabled
	far_uv_factor = render_settings.far_uv_factor
	uv_near_distance = render_settings.uv_near_distance
	uv_far_distance = render_settings.uv_far_distance
	displacement_enabled = render_settings.displacement_enabled
	displacement_refinement_enabled = render_settings.displacement_refinement_enabled
	displacement_vertex_spacing = render_settings.displacement_vertex_spacing
	displacement_refinement_radius = render_settings.displacement_refinement_radius
	displacement_refinement_budget = render_settings.displacement_refinement_budget
	pixel_sampling = render_settings.pixel_sampling
	if _shader_material != null and _custom_light_code() != _light_code_applied:
		_schedule_light_rebuild()
	if _shader_material != null: _update_shading_variant()
	_update_parallax_settings()
	_update_cache_shading_settings()
	_mark_cache_material_dirty()
	_invalidate_geometry_lod()

func _projection_scale() -> float:
	if render_settings == null or not render_settings.screen_relative or not is_instance_valid(_camera): return 1.0
	var height := float(_camera.get_viewport().get_visible_rect().size.y)
	# Reference: 1080 pixels and 75 degree vertical FOV. This is a projected
	# density heuristic, not a measured terrain height-error guarantee.
	if _camera.projection == Camera3D.PROJECTION_ORTHOGONAL:
		var vertical_size := _camera.size
		if _camera.keep_aspect == Camera3D.KEEP_WIDTH:
			vertical_size *= height / maxf(float(_camera.get_viewport().get_visible_rect().size.x), 1.0)
		return clampf((height / 1080.0) * 128.0 / maxf(vertical_size, 0.01), 1.0, 3.0)
	var fov := clampf(_camera.fov, 5.0, 150.0)
	if _camera.keep_aspect == Camera3D.KEEP_WIDTH:
		var aspect := float(_camera.get_viewport().get_visible_rect().size.x) / maxf(height, 1.0)
		fov = rad_to_deg(2.0 * atan(tan(deg_to_rad(fov) * 0.5) / maxf(aspect, 0.01)))
	return clampf(sqrt(maxf(height, 1.0) / 1080.0) * tan(deg_to_rad(75.0) * 0.5) / tan(deg_to_rad(fov) * 0.5), 1.0, 3.0)

## The camera's vertical angle per pixel (radians), for the cache shading's footprint-based far
## UV blend. Quantized to 2 % steps: each change refills the surface cache.
func _update_pixel_angle() -> void:
	var angle := 0.0
	var height := float(_camera.get_viewport().get_visible_rect().size.y)
	if _camera.projection == Camera3D.PROJECTION_PERSPECTIVE and height > 0.0:
		var fov := clampf(_camera.fov, 1.0, 170.0)
		if _camera.keep_aspect == Camera3D.KEEP_WIDTH:
			var aspect := float(_camera.get_viewport().get_visible_rect().size.x) / height
			fov = rad_to_deg(2.0 * atan(tan(deg_to_rad(fov) * 0.5) / maxf(aspect, 0.01)))
		angle = pow(2.0, roundf(log(2.0 * tan(deg_to_rad(fov) * 0.5) / height) / log(2.0) * 50.0) / 50.0)
	if angle == _pixel_angle: return
	_pixel_angle = angle
	_shader_material.set_shader_parameter("surface_cache_pixel_angle", angle)
	_mark_cache_material_dirty()

func _invalidate_geometry_lod() -> void:
	_lod_settings_dirty = true
	_refinement_warning_emitted = false
	if is_inside_tree(): update_configuration_warnings()

func _refinement_requested() -> bool:
	return displacement_enabled and displacement_refinement_enabled

func _refinement_zone_active(height_range: Vector2 = Vector2(NAN, NAN)) -> bool:
	if not _refinement_requested() or displacement_refinement_radius <= 0.0: return false
	# Conservative cheap height cull: no base surface point can enter the shader
	# sphere outside the complete heightfield extrema. No local-slope assumption.
	if (height_range.is_finite() or _height_image != null or not _regions.is_empty()) and is_instance_valid(_source) and is_instance_valid(_camera):
		var minimum := float(height_range.x) if height_range.is_finite() else _height_min
		var maximum := float(height_range.y) if height_range.is_finite() else _height_max
		var camera_y := _source.to_local(_camera.global_position).y
		if camera_y > maximum + displacement_refinement_radius or camera_y < minimum - displacement_refinement_radius: return false
	return true

static func vertex_spacing_is_representable(bounds: Rect2, spacing: float) -> bool:
	if not is_finite(spacing) or spacing <= 0.0: return false
	var maximum_coordinate := maxf(maxf(absf(bounds.position.x), absf(bounds.position.y)), maxf(absf(bounds.end.x), absf(bounds.end.y)))
	if not is_finite(maximum_coordinate): return false
	if maximum_coordinate == 0.0: return true
	var exponent := floori(log(maximum_coordinate) / log(2.0))
	# An endpoint exactly at a power of two uses the preceding bin's ULP for
	# the adjacent interval inside the bounds. Equal-ULP dyadic grids are valid.
	if maximum_coordinate == pow(2.0, float(exponent)): exponent -= 1
	var ulp := pow(2.0, float(maxi(exponent, -126) - 23))
	return spacing >= ulp

static func refinement_target_patch_size(bounds: Rect2, cells: int, requested_spacing: float) -> float:
	if not is_finite(bounds.size.x) or bounds.size.x <= 0.0 or cells < 1 or not is_finite(requested_spacing) or requested_spacing <= 0.0: return NAN
	# Subtract logarithms to avoid overflow for finite extreme spacing values.
	var requested_depth := (log(bounds.size.x) - log(requested_spacing) - log(float(cells))) / log(2.0)
	var nearest := round(requested_depth)
	if absf(requested_depth - nearest) <= 0.000000000001: requested_depth = nearest
	var depth := clampi(ceili(requested_depth), 0, 12)
	return bounds.size.x / float(1 << depth)

func _camera_update_threshold(bounds: Rect2, active_override: Variant = null) -> float:
	var patch_size := min_patch_size
	var active := _refinement_zone_active() if active_override == null else bool(active_override)
	if active:
		# Keep the movement threshold at least as strict as the requested snapped
		# lattice even when budget pressure returns coarser leaves. The same band
		# is added to the native selection radius, not the shader fade radius.
		patch_size = minf(patch_size, refinement_target_patch_size(bounds, cells_per_patch, displacement_vertex_spacing))
	return maxf(patch_size * 0.25, 0.000001)

func get_patch_capacity() -> int:
	return mini(4096, max_patches + (displacement_refinement_budget if _refinement_requested() else 0))

func _get_configuration_warnings() -> PackedStringArray:
	var warnings := PackedStringArray()
	if _refinement_requested() and _mesher != null and not _mesher.has_method("select_refined_patches"):
		warnings.append("Near displacement geometry needs the updated native terrain extension. Rebuild/restart Godot, or disable displacement refinement.")
	return warnings

## [param scale] is _projection_scale() and [param active] _refinement_zone_active(), which look at the
## camera: a caller on another thread passes what it asked before.
func _select_patch_plan(bounds: Rect2, camera_position: Vector2, height_range: Vector2 = Vector2(NAN, NAN), scale := NAN, active: Variant = null) -> Array:
	if not _validate_lod_parameters(bounds) or not camera_position.is_finite(): return []
	if active == null: active = _refinement_zone_active(height_range)
	if is_nan(scale): scale = _projection_scale()
	var plan_stats: Dictionary = {}
	plan_stats.refinement_supported = _mesher.has_method("select_refined_patches")
	plan_stats.refinement_active = active
	plan_stats.refinement_requested_vertex_spacing = displacement_vertex_spacing
	plan_stats.refinement_radius = displacement_refinement_radius
	plan_stats.refinement_selection_radius = 0.0
	plan_stats.refinement_guard_band = 0.0
	plan_stats.refinement_limited = false
	plan_stats.refinement_depth_limited = false
	plan_stats.refinement_effective_vertex_spacing = 0.0
	plan_stats.refinement_patch_count = 0
	plan_stats.refinement_status = "Disabled" if not _refinement_requested() else "Outside the vertical displacement range"
	var plan: Array
	if _refinement_requested() and not plan_stats.refinement_supported:
		plan_stats.refinement_status = "Native refinement unavailable: rebuild the terrain extension or disable refinement."
		if not _refinement_warning_emitted:
			push_warning(plan_stats.refinement_status)
			_refinement_warning_emitted = true
		_stats.refinement_supported = false
		_stats.refinement_status = plan_stats.refinement_status
		_last_refinement_active = active
		_lod_settings_dirty = false
		return []
	if active:
		var target := refinement_target_patch_size(bounds, cells_per_patch, displacement_vertex_spacing)
		var guard := _camera_update_threshold(bounds, active)
		var selection_radius := displacement_refinement_radius + guard
		var result: Dictionary = _mesher.call("select_refined_patches", bounds, camera_position, min_patch_size, split_ratio * scale, max_patches, target, selection_radius, displacement_refinement_budget)
		if result.is_empty():
			push_warning("Native near-displacement selection failed; previous visible patches retained.")
			return []
		plan = result.get("patches", [])
		plan_stats.base_patch_count = int(result.get("base_patch_count", 0))
		plan_stats.refinement_patch_count = int(result.get("refinement_patch_count", 0))
		plan_stats.refinement_effective_vertex_spacing = float(result.get("effective_refinement_patch_size", 0.0)) / float(cells_per_patch)
		plan_stats.refinement_selection_radius = selection_radius
		plan_stats.refinement_guard_band = guard
		plan_stats.refinement_depth_limited = target / float(cells_per_patch) > displacement_vertex_spacing * 1.000001
		plan_stats.refinement_limited = bool(result.get("refinement_limited", false)) or plan_stats.refinement_depth_limited
		plan_stats.refinement_status = "Limited by extra patch budget or depth" if plan_stats.refinement_limited else "Active"
	else:
		plan = _mesher.call("select_patches", bounds, camera_position, min_patch_size, split_ratio * scale, max_patches)
		plan_stats.base_patch_count = plan.size()
	if plan.is_empty():
		push_warning("Native LOD selector returned no valid patches; previous visible patch set retained.")
		return []
	# Refined interior vertices can collapse before patch boundaries do. Validate
	# the actual finest selected leaf, so a coarser budget fallback remains valid.
	var finest := bounds.size.x
	for leaf in plan: finest = minf(finest, float(leaf.size))
	if not vertex_spacing_is_representable(bounds, finest / float(cells_per_patch)):
		push_warning("Refined terrain vertices exceed local float32 precision; use a local origin or coarser spacing. Previous patches retained.")
		return []
	_pending_plan_stats = plan_stats
	return plan

func _prepare_patch_meshes(plan: Array) -> bool:
	for leaf in plan:
		var key := Vector3(float(leaf.size), float(leaf.stitch_mask), float(cells_per_patch))
		if not _mesh_cache.has(key):
			var mesh: ArrayMesh = _mesher.call("build_patch", cells_per_patch, leaf.size, leaf.stitch_mask)
			if mesh == null:
				push_warning("Native patch mesh failed; previous visible patches retained.")
				return false
			_mesh_cache[key] = mesh
			_mesh_triangles[key] = mesh.surface_get_array_index_len(0) / 3
	return true

## A selection on its way: the task, and what it was asked and found. See _begin_lod_update().
var _lod_task := -1
var _lod_job: Dictionary = {}

## Starts choosing the patches on a worker thread, which takes milliseconds with many patches;
## _finish_lod_update() applies what changed on a later frame. While the camera moves evenly the
## selection radius covers the distance it travels meanwhile.
func _begin_lod_update() -> void:
	if _lod_task != -1 or _mesher == null or not is_instance_valid(_source) or _shader_material == null: return
	var camera_position := _source.to_local(_camera.global_position) if is_instance_valid(_camera) else Vector3.ZERO
	_lod_job = {"camera": camera_position, "bounds": _render_bounds, "scale": _projection_scale(), "active": _refinement_zone_active(),
		"material": _shader_material.get_instance_id(), "states": _patch_state.duplicate()}
	_lod_task = WorkerThreadPool.add_task(_choose_patches.bind(_lod_job), true, "Strata patches")

## On a worker thread: the selection and how it differs from the patches shown.
func _choose_patches(job: Dictionary) -> void:
	var camera_position: Vector3 = job.camera
	var leaves := _select_patch_plan(job.bounds, Vector2(camera_position.x, camera_position.z), Vector2(NAN, NAN), job.scale, job.active)
	var states: Dictionary = job.states
	var keep: Dictionary = {}
	var changed: Dictionary = {}
	for leaf in leaves:
		var origin: Vector2i = leaf.lattice_origin
		var key := Vector4i(origin.x, origin.y, int(leaf.lattice_span), int(leaf.lattice_units))
		keep[key] = leaf
		var state: Variant = states.get(key)
		if state == null or state.mesh != Vector3(float(leaf.size), float(leaf.stitch_mask), float(cells_per_patch)) or state.material != job.material or state.root_bounds != job.bounds: changed[key] = leaf
	var gone: Array = []
	for key in states:
		if not keep.has(key): gone.append(key)
	job["count"] = leaves.size()
	job["changed"] = changed
	job["gone"] = gone

## Applies a finished selection. False while none is ready; a selection made for other settings is dropped.
func _finish_lod_update() -> bool:
	if _lod_task == -1 or not WorkerThreadPool.is_task_completed(_lod_task): return false
	WorkerThreadPool.wait_for_task_completion(_lod_task)
	_lod_task = -1
	var job := _lod_job
	_lod_job = {}
	if int(job.count) == 0 or _lod_settings_dirty or job.bounds != _render_bounds or _shader_material == null or job.material != _shader_material.get_instance_id(): return false
	if not _prepare_patch_meshes(job.changed.values()): return false
	_last_camera = Vector2(job.camera.x, job.camera.z)
	_last_projection_scale = job.scale
	_last_refinement_active = job.active
	_apply_patch_plan([], false, job)
	return true

## Waits for a selection on its way and forgets it: what it was compared with is about to change.
func _drop_lod_update() -> void:
	if _lod_task == -1: return
	WorkerThreadPool.wait_for_task_completion(_lod_task)
	_lod_task = -1
	_lod_job = {}

func force_lod_update() -> bool:
	_drop_lod_update()
	if _mesher == null or not is_instance_valid(_source) or _shader_material == null:
		return false
	var started := Time.get_ticks_usec()
	var camera_position := _source.to_local(_camera.global_position) if is_instance_valid(_camera) else Vector3.ZERO
	var leaves := _select_patch_plan(_render_bounds, Vector2(camera_position.x, camera_position.z))
	_stats.last_lod_select_cpu_ms = (Time.get_ticks_usec() - started) / 1000.0
	var mesh_started := Time.get_ticks_usec()
	if leaves.is_empty() or not _prepare_patch_meshes(leaves):
		return false
	_stats.last_mesh_prepare_cpu_ms = (Time.get_ticks_usec() - mesh_started) / 1000.0
	_shader_material.set_shader_parameter("camera_position", camera_position)
	_last_camera = Vector2(camera_position.x, camera_position.z)
	_last_projection_scale = _projection_scale()
	_last_refinement_active = _refinement_zone_active()
	_lod_settings_dirty = false
	var apply_started := Time.get_ticks_usec()
	_apply_patch_plan(leaves)
	_stats.last_patch_apply_cpu_ms = (Time.get_ticks_usec() - apply_started) / 1000.0
	_stats.last_lod_cpu_ms = (Time.get_ticks_usec() - started) / 1000.0
	return true

## [param job] holds the difference to the patches shown (_choose_patches()) instead of all [param leaves].
func _apply_patch_plan(leaves: Array, refresh_bounds: bool = false, job := {}) -> void:
	var keep: Dictionary = job.get("changed", {})
	var triangles := int(_stats.triangles) if not job.is_empty() else 0
	# Integer lattice keys avoid float/string formatting and stay exact for
	# fractional world origins. Release first so a teleport can reuse the same
	# bounded set of render instances without scene-tree allocation churn.
	for leaf in leaves:
		var origin: Vector2i = leaf.lattice_origin
		keep[Vector4i(origin.x, origin.y, int(leaf.lattice_span), int(leaf.lattice_units))] = leaf
	for key in (job.gone if not job.is_empty() else _patches.keys()):
		if not job.is_empty() or not keep.has(key):
			var released: MeshInstance3D = _patches[key]
			released.visible = false
			if not job.is_empty(): triangles -= int(_mesh_triangles[_patch_state[key].mesh])
			_patches.erase(key)
			_patch_state.erase(key)
			if _patch_pool.size() < get_patch_capacity():
				_patch_pool.append(released)
			else:
				released.free()
	var allocated := 0; var reused := 0; var retained := 0; var changed := 0
	var material_id := _shader_material.get_instance_id()
	for key in keep:
		var leaf: Dictionary = keep[key]
		var cache_key := Vector3(float(leaf.size), float(leaf.stitch_mask), float(cells_per_patch))
		var mesh: ArrayMesh = _mesh_cache[cache_key]
		var instance: MeshInstance3D
		var fresh := not _patches.has(key)
		if fresh:
			if _patch_pool.is_empty():
				instance = MeshInstance3D.new(); add_child(instance); allocated += 1
			else:
				instance = _patch_pool.pop_back(); reused += 1
			_patches[key] = instance
		else:
			instance = _patches[key]; retained += 1
		var state: Dictionary = {} if fresh else _patch_state[key]
		if not fresh and not job.is_empty(): triangles -= int(_mesh_triangles[state.mesh])
		var material_changed: bool = fresh or state.get("material") != material_id
		var mesh_changed: bool = fresh or state.get("mesh") != cache_key
		var bounds_changed: bool = fresh or state.get("root_bounds") != _render_bounds
		if material_changed: instance.material_override = _shader_material
		if mesh_changed: instance.mesh = mesh; changed += 1
		if fresh or bounds_changed:
			var uv_origin := Vector2(leaf.lattice_origin) / float(leaf.lattice_units)
			var uv_scale := float(leaf.lattice_span) / float(leaf.lattice_units)
			if fresh:
				instance.set_instance_shader_parameter("patch_uv_origin", uv_origin)
				instance.set_instance_shader_parameter("patch_uv_scale", uv_scale)
				instance.set_instance_shader_parameter("patch_level", float(leaf.level))
			var start := _render_bounds.position + _render_bounds.size * uv_origin
			var end := _render_bounds.position + _render_bounds.size * (uv_origin + Vector2.ONE * uv_scale)
			instance.set_meta("terrain_patch_bounds", Rect2(start, end - start))
		if fresh or refresh_bounds or bounds_changed: _update_patch_bounds(instance)
		if fresh: instance.visible = true
		if material_changed or mesh_changed or bounds_changed:
			_patch_state[key] = {"mesh": cache_key, "material": material_id, "root_bounds": _render_bounds}
		triangles += int(_mesh_triangles[cache_key])
	while _patch_pool.size() + _patches.size() > get_patch_capacity() and not _patch_pool.is_empty(): _patch_pool.pop_back().free()
	_stats.merge(_pending_plan_stats, true)
	_last_refinement_active = bool(_stats.get("refinement_active", false))
	_stats.patches = _patches.size()
	_stats.triangles = triangles
	_stats.mesh_cache_entries = _mesh_cache.size()
	_stats.lod_updates += 1
	_stats.last_patch_allocated = allocated; _stats.last_patch_reused = reused
	_stats.last_patch_retained = retained; _stats.last_patch_mesh_changes = changed
	_stats.pooled_instances = _patch_pool.size()

func _update_patch_bounds(patch: MeshInstance3D) -> void:
	if patch.mesh == null:
		return
	var bounds: Rect2 = patch.get_meta("terrain_patch_bounds", Rect2())
	# Matches the cached uniform values, even if a source Resource is edited later.
	# Relief moves along the unit terrain normal, so on cliffs its full reach is
	# lateral; pad X/Z by the same reach as Y.
	var reach := maxf(displacement_strength, 0.0) * _bound_displacement_multiplier * 0.5 if displacement_enabled and displacement_refinement_radius > 0.0 else 0.0
	var lateral := reach + 0.01
	var padding := reach + 0.1
	var range := _patch_height_range(bounds)
	patch.custom_aabb = AABB(Vector3(bounds.position.x - lateral, range.x - padding, bounds.position.y - lateral), Vector3(bounds.size.x + lateral * 2.0, range.y - range.x + padding * 2.0, bounds.size.y + lateral * 2.0))

## Height extrema of the resident regions a patch overlaps; the global range when no region
## data exists yet. Patches overlapping only low regions keep a tight bound when another
## region is edited.
func _patch_height_range(bounds: Rect2) -> Vector2:
	if _region_spec.is_empty() or _regions.is_empty() and _coarse_extrema.is_empty(): return Vector2(_height_min, _height_max)
	var minimum := INF; var maximum := -INF
	for xy in StrataRegions.regions_touching(_region_spec, bounds):
		var data: StrataRegionData = _regions.get(xy)
		if data == null:
			# A region drawn from the coarse maps contributes the extrema of its coarse texels.
			var coarse: Vector2 = _coarse_extrema.get(xy, Vector2(INF, -INF))
			minimum = minf(minimum, coarse.x); maximum = maxf(maximum, coarse.y)
			continue
		minimum = minf(minimum, data.height_min); maximum = maxf(maximum, data.height_max)
	return Vector2(minimum, maximum) if is_finite(minimum) else Vector2(_height_min, _height_max)

func get_stats() -> Dictionary:
	return _stats.duplicate(true)

# ---------------------------------------------------------------------------------------
# Regions (docs/development/terrain_renderer_regions.md)
# ---------------------------------------------------------------------------------------

const _SAMPLER_UNIFORMS := {
	StrataRegions.MAP_HEIGHT: "height",
	StrataRegions.MAP_MATERIAL_IDS: "material_ids",
	StrataRegions.MAP_MATERIAL_WEIGHTS: "material_weights",
	StrataRegions.MAP_HOLES: "holes",
	StrataRegions.MAP_MACRO: "macro",
}
## Maps the shader reads: format and kind each must have.
const _SHADER_MAPS := {
	StrataRegions.MAP_HEIGHT: [[Image.FORMAT_RF], StrataRegions.KIND_SAMPLE],
	StrataRegions.MAP_MATERIAL_IDS: [[Image.FORMAT_RGBA8], StrataRegions.KIND_SAMPLE],
	StrataRegions.MAP_MATERIAL_WEIGHTS: [[Image.FORMAT_RGBA8, Image.FORMAT_RGBAF], StrataRegions.KIND_SAMPLE],
	StrataRegions.MAP_HOLES: [[Image.FORMAT_L8], StrataRegions.KIND_CELL],
	StrataRegions.MAP_MACRO: [[Image.FORMAT_RGBAH], StrataRegions.KIND_SAMPLE],
}
## Region apron per adapter map, in that map's own texels. Height needs one texel for the
## hardware filter (two keep the plan's default); the point-sampled maps read no apron.
const _ADAPTER_APRON := {
	StrataRegions.MAP_HEIGHT: 2, StrataRegions.MAP_MATERIAL_IDS: 1, StrataRegions.MAP_MATERIAL_WEIGHTS: 1,
	StrataRegions.MAP_HOLES: 1, StrataRegions.MAP_MACRO: 1,
}
const _ADAPTER_MAX_CONTROL_SCALE := 32
const _ADAPTER_MAX_MACRO_SCALE := 4
const _ADAPTER_MAX_RESAMPLE_TEXELS := 4 * 1024 * 1024
static var _placeholder_arrays := {}
static var _placeholder_table: ImageTexture
static var _placeholder_coarse := {}

## The region spec in effect (a copy); empty before any regions exist.
func region_spec() -> Dictionary:
	return _region_spec.duplicate(true)

## The CPU region at a grid index, or null.
func get_region(xy: Vector2i) -> StrataRegionData:
	return _regions.get(xy)

## Replaces every region at once. [param spec] is a StrataRegions spec whose bounds are the
## terrain's, [param regions] maps Vector2i -> StrataRegionData for the resident regions (a
## missing one is left non-resident and renders as height 0, no holes, no material, or from the
## coarse maps when there are any). The shader reads height (RF), material_ids (RGBA8),
## material_weights (RGBA8 or RGBAF, same scale and apron as the ids), holes (L8 cell map) and
## macro (RGBAH); other maps are ignored. Everything is validated and built before anything is
## swapped, so a rejected call changes nothing. Whole-image adapters (set_compiled_field and
## friends) replace regions set here, and the other way round.
##
## [param residency] selects the residency tiers (docs/development/terrain_renderer_regions.md).
## Empty is the Phase A layout: every grid region owns a near layer, no far tier, no coarse
## maps. Otherwise {near_slots: int, far_slots: int, far_level: int, coarse_level: int,
## coarse_maps: {map name: Image}}: near arrays hold near_slots layers at level 0, far arrays
## far_slots layers (0 = no far tier) of the level-far_level maps, and coarse_maps (one image
## per shader map, sized StrataRegions.coarse_map_size at coarse_level) draw every region
## without a tier. [param regions] are bound into near slots and must fit. Defaults for missing
## keys: near_slots = the number of grid regions, far_slots 0, far_level 2, no coarse maps. Residency
## mode serves slots through set_region_level()/release_region(); the whole-image adapters are
## not available with it.
func set_regions(spec: Dictionary, regions: Dictionary, residency: Dictionary = {}) -> bool:
	if _shader_material == null or not is_instance_valid(_source):
		push_warning("set_regions needs a configured renderer; nothing changed.")
		return false
	var plan := _residency_plan(spec, residency)
	var problem := _regions_problem(spec, regions, plan)
	if not problem.is_empty():
		push_warning("Region set rejected, previous regions retained: " + problem)
		return false
	if spec.bounds != _bounds_for_source():
		push_warning("Region set rejected, previous regions retained: spec bounds differ from the terrain bounds.")
		return false
	var state := _build_region_state(spec, regions, plan)
	if state.is_empty(): return false
	_drop_lod_update()
	var camera_position := _source.to_local(_camera.global_position) if is_instance_valid(_camera) else Vector3.ZERO
	var plan_patches := _select_patch_plan(spec.bounds, Vector2(camera_position.x, camera_position.z), Vector2(state.minimum, state.maximum))
	if plan_patches.is_empty() or not _prepare_patch_meshes(plan_patches): return false
	_height_image = null
	_control_ids = null; _control_weights = null; _hole_image = null; _macro_image = null
	_compiled_input = {}
	_controls_resampled = false
	_render_bounds = spec.bounds
	_commit_region_state(state)
	_holes_enabled = spec.maps.has(StrataRegions.MAP_HOLES)
	_macro_enabled = spec.maps.has(StrataRegions.MAP_MACRO)
	_bind_region_flags()
	_shader_material.set_shader_parameter("field_origin", spec.bounds.position)
	_shader_material.set_shader_parameter("field_size", spec.bounds.size)
	_shader_material.set_shader_parameter("camera_position", camera_position)
	_apply_patch_plan(plan_patches, true)
	return true

## Replaces one region's data (all of its maps) in place: layers are rewritten, the table and
## texture arrays keep their identity, and the region keeps its tier (near, or far with the
## level-far_level maps). False and no change for an unknown region, data that does not match
## the spec or lacks the tier's level, and, with residency, a region that is not bound (use
## set_region_level).
func update_region(xy: Vector2i, data: StrataRegionData) -> bool:
	if _region_spec.is_empty() or data == null or not _regions.has(xy) and not StrataRegions.contains_region(_region_spec, xy): return false
	if bool(_residency.get("active", false)) and not _regions.has(xy): return false
	return _bind_region(xy, data, maxi(region_level(xy), 0))

## Binds [param data] into the tier of [param level]: 0 is near, the residency's far_level is
## far. A region moving between tiers frees its old slot. False, with nothing changed, when the
## tier has no free slot (free_slots), the level is neither 0 nor the far level of an existing
## far tier, the data lacks that level for a shader map, or it does not match the spec.
func set_region_level(xy: Vector2i, data: StrataRegionData, level: int) -> bool:
	if _region_spec.is_empty() or data == null or not StrataRegions.contains_region(_region_spec, xy): return false
	if level != 0 and not (_has_far_tier() and level == int(_residency.far_level)): return false
	return _bind_region(xy, data, level)

## Unbinds a region: its slot is freed (the layer keeps stale pixels the table no longer
## points at) and it renders from the coarse maps, or as nothing without them. False when the
## region is not bound.
func release_region(xy: Vector2i) -> bool:
	if not _regions.has(xy): return false
	var was_active := _refinement_zone_active()
	_free_slot(xy)
	_regions.erase(xy)
	_write_region_table(xy)
	_region_changed(xy, was_active)
	_update_residency_stats()
	return true

## 0 for a near region, the far level for a far region, -1 when the region is not bound.
func region_level(xy: Vector2i) -> int:
	if not _regions.has(xy): return -1
	return int(_residency.far_level) if _far_layers.has(xy) else 0

## Unused slots of the tier of [param level] (0 near, the far level for far); 0 for any other
## level.
func free_slots(level: int) -> int:
	if _region_spec.is_empty(): return 0
	if level == 0: return int(_residency.near_slots) - (_regions.size() - _far_layers.size())
	if _has_far_tier() and level == int(_residency.far_level): return int(_residency.far_slots) - _far_layers.size()
	return 0

func _has_far_tier() -> bool:
	return int(_residency.get("far_slots", 0)) > 0

## Uploads [param data] at [param level] into a slot of that tier (reusing the region's own
## slot when it is already there) and moves the bookkeeping; validates before touching state.
func _bind_region(xy: Vector2i, data: StrataRegionData, level: int) -> bool:
	var problem := _region_problem(_region_spec, xy, data)
	if not problem.is_empty():
		push_warning("Region update rejected, previous region retained: " + problem)
		return false
	var images := {}
	for name in _region_arrays:
		var image := data.get_image(name, level)
		if image == null:
			push_warning("Region %s lacks level %d of %s; previous region retained." % [str(xy), level, name])
			return false
		images[name] = image
	var far := level != 0
	var slots: Dictionary = _far_layers if far else _region_layers
	var fresh := not slots.has(xy)
	if fresh and (_far_free if far else _near_free).is_empty():
		return false
	var slot: int = (_far_free if far else _near_free)[0] if fresh else int(slots[xy])
	var was_active := _refinement_zone_active()
	var arrays: Dictionary = _far_arrays if far else _region_arrays
	for name in images:
		(arrays[name] as Texture2DArray).update_layer(images[name], slot)
	if fresh:
		if _regions.has(xy): _free_slot(xy)
		(_far_free if far else _near_free).erase(slot)
		slots[xy] = slot
	_regions[xy] = data
	_write_region_table(xy, false)  # _region_changed() marks the cached pages
	_region_changed(xy, was_active)
	_update_residency_stats()
	return true

## Returns the region's slot to its free list. The Phase A layout keeps its fixed near layers.
func _free_slot(xy: Vector2i) -> void:
	if _far_layers.has(xy):
		_far_free.append(int(_far_layers[xy]))
		_far_layers.erase(xy)
	elif bool(_residency.get("active", false)) and _region_layers.has(xy):
		_near_free.append(int(_region_layers[xy]))
		_region_layers.erase(xy)

## Writes [param patch] into texels of one region's map starting at [param texel_origin]
## (apron included): the CPU region and the GPU layer are patched in place. The patch must
## have the map's format and lie inside the region's map; heights must be finite. Serves near
## regions only (false for far, coarse-only and unbound regions).
func update_region_window(xy: Vector2i, map: String, patch: Image, texel_origin: Vector2i) -> bool:
	if not _regions.has(xy) or _far_layers.has(xy) or not _region_spec.get("maps", {}).has(map) or patch == null: return false
	var description: Dictionary = _region_spec.maps[map]
	if patch.get_format() != int(description.format) or patch.is_compressed() or patch.has_mipmaps(): return false
	var size := StrataRegions.map_size(_region_spec.cells, description, 0)
	if texel_origin.x < 0 or texel_origin.y < 0 or texel_origin.x + patch.get_width() > size.x or texel_origin.y + patch.get_height() > size.y or patch.get_width() < 1 or patch.get_height() < 1: return false
	if map == StrataRegions.MAP_HEIGHT and not bool(StrataLayerData.validate_dense(patch).get("ok", false)): return false
	return _write_region_window(xy, map, patch, texel_origin)

func _write_region_window(xy: Vector2i, map: String, patch: Image, texel_origin: Vector2i) -> bool:
	var data: StrataRegionData = _regions[xy]
	var image := data.get_image(map, 0)
	if image == null: return false
	image.blit_rect(patch, Rect2i(Vector2i.ZERO, patch.get_size()), texel_origin)
	if not data.set_image(map, image, 0): return false
	var was_active := _refinement_zone_active()
	(_region_arrays[map] as Texture2DArray).update_layer(image, int(_region_layers[xy]))
	if map == StrataRegions.MAP_HEIGHT: _recompute_region_extrema(data)
	_region_changed(xy, was_active)
	return true

func _recompute_region_extrema(data: StrataRegionData) -> void:
	var description := data.description(StrataRegions.MAP_HEIGHT)
	var apron := int(description.apron)
	var side := StrataRegions.texels_per_axis(data.cells, description, 0) + 1
	var core := data.get_image(StrataRegions.MAP_HEIGHT, 0).get_region(Rect2i(apron, apron, side, side))
	var extrema: Dictionary = StrataLayerData.validate_dense(core)
	if extrema.get("ok", false):
		data.height_min = float(extrema.min); data.height_max = float(extrema.max)

func _region_changed(xy: Vector2i, was_active: bool) -> void:
	_refresh_hole_presence(xy)
	_invalidate_surface_cache(StrataRegions.region_bounds(_region_spec, xy).grow(4.0 * float(_region_spec.get("spacing", 1.0))))
	_refresh_height_extrema()
	if was_active != _refinement_zone_active(): _invalidate_geometry_lod()
	var area := StrataRegions.region_bounds(_region_spec, xy).grow(0.001)
	for instance: MeshInstance3D in _patches.values():
		if (instance.get_meta("terrain_patch_bounds", Rect2()) as Rect2).intersects(area): _update_patch_bounds(instance)

func _region_resident(xy: Vector2i) -> bool:
	return _region_table_image != null and _region_table_image.get_pixelv(xy).a > 0.0

## Alpha of a bound near region in the table: 1 with residency, 255 in the Phase A layout
## (which predates the tier flags; the shader reads any value but 0 and 2 as near).
func _near_flag() -> int:
	return 1 if bool(_residency.get("active", false)) else 255

## Writes the table texel from the bookkeeping: R/G slot low/high byte, B level (0 near, the
## far level far, 255 none), A flag (1 near, 2 far, 0 none). An unbound region of the fixed
## Phase A layout keeps its layer in R/G.
func _write_region_table(xy: Vector2i, invalidate := true) -> void:
	var color := Color8(0, 0, 255, 0)
	if _far_layers.has(xy) and _regions.has(xy):
		var slot := int(_far_layers[xy])
		color = Color8(slot & 255, slot >> 8, int(_residency.far_level), 2)
	elif _region_layers.has(xy):
		var slot := int(_region_layers[xy])
		color = Color8(slot & 255, slot >> 8, 0, _near_flag()) if _regions.has(xy) else Color8(slot & 255, slot >> 8, 255, 0)
	_region_table_image.set_pixelv(xy, color)
	_region_table_texture.update(_region_table_image)
	if invalidate and not _region_spec.is_empty():
		_invalidate_surface_cache(StrataRegions.region_bounds(_region_spec, xy).grow(4.0 * float(_region_spec.get("spacing", 1.0))))

## Height extrema of the resident regions (the global range that drives refinement culling).
func _refresh_height_extrema() -> void:
	var minimum := _coarse_range.x; var maximum := _coarse_range.y
	for data: StrataRegionData in _regions.values():
		minimum = minf(minimum, data.height_min); maximum = maxf(maximum, data.height_max)
	_height_min = minimum if is_finite(minimum) else 0.0
	_height_max = maximum if is_finite(maximum) else 0.0

## The residency of a set_regions call with defaults filled in: {active, near_slots, far_slots,
## far_level, coarse_level, coarse_maps}. Not validated; _regions_problem does that.
func _residency_plan(spec: Dictionary, residency: Dictionary) -> Dictionary:
	var count := 0
	if StrataRegions.validate_spec(spec).ok:
		var grid := StrataRegions.grid_size(spec)
		count = grid.x * grid.y
	if residency.is_empty():
		return {"active": false, "near_slots": count, "far_slots": 0, "far_level": 1, "coarse_level": 0, "coarse_maps": {}}
	return {"active": true, "near_slots": residency.get("near_slots", count), "far_slots": residency.get("far_slots", 0), "far_level": residency.get("far_level", 2), "coarse_level": residency.get("coarse_level", 0), "coarse_maps": residency.get("coarse_maps", {})}

## Why a region set cannot be bound, or "" when it can.
func _regions_problem(spec: Dictionary, regions: Dictionary, plan: Dictionary = {}) -> String:
	if plan.is_empty(): plan = _residency_plan(spec, {})
	var checked := StrataRegions.validate_spec(spec)
	if not checked.ok: return String(checked.message)
	var maps: Dictionary = spec.maps
	if not maps.has(StrataRegions.MAP_HEIGHT): return "the spec has no height map"
	for name in maps:
		if not _SHADER_MAPS.has(name): continue
		var rule: Array = _SHADER_MAPS[name]
		var description: Dictionary = maps[name]
		if int(description.format) not in rule[0] or String(description.kind) != rule[1]: return "%s has an unsupported format or kind" % name
	if maps.has(StrataRegions.MAP_MATERIAL_IDS) != maps.has(StrataRegions.MAP_MATERIAL_WEIGHTS): return "material ids and weights must come together"
	if maps.has(StrataRegions.MAP_MATERIAL_IDS) and (int(maps.material_ids.get("scale", 1)) != int(maps.material_weights.get("scale", 1)) or int(maps.material_ids.get("apron", spec.apron)) != int(maps.material_weights.get("apron", spec.apron))): return "material ids and weights must share scale and apron"
	var problem := _residency_problem(spec, regions, plan)
	if not problem.is_empty(): return problem
	for key in regions:
		if typeof(key) != TYPE_VECTOR2I or not StrataRegions.contains_region(spec, key): return "region %s lies outside the grid" % str(key)
		if not regions[key] is StrataRegionData: return "region %s is not a StrataRegionData" % str(key)
		problem = _region_problem(spec, key, regions[key])
		if not problem.is_empty(): return problem
	return ""

## Slot counts, levels and coarse images of a residency plan against the spec and the device.
func _residency_problem(spec: Dictionary, regions: Dictionary, plan: Dictionary) -> String:
	for key in ["near_slots", "far_slots", "far_level", "coarse_level"]:
		if typeof(plan[key]) != TYPE_INT: return "residency %s must be an integer" % key
	if not plan.coarse_maps is Dictionary: return "residency coarse_maps must be a Dictionary"
	var device := RenderingServer.get_rendering_device()
	var limit: int = device.limit_get(RenderingDevice.LIMIT_MAX_TEXTURE_ARRAY_LAYERS) if device != null else 2048
	if plan.near_slots < 1 or plan.near_slots > limit: return "%d near slots are outside 1..%d (the device's array layers)" % [plan.near_slots, limit]
	if plan.far_slots < 0 or plan.far_slots > limit: return "%d far slots are outside 0..%d (the device's array layers)" % [plan.far_slots, limit]
	if regions.size() > plan.near_slots: return "%d regions do not fit %d near slots" % [regions.size(), plan.near_slots]
	var deepest := 1 << 20
	for name in spec.maps:
		if _SHADER_MAPS.has(name): deepest = mini(deepest, StrataRegions.max_level(int(spec.cells), spec.maps[name]))
	if plan.far_slots > 0 and (plan.far_level < 1 or plan.far_level > deepest): return "far level %d is outside 1..%d, the deepest level every map has" % [plan.far_level, deepest]
	return _coarse_problem(spec, plan.coarse_level, plan.coarse_maps, deepest)

## Why coarse images cannot be bound at [param level], or "". Empty images mean no coarse tier.
func _coarse_problem(spec: Dictionary, level: int, images: Dictionary, deepest: int = -1) -> String:
	if images.is_empty(): return ""
	if deepest < 0:
		deepest = 1 << 20
		for name in spec.maps:
			if _SHADER_MAPS.has(name): deepest = mini(deepest, StrataRegions.max_level(int(spec.cells), spec.maps[name]))
	if level < 0 or level > deepest: return "coarse level %d is outside 0..%d" % [level, deepest]
	for name in spec.maps:
		if not _SHADER_MAPS.has(name): continue
		var image := images.get(name) as Image
		if image == null: return "the coarse maps lack %s" % name
		var description: Dictionary = spec.maps[name]
		if image.get_format() != int(description.format) or image.is_compressed() or image.has_mipmaps(): return "coarse %s has the wrong format" % name
		var size := StrataRegions.coarse_map_size(spec, description, level)
		if image.get_size() != size: return "coarse %s is %s, expected %s" % [name, str(image.get_size()), str(size)]
	if not bool(StrataLayerData.validate_dense(images[StrataRegions.MAP_HEIGHT]).get("ok", false)): return "the coarse height map holds non-finite values"
	return ""

func _region_problem(spec: Dictionary, xy: Vector2i, data: StrataRegionData) -> String:
	var label := "region %s" % str(xy)
	var checked := data.validate()
	if not checked.ok: return "%s: %s" % [label, checked.message]
	if data.region != xy or data.cells != int(spec.cells) or data.apron != int(spec.apron) or not is_equal_approx(data.spacing, float(spec.spacing)) or not data.origin.is_equal_approx(StrataRegions.region_origin(spec, xy)):
		return "%s does not match the spec geometry" % label
	for name in spec.maps:
		if not data.has_map(name) or data.level_count(name) < 1: return "%s lacks map %s" % [label, name]
		var description: Dictionary = spec.maps[name]
		var held := data.description(name)
		if int(held.format) != int(description.format) or String(held.kind) != String(description.kind) or int(held.scale) != int(description.get("scale", 1)) or int(held.apron) != int(description.get("apron", spec.apron)):
			return "%s map %s differs from the spec" % [label, name]
	return ""

## Creates the texture arrays and table for a region set without touching renderer state.
func _build_region_state(spec: Dictionary, regions: Dictionary, plan: Dictionary = {}) -> Dictionary:
	if plan.is_empty(): plan = _residency_plan(spec, {})
	var grid := StrataRegions.grid_size(spec)
	var table := Image.create(grid.x, grid.y, false, Image.FORMAT_RGBA8)
	var layers := {}
	var near_order: Array[Vector2i] = []
	var minimum := INF; var maximum := -INF
	for y in range(grid.y):
		for x in range(grid.x):
			var xy := Vector2i(x, y)
			var resident := regions.has(xy)
			if plan.active:
				if resident:
					layers[xy] = near_order.size()
					near_order.append(xy)
			else:
				layers[xy] = y * grid.x + x
				near_order.append(xy)
			var layer: int = layers.get(xy, 0)
			table.set_pixel(x, y, Color8(layer & 255, layer >> 8, 0 if resident else 255, (1 if plan.active else 255) if resident else 0))
			if resident:
				minimum = minf(minimum, (regions[xy] as StrataRegionData).height_min)
				maximum = maxf(maximum, (regions[xy] as StrataRegionData).height_max)
	# On first preview the renderer already has its empty slot arrays. Installing the
	# coarse images changes the table, bounds and coarse textures but none of those slots.
	var reuse_slots: bool = plan.active and _residency.get("active", false) \
			and regions.is_empty() and _regions.is_empty() and _coarse_images.is_empty() \
			and not plan.coarse_maps.is_empty() and _region_spec == spec \
			and plan.near_slots == _residency.near_slots and plan.far_slots == _residency.far_slots \
			and plan.far_level == _residency.far_level
	var arrays := _region_arrays if reuse_slots else {}
	var far_arrays := _far_arrays if reuse_slots else {}
	for name in spec.maps:
		if reuse_slots or not _SHADER_MAPS.has(name): continue
		var description: Dictionary = spec.maps[name]
		var size := StrataRegions.map_size(spec.cells, description, 0)
		var blank := Image.create(size.x, size.y, false, int(description.format))
		var images: Array[Image] = []
		if plan.active:
			for slot in range(plan.near_slots):
				var data: StrataRegionData = regions.get(near_order[slot]) if slot < near_order.size() else null
				var image: Image = data.get_image(name, 0) if data != null else null
				images.append(image if image != null else blank)
		else:
			for xy in near_order:
				var data: StrataRegionData = regions.get(xy)
				var image: Image = data.get_image(name, 0) if data != null else null
				images.append(image if image != null else blank)
		var array := Texture2DArray.new()
		var error := array.create_from_images(images)
		if error != OK:
			push_warning("Region texture array for %s could not be created (error %d); previous regions retained." % [name, error])
			return {}
		arrays[name] = array
		if plan.far_slots > 0:
			var far_size := StrataRegions.map_size(spec.cells, description, plan.far_level)
			var far_blank := Image.create(far_size.x, far_size.y, false, int(description.format))
			var far_images: Array[Image] = []
			for slot in range(plan.far_slots): far_images.append(far_blank)
			var far_array := Texture2DArray.new()
			error = far_array.create_from_images(far_images)
			if error != OK:
				push_warning("Far texture array for %s could not be created (error %d); previous regions retained." % [name, error])
				return {}
			far_arrays[name] = far_array
	var coarse := _build_coarse(spec, plan.coarse_level, plan.coarse_maps)
	var near_free: Array[int] = []
	if plan.active:
		for slot in range(near_order.size(), plan.near_slots): near_free.append(slot)
	var far_free: Array[int] = []
	for slot in range(plan.far_slots): far_free.append(slot)
	var coarse_range: Vector2 = coarse.range
	return {"spec": spec.duplicate(true), "regions": regions.duplicate(), "layers": layers, "arrays": arrays, "far_arrays": far_arrays, "coarse": coarse, "residency": plan.duplicate(), "near_free": near_free, "far_free": far_free, "table_image": table, "table_texture": ImageTexture.create_from_image(table), "minimum": minf(minimum, coarse_range.x) if is_finite(minf(minimum, coarse_range.x)) else 0.0, "maximum": maxf(maximum, coarse_range.y) if is_finite(maxf(maximum, coarse_range.y)) else 0.0}

## Coarse textures, images and per-region height extrema for validated coarse images.
func _build_coarse(spec: Dictionary, level: int, images: Dictionary) -> Dictionary:
	var result := {"textures": {}, "images": {}, "extrema": {}, "range": Vector2(INF, -INF)}
	if images.is_empty(): return result
	for name in spec.maps:
		if not _SHADER_MAPS.has(name): continue
		var image := (images[name] as Image).duplicate() as Image
		result.images[name] = image
		result.textures[name] = ImageTexture.create_from_image(image)
	var height: Image = result.images[StrataRegions.MAP_HEIGHT]
	var description: Dictionary = spec.maps[StrataRegions.MAP_HEIGHT]
	var grid := StrataRegions.grid_size(spec)
	var low := INF; var high := -INF
	for y in range(grid.y):
		for x in range(grid.x):
			var placement := StrataRegions.coarse_placement(spec, Vector2i(x, y), description, level)
			var origin: Vector2i = placement.destination
			var side: int = (placement.source as Rect2i).size.x
			var core := height.get_region(Rect2i(origin, Vector2i(side, side)))
			var extrema: Dictionary = StrataLayerData.validate_dense(core)
			if not extrema.get("ok", false): continue
			result.extrema[Vector2i(x, y)] = Vector2(float(extrema.min), float(extrema.max))
			low = minf(low, float(extrema.min)); high = maxf(high, float(extrema.max))
	result.range = Vector2(low, high)
	return result

func _commit_region_state(state: Dictionary) -> void:
	_region_spec = state.spec
	_regions = state.regions
	_region_layers = state.layers
	_region_arrays = state.arrays
	_far_arrays = state.far_arrays
	_far_layers = {}
	_residency = state.residency
	_near_free = state.near_free
	_far_free = state.far_free
	_coarse_textures = state.coarse.textures
	_coarse_images = state.coarse.images
	_coarse_extrema = state.coarse.extrema
	_coarse_range = state.coarse.range
	_region_table_image = state.table_image
	_region_table_texture = state.table_texture
	_window_cache.clear()
	_height_min = state.minimum
	_height_max = state.maximum
	_height_texture = _region_arrays.get(StrataRegions.MAP_HEIGHT)
	_control_ids_texture = _region_arrays.get(StrataRegions.MAP_MATERIAL_IDS)
	_control_weights_texture = _region_arrays.get(StrataRegions.MAP_MATERIAL_WEIGHTS)
	_hole_texture = _region_arrays.get(StrataRegions.MAP_HOLES)
	_macro_texture = _region_arrays.get(StrataRegions.MAP_MACRO)
	_bind_region_uniforms()
	var grid := StrataRegions.grid_size(_region_spec)
	_stats.regions = _regions.size()
	_stats.region_grid = grid
	_stats.region_cells = int(_region_spec.cells)
	_stats.region_bytes = _tier_bytes(0)
	_stats.height_resolution = _map_resolution(StrataRegions.MAP_HEIGHT)
	_stats.control_resolution = _map_resolution(StrataRegions.MAP_MATERIAL_IDS)
	_update_residency_stats()

## Bytes of one region's shader maps at a level.
func _tier_bytes(level: int) -> int:
	var total := 0
	for name in _region_spec.maps:
		if _SHADER_MAPS.has(name): total += StrataRegions.map_bytes(_region_spec.cells, _region_spec.maps[name], level)
	return total

func _update_residency_stats() -> void:
	var far_slots := int(_residency.get("far_slots", 0))
	var coarse_bytes := 0
	for image: Image in _coarse_images.values(): coarse_bytes += image.get_data_size()
	_stats.regions = _regions.size()
	_stats.near_resident = _regions.size() - _far_layers.size()
	_stats.far_resident = _far_layers.size()
	_stats.near_slots = int(_residency.get("near_slots", 0))
	_stats.far_slots = far_slots
	_stats.gpu_bytes_near = int(_residency.get("near_slots", 0)) * _tier_bytes(0)
	_stats.gpu_bytes_far = far_slots * _tier_bytes(int(_residency.far_level)) if far_slots > 0 else 0
	_stats.gpu_bytes_coarse = coarse_bytes

## Replaces the coarse maps: [param images] maps each shader map of the spec to a terrain-wide
## Image sized StrataRegions.coarse_map_size(spec, description, [param coarse_level]) in the
## map's format (an empty Dictionary removes the coarse tier). Regions without a tier render
## from them. Height extrema of coarse-only regions come from the coarse height map and are
## computed here once. False, with nothing changed, if any image is missing, mis-sized or in
## the wrong format.
func set_coarse_maps(coarse_level: int, images: Dictionary) -> bool:
	if _region_spec.is_empty(): return false
	var problem := _coarse_problem(_region_spec, coarse_level, images)
	if not problem.is_empty():
		push_warning("Coarse maps rejected, previous maps retained: " + problem)
		return false
	# New textures (new RIDs) for possibly new contents everywhere: every cached page re-reads.
	_invalidate_surface_cache()
	_stats.coarse_replacements = int(_stats.get("coarse_replacements", 0)) + 1
	var coarse := _build_coarse(_region_spec, coarse_level, images)
	var was_active := _refinement_zone_active()
	_coarse_textures = coarse.textures
	_coarse_images = coarse.images
	_coarse_extrema = coarse.extrema
	_coarse_range = coarse.range
	_residency.coarse_level = coarse_level
	_bind_region_uniforms()
	_refresh_height_extrema()
	if was_active != _refinement_zone_active(): _invalidate_geometry_lod()
	for instance: MeshInstance3D in _patches.values(): _update_patch_bounds(instance)
	_update_residency_stats()
	return true

## Takes the coarse maps of [param images] only inside [param areas] (terrain-local Rect2s, any
## number, disjoint or not): the texels there (grown by one texel for bilinear reach) are copied
## into the renderer's own coarse images, the existing coarse textures are re-uploaded in place
## (same textures, so shader and surface-cache bindings stay valid) and only the surface-cache
## pages over those areas, the coarse height extrema of the regions they touch and the bounds of
## the patches over them are refreshed. Untouched resident cache pages keep their content.
## Requires the coarse layout the renderer already holds: the same [param coarse_level] and, per
## shader map, an image of the current size and format. Everything is validated first (finite
## heights inside the areas); false changes nothing. Use [method set_coarse_maps] for a new
## layout, which replaces every texture and invalidates the whole cache. When the snapped height
## range the surface cache encodes changes, the cache still invalidates every page (its encoding
## changed); otherwise nothing global happens.
func update_coarse_maps(coarse_level: int, images: Dictionary, areas: Array) -> bool:
	if _region_spec.is_empty() or _coarse_images.is_empty(): return false
	for value in areas:
		if not value is Rect2: return false
		var area: Rect2 = value
		if not area.position.is_finite() or not area.size.is_finite() or not area.end.is_finite() or area.size.x < 0.0 or area.size.y < 0.0: return false
	if coarse_level != int(_residency.get("coarse_level", -1)):
		push_warning("Coarse update rejected, previous maps retained: coarse level %d differs from the bound level %d" % [coarse_level, int(_residency.get("coarse_level", -1))])
		return false
	var spec := _region_spec
	var rects := {}
	for name in _coarse_images:
		var own: Image = _coarse_images[name]
		var image := images.get(name) as Image
		if image == null or image.get_size() != own.get_size() or image.get_format() != own.get_format() or image.is_compressed() or image.has_mipmaps():
			push_warning("Coarse update rejected, previous maps retained: %s does not match the bound coarse layout" % name)
			return false
		var window := StrataRegions.coarse_window(spec, spec.maps[name], coarse_level)
		var step := float(window.step)
		var list: Array[Rect2i] = []
		for area: Rect2 in areas:
			var extent := Rect2(window.origin, Vector2(own.get_size() - Vector2i.ONE) * step).grow(step)
			if not extent.intersects(area, true): continue
			var bounded := area.intersection(extent)
			var begin := Vector2i(((bounded.position - (window.origin as Vector2)) / step).floor()) - Vector2i.ONE
			var end := Vector2i(((bounded.end - (window.origin as Vector2)) / step).ceil()) + Vector2i(2, 2)
			var rect := Rect2i(begin, end - begin).intersection(Rect2i(Vector2i.ZERO, own.get_size()))
			if rect.has_area(): list.append(rect)
		rects[name] = list
	for rect: Rect2i in rects.get(StrataRegions.MAP_HEIGHT, []):
		if not bool(StrataLayerData.validate_dense(images[StrataRegions.MAP_HEIGHT].get_region(rect)).get("ok", false)):
			push_warning("Coarse update rejected, previous maps retained: non-finite coarse heights in %s" % rect)
			return false
	var touched := false
	for name in _coarse_images:
		var own: Image = _coarse_images[name]
		for rect: Rect2i in rects[name]:
			own.blit_rect(images[name], rect, rect.position)
			touched = true
		if not (rects[name] as Array).is_empty(): (_coarse_textures[name] as ImageTexture).update(own)
	if not touched: return true
	var was_active := _refinement_zone_active()
	# Coarse height extrema of the regions the areas touch, then the overall range.
	var description: Dictionary = spec.maps[StrataRegions.MAP_HEIGHT]
	var height: Image = _coarse_images[StrataRegions.MAP_HEIGHT]
	var regions := {}
	for area: Rect2 in areas:
		if area.position.is_finite() and area.size.is_finite():
			for xy in StrataRegions.regions_touching(spec, area.grow(StrataRegions.texel_step(spec, description, coarse_level)), description): regions[xy] = true
	for xy: Vector2i in regions:
		var placement := StrataRegions.coarse_placement(spec, xy, description, coarse_level)
		var side: int = (placement.source as Rect2i).size.x
		var core := Rect2i(placement.destination, Vector2i(side, side)).intersection(Rect2i(Vector2i.ZERO, height.get_size()))
		var extrema: Dictionary = StrataLayerData.validate_dense(height.get_region(core)) if core.has_area() else {}
		if extrema.get("ok", false): _coarse_extrema[xy] = Vector2(float(extrema.min), float(extrema.max))
	var low := INF; var high := -INF
	for value: Vector2 in _coarse_extrema.values():
		low = minf(low, value.x); high = maxf(high, value.y)
	_coarse_range = Vector2(low, high)
	_refresh_height_extrema()
	if _coarse_images.has(StrataRegions.MAP_HOLES):
		var holes: Image = _coarse_images[StrataRegions.MAP_HOLES]
		_coarse_holes = holes.get_data().count(0) != holes.get_data_size()
		_apply_hole_presence()
	for area: Rect2 in areas:
		if area.position.is_finite() and area.size.is_finite():
			_invalidate_surface_cache(area.grow(StrataRegions.texel_step(spec, description, coarse_level) * 2.0))
	if was_active != _refinement_zone_active(): _invalidate_geometry_lod()
	for instance: MeshInstance3D in _patches.values():
		var bounds: Rect2 = instance.get_meta("terrain_patch_bounds", Rect2())
		for area: Rect2 in areas:
			if bounds.intersects(area.grow(StrataRegions.texel_step(spec, description, coarse_level) * 2.0), true):
				_update_patch_bounds(instance)
				break
	_stats.coarse_local_updates = int(_stats.get("coarse_local_updates", 0)) + 1
	_stats.last_coarse_update_areas = areas.size()
	return true

## Samples per axis the regions imply for a sample map (the lattice over the terrain bounds).
func _map_resolution(map: String) -> Vector2i:
	if not _region_spec.get("maps", {}).has(map): return Vector2i.ZERO
	return _lattice_max(map) + (Vector2i.ONE if String(_region_spec.maps[map].kind) == StrataRegions.KIND_SAMPLE else Vector2i.ZERO)

func _lattice_count(extent: float, step: float) -> int:
	var count := extent / step
	return roundi(count) if absf(count - roundf(count)) < 0.001 else ceili(count)

## Last sample index per axis of a map's lattice over the terrain bounds (cell maps: the
## number of cells).
func _lattice_max(map: String) -> Vector2i:
	var step := StrataRegions.texel_step(_region_spec, _region_spec.maps[map], 0)
	return Vector2i(_lattice_count(_render_bounds.size.x, step), _lattice_count(_render_bounds.size.y, step))

func _bind_region_uniforms() -> void:
	if _shader_material == null: return
	var material := _shader_material
	var spec := _region_spec
	if spec.is_empty():
		material.set_shader_parameter("region_table", _table_placeholder())
	else:
		var extent := StrataRegions.extent(spec)
		material.set_shader_parameter("region_origin", (spec.bounds as Rect2).position)
		material.set_shader_parameter("region_extent", extent)
		material.set_shader_parameter("region_spacing", float(spec.spacing))
		material.set_shader_parameter("region_cells", int(spec.cells))
		material.set_shader_parameter("region_grid", StrataRegions.grid_size(spec))
		var lattice := Vector2i(_lattice_count(_render_bounds.size.x, float(spec.spacing)), _lattice_count(_render_bounds.size.y, float(spec.spacing)))
		material.set_shader_parameter("region_lattice", lattice)
		material.set_shader_parameter("region_table", _region_table_texture)
	var layouts := [StrataRegions.MAP_HEIGHT, StrataRegions.MAP_MATERIAL_IDS, StrataRegions.MAP_HOLES, StrataRegions.MAP_MACRO]
	for name in _SAMPLER_UNIFORMS:
		var prefix: String = _SAMPLER_UNIFORMS[name]
		var array: Texture2DArray = _region_arrays.get(name)
		material.set_shader_parameter(prefix + "_regions", array if array != null else _array_placeholder(name))
		var far_array: Texture2DArray = _far_arrays.get(name)
		material.set_shader_parameter(prefix + "_far_regions", far_array if far_array != null else _array_placeholder(name))
		var coarse_texture: Texture2D = _coarse_textures.get(name)
		material.set_shader_parameter("coarse_" + prefix, coarse_texture if coarse_texture != null else _coarse_placeholder(name))
		if name in layouts and spec.get("maps", {}).has(name):
			material.set_shader_parameter(prefix + "_scale", int(spec.maps[name].get("scale", 1)))
			material.set_shader_parameter(prefix + "_apron", int(spec.maps[name].get("apron", spec.apron)))
	material.set_shader_parameter("far_level", int(_residency.get("far_level", 1)))
	material.set_shader_parameter("coarse_level", int(_residency.get("coarse_level", 0)))
	material.set_shader_parameter("has_far_tier", not _far_arrays.is_empty())
	material.set_shader_parameter("has_coarse_maps", not _coarse_textures.is_empty())
	_bind_region_flags()

## Which optional maps the shader reads. The adapters clear a flag without dropping the map.
func _bind_region_flags() -> void:
	if _shader_material == null: return
	var maps: Dictionary = _region_spec.get("maps", {})
	_shader_material.set_shader_parameter("has_material_maps", maps.has(StrataRegions.MAP_MATERIAL_IDS))
	_shader_material.set_shader_parameter("has_terrain_macro_map", _macro_enabled and maps.has(StrataRegions.MAP_MACRO))
	_invalidate_surface_cache()
	_refresh_hole_presence()

## Whether a region's hole map has a hole cell (its finest level held).
static func _region_has_holes(data: StrataRegionData) -> bool:
	if data == null: return false
	var entry: Variant = data.maps.get(StrataRegions.MAP_HOLES)
	if not entry is Dictionary: return false
	var levels: Array = (entry as Dictionary).get("levels", [])
	if levels.is_empty(): return false
	var bytes: PackedByteArray = levels[0]
	return bytes.count(0) != bytes.size()

## Rescans the region at [param xy] for hole cells, or every region and the coarse hole map when
## it is null, and sets has_holes: the vertex shader's hole lookups cost four region fetches per
## vertex, spent only while the terrain has a hole.
func _refresh_hole_presence(xy: Variant = null) -> void:
	if xy == null:
		_hole_regions.clear()
		for key: Vector2i in _regions:
			if _region_has_holes(_regions[key]): _hole_regions[key] = true
		var coarse: Image = _coarse_images.get(StrataRegions.MAP_HOLES)
		_coarse_holes = coarse != null and coarse.get_data().count(0) != coarse.get_data_size()
	elif _region_has_holes(_regions.get(xy)): _hole_regions[xy] = true
	else: _hole_regions.erase(xy)
	_apply_hole_presence()

## Sets has_holes from the region scan and the coarse hole flag already gathered.
func _apply_hole_presence() -> void:
	var present: bool = _holes_enabled and _region_spec.get("maps", {}).has(StrataRegions.MAP_HOLES) and (not _hole_regions.is_empty() or _coarse_holes)
	if _shader_material != null: _shader_material.set_shader_parameter("has_holes", present)
	if present == _holes_present: return
	_holes_present = present
	# The cache's fill reads has_holes for its relief.
	_mark_cache_material_dirty()

static func _array_placeholder(map: String) -> Texture2DArray:
	if not _placeholder_arrays.has(map):
		var image := Image.create(1, 1, false, int((_SHADER_MAPS[map] as Array)[0][0]))
		var array := Texture2DArray.new()
		array.create_from_images([image] as Array[Image])
		_placeholder_arrays[map] = array
	return _placeholder_arrays[map]

static func _coarse_placeholder(map: String) -> ImageTexture:
	if not _placeholder_coarse.has(map):
		_placeholder_coarse[map] = ImageTexture.create_from_image(Image.create(1, 1, false, int((_SHADER_MAPS[map] as Array)[0][0])))
	return _placeholder_coarse[map]

static func _table_placeholder() -> ImageTexture:
	if _placeholder_table == null: _placeholder_table = ImageTexture.create_from_image(Image.create(1, 1, false, Image.FORMAT_RGBA8))
	return _placeholder_table

# ---- CPU sampling over the regions ----

func _texel_bytes(map: String, xy: Vector2i) -> PackedByteArray:
	var data: StrataRegionData = _regions.get(xy)
	return data.level_bytes(map, 0) if data != null else PackedByteArray()

## Region and texel inside it for a lattice index of a sample map.
func _lattice_texel(map: String, index: Vector2i) -> Array:
	var description: Dictionary = _region_spec.maps[map]
	var per_region := StrataRegions.texels_per_axis(_region_spec.cells, description, 0)
	var grid := StrataRegions.grid_size(_region_spec)
	var xy := Vector2i(index / per_region).clamp(Vector2i.ZERO, grid - Vector2i.ONE)
	var first: Vector2i = _region_window(map, xy).first
	return [xy, index - first]

func _region_window(map: String, xy: Vector2i) -> Dictionary:
	var key := [map, xy]
	if not _window_cache.has(key): _window_cache[key] = StrataRegions.map_window(_region_spec, xy, _region_spec.maps[map], 0)
	return _window_cache[key]

## Height of a fine lattice point for a region without data: the bilinear sample of the coarse
## height image (0 without coarse maps), the same surface the GPU draws.
func _coarse_lattice_height(index: Vector2i) -> float:
	var image: Image = _coarse_images.get(StrataRegions.MAP_HEIGHT)
	if image == null: return 0.0
	var texel := Vector2(index) / float(1 << int(_residency.coarse_level))
	var last := image.get_size() - Vector2i.ONE
	var base := Vector2i(texel.floor()).clamp(Vector2i.ZERO, last)
	var f := (texel - Vector2(base)).clamp(Vector2.ZERO, Vector2.ONE)
	var next := (base + Vector2i.ONE).min(last)
	var top := lerpf(image.get_pixel(base.x, base.y).r, image.get_pixel(next.x, base.y).r, f.x)
	var bottom := lerpf(image.get_pixel(base.x, next.y).r, image.get_pixel(next.x, next.y).r, f.x)
	return lerpf(top, bottom, f.y)

func _lattice_height(index: Vector2i) -> float:
	var located := _lattice_texel(StrataRegions.MAP_HEIGHT, index)
	var bytes := _texel_bytes(StrataRegions.MAP_HEIGHT, located[0])
	if bytes.is_empty(): return _coarse_lattice_height(index)
	var size: Vector2i = _region_window(StrataRegions.MAP_HEIGHT, located[0]).size
	var texel: Vector2i = located[1]
	return bytes.decode_float((texel.y * size.x + texel.x) * 4)

func _texel_color(map: String, xy: Vector2i, texel: Vector2i) -> Color:
	var bytes := _texel_bytes(map, xy)
	if bytes.is_empty(): return Color(0, 0, 0, 0)
	var size: Vector2i = _region_window(map, xy).size
	var offset := texel.y * size.x + texel.x
	match int(_region_spec.maps[map].format):
		Image.FORMAT_L8, Image.FORMAT_R8: return Color(bytes[offset] / 255.0, 0, 0, 1)
		Image.FORMAT_RGBA8: return Color(bytes[offset * 4] / 255.0, bytes[offset * 4 + 1] / 255.0, bytes[offset * 4 + 2] / 255.0, bytes[offset * 4 + 3] / 255.0)
		Image.FORMAT_RF: return Color(bytes.decode_float(offset * 4), 0, 0, 1)
		Image.FORMAT_RGBAF: return Color(bytes.decode_float(offset * 16), bytes.decode_float(offset * 16 + 4), bytes.decode_float(offset * 16 + 8), bytes.decode_float(offset * 16 + 12))
	return Color(0, 0, 0, 0)

func _cell_is_hole(position: Vector2) -> bool:
	if not _region_spec.get("maps", {}).has(StrataRegions.MAP_HOLES): return false
	var description: Dictionary = _region_spec.maps[StrataRegions.MAP_HOLES]
	var step := StrataRegions.texel_step(_region_spec, description, 0)
	var cells := _lattice_max(StrataRegions.MAP_HOLES)
	var cell := Vector2i(((position - _render_bounds.position) / step).floor()).clamp(Vector2i.ZERO, cells - Vector2i.ONE)
	var per_region := StrataRegions.texels_per_axis(_region_spec.cells, description, 0)
	var xy := Vector2i(cell / per_region).clamp(Vector2i.ZERO, StrataRegions.grid_size(_region_spec) - Vector2i.ONE)
	var first: Vector2i = _region_window(StrataRegions.MAP_HOLES, xy).first
	return _texel_color(StrataRegions.MAP_HOLES, xy, cell - first).r >= 0.5

## The shader's control blend at a terrain position, read from the regions: the CPU reference
## for what the terrain draws (IDs, normalized soft-limit weights, discarded mass).
func sample_control_blend(position: Vector2) -> Dictionary:
	var maps: Dictionary = _region_spec.get("maps", {})
	if not maps.has(StrataRegions.MAP_MATERIAL_IDS): return {"ids": PackedInt32Array([0, 0, 0, 0]), "weights": PackedFloat32Array([0, 0, 0, 0]), "discarded_weight": 0.0}
	var step := StrataRegions.texel_step(_region_spec, maps.material_ids, 0)
	var lattice_max := _lattice_max(StrataRegions.MAP_MATERIAL_IDS)
	var grid := ((position - _render_bounds.position) / step).clamp(Vector2.ZERO, Vector2(lattice_max))
	var base := Vector2i(floor(grid.x), floor(grid.y))
	var corner_ids: Array[Color] = []; var corner_weights: Array[Color] = []
	for corner in range(4):
		var located_ids := _lattice_texel(StrataRegions.MAP_MATERIAL_IDS, (base + Vector2i(corner % 2, corner / 2)).min(lattice_max))
		corner_ids.append(_texel_color(StrataRegions.MAP_MATERIAL_IDS, located_ids[0], located_ids[1]))
		corner_weights.append(_texel_color(StrataRegions.MAP_MATERIAL_WEIGHTS, located_ids[0], located_ids[1]))
	return _blend_corners(corner_ids, corner_weights, grid - Vector2(base))

# ---- Whole-image adapters: slicing into regions ----

## The region layout implied by the whole-terrain images, and the image each map slices
## from, or {} (after a warning) when it cannot be represented. The finest lattice among the
## height and control images becomes the region spacing; every other map is a power-of-two
## multiple of it. Controls whose step is no such multiple are resampled (bilinear weights,
## nearest IDs) and macro images that do not already match the lattice are resampled bilinearly
## (a transitional cost; the planned region producers write the maps directly).
func _adapter_plan() -> Dictionary:
	if _height_image == null or not _render_bounds.size.is_finite(): return {}
	var bounds := _render_bounds
	var dimensions := _height_image.get_size()
	var height_step := bounds.size.x / float(dimensions.x - 1)
	if absf(bounds.size.y / float(dimensions.y - 1) - height_step) > height_step * 0.0001:
		push_warning("Height lattice steps differ per axis; regions need a square lattice. Previous maps retained.")
		return {}
	var sources := {StrataRegions.MAP_HEIGHT: _height_image}
	var steps := {StrataRegions.MAP_HEIGHT: height_step}
	var spacing := height_step
	_controls_resampled = false
	if _control_ids != null:
		var ids := _control_ids
		var weights := _control_weights
		var control_step := bounds.size.x / float(ids.get_width() - 1)
		var aligned := absf(bounds.size.y / float(ids.get_height() - 1) - control_step) <= control_step * 0.0001
		var ratio := control_step / height_step
		if not aligned or not _is_power_of_two_ratio(ratio, 1.0 / 1024.0, float(_ADAPTER_MAX_CONTROL_SCALE)):
			# Resample onto a power-of-two multiple of the height lattice with about 1025 texels.
			var scale := 1
			while bounds.size.x / (height_step * scale) > 1025.0: scale *= 2
			control_step = height_step * scale
			var resampled := _resample_controls(ids, weights, Vector2i(Vector2(bounds.size / control_step).round()) + Vector2i.ONE)
			ids = resampled[0]; weights = resampled[1]
			_controls_resampled = true
		sources[StrataRegions.MAP_MATERIAL_IDS] = ids
		sources[StrataRegions.MAP_MATERIAL_WEIGHTS] = weights
		steps[StrataRegions.MAP_MATERIAL_IDS] = control_step
		steps[StrataRegions.MAP_MATERIAL_WEIGHTS] = control_step
		spacing = minf(spacing, control_step)
	if _hole_image != null and _hole_image.get_size() == dimensions - Vector2i.ONE:
		sources[StrataRegions.MAP_HOLES] = _hole_image
		steps[StrataRegions.MAP_HOLES] = height_step
	var scales := {}
	for name in steps: scales[name] = maxi(1, roundi(float(steps[name]) / spacing))
	var macro_scale := 1
	if _macro_image != null:
		if _macro_bounds == bounds:
			var macro_ratio := _macro_bounds.size.x / float(_macro_image.get_width() - 1) / spacing
			macro_scale = clampi(1 << maxi(0, roundi(log(maxf(macro_ratio, 1.0)) / log(2.0))), 1, _ADAPTER_MAX_MACRO_SCALE)
		else:
			# A macro map with its own extent never lies on the region lattice: resample it as
			# finely as the lattice stays near 1025 texels so its corners stay close to exact.
			while bounds.size.x / (spacing * macro_scale) > 1025.0 and macro_scale < _ADAPTER_MAX_MACRO_SCALE: macro_scale *= 2
		scales[StrataRegions.MAP_MACRO] = macro_scale
		steps[StrataRegions.MAP_MACRO] = spacing * macro_scale
	var lattice := maxi(_lattice_count(bounds.size.x, spacing), _lattice_count(bounds.size.y, spacing))
	var cells := clampi(_next_power_of_two(lattice), StrataRegions.MIN_CELLS, StrataRegions.DEFAULT_CELLS)
	var maps := {}
	for name in scales:
		var apron: int = _ADAPTER_APRON[name]
		cells = maxi(cells, _next_power_of_two(2 * int(scales[name]) * apron))
	if cells > StrataRegions.MAX_CELLS:
		push_warning("The control and height lattices differ too much to share a region size. Previous maps retained.")
		return {}
	var formats := {
		StrataRegions.MAP_HEIGHT: Image.FORMAT_RF, StrataRegions.MAP_MATERIAL_IDS: Image.FORMAT_RGBA8, StrataRegions.MAP_MATERIAL_WEIGHTS: Image.FORMAT_RGBAF,
		StrataRegions.MAP_HOLES: Image.FORMAT_L8, StrataRegions.MAP_MACRO: Image.FORMAT_RGBAH,
	}
	for name in scales:
		var kind := StrataRegions.KIND_CELL if name == StrataRegions.MAP_HOLES else StrataRegions.KIND_SAMPLE
		maps[name] = StrataRegions.map(formats[name], kind, int(scales[name]), int(_ADAPTER_APRON[name]))
	var spec := {"bounds": bounds, "spacing": spacing, "cells": cells, "apron": int(_ADAPTER_APRON[StrataRegions.MAP_HEIGHT]), "maps": maps}
	var checked := StrataRegions.validate_spec(spec)
	if not checked.ok:
		push_warning("Region layout rejected: %s. Previous maps retained." % checked.message)
		return {}
	if _macro_image != null:
		var macro := _macro_for_lattice(spec, maps[StrataRegions.MAP_MACRO])
		if macro == null: return {}
		sources[StrataRegions.MAP_MACRO] = macro
	return {"spec": spec, "sources": sources}

static func _is_power_of_two_ratio(ratio: float, minimum: float, maximum: float) -> bool:
	if not is_finite(ratio) or ratio < minimum * 0.999 or ratio > maximum * 1.001: return false
	var exponent := log(ratio) / log(2.0)
	return absf(exponent - roundf(exponent)) < 0.001

static func _next_power_of_two(value: int) -> int:
	var result := 1
	while result < value: result <<= 1
	return result

## Resamples a control pair onto a coarser or finer endpoint-aligned lattice: nearest IDs and
## bilinear weights of the source's four surrounding texels.
func _resample_controls(ids: Image, weights: Image, size: Vector2i) -> Array:
	var out_ids := Image.create(size.x, size.y, false, Image.FORMAT_RGBA8)
	var out_weights := Image.create(size.x, size.y, false, Image.FORMAT_RGBAF)
	var source := ids.get_size() - Vector2i.ONE
	for z in range(size.y):
		for x in range(size.x):
			var grid := Vector2(float(x) / float(maxi(size.x - 1, 1)), float(z) / float(maxi(size.y - 1, 1))) * Vector2(source)
			var base := Vector2i(floor(grid.x), floor(grid.y)).min(source - Vector2i.ONE).max(Vector2i.ZERO)
			var f := grid - Vector2(base)
			var nearest := Vector2i(grid.round()).clamp(Vector2i.ZERO, source)
			out_ids.set_pixelv(Vector2i(x, z), ids.get_pixelv(nearest))
			# Bilinear weights follow the nearest texel's ID layout only where the layouts agree.
			var nearest_ids := ids.get_pixelv(nearest)
			var accumulated := Color(0, 0, 0, 0)
			for corner in range(4):
				var texel := (base + Vector2i(corner % 2, corner / 2)).min(source)
				var corner_ids := ids.get_pixelv(texel)
				var corner_weights := weights.get_pixelv(texel)
				var bilinear := (1.0 - f.x if corner % 2 == 0 else f.x) * (1.0 - f.y if corner / 2 == 0 else f.y)
				for slot in range(4):
					for target in range(4):
						if roundi(corner_ids[slot] * 255.0) == roundi(nearest_ids[target] * 255.0):
							accumulated[target] += corner_weights[slot] * bilinear
							break
			out_weights.set_pixelv(Vector2i(x, z), accumulated)
	return [out_ids, out_weights]

## The macro image on the region lattice of its map: the image itself when it already is,
## otherwise a bilinear resample clamped to the macro bounds. Null (after a warning) when the
## resample would be too large.
func _macro_for_lattice(spec: Dictionary, description: Dictionary) -> Image:
	var step := StrataRegions.texel_step(spec, description, 0)
	var size := Vector2i(_lattice_count(spec.bounds.size.x, step), _lattice_count(spec.bounds.size.y, step)) + Vector2i.ONE
	var macro_step := _macro_bounds.size / Vector2(_macro_image.get_size() - Vector2i.ONE)
	if _macro_image.get_size() == size and _macro_bounds == spec.bounds and absf(macro_step.x - step) <= step * 0.0001 and absf(macro_step.y - step) <= step * 0.0001: return _macro_image
	if size.x * size.y > _ADAPTER_MAX_RESAMPLE_TEXELS:
		push_warning("The macro map does not match the region lattice and is too large to resample. Previous maps retained.")
		return null
	var result := Image.create(size.x, size.y, false, Image.FORMAT_RGBAH)
	var last := _macro_image.get_size() - Vector2i.ONE
	var origin: Vector2 = spec.bounds.position
	for z in range(size.y):
		for x in range(size.x):
			var grid: Vector2 = ((origin + Vector2(x, z) * step - _macro_bounds.position) / macro_step).clamp(Vector2.ZERO, Vector2(last))
			var base := Vector2i(floor(grid.x), floor(grid.y)).min(last - Vector2i.ONE).max(Vector2i.ZERO)
			var f: Vector2 = grid - Vector2(base)
			var low := _macro_image.get_pixelv(base).lerp(_macro_image.get_pixelv(base + Vector2i(1, 0)), f.x)
			var high := _macro_image.get_pixelv(base + Vector2i(0, 1)).lerp(_macro_image.get_pixelv(base + Vector2i.ONE), f.x)
			result.set_pixel(x, z, low.lerp(high, f.y))
	return result

## A window of a whole-lattice image, with texels outside the image replicating its nearest
## edge texel.
static func _slice_clamped(source: Image, first: Vector2i, size: Vector2i) -> Image:
	var result := Image.create(size.x, size.y, false, source.get_format())
	var image_rect := Rect2i(Vector2i.ZERO, source.get_size())
	var clipped := Rect2i(first, size).intersection(image_rect)
	if clipped.size.x <= 0 or clipped.size.y <= 0: return result
	var offset := clipped.position - first
	result.blit_rect(source, clipped, offset)
	# Columns first (over the clipped rows), then whole rows, so corners replicate too.
	for column in range(0, offset.x):
		result.blit_rect(result, Rect2i(offset.x, offset.y, 1, clipped.size.y), Vector2i(column, offset.y))
	for column in range(offset.x + clipped.size.x, size.x):
		result.blit_rect(result, Rect2i(offset.x + clipped.size.x - 1, offset.y, 1, clipped.size.y), Vector2i(column, offset.y))
	for row in range(0, offset.y):
		result.blit_rect(result, Rect2i(0, offset.y, size.x, 1), Vector2i(0, row))
	for row in range(offset.y + clipped.size.y, size.y):
		result.blit_rect(result, Rect2i(0, offset.y + clipped.size.y - 1, size.x, 1), Vector2i(0, row))
	return result

## Makes the regions match the whole-terrain images. [param changed] names the maps whose
## content changed: when the layout in effect already covers the new one they are rewritten
## layer by layer in place (array and table keep their identity), otherwise every region is
## rebuilt and swapped in one step. False, with nothing changed, if it cannot be built.
func _sync_regions(changed: Array) -> bool:
	if _height_image == null or _shader_material == null: return true
	if bool(_residency.get("active", false)):
		push_warning("The whole-image adapters are not available with region residency; use set_region_level.")
		return false
	var plan := _adapter_plan()
	if plan.is_empty(): return false
	var spec: Dictionary = plan.spec
	var sources: Dictionary = plan.sources
	if _layout_covers(spec):
		for name in changed:
			if not sources.has(name) or not _region_spec.maps.has(name): continue
			if not _refresh_map(name, sources[name]): return false
		_regions_refreshed(changed)
		return true
	var regions := {}
	var grid := StrataRegions.grid_size(spec)
	for y in range(grid.y):
		for x in range(grid.x):
			var data := _slice_region(spec, Vector2i(x, y), sources)
			if data == null: return false
			regions[Vector2i(x, y)] = data
	var state := _build_region_state(spec, regions)
	if state.is_empty(): return false
	_commit_region_state(state)
	_regions_refreshed(changed)
	return true

func _layout_covers(spec: Dictionary) -> bool:
	if _region_spec.is_empty(): return false
	for key in ["bounds", "spacing", "cells", "apron"]:
		if _region_spec[key] != spec[key]: return false
	for name in spec.maps:
		if not _region_spec.maps.has(name) or _region_spec.maps[name] != spec.maps[name]: return false
	return true

func _slice_region(spec: Dictionary, xy: Vector2i, sources: Dictionary) -> StrataRegionData:
	var data := StrataRegionData.new()
	data.region = xy
	data.cells = int(spec.cells)
	data.apron = int(spec.apron)
	data.spacing = float(spec.spacing)
	data.origin = StrataRegions.region_origin(spec, xy)
	for name in spec.maps:
		var description: Dictionary = spec.maps[name]
		var window := StrataRegions.map_window(spec, xy, description, 0)
		if not data.set_image(name, _slice_clamped(sources[name], window.first, window.size), 0, description):
			push_warning("Region %s could not hold map %s. Previous maps retained." % [str(xy), name])
			return null
	_recompute_region_extrema(data)
	return data

func _refresh_map(name: String, source: Image) -> bool:
	var description: Dictionary = _region_spec.maps[name]
	var array: Texture2DArray = _region_arrays.get(name)
	if array == null: return false
	for xy in _regions:
		var window := StrataRegions.map_window(_region_spec, xy, description, 0)
		var image := _slice_clamped(source, window.first, window.size)
		var data: StrataRegionData = _regions[xy]
		if not data.set_image(name, image, 0): return false
		array.update_layer(image, int(_region_layers[xy]))
		if name == StrataRegions.MAP_HEIGHT: _recompute_region_extrema(data)
	return true

func _regions_refreshed(changed: Array) -> void:
	_invalidate_surface_cache()
	_refresh_height_extrema()
	if changed.has(StrataRegions.MAP_HOLES): _holes_enabled = _hole_image != null
	if changed.has(StrataRegions.MAP_MACRO): _macro_enabled = _macro_image != null
	_bind_region_flags()
	if changed.has(StrataRegions.MAP_MATERIAL_IDS): _update_discarded_diagnostic()

## Writes a patch of a map's lattice into every region whose window (apron included)
## overlaps it. Patches reaching the terrain edge are extended by edge replication over the
## rest of the last region and its apron, as the initial slicing does. [param origin] is in
## the map's lattice indices. Validates the patch first; false changes nothing.
func _blit_lattice_patch(map: String, patch: Image, origin: Vector2i) -> bool:
	var maps: Dictionary = _region_spec.get("maps", {})
	if not maps.has(map) or patch == null or patch.get_format() != int(maps[map].format): return false
	if map == StrataRegions.MAP_HEIGHT and not bool(StrataLayerData.validate_dense(patch).get("ok", false)): return false
	var description: Dictionary = maps[map]
	var sample := String(description.kind) == StrataRegions.KIND_SAMPLE
	var apron := int(description.get("apron", _region_spec.apron))
	var per_region := StrataRegions.texels_per_axis(_region_spec.cells, description, 0)
	var grid := StrataRegions.grid_size(_region_spec)
	var edge := _lattice_max(map) - (Vector2i.ZERO if sample else Vector2i.ONE)
	var reach := grid * per_region + Vector2i.ONE * apron - (Vector2i.ZERO if sample else Vector2i.ONE)
	var before := Vector2i(apron if origin.x == 0 else 0, apron if origin.y == 0 else 0)
	var last := origin + patch.get_size() - Vector2i.ONE
	var after := Vector2i(reach.x - edge.x if last.x == edge.x else 0, reach.y - edge.y if last.y == edge.y else 0)
	var extended := patch
	if before != Vector2i.ZERO or after != Vector2i.ZERO:
		extended = _slice_clamped(patch, -before, patch.get_size() + before + after)
	var start := origin - before
	var step := StrataRegions.texel_step(_region_spec, description, 0)
	var area := Rect2(_render_bounds.position + Vector2(start) * step, Vector2(extended.get_size()) * step)
	for xy in StrataRegions.regions_touching(_region_spec, area, description):
		if not _regions.has(xy) or _far_layers.has(xy): continue
		var window := StrataRegions.map_window(_region_spec, xy, description, 0)
		var destination := start - Vector2i(window.first)
		var clipped := Rect2i(destination, extended.get_size()).intersection(Rect2i(Vector2i.ZERO, window.size))
		if clipped.size.x <= 0 or clipped.size.y <= 0: continue
		var piece := extended.get_region(Rect2i(clipped.position - destination, clipped.size))
		if not _write_region_window(xy, map, piece, clipped.position): return false
	return true

## CPU reference for the GLSL by-ID merge and fifth-weight soft top-four rule. CPU accumulation
## uses doubles, GPU uses floats: rankings can differ for near-tied weights.
static func blend_control_samples(ids: Image, weights: Image, position: Vector2, bounds: Rect2) -> Dictionary:
	var dimensions := ids.get_size()
	var normalized := ((position - bounds.position) / bounds.size).clamp(Vector2.ZERO, Vector2.ONE)
	var grid := normalized * Vector2(dimensions - Vector2i.ONE)
	var base := Vector2i(floor(grid.x), floor(grid.y))
	var corner_ids: Array[Color] = []; var corner_weights: Array[Color] = []
	for corner in range(4):
		var texel := (base + Vector2i(corner % 2, corner / 2)).min(dimensions - Vector2i.ONE)
		corner_ids.append(ids.get_pixelv(texel))
		corner_weights.append(weights.get_pixelv(texel))
	return _blend_corners(corner_ids, corner_weights, grid - Vector2(base))

## The blend of the four corners (order x fastest) of a control cell at a fractional position.
static func _blend_corners(corner_ids: Array[Color], corner_weights: Array[Color], fraction: Vector2) -> Dictionary:
	var accumulated: Dictionary = {}
	for corner in range(4):
		var incoming_ids := corner_ids[corner]
		var incoming_weights := corner_weights[corner]
		var total := maxf(incoming_weights.r, 0.0) + maxf(incoming_weights.g, 0.0) + maxf(incoming_weights.b, 0.0) + maxf(incoming_weights.a, 0.0)
		var bilinear := (1.0 - fraction.x if corner % 2 == 0 else fraction.x) * (1.0 - fraction.y if corner / 2 == 0 else fraction.y)
		for slot in range(4):
			var contribution := maxf(incoming_weights[slot], 0.0) * bilinear / total if total > 0.0 else 0.0
			if contribution > 0.0:
				var id := clampi(roundi(incoming_ids[slot] * 255.0), 0, 31)
				accumulated[id] = float(accumulated.get(id, 0.0)) + contribution
	var sorted: Array = accumulated.keys()
	sorted.sort_custom(func(a: int, b: int): return a < b if accumulated[a] == accumulated[b] else accumulated[a] > accumulated[b])
	var result_ids := PackedInt32Array([0, 0, 0, 0])
	var result_weights := PackedFloat32Array([0.0, 0.0, 0.0, 0.0])
	var total := 0.0
	var retained := 0.0
	var threshold: float = accumulated[sorted[4]] if sorted.size() > 4 else 0.0
	var softened_total := 0.0
	for id in sorted:
		total += accumulated[id]
	for slot in range(mini(4, sorted.size())):
		result_ids[slot] = sorted[slot]
		result_weights[slot] = accumulated[sorted[slot]]
		retained += accumulated[sorted[slot]]
		softened_total += maxf(float(accumulated[sorted[slot]]) - threshold, 0.0)
	if retained > 0.0:
		for slot in range(mini(4, sorted.size())):
			# No epsilon: a positive remainder is normalized even near a tie.
			# Equal maxima fall back to the deterministic hard selection.
			result_weights[slot] = maxf(float(accumulated[sorted[slot]]) - threshold, 0.0) / softened_total if softened_total > 0.0 else float(accumulated[sorted[slot]]) / retained
	return {"ids": result_ids, "weights": result_weights, "discarded_weight": maxf(0.0, total - retained) / total if total > 0.0 else 0.0}

func _update_discarded_diagnostic() -> void:
	if not _region_spec.get("maps", {}).has(StrataRegions.MAP_MATERIAL_IDS):
		return
	var maximum := 0.0
	var dimensions := _map_resolution(StrataRegions.MAP_MATERIAL_IDS)
	# Midpoint diagnostic is sampled, not a mathematical bound over every point.
	var stride := maxi(1, ceili(float(maxi(dimensions.x, dimensions.y)) / 65.0))
	for z in range(0, dimensions.y - 1, stride):
		for x in range(0, dimensions.x - 1, stride):
			var point := _render_bounds.position + _render_bounds.size * Vector2((x + 0.5) / (dimensions.x - 1), (z + 0.5) / (dimensions.y - 1))
			maximum = maxf(maximum, float(sample_control_blend(point).discarded_weight))
	_stats.max_discarded_weight = maximum

## Pure reference for valid normalized painted weights and validated parameters.
## Uses CPU doubles for exp/sum; GPU float results can differ in the last bits.
static func height_blend_weights(painted: Vector4, heights: Vector4, contrasts: Vector4, biases: Vector4 = Vector4.ZERO, enabled: bool = true) -> Vector4:
	if not enabled: return painted
	var gains := Vector4.ZERO
	var maximum := -100.0; var minimum := 100.0; var influence := 0.0
	for i in range(4):
		if painted[i] > 0.0:
			var height := float(heights[i]) if is_finite(heights[i]) else 0.5
			gains[i] = contrasts[i] * (clampf(height + biases[i], 0.0, 1.0) - 0.5)
			maximum = maxf(maximum, gains[i]); minimum = minf(minimum, gains[i]); influence = maxf(influence, contrasts[i])
	if influence == 0.0 or maximum == minimum: return painted
	var adjusted := Vector4.ZERO
	var total := 0.0
	for i in range(4):
		if painted[i] > 0.0:
			adjusted[i] = painted[i] * pow(2.0, gains[i] - maximum)
			total += adjusted[i]
	return adjusted / total if total > 0.0 else painted
