// Terrain material evaluation shared by terrain_surface.gdshader and the compute fill of
// StrataSurfaceCache (strata_surface_cache.gd), which splices this file into GLSL. Keep it in
// the common subset of the Godot shading language and GLSL 450: no uniform declarations, hints,
// built-ins or render-mode dependent code. Every value comes from a parameter or from the
// host's uniforms of the same names (see terrain_surface.gdshader):
//   triangle_height_sampling, smooth_shading, crease_cosine, field_origin, uv_scales,
//   top_texture_slots, top_uv_scales, triplanar_sharpnesses, projection_modes,
//   material_displacement, top_material_displacement, height_blend_contrasts, height_blend_biases, far_uv_factor,
//   material_roughness_scales, material_roughness_biases
// plus the uniforms of terrain_regions, terrain_controls, terrain_texture_dispatch,
// terrain_normals, terrain_height_blend and terrain_triplanar, included before this file.

float base_height(vec2 position) {
	if (!triangle_height_sampling) { return terrain_linear_height(position); }
	ivec2 lattice_max = terrain_lattice_max();
	vec2 grid = clamp((position - field_origin) / terrain_lattice_step(), vec2(0.0), vec2(lattice_max));
	ivec2 first = min(ivec2(floor(grid)), lattice_max - ivec2(1));
	vec2 f = grid - vec2(first);
	float a = terrain_texel_height(first);
	float b = terrain_texel_height(first + ivec2(1, 0));
	float c = terrain_texel_height(first + ivec2(0, 1));
	float d = terrain_texel_height(first + ivec2(1, 1));
	return f.x + f.y <= 1.0 ? a + (b - a) * f.x + (c - a) * f.y : d + (c - d) * (1.0 - f.x) + (b - d) * (1.0 - f.y);
}

// The default smooth path returns the caller's continuous gradient without
// further fetches. Crease and legacy lighting replace it for lighting only.
vec2 base_shading_gradient(vec2 position, vec2 smooth_gradient) {
	if (smooth_shading) {
#ifdef HEGO_TERRAIN_CREASES
		vec3 normal = terrain_crease_normal(position, crease_cosine);
		return -normal.xz / normal.y;
#else
		return smooth_gradient;
#endif
	}
	// Compatibility/A-B mode: the previous triangle-constant field derivatives.
	float epsilon = 0.08;
	return vec2(
		(base_height(position + vec2(epsilon, 0.0)) - base_height(position - vec2(epsilon, 0.0))) / (2.0 * epsilon),
		(base_height(position + vec2(0.0, epsilon)) - base_height(position - vec2(0.0, epsilon))) / (2.0 * epsilon));
}

// Texture slot and UV scale of material id's projection along axis: the top layer set for the
// upward (+Y) projection when the material has one, otherwise the material's own set.
int terrain_axis_texture(int id, int axis, vec3 projection_normal, inout float scale) {
	int top = top_texture_slots[id];
	if (axis == 1 && top > 0 && projection_normal.y >= 0.0) { scale = top_uv_scales[id]; return top - 1; }
	return id;
}

// Signed material relief in metres along the terrain normal, before the renderer's
// displacement strength and camera fade. The projections match terrain_surface_evaluate():
// same base point, smooth normal and per-material axis weights. The cache may
// filter each source height over its projected cell footprint before blending.
float terrain_material_relief(vec3 base_point, vec3 projection_normal, float far_mix) {
	ivec4 ids; vec4 weights; float discarded;
	terrain_blend(base_point.xz, ids, weights, discarded);
	float height_detail = 0.0;
	mat3 frames[3];
	for (int axis = 0; axis < 3; axis++) { frames[axis] = terrain_triplanar_frame(axis, projection_normal); }
#ifdef STRATA_RELIEF_CELL_SIZE
	vec2 gradient = -projection_normal.xz / max(projection_normal.y, 0.0001);
	vec3 cell_dx = vec3(1.0, gradient.x, 0.0) * STRATA_RELIEF_CELL_SIZE;
	vec3 cell_dy = vec3(0.0, gradient.y, 1.0) * STRATA_RELIEF_CELL_SIZE;
#endif
	// reliefs: each material's displaced height; the top set's projection uses its own strength.
	vec4 reliefs = vec4(0.0); vec4 blend_heights = vec4(0.5); vec4 contrasts = vec4(0.0); vec4 biases = vec4(0.0);
	for (int slot = 0; slot < 4; slot++) {
		if (weights[slot] > 0.0) {
			int id = ids[slot];
			vec3 axis_weights = terrain_projection_weights(projection_normal, triplanar_sharpnesses[id], projection_modes[id]);
			blend_heights[slot] = 0.0;
			for (int axis = 0; axis < 3; axis++) {
				float axis_weight = axis_weights[axis];
				if (axis_weight > 0.0) {
					float axis_scale = uv_scales[id];
					int tid = terrain_axis_texture(id, axis, projection_normal, axis_scale);
					float strength = tid != id ? top_material_displacement[id] : material_displacement[id];
					vec2 uv = terrain_triplanar_uv(frames[axis], base_point) * axis_scale;
#ifdef STRATA_RELIEF_CELL_SIZE
					vec2 dx = terrain_triplanar_uv(frames[axis], cell_dx) * axis_scale;
					vec2 dy = terrain_triplanar_uv(frames[axis], cell_dy) * axis_scale;
					vec3 corner_weights;
					vec2 sampled_alpha = vec2(terrain_bombed(id) ? terrain_bomb_ormh(tid, id, uv, dx, dy, corner_weights).a : terrain_ormh_grad(tid, uv, dx, dy).a);
					if (far_mix > 0.0) { sampled_alpha.y = terrain_ormh_grad(tid, uv * far_uv_factor, dx * far_uv_factor, dy * far_uv_factor).a; }
#else
					vec2 sampled_alpha = vec2(terrain_bombed(id) ? terrain_bomb_height_lod(tid, id, uv, 0.0) : terrain_ormh_lod(tid, uv, 0.0).a);
					if (far_mix > 0.0) { sampled_alpha.y = terrain_ormh_lod(tid, uv * far_uv_factor, 0.0).a; }
#endif
					blend_heights[slot] += mix(sampled_alpha.x, sampled_alpha.y, far_mix) * axis_weight;
					reliefs[slot] += (mix(terrain_finite_height(sampled_alpha.x), terrain_finite_height(sampled_alpha.y), far_mix) - 0.5) * strength * axis_weight;
				}
			}
			contrasts[slot] = height_blend_contrasts[id]; biases[slot] = height_blend_biases[id];
		}
	}
	weights = terrain_height_blend_weights(weights, blend_heights, contrasts, biases);
	for (int slot = 0; slot < 4; slot++) {
		if (weights[slot] > 0.0) { height_detail += reliefs[slot] * weights[slot]; }
	}
	return height_detail;
}

// The blended terrain material at a terrain position. base_point is the undisplaced surface
// point, point_dx/point_dy its screen (or cache texel) derivatives, projection_normal the
// continuous RF normal and geometric_normal the lighting normal the detail is reoriented onto.
// Returns linear albedo before the terrain macro tint, AO/roughness/metallic after the
// per-material roughness remap, the unit terrain-local normal and the emission.
//
// With STRATA_MATERIAL_HOOKS defined (StrataMaterial.custom_fragment_code; the host defines
// strata_material_has_hook() and strata_material_hook() before this file), each material with
// code is completed by it before the blend. view, world_position and screen_uv fill its
// StrataContext: the fragment's in the terrain shader; in the surface cache fill, which has no
// camera, straight up, the terrain-local point and the screen centre.
void terrain_surface_evaluate(vec2 position, vec3 base_point, vec3 point_dx, vec3 point_dy,
		vec3 projection_normal, vec3 geometric_normal, float far_mix,
		vec3 view, vec3 world_position, vec2 screen_uv,
		out vec3 color, out vec3 orm, out vec3 final_normal, out vec3 emission, out float discarded) {
	ivec4 ids; vec4 weights;
	terrain_blend(position, ids, weights, discarded);
	color = vec3(0.0); orm = vec3(0.0); emission = vec3(0.0);
	mat3 frames[3];
	for (int axis = 0; axis < 3; axis++) { frames[axis] = terrain_triplanar_frame(axis, projection_normal); }
	// Cache the RGBA ORMH projections before weighting the other families. Each
	// material's axis weights are shared by all families and by height competition.
	// Exactly zero axis weights are skipped; no threshold is applied.
	vec4 packed_samples[4]; vec3 slot_axis_weights[4]; vec4 heights = vec4(0.5); vec4 contrasts = vec4(0.0); vec4 biases = vec4(0.0);
	// Corner weights of the bombed ORMH reads (terrain_bombed()), per slot and axis, for the colour
	// and normal reads of the second pass.
	vec3 cell_weights[12];
	for (int i = 0; i < 12; i++) { cell_weights[i] = vec3(0.0); }
	for (int slot = 0; slot < 4; slot++) {
		packed_samples[slot] = vec4(0.0); slot_axis_weights[slot] = vec3(0.0);
		if (weights[slot] > 0.0) {
			int id = ids[slot]; float scale = uv_scales[id];
			vec3 axis_weights = terrain_projection_weights(projection_normal, triplanar_sharpnesses[id], projection_modes[id]);
			slot_axis_weights[slot] = axis_weights;
			for (int axis = 0; axis < 3; axis++) {
				float axis_weight = axis_weights[axis];
				if (axis_weight > 0.0) {
					float axis_scale = scale;
					int tid = terrain_axis_texture(id, axis, projection_normal, axis_scale);
					vec2 uv = terrain_triplanar_uv(frames[axis], base_point) * axis_scale;
					vec2 dx = terrain_triplanar_uv(frames[axis], point_dx) * axis_scale; vec2 dy = terrain_triplanar_uv(frames[axis], point_dy) * axis_scale;
					vec4 projected;
					if (terrain_bombed(id)) {
						vec3 corner_weights;
						projected = terrain_bomb_ormh(tid, id, uv, dx, dy, corner_weights);
						cell_weights[slot * 3 + axis] = corner_weights;
					} else { projected = terrain_ormh_grad(tid, uv, dx, dy); }
					if (far_mix > 0.0) { projected = mix(projected, terrain_ormh_grad(tid, uv * far_uv_factor, dx * far_uv_factor, dy * far_uv_factor), far_mix); }
					packed_samples[slot] += projected * axis_weight;
				}
			}
			heights[slot] = packed_samples[slot].a;
			contrasts[slot] = height_blend_contrasts[id]; biases[slot] = height_blend_biases[id];
		}
	}
	weights = terrain_height_blend_weights(weights, heights, contrasts, biases);
#ifdef STRATA_MATERIAL_HOOKS
	vec3 hooked_normal = vec3(0.0);
	StrataContext context;
	context.position = base_point;
	context.world_position = world_position;
	context.view = view;
	context.geometric_normal = geometric_normal;
	context.screen_uv = screen_uv;
#endif
	// Tangent-space detail is accumulated per projection axis across materials;
	// reorientation is linear in it, so each axis is reoriented once below.
	vec3 axis_details[3];
	for (int axis = 0; axis < 3; axis++) { axis_details[axis] = vec3(0.0); }
	for (int slot = 0; slot < 4; slot++) {
		if (weights[slot] > 0.0) {
			int id = ids[slot]; float scale = uv_scales[id];
			vec3 axis_weights = slot_axis_weights[slot];
#ifdef STRATA_MATERIAL_HOOKS
			// A material with code is completed on its own before the blend.
			bool hooked = strata_material_has_hook(id);
			vec3 slot_color = vec3(0.0); vec3 slot_normal = vec3(0.0);
#endif
			for (int axis = 0; axis < 3; axis++) {
				float axis_weight = axis_weights[axis];
				if (axis_weight > 0.0) {
					float axis_scale = scale;
					int tid = terrain_axis_texture(id, axis, projection_normal, axis_scale);
					vec2 uv = terrain_triplanar_uv(frames[axis], base_point) * axis_scale;
					vec2 dx = terrain_triplanar_uv(frames[axis], point_dx) * axis_scale; vec2 dy = terrain_triplanar_uv(frames[axis], point_dy) * axis_scale;
					vec3 sampled_color; vec2 near_rg;
					if (terrain_bombed(id)) {
						vec3 corner_weights = cell_weights[slot * 3 + axis];
						sampled_color = terrain_bomb_color(tid, id, uv, dx, dy, corner_weights);
						near_rg = terrain_bomb_normal_rg(tid, id, uv, dx, dy, corner_weights);
					} else {
						sampled_color = terrain_color_grad(tid, uv, dx, dy).rgb;
						near_rg = terrain_normal_grad(tid, uv, dx, dy).rg * 2.0 - 1.0;
					}
					vec3 near_normal = vec3(near_rg, sqrt(max(0.0, 1.0 - dot(near_rg, near_rg))));
					if (far_mix > 0.0) {
						sampled_color = mix(sampled_color, terrain_color_grad(tid, uv * far_uv_factor, dx * far_uv_factor, dy * far_uv_factor).rgb, far_mix);
						vec2 far_rg = terrain_normal_grad(tid, uv * far_uv_factor, dx * far_uv_factor, dy * far_uv_factor).rg * 2.0 - 1.0;
						vec3 far_normal = vec3(far_rg, sqrt(max(0.0, 1.0 - dot(far_rg, far_rg))));
						near_normal = mix(near_normal, far_normal, far_mix);
					}
#ifdef STRATA_MATERIAL_HOOKS
					// Reorientation is linear in detail, so this material's own sum
					// equals its share of the per-axis accumulation below.
					if (hooked) {
						slot_color += sampled_color * axis_weight;
						slot_normal += terrain_reoriented_normal(frames[axis], geometric_normal, near_normal * axis_weight);
						continue;
					}
#endif
					color += sampled_color * (weights[slot] * axis_weight);
					axis_details[axis] += near_normal * (weights[slot] * axis_weight);
				}
			}
			vec3 sampled_orm = packed_samples[slot].rgb;
			sampled_orm.g = clamp(sampled_orm.g * material_roughness_scales[id] + material_roughness_biases[id], 0.0, 1.0);
#ifdef STRATA_MATERIAL_HOOKS
			if (hooked) {
				float normal_length = length(slot_normal);
				StrataSurface surface = StrataSurface(slot_color, normal_length > 0.00000001 ? slot_normal / normal_length : geometric_normal, sampled_orm.g, sampled_orm.b, sampled_orm.r, vec3(0.0));
				context.uv = base_point.xz * scale; context.axis_weights = axis_weights;
				context.weight = weights[slot]; context.height = packed_samples[slot].a; context.id = id;
				strata_material_hook(id, surface, context);
				float written_length = length(surface.normal);
				// An unchanged normal restores this material's exact contribution.
				vec3 written_normal = written_length > 0.00000001 ? surface.normal / written_length : geometric_normal;
				color += surface.albedo * weights[slot];
				hooked_normal += written_normal * (max(normal_length, 0.00000001) * weights[slot]);
				sampled_orm = vec3(surface.ao, surface.roughness, surface.metallic);
				emission += surface.emission * weights[slot];
			}
#endif
			orm += sampled_orm * weights[slot];
		}
	}
	// An unassigned authoring stage has no repeating source or displacement.
	// Show a neutral surface while retaining the normal terrain lighting.
	if (dot(weights, vec4(1.0)) <= 0.0) {
		color = vec3(0.45); orm = vec3(1.0, 0.94, 0.0);
	}
	// Each projection's detail is reoriented onto the lighting normal, so a flat
	// normal map reproduces it exactly for every sharpness and crease setting.
	final_normal = vec3(0.0);
	for (int axis = 0; axis < 3; axis++) { final_normal += terrain_reoriented_normal(frames[axis], geometric_normal, axis_details[axis]); }
#ifdef STRATA_MATERIAL_HOOKS
	final_normal += hooked_normal;
#endif
	float final_length_squared = dot(final_normal, final_normal);
	final_normal = final_length_squared > 0.00000001 ? final_normal * inversesqrt(final_length_squared) : geometric_normal;
}
