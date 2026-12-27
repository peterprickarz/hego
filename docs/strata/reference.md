# Strata reference

Conventions and settings in one place. The Strata classes themselves (`StrataTerrain3D`,
`StrataLayer`, `StrataBake` and so on) document their members in the inspector and in
Godot's built-in help. The bridge classes are in the class reference:
{ref}`HEGoStrataInput<class_HEGoStrataInput>`,
{ref}`HEGoStrataOutput<class_HEGoStrataOutput>` and
{ref}`HEGoStrataInputSettings<class_HEGoStrataInputSettings>`.

## Channels

Any name is a valid channel; layers store and compose whatever you paint or cook. These
names have a meaning to Strata:

| Channel | Meaning | Notes |
| --- | --- | --- |
| `height` | terrain height in metres | The stack starts from a flat 0. |
| `hole` | 1 cuts the cell out of rendering, collision and navigation; 0 is solid | Mask; Replace only. |
| `nav_exclusion` | 1 removes the cell from navigation only | Mask; Replace only. |
| `footpath` | 0 to 1 trail network, 1 on the centreline, 0 off the trail | Cooked by `HEGo_IslandErosion`; for [navigation profiles](#navigation-profile-rules). |
| `terrain_tint_r`, `terrain_tint_g`, `terrain_tint_b` | linear multiplier on material colour | Neutral 1, range 0 to 2. |
| `terrain_ao` | multiplier on ambient and indirect light | Neutral 1, range 0 to 1. |
| the names in `editor_material_channels` | the weight of the material with the same index in `editor_materials` | Zero or positive. The island calls them `material_<name>`. |

Every other channel starts from 0, except the four tint and AO channels, which start from a
neutral 1 so a layer that paints only one of them leaves the others alone. The bake keeps
the tint and AO channels as one terrain-wide map whenever a layer owns any of them.

**Masks** are categorical. A cell of the bake is masked as soon as any part of it is
covered by a masked region, so holes grow to whole bake cells and a narrow hole never
disappears. A higher layer that paints 0 restores ground over a lower layer's hole. Cooked
mask channels must be exactly 0 or 1, unless you pass
`"cell_masks": {"continuous_channels": PackedStringArray(["hole"])}` to the bake, which
thresholds them at 0.5 (or at your own value in `thresholds`).

**Holes in rendering** are cut in the vertex shader: a mesh vertex inside or on the edge of a
hole cell is dropped with every triangle that uses it, so a rendered hole covers all of its cells
and at most one vertex spacing more (`displacement_vertex_spacing` near the camera, wider in
distant LOD rings). The terrain shader has no `discard`, which keeps the depth prepass and shadow
passes on early depth testing; the vertex hole lookups run only while a loaded region or the
coarse hole map has a hole cell.

## Composition

Each layer composes each channel in one mode, set in its `composition_modes` (missing
channels use Replace):

| Mode | Value | Result where the layer owns samples |
| --- | --- | --- |
| Replace | `StrataLayer.Composition.REPLACE` (0) | the layer's value |
| Add | `StrataLayer.Composition.ADD` (1) | the value below plus the layer's value |

Ownership is per sample. Between owned and unowned samples the layer blends in smoothly by
its interpolated coverage; unowned values never leak in. An owned sample counts even when
its value equals what is below it, so painting the same height still pins it.

A cook sets the composition of each channel it publishes from `hegostrata_composition`.

## Contribution layers

A procedural layer with a positive `contribution_spacing` is a *contribution layer*: many
independent producers (for example one HEGo node per river) each own a bounded contribution
to it, and the layer's result is their merge. Use it when producers are independent and you
want to recook one of them without recooking, or re-publishing, the others.

| Property | Meaning |
| --- | --- |
| `contribution_spacing` | metres between lattice samples; 0 makes an ordinary procedural layer |
| `contribution_origin` | terrain-local X/Z of lattice index (0, 0); contributions must not start before it, so set it to the terrain's lower corner (`base_bounds.position`) |
| `contribution_rules` | `{channel: {"merge": rule, "composition": "replace" or "add"}}`; a channel without a rule is refused |
| `contributions` | the contributions by contributor key (`StrataContribution`), written only by `StrataContributions` |

Every contribution's volumes must lie on the lattice (axis-aligned steps of
`contribution_spacing`, origin a whole number of steps from `contribution_origin`). Merge
rules combine only the contributions that own a sample; the terrain below is never read:

| Rule | Overlapping contributions give |
| --- | --- |
| `min` | the lowest value: overlapping river beds keep the deepest |
| `max` | the highest value: overlapping masks keep the strongest |
| `sum` | the sum: overlapping additive deltas accumulate |
| `priority` | the value of the contribution with the highest priority (then key) |

A rule does not cut into the terrain by itself. A bed that cuts in is an `add` channel of
negative deltas merged with `min`, or a `replace` height that owns only the bed.

A cook replaces only its own contribution. The layer is recombined natively
(`StrataLayerData.merge_tiles`) on just the 256 × 256 sample tiles the old or new
contribution covers; where no contribution owns a sample any more, the sample is removed,
so the layers below show again. Moving or deleting a contribution therefore restores the
terrain it covered exactly, and tiles no contribution touched keep their bytes. An empty
result (an explicit-empty marker, or volumes that own no sample) or
`StrataContributions.remove(layer, key)` removes a contribution.

A commit is all or nothing across its target layers: the touched tiles of every target and
channel are first merged into scratch tiles and every target is checked
(`StrataLayerData.take_tiles` with `apply` false), and only then are the prepared tiles moved
into the layers. A merge that fails on one target (an overflowing `sum`, the tile budget)
therefore changes no target, and a layer's merged result always equals the merge of its
registered contributions.

Each contribution is checked like a complete cook: a stale input snapshot, a newer cook by the
same contributor, a target that is also an input, a changed lattice or rule set, or an
invalid volume rejects it, and the previous contribution and merged result stay. Cooks by
other contributors do not make it stale. For cycle detection a contribution layer reads what
its committed contributions read plus what its cooks in flight read; a rejected or stale cook
drops its own reads, and the contributor's last committed reads stay. Restoring a contribution
for undo replaces its committed reads and drops its superseded cook's pending reads; an undo
that would introduce a dependency cycle is refused. A contribution layer cannot be the target of an
ordinary (complete-field) publication, and a cook cannot target both kinds of layer. The
layer is stale while any contribution is; contributions loaded from disk are stale until
their producers cook again.

The editor preview is told which tiles changed, in which channels
(`StrataEditorPreview.refresh_areas`, once per terrain for a commit to several of its layers),
and recomposes only those parts of the regions, far levels and coarse maps; untouched regions
keep their cache. The runtime bake is told too; see
[Local runtime updates](#local-runtime-updates).

`StrataContributions.begin(host, key, layers, inputs, context)` and `commit(ticket, results)`
are the scripting API (the results have the shape `StrataProcedural.commit_fields` takes);
HEGo publishes through them automatically, see [Strata and Houdini](houdini.md#shared-contribution-layers).
A `raw` snapshot of a contribution layer covers just the rectangle its contributions own, at
its lattice position, so a small contribution far from `contribution_origin` stays a small
input.

Merging happens in `StrataLayerData.merge_tiles`, which takes plain index-lattice resources: it
does not know physical lattices and merges whatever it is given. Lattice alignment (spacing,
origin, axis alignment) is the caller's contract, which `StrataContributions` enforces before any
merge; call `merge_tiles` directly only with sources on the target's own index lattice.

### Lifecycle

Contributions change only through `StrataContributions`; producers leaving the tree never
remove them (closing or switching a scene does that too). The caller decides:

| Call | Effect |
| --- | --- |
| `remove(layer, key)` | removes the contribution and restores what it covered; a cook of it in flight becomes stale |
| `set_enabled(layer, key, enabled)` | keeps a contribution stored but out of the merge (recooks keep it disabled) |
| `replace(layer, key, contribution)` | puts back an earlier `StrataContribution` (or removes it for `null`) as a new revision: for undo, keep `layer.contributions.get(key)` before a change and pass it back |
| `HEGoStrataOutput.retire(host)` | removes every contribution an HEGo node made, for the user action that deletes the node |

## Local runtime updates

A published bake can take a local change without a full bake. `StrataTerrain3D.update_runtime_regions(areas, options)`
(or `StrataBake.update_regions`) recomposes only the bake regions whose maps sample within
reach of `areas` (terrain-local rectangles of changed samples): each area grown by (apron + 1)
texels of the most coarsely scaled map, which covers normals and cell masks. A region is
recomposed whole with the full bake's own composition, mips and validation, so it equals a full
bake; the coarse maps are re-stitched from those regions only, and extrema are updated. Every
other region keeps its object, its file and its resident state.

Contribution commits record their changed areas on the terrain. `publish_runtime_changes()`
publishes them; with `runtime_local_updates` on (Runtime group) each commit publishes at once.
Publishing *claims* the recorded layers: when nothing else changed since the bake, the bake is
current afterwards. Any other edit (a painted layer, a disabled layer, a reorder) keeps it
stale until a full bake, even though the regions were updated. Options: `claim_layers`,
`max_regions` (refuse above that many regions) and `allow_stale_procedural`.

A local update is refused, asking for a full bake, when the bake predates local updates, used
precompiled heights or explicit cell masks, or the spec a full bake would now produce (bounds,
spacing, region size, maps, material channels, macro) differs from the bake's. It never turns
into a full bake on its own; the report says how many of how many regions it recomposed.

With a storage directory, new, uniquely named region files are written first and the runtime
manifest is replaced last (one rename); superseded region files remain for other saved references. A failure
removes the new files and keeps the previous bake in memory and on disk. Embedded bakes are
updated in memory (and saved whole when they live in the storage directory).

Followers react to `StrataTerrain3D.runtime_regions_updated(regions, areas, coarse_changed)`:

| Follower | Refresh |
| --- | --- |
| `StrataRegionStreamer` | rebinds updated resident regions into their existing slots and patches affected coarse texels; a threaded load of an old file is discarded and loaded again |
| `StrataCollision` | rebuilds only the resident chunks over the updated regions (new shapes built before any is swapped) |
| `StrataNavigation` | rebakes requested tiles whose padded bake sources reach the updated regions, including formerly empty tiles; tracked navigation releases them for the next tracking step |

A `StrataRenderer` configured directly from runtime data follows the same update signal. Both
paths preserve unrelated surface-cache pages and texture bindings. Coarse textures upload in
place, with only intersecting surface pages and patch bounds invalidated. A height-encoding
range change still requires a global surface-cache refresh. Renderers which missed or failed
an update remain stale and appear in the update report; reconfigure them to recover.

## Layer and terrain state

| Property | On | Meaning |
| --- | --- | --- |
| `procedural` | `StrataLayer` | the layer holds cooked results rather than painted samples |
| `procedural_stale` | `StrataLayer` | the cooked result is out of date and needs a recook |
| `procedural_status` | `StrataLayer` | what happened last, or why the layer is stale |
| `producer_id`, `producer_path` | `StrataLayer` | the `HEGoNode3D` that published the result |
| `enabled` | `StrataLayer` | whether the layer takes part in the stack |
| `runtime_data` | `StrataTerrain3D` | the published bake |
| `runtime_bake_stale` | `StrataTerrain3D` | the stack changed since the bake; also `is_runtime_bake_stale()` and the `runtime_bake_stale_changed(stale)` signal |
| `playback_only` | `StrataTerrain3D` | set by a game from a script before the terrain is ready when it only plays the bake: the saved results of the layers aren't loaded, which saves loading time and memory; sampling the stack or baking needs `StrataStorage.load_layers()` first (not saved with the scene) |
| **Bake runtime data** | `StrataTerrain3D` | inspector button, Runtime group: `bake_runtime()`, a `StrataBake.bake` with cell masks that accepts saved cooks and publishes the result |
| **Add collision** / **Add navigation** / **Add runtime renderer** | `StrataTerrain3D` | inspector buttons, Runtime group: `add_collision()`, `add_navigation()`, `add_runtime_renderer()` add child nodes that follow the terrain's bake |
| material channel values | composition | a material channel is coverage: values below 0 count as 0 (a channel painted as a generic signed channel can be mapped later), relative values above 1 are normalized against the other channels; non-finite values fail the bake |
| `follow_terrain` | `StrataCollision`, `StrataNavigation` | use and follow the parent terrain's bake when `data` is empty (default on) |
| `track_target` / `track_targets` / `track_group` | `StrataCollision`, `StrataNavigation` | actors that need ground or navigation: one path, an array of paths, and a scene group whose Node3D members are tracked (re-scanned when the group size changes, and every 30 ticks); all are combined, duplicates and invalid paths skipped |
| `track_radius` / `look_ahead` | `StrataCollision`, `StrataNavigation` | metres kept around each actor (default 96); seconds of velocity added to an actor's planning point (default 0, velocity of a CharacterBody3D or RigidBody3D, else measured between ticks) |
| `track_immediate` | `StrataCollision` | chunks within this many metres of an actor (default 24) are built on the physics tick on which it enters a new chunk, the rest of `track_radius` one per tick, nearest first; the actor's own chunk is always built at once |
| `auto_prepare` / `auto_bake` | `StrataCollision` / `StrataNavigation` | without any tracked actor, cover the whole terrain when it fits the chunk or tile budget, otherwise warn once (default on) |
| `auto_start` | `StrataRegionStreamer` | start on ready from the parent terrain's bake and materials, with a sibling `StrataRenderer` and the viewport camera when unset (default on; never in the editor or headless) |
| `loads_per_frame` / `binds_per_frame` | `StrataRegionStreamer` | region files requested per frame (default 2); loaded regions handed to the renderer per frame (default 1), which spreads the uploads while the camera moves. At the start and after a jump of more than one region every loaded region is handed over at once |

## Regions

The editor view and the bake store a terrain as square regions. These `StrataTerrain3D`
properties (the *Regions* group) set them:

| Property | Default | Meaning |
| --- | --- | --- |
| `region_spacing` | 1.0 | metres between samples of the region maps: heights, holes and material IDs and weights. The tint and AO map uses about 4 m. `editor_compile_spacing` is an alias |
| `region_cells` | 0 | cells per region side. 0 is automatic: the largest power of two at or below 256 and the terrain's smaller side in cells, at least 16 (64 m at 1 m gives 64, 4 km gives 256). Otherwise a power of two from 16 to 4096 |

`StrataBake` takes both from the terrain unless its options say otherwise, so a bake of the
default settings uses the regions you see in the editor.

Memory: with materials, a 256-cell region at 1 m is about 0.9 MB of video memory at full
resolution (height 0.27 MB, material IDs 0.27 MB, material weights 0.27 MB, holes 0.07 MB,
tint 0.04 MB) plus a CPU copy for sampling. Only the regions near the camera are held at
full resolution: farther regions use a reduced level and the rest of the terrain draws from
one coarse map set, so resident video memory depends on the streaming budgets, not on the
terrain size (about 48 MB for the 4 km island, about 51 MB for an 8 km terrain at 1 m).
Halving `region_spacing` quadruples the size of each region's data on disk.

## Bridge attributes

Primitive attributes on heightfield volumes exchanged with Houdini:

| Attribute | Direction | Meaning |
| --- | --- | --- |
| `hegostrata_layer_path` | out | the procedural layer to publish into; marks the volume as Strata's |
| `hegostrata_channel` | in, out | the channel; on a companion, the channel it belongs to |
| `hegostrata_role` | in, out | `value`, `ownership`, `coverage`, or `empty` for an empty-result marker |
| `hegostrata_composition` | in, out | `replace` or `add` |
| `hegostrata_empty` | out | 1 on an empty-result marker |
| `hegostrata_contribution_priority` | out | integer order of a contribution for the `priority` merge rule (default 0) |
| `hegostrata_snapshot_mode` | in | `cumulative` or `raw` |
| `hegostrata_resampled_spacing` | in | the spacing an input channel was resampled to |
| `_hego_node_path` | in | the source layer's node path |

The input row settings, as stored in a `HEGoNode3D`'s `input_stash`:

| Setting | Default | Meaning |
| --- | --- | --- |
| `terrain_mode` | `cumulative` | `cumulative` or `raw` |
| `terrain_channels` | `height` | channel names, as a comma-separated string or a `PackedStringArray`; empty sends all |
| `terrain_spacing` | 0 | cumulative resampling spacing in metres; 0 keeps the layer's grid |
| `terrain_channel_spacings` | none | per-channel cumulative spacings, `{channel: metres}` |
| `terrain_max_samples` | 64 Mi | the input's sample budget, at most 512 Mi |
| `terrain_compact_empty` | false | send an unpainted raw channel as a single empty sample instead of a full-size empty grid |

## Bake options

Options of `StrataBake.bake(terrain, options)` and `StrataBake.compile()`:

| Option | Default | Meaning |
| --- | --- | --- |
| `spacing` | the terrain's `region_spacing` | metres between baked samples; `base_bounds` must be a whole number of them |
| `region_cells` | the terrain's `region_cells` | cells per region side, a power of two from 16 to 4096; 0 is automatic |
| `cell_masks` | off | `true` bakes the `hole` and `nav_exclusion` channels; a dictionary passes mask options such as `continuous_channels` and `thresholds` |
| `holes`, `nav_exclusions` | none | explicit cell masks instead of `cell_masks`: an image or bytes of (width − 1) × (height − 1) cells |
| `material_ids`, `material_weights` | none | packed material controls: an RGBA8 ID image and an RGBAF or RGBAH weight image, both covering the terrain at the bake's spacing |
| `macro` | `"auto"` | the tint and AO map: `"auto"` when a layer owns a tint or AO channel, `true` always, `false` never, or a dictionary with a `spacing` (default 4 m) |
| `channels` | none | extra channels to keep in the bake for `StrataRuntimeData.sample_channel()` and for navigation profile rules |
| `nav_profiles` | none | an array of `{"name": StringName, "rule": Dictionary}`; one walkability mask per name, one byte per cell. `default` is reserved: it is always the `nav_exclusion` mask. A rule that is invalid, or reads a channel the bake does not keep, fails the bake |
| `allow_stale_procedural` | false | bake stale or loaded procedural results as they are; the report lists them |
| `max_runtime_bytes` | 512 MiB | the size budget of a bake saved inside the scene, at most 512 MiB |
| `bake_batch` | 32 | regions baked and written together when the terrain has a storage directory |
| `lod_level` | 2 | first detail level kept in the reduced-detail region files |
| `max_directory_bytes` | 64 GiB | upper bound for the files of a bake saved to the storage directory |
| `mip_levels` | 3 | levels per map in every region; raised so the far level and the coarse maps exist |
| `far_level` | 2 | the level `StrataRegionStreamer` draws distant regions at |
| `coarse_max_side` | 1024 | longest side, in cells, of the terrain-wide coarse maps every bake stores for the streamer |

`bake()` returns `{ok, data, report}` or `{ok: false, message}`. Options of
`StrataBake.export_runtime()` and `save_runtime_scene()`: `collision` and `navigation`
(`true` or a dictionary of node properties), `name`, `share_data` (reference the
terrain's bake instead of copying it), `allow_stale_bake`, and for `save_runtime_scene()`,
`data_path` to save the bake as its own resource.

## Navigation profile rules

A rule is a Dictionary that is true where a cell is walkable. Each Dictionary is exactly
one of these forms; unknown keys, wrong types and empty lists are errors.

| Form | Walkable where | Notes |
| --- | --- | --- |
| `{"channel": name, "min": x, "max": y}` | the channel is within the range | `min` and/or `max`, inclusive. The channel must be in the bake's `channels`. |
| `{"height_min": x, "height_max": y}` | the height is within the range | Either or both, in metres. |
| `{"slope_min": x, "slope_max": y}` | the slope is within the range | Either or both, in degrees from 0 to 90. The steeper of the cell's two triangles counts. |
| `{"exclusion": true}` | the cell is not in the `nav_exclusion` mask | The mask's own per-cell value. |
| `{"not": rule}` | the inner rule is false | |
| `{"all": [rules]}` | every inner rule is true | Non-empty list. |
| `{"any": [rules]}` | at least one inner rule is true | Non-empty list. |

Channel and height tests use the mean of the cell's four corner samples. A 0/1 channel meant
as a category should use `"min": 0.5`, which means at least two corners are set. One rule may
contain at most `StrataNavProfiles.MAX_TERMS` (8) distinct tests.

Runtime API:

| Member | Meaning |
| --- | --- |
| `StrataRuntimeData.get_nav_profile_names()` | the profile names, including `default` |
| `StrataRuntimeData.has_nav_profile(name)`, `get_nav_profile_rule(name)` | whether a profile exists, and the rule it was baked from |
| `StrataRuntimeData.is_nav_blocked_cell(cell, profile)` | whether the cell is a hole or blocked for that profile |
| `StrataRuntimeData.sample_channel(name, position, interpolation)` | `{ok, status, value, coverage}` for a retained channel; `has_channel(name)` tests for one |
| `StrataTerrain3D.sample_runtime_channel(name, world_position)` | the same, in world space |
| `StrataRuntimeData.sample_materials(position, interpolation)` | `{ok, status, ids, weights, channels, dominant, coverage}`: the blended material ids at a position, heaviest first, with their channel names from `material_channels`; `has_materials()` tests for the maps |
| `StrataTerrain3D.sample_runtime_materials(world_position)` | the same in world space, plus `materials` (the `StrataMaterial` of each id), `material` (the dominant one) and its `surface_type` |
| `StrataTerrain3D.runtime_surface_type(world_position)` | the dominant material's `surface_type` under a point, or empty |
| `StrataCollision.surface_type_at(world_position)` | the same through the collision body a ray or contact reported |
| `StrataMaterial.surface_type` | the material's gameplay tag (footsteps, impacts), the analogue of a physical material; rendering ignores it |
| `StrataMaterial.projection` | `BIPLANAR` (default: the two dominant axes at each point), `SIDES` (X and Z only) or `TOP` (Y only): the axes this material's textures project along. A saved `TRIPLANAR` (0) loads as `BIPLANAR` |
| `StrataNavigation.profile` | the profile this node bakes; default `default`. A profile missing from the data is reported by the bake |
| `StrataNavigation.navigation_layers` | the layer bits of this node's regions; agents choose a population with them |

## World-space AO overlay

Optional contact shadows on the terrain from objects standing on it (ground cover, props,
plants), baked per square world tile and streamed around the camera. Off by default: a terrain
without an overlay node draws exactly as before (the shader tests one uniform bool).

**Renderer.** `StrataRenderer.set_ao_overlay(layers, table, origin, tile_size, settings)` binds a
2D-array `TextureLayered` of single-channel occlusion maps (1 = unoccluded; a `Texture2DArray`,
or a `Texture2DArrayRD` whose layers are written on the GPU) and a lookup table (one R8
texel per world tile: layer + 1, 0 = no map). World XZ is split into tiles of `tile_size` metres
from `origin`. The terrain's AO is multiplied by `mix(1, overlay, ao_strength)` and its albedo by
`mix(1, overlay, albedo_strength)`, and its roughness moves towards 1 by
`(1 − overlay) × roughness_strength` (ground under cover is littered and sheltered, so it does not
share the open ground's sheen); the overlay fades to 1 between `fade_start` and `fade_end`
metres from the camera (defaults: AO 1, albedo 0, roughness 0, 40 to 60 m). The `mip_scale`
setting (default 1, at least 1) multiplies the overlay's texture gradients, so 2, 4 and 8 sample
it one, two and three mip levels coarser: a way to see how a lower bake resolution would look
before rebaking at it. `clear_ao_overlay()` turns it off;
it is runtime state and is not saved. Textures are updated in place to stream tiles.

**Baker.** `StrataAOOverlayBaker` rasterizes blobs on the GPU (a local `RenderingDevice` compute
pass; needs Forward+ or Mobile, not headless) from the instances of `MultiMeshInstance3D` nodes
(their MultiMesh transforms) and `MeshInstance3D` nodes. A blob sits at the mesh's AABB centre;
its radius is `radius` (metres at instance scale 1) or `footprint` × half the mesh's larger
horizontal AABB side, times the instance's horizontal scale, clamped to `max_radius`. Its
occlusion is `strength × (1 − d²/r²)²`; blobs multiply, down to `floor`. A source's rule comes,
first match wins, from its `strata_ao` metadata (on the node or its mesh: `{radius or footprint,
strength}`; strength 0 excludes it), from `rules[key]` with key = an optional `classify(node)`,
the mesh file's base name or path, else from `default` (or the node is skipped). `max_range`
keeps only sources whose visibility range ends within it.

Procedural sources can set `options.blob_source` (or the overlay node's
`blob_source`) to a `Callable(Rect2) -> PackedFloat32Array`. Return world-space
`[x, z, radius, strength]` groups whose centres belong to the supplied tile.
These samples use the same GPU splat, persistent edge files and neighbour
rebakes as mesh sources; `procedural_blobs` reports their count. The provider
owns shape sampling, contact tests and any density normalization. This is useful
for shader-deformed splines whose MultiMesh transforms are packed curve data.

Instance stores that keep their transforms in packed arrays can set `options.raw_source` (or the
overlay node's `raw_source`) to a `Callable(Rect2) -> Dictionary` instead of building temporary
nodes. The baker passes the tile's world rectangle and splats the result on the GPU with the
same blob shape as mesh sources. The dictionary holds:

| Key | Contents |
| --- | --- |
| `transforms` | `PackedFloat32Array`, 12 floats per instance: the basis columns x, y and z, then the origin (each x, y, z) |
| `objects` | `PackedInt32Array`, one object index `k` per instance, in the same order |
| `rules` | `PackedFloat32Array`: first `origin.x, origin.y, origin.z, 0`, added to every instance origin (for example the store's world position), then 8 floats per object `k`: the mesh AABB centre x, y, z, half the larger horizontal AABB side, `radius`, `footprint`, `strength`, key index |
| `count` | the number of instances |
| `key_names` | `PackedStringArray`, the report name of each key index |

An instance's blob centre is the origin entry plus its origin plus its basis applied to the
object's AABB centre (the rotation and scale of the store itself are not applied). Its radius
is `radius` when positive, otherwise `footprint` × the half side, times the larger horizontal
length of the basis columns x and z, clamped to `max_radius`; the falloff is the mesh sources'.
An object with strength 0 is skipped; every other object's key index must be an index into
`key_names`. `rule_for()`, `max_range` and `classify` do not apply: the provider decides which
objects contribute and with which rule. Only instances whose blob centre lies in the tile are
drawn, so the provider may return everything near the rectangle. Those within
`2 × max_radius` of an edge are written to the tile's edge file like mesh instances, and the
tile report adds them to `instances` and, per key name, to `by_key`. `bake()` also returns
them as `raw_owned` and `raw_by_key`. Arrays shorter than `count` or a key index outside
`key_names` fail the bake with a message.

A tile coarser than 0.25 m per texel is rasterized at twice, four times ... its resolution
(until 0.25 m per texel or 1024²) and box-filtered down to its resolution, so sources smaller
than a texel keep their share of occlusion instead of growing to one texel. `bake()` returns
`image` null when there is nothing to bake (no instances and no blobs), with a histogram that
counts every texel as unoccluded.

**Tiles.** `bake_tile(layout, tile, roots, options)` writes `<directory>/tile_X_Z.res` (an R8
`Image`, mip 0, compressed; none when nothing is occluded) and `edges/tile_X_Z.f32` (the blobs
within `2 × max_radius` of the tile's edges). A tile owns the instances whose blob centre lies
in it and adds its neighbours' edge blobs; afterwards the `max_radius` band along the edges of
every neighbour that has an edge file is rebaked from those files, so seams agree in any bake
order. 2048² texels per 256 m tile (0.125 m) take 1-3 MB on disk.

**Node.** `StrataAOOverlay` (child of a `StrataTerrain3D`, or `terrain` set) streams the tiles
within `load_radius` of the camera on threads into `slots` array layers (mipmaps built on a
worker thread, one layer upload per frame, about 0.5 ms), frees those beyond `unload_radius`, and
binds every `StrataRenderer` child and the editor preview (`editor_preview`). With
`editor_from_layer` set to the stage the sources belong to, the editor preview draws the overlay
only while it shows that layer or a later one. Each slot costs
resolution² × 4/3 bytes of video memory (5.6 MB at 2048²); changing `slots` while tiles are
resident rebuilds the layer array and loads them again. `mip_scale` is passed to the renderers
as the `mip_scale` setting. `rebake_tiles(tiles)` (and the
inspector button **Rebake tiles near the camera**) bakes from the nodes in `source_group`
(default `strata_ao_sources`; a group on a parent covers its subtree, hand-placed objects
included) and from source providers: nodes in the group `strata_ao_source_providers` with
`get_ao_overlay_sources(rect) -> Array` of nodes, for streamed or unloaded content (nodes outside
the scene tree are freed after the bake). `get_stats()` reports residency, uploads and memory.

## Surface cache

A sparse virtual texture of the evaluated terrain surface (`StrataSurfaceCache`,
`strata_surface_cache.gd`), filled on the GPU from the terrain material. The terrain can shade
from it, reads its near displacement relief from it instead of sampling four materials per
vertex, and shows surface writers through it. Other shaders read the ground below a point from
it (rocks, cliffs and props that blend into the terrain). Off by default
(`StrataRenderSettings.surface_cache_enabled`); needs Forward+ or Mobile.

**Layout.** The cache covers the whole terrain in a mip chain. Mip 0 has one cell per material
texel (`surface_cache_texels_per_metre`, default 128: 1/128 m) and each further mip doubles the
cell; cells are world-aligned at every mip. A mip is cut into pages of
`surface_cache_page_size`² cells (default 128). Only the pages something reads are kept, in a
pool of `surface_cache_pool_pages` slots (default 1024) laid out in atlas textures. A slot is a
page with a border of 4 cells of its neighbours on every side, so filtering and corner heights
never leave the slot. A page table (one R16 texture with a mip per page mip, one texel per
page) holds each resident page's slot. It may not exceed 4096 texels per side: a terrain wider
than 4096 pages of mip 0 needs larger pages or fewer texels per metre, and the cache says so
in its status and stays off.

The surface and its heights are two such caches over the same pages (a page key names the
same ground in both), each with its pool, atlases and page table:

| Atlas (2D array) | Per cell |
| --- | --- |
| albedo, BC3 | sRGB albedo after the terrain tint map; A: roughness |
| normal, BC5 | terrain-local unit normal, x and z (y is positive) |
| height, RG16 unorm (height cache) | at the cell corner: R base height over the terrain's height range (snapped outward to 32 m, so about 1 cm per step over 600 m; 0 in holes), G the raw material relief before `displacement_strength` and the camera fade, over ±8 m |

The cache holds no ambient occlusion, metallic or writer coverage: the terrain is a
dielectric, and its large-scale occlusion comes from the macro map and the AO overlay at
shading time. The surface takes 2 bytes per cell, about 37 KB per slot of a 128-cell page
(136² cells), plus 3 MB of scratch layers for the encoder; the height cache 4 bytes per cell.

**Compression** (`surface_cache_compression`, default on). A page is filled into uncompressed
scratch layers; a compute shader then encodes each 4 × 4 cells into a BC3 and a BC5 block, and
`texture_copy()` moves the blocks into the compressed atlases. This adds about 5 % to the GPU
time of a page fill. Off, or on a device without the formats or the copy
(`stats.surface_cache.compressed`), the atlases are RGBA8 and RG16 and the fill writes them
directly: 8 bytes per cell. Godot samples these atlases without sRGB decoding, so readers
decode the albedo themselves. The normal is never RG8: Godot shows a two-channel 8-bit
RenderingDevice texture to shaders as luminance and alpha.

**Heights** (`surface_cache_height_pool_pages`, default 256; `surface_cache_height_min_mip`,
default 2). The height cache follows the surface pages the screen asks for. Within the parallax
radius (or the displacement radius) it holds the page of the same mip, though no finer than
its minimum mip: at 2, heights and relief have a quarter of the surface's cells per metre
each way and a sixteenth of its cells. Beyond that radius it holds the base height only as
fine as the terrain's height lattice (cells of half its spacing), which is all that readers of
the ground height (contact blends, the feedback pass's on-terrain test) need. Its page table
starts at the minimum mip.

**Block encoder (not used by the cache).** `StrataBlockEncoder`
(`strata_block_encoder.gd`) compresses regions of an RGBA8 texture array on the GPU into a
BC7 or BC5 texture array. A compute pass writes one 16-byte block per thread into an RGBA32UI
scratch texture, and `texture_copy()` moves the blocks into the target. Vulkan allows that copy
between formats of the same block size. Godot's D3D12 driver cannot create a BC texture that is
a copy destination: `StrataBlockEncoder.target_supported()` says so, and callers keep
uncompressed data there. BC7 tries modes 6 and 5, then mode 7 on the one partition (of the
first 16) that a line-fit estimate ranks best, plus modes 1 and 3 for opaque blocks, and keeps
the one with the least squared error. A texel's index comes from its projection onto the
palette's line. BC5 encodes two chosen source channels as BC4 blocks, in the 8-level form or
the 6-level form with exact 0 and 255. Measured on 24 resident 256-cell pages of a test terrain
(98,304 blocks, RX 9070 XT): BC7 took 0.8 to 1.1 ms, with a mean error of 2.94/255 against 3.29
for Godot's offline BC7 encoder and 19% of texels off by over 4/255 against 23%. BC5 took
0.45 ms for normals and 0.26 ms for roughness and metallic, slightly more accurate than Godot's
offline BC5. Call `free_resources()` on the render thread before the RenderingDevice goes away.

**Which pages are resident.** Three things request pages each frame:

- The screen. With `surface_cache_feedback` (default on) a compute pass after the opaque pass
  (`StrataVirtualTextureFeedback`, a `CompositorEffect`) reads the depth of one pixel per 8 × 8
  tile, a different one each frame, and reports the page under it at the two mips around its
  footprint plus `surface_cache_shading_lod_bias`. The depth holds every opaque surface, so a
  pixel requests pages only when it lies on or near the terrain: its height is compared with the
  cached ground height there, read from a deciding mip (cells of at most 0.5 m, never finer than
  the pixel's next mip) that the pixel always requests. Within about 1 m of the ground (more
  with distance and while only coarse heights are resident) it counts: a rock or a trunk base
  requests the ground it blends into, while canopies and the upper parts of trunks and props
  request nothing. On surfaces steeper than 60° the footprint is the pixel's extent in space
  rather than on the ground plane, which tends to zero there. `surface_cache_feedback` in the
  stats reports the sampled pixels rejected and those waiting for their deciding page. The renderer adds the effect to the compositor its
  camera renders with (the camera's, else the `WorldEnvironment`'s, created when there is
  none). In the editor each 3D viewport camera gets a compositor of its own with the scene's
  effects and the feedback, so nothing is written into the scene. With feedback off the pages
  around the camera are requested at every mip, whatever the view.
- The displaced mesh: the height pages of the mip matching `displacement_vertex_spacing`
  around the camera, since vertices cannot wait for the screen.
- The coarsest mips, which stay resident while they hold at most 64 pages together. Every
  lookup ends there at the latest.

At most `surface_cache_page_fills_per_frame` pages (default 8) are evaluated per frame,
coarse mips first. A full pool evicts the pages requested longest ago, never those requested
within one feedback cycle (the 64 frames in which the sampled pixel visits its whole tile, plus
two for the readback; two frames with feedback off): a still view keeps its pages. When one frame requests more than 85 % of the pool, the cache raises the lod bias
of every lookup until the requests fit (`stats.pressure_bias`): the surface gets softer instead
of pages going missing. It falls back once requests drop below 60 %. A 4K view at lod bias 0
requests about 1,500 to 2,500 pages, a 1440p view about a third of that. Terrain edits
(heights, holes, controls, region changes, macro and coarse maps) mark the pages over the
edited rectangle stale; they keep their content until evaluated again.

**Surface writers.** Meshes with a writer material (`StrataSurfaceWriter`) are drawn top-down and
composited over the terrain material by the same fill. A page a writer touches waits for its
writer tile and is evaluated once, with the writers, so a road never appears a moment after
its ground. Writers show at every distance, in the coarse mips too. The height cache has a
writer pass of its own, which draws tiles for its own, coarser pages and takes their relief.
See "Surface writers" in the addon's `README.md`.

**Background refresh.** While every requested page is resident and current or waits for its
writer tile, the cache draws the on-screen pages that writers touch again, in slot order,
`surface_cache_refresh_pages_per_frame` (default 2, 0 off) at a time. Each keeps its content
until its tile is drawn. Writer materials that change slowly (rain wetness set from a script,
say) reach the cache within one pass without an `invalidate()`; `stats.refresh_cycle_frames` is
the length of the last pass and `stats.refreshed_last_frame` the pages queued in the last frame.
Neighbouring pages are drawn at different moments, so a fast change shows page edges until the
pass is done: invalidate the writer for an instant change. Terrain-only pages change through
edits alone and are not refreshed.

The cache holds the material evaluated by the same functions as the terrain shader
(`terrain_surface_core.gdshaderinc`, which the compute fill splices into GLSL), with texture
bombing applied. A material's custom fragment code is spliced in too and runs once per cell,
without a camera (see [Custom material shader code](#custom-material-shader-code)).

**Baked pages** (`surface_cache_baked_pages`, default on; `surface_cache_baked_path`). The
coarse mips can come from disk. `StrataSurfaceCacheBaker` (a node: add it to the running scene
and call `start(renderer, terrain, camera, streamer, path)`, the last two optional; the window
must render, and it emits `finished(result)`) moves the camera over the terrain tile by tile so
that each tile is covered by full terrain data, has the cache fill the pages of the mips from
`first_mip` (default 7) up with their writers, reads their BC3 and BC5 blocks back from the
atlases and writes them, Zstandard compressed with an index, to `surface_cache_pages.bin`
beside the runtime data (`StrataSurfaceCachePages`; an empty `surface_cache_baked_path` means
that file). A renderer showing runtime data opens it, and the cache then reads a missing page
of those mips on a worker thread and copies its blocks into the slot: no page fill and no
writer tile. Such a page is static: it is not evaluated again when terrain regions change
residency tier around the camera, when a writer changes, or by the background refresh, so a
writer material that changes over time shows that only in the finer mips.

The file is used only while it matches (`stats.surface_cache.baked_status` says so, or why
not): the same cache layout with compression on, the same material settings and custom
fragment code, and the runtime data's bake revision. With distance UVs on, a page's far blend
follows the pixel footprint, so a mip is used only where the blend baked into it is the
current one (the coarsest mips are fully far at any resolution; bake at the window height and
field of view the game runs at for the finest). Changed textures and added, moved or edited
surface writers are not detected: bake again after those. A page that cannot be read is filled
instead. An exported project must include the file (an export filter such as `*.bin`).

**Shading from the cache (off by default).** With `surface_cache_shading` the terrain takes
colour, normal and roughness from the cache on every slope instead of evaluating its
materials, at the mip matching the pixel footprint plus `surface_cache_shading_lod_bias`. The
cells are laid out from above, so they stretch on steep ground, which is meant to be covered by
cliff meshes. Off, the terrain evaluates its materials per pixel and shows no surface writers:
only shaders that read the cache do. `surface_cache_filter` sets how cells are read:

| Filter | Reads |
| --- | --- |
| Nearest (default) | the nearest cell, two mips blended: the look of nearest-texel materials with mipmaps |
| Linear | bilinear in the nearest mip |
| Trilinear | bilinear, two mips blended |
| Anisotropic | the mip of the footprint's short axis, up to `surface_cache_anisotropy` (2, 4 or 8) times finer, sampled along the long axis; grazing ground stays sharp and requests up to that factor squared more pages there |

While a pixel's page is not resident, the finest resident coarser page stands in; only pixels
with no page at all (before the coarsest pages are filled) are shaded directly. The far UV blend follows the pixel footprint instead of the camera distance, so each mip holds
its share: a footprint counts as the distance at which flat ground seen from
`surface_cache_shading_eye_height` has it. Albedo is stored sRGB-encoded, so the bilinear
filters blend it in that encoding.

**Debug views.** `surface_cache_debug_view` picks one. Coverage tints pixels shaded from the
cache green and directly shaded ones red. The others colour the terrain by the page it reads at
the pixel footprint, with or without cache shading, and draw the page edges as dark lines:

| View | Colours |
| --- | --- |
| Pages | each page in a random colour |
| Status | green current; yellow stale (waiting to be filled again); cyan waiting for its writer tile; blue being redrawn by the background refresh; purple coarser than the footprint asks because the pool is full (`pressure_bias`); orange one mip coarser because the page is missing, red two or more; magenta no page |
| Age | time since the page was last filled: green new, yellow at half of `surface_cache_debug_age_seconds` (10 s), red at it or older |

The renderer uploads each slot's state and age (`StrataSurfaceCache.debug_slot_image()`) every
frame while a view is on.

**Displacement.** With `surface_cache_displacement` (default on) the terrain shader reads near
relief from the height cache's page of the mip whose cell matches `displacement_vertex_spacing`
(bilinear between corner heights), and evaluates the material directly where that page is not resident yet and beyond
the near UV distance.

**Parallax (prototype, off by default).** `parallax_mode` marches each near pixel's view ray
through the relief the displaced mesh does not carry: the relief of the mip matching the pixel
footprint minus the relief mip's, scaled by `parallax_strength`, inside a shell of
±`parallax_depth` metres around the mesh surface along the smooth normal. Smooth reads the
fine mip bilinearly; Columns reads it per cell (flat-topped columns whose walls show the
column's texel darkened by `parallax_wall_shade`). `parallax_min_level` sets the finest mip
read (no finer than `surface_cache_height_min_mip`, the finest the height cache holds),
`parallax_radius` the fade distance, `parallax_steps` the step limit (one step per cell
crossed, plus three to refine the hit, five for Columns) and `parallax_debug` shows hit height
and walls (1) or mip and step share (2). With displacement off the whole relief is marched. It
moves only the position the material is evaluated at: no depth is written, nothing is cast into
shadow maps, and readers of the cache see the mesh surface as before. A ray that stays on one
page looks it up in the page table once, otherwise (and for Columns) each step does; where a
page the ray crosses is not resident the ray sees flat ground. Each mip holds the height maps
point-sampled at mip 0, so on noisy scanned heights single texels stand out as spikes and the
residual also contains the mesh's own sampling error; a filtered relief per mip would be needed
before this is usable.

**Readers.** With `surface_cache_publish_globals` (default on) the cache is published as the
`strata_cache_*` global shader parameters. The Strata plugin brings the project's
`[shader_globals]` up to date when it loads (or call
`StrataSurfaceCache.register_project_globals()` and save the project settings); a shader using
them does not compile without them. Include
`res://addons/strata/shaders/strata_surface_cache.gdshaderinc` in any spatial shader:

```glsl
float footprint = strata_ground_footprint(world_position);   // uniform control flow
StrataGround ground;
if (strata_ground_sample(world_position, footprint, ground)) {
    float w = strata_ground_blend_weight(ground, world_position, world_normal, 0.3, 1.0);
    // mix albedo, normal, roughness, ao, specular toward ground.* by w
}
```

`strata_ground_sample()` takes the finest resident mip at or above the pixel footprint's and
returns the ground's linear albedo, world normal, roughness, the terrain's specular level and
the rendered ground height, read from the finest resident height page from that mip upwards.
`StrataGround.ao` is always 1 (the cache holds no ambient occlusion) and there is no metallic. Inside the displacement radius that height
includes the relief as the terrain mesh shows it: read at the mip whose cells match
`displacement_vertex_spacing` (published in `strata_cache_surface.z`), interpolated between
those vertices, along the smooth terrain normal, with the terrain's distance fade. It returns
false outside the terrain, in holes, before a page holding the point is resident and while the
cache is disabled. Cells are read as the terrain filters them: the nearest cell with the
Nearest filter (texel-exact, matching pixel sampling), bilinear otherwise.
`strata_ground_blend_weight()` is 1 at and below the ground and fades to 0 at `band` metres
above it, reduced on faces turned away from the sky by `facing`. The cache reaches every
distance, so a blend needs no fade toward an edge; `strata_cache_edge_fade()` remains for
shaders written against the earlier clipmap and returns 1 while the cache is enabled.

The page lookup itself is `shaders/strata_virtual_texture.gdshaderinc`: define
`STRATA_VT_TABLE`, `STRATA_VT_PARAMS` and `STRATA_VT_LAYOUT` to your page table sampler and
the two parameter vectors, include it, and call `strata_vt_locate(position, mip, atlas)` or
`strata_vt_find(position, first_mip, atlas)`. With `STRATA_VT_HEIGHT_TABLE` and
`STRATA_VT_HEIGHT_LAYOUT` defined too (the height cache's page table and its slots per atlas
side and finest mip), `strata_vt_locate_height()` and `strata_vt_find_height()` look up the
height cache.

Parameters are sent only when they change (a global texture parameter dirties every material
using it). `StrataRenderer.get_stats().surface_cache` reports the status, the pages resident,
requested and missing, those waiting for a writer tile, the pressure bias, memory, whether the
atlases are compressed, the baked pages' status and the cells filled in the last frame; `surface_cache_feedback` and `surface_writers` report the
feedback pass and the writer tiles. `get_surface_cache()` returns the cache.

**Cost** (RX 9070 XT, 2386 × 1200 editor viewport; a 4 km island level of a game using Strata,
128 cells per metre, 1,058 slots, lod bias 0):

- Evaluating a page costs 0.06 ms GPU (136² cells), a writer tile 0.04 ms GPU and 0.04 to
  0.1 ms CPU.
- A cold start over a road reached 631 resident pages in under 120 frames, 314 of them drawn
  with a writer tile.
- Flying 180 m at 0.75 m per frame: frame time 10.0 ms median and 13.9 ms at the 90th
  percentile, at most 32 pages missing at a time.
- The feedback pass and the page lookup did not show in the frame time: the same road view
  rendered in 4.1 ms GPU with the pages against 5.3 ms with the clipmap this cache replaced.
- Anisotropic at ratio 4 fitted the 1,058 slots with a pressure bias of 0.36; at ratio 8 the
  view requested 1,316 pages.

These were measured with the earlier layout of 13 bytes per cell in one pool. With the current
one (RTX 4090 Laptop GPU, 1920 × 1200; the same level at 256 texels per metre, 256-cell pages,
1,125 surface slots) the surface takes 203 MB and the heights 79 MB (288 pages), where the
earlier layout took 1,015 MB. Compressed and uncompressed captures differ by 0.8 to 2.0 of 255
per channel on average. Baked from mip 7, the pages file held 1,364 pages in 144 MB; until the
first view was complete the cache then spent 52 ms of GPU time instead of 350 ms (630 writer
tiles drawn without the file, 305 with it).

## Custom material shader code

`StrataMaterial.custom_fragment_code` is the body of a function the renderer adds to the
terrain shader for that material:

```glsl
void strata_material_<id>(inout StrataSurface s, in StrataContext c) {
    // custom_fragment_code
}
```

It runs once per pixel for each blended material that has code, before blending, and its
result is weighted like the material's textures. All vectors are in the terrain's local space
(the `StrataTerrain3D` node's axes, Y up). `TIME` and the other global built-ins are available.

With the terrain shaded from the surface cache (`surface_cache_shading`) the code runs once
per cache cell instead, when the page is filled, and without a camera: `c.view` is straight
up, `c.world_position` the terrain-local point and `c.screen_uv` the screen centre, and
`s.emission`, `s.metallic` and `s.ao` are not kept. The code must then also compile as GLSL
450 (no fragment built-ins such as `TIME`, no textures); otherwise the cache holds the
material without it. What the code derives from the view direction (a glossy rim, say) is
fixed in the page.

| `s` (`StrataSurface`, read and write) | Starts as |
| --- | --- |
| `vec3 albedo` | the material's linear colour, before the terrain tint map |
| `vec3 normal` | the unit normal including the material's normal map |
| `float roughness` | roughness after `roughness_scale` and `roughness_bias` |
| `float metallic` | metallic from the ORMH map |
| `float ao` | occlusion from the ORMH map |
| `vec3 emission` | 0; added to the terrain's emission |

| `c` (`StrataContext`, read only) | Meaning |
| --- | --- |
| `vec3 position` | the surface point before material displacement, in metres |
| `vec3 world_position` | the rendered point in world space |
| `vec3 view` | unit vector from the surface toward the camera |
| `vec3 geometric_normal` | the lighting normal without any material normal map |
| `vec2 uv` | the top projection's texture coordinate, `position.xz * uv_scale` |
| `vec2 screen_uv` | the screen position, as `SCREEN_UV` |
| `vec3 axis_weights` | the material's weights for the X, Y (top) and Z projections |
| `float weight` | the material's final blend weight at this point, above 0 and at most 1 |
| `float height` | the material's ORMH height, 0.5 neutral |
| `int id` | the material's ID, its index in the material list |

`custom_fragment_parameters` maps names to values. Each entry becomes a variable of that
name in the code. Names must be snake_case (lowercase letters, digits and underscores,
starting with a letter), must not be `s`, `c` or a shader keyword, and must not start with
`strata_` or `gl_`; other entries are ignored with a warning. Supported values:

| Value | Type in the code |
| --- | --- |
| `float`, `int`, `bool` | `float`, `int`, `bool` |
| `Vector2`, `Vector3`, `Vector4` | `vec2`, `vec3`, `vec4` |
| `Color` | `vec4`, converted to linear |

In the shader the values are uniforms named `strata_material_<id>_<name>`, so they never
clash with Strata's own uniforms or with another material's. Changing a value only updates
its uniform. Changing the code, or adding, removing or retyping a parameter, regenerates
the terrain shader. When no material has code, the terrain uses its plain shader unchanged.

Code that does not compile is reported with the material's path and ID, and that material is
drawn without it. The code runs in the pixel stage only: it cannot move vertices, change
displacement or the height blend, discard pixels, or declare its own textures.

## Custom light code

`StrataRenderSettings.custom_light_include` is a `ShaderInclude` whose code supplies the
terrain shader's `light()` function. It replaces Godot's built-in light model for the terrain,
for example to apply a screen-space shadow mask or a stylised light response, while the
project keeps its lighting code in its own file. The renderer adds the code to the terrain
shader as written, ahead of `vertex()`:

```glsl
// A wrapped diffuse term and a simple highlight, dimmed below a fixed height.
const float SHADE_HEIGHT = 0.0;

void light() {
    float lit = clamp(dot(NORMAL, LIGHT) * 0.5 + 0.5, 0.0, 1.0);
    float below = 1.0 - smoothstep(SHADE_HEIGHT - 2.0, SHADE_HEIGHT, strata_world_position.y);
    vec3 incoming = LIGHT_COLOR * ATTENUATION * mix(1.0, 0.5, below);
    DIFFUSE_LIGHT += lit * lit * incoming / PI;
    vec3 half_vector = normalize(VIEW + LIGHT);
    float gloss = exp2(10.0 * (1.0 - ROUGHNESS) + 1.0);
    SPECULAR_LIGHT += strata_specular * 0.08 * pow(clamp(dot(NORMAL, half_vector), 0.0, 1.0), gloss) * clamp(dot(NORMAL, LIGHT), 0.0, 1.0) * incoming;
}
```

The code must define `light()` and may also declare uniforms, global uniforms, constants and
helper functions. Everything Godot's `light()` stage offers (`NORMAL`, `VIEW`, `LIGHT`,
`LIGHT_COLOR`, `ATTENUATION`, `ALBEDO`, `ROUGHNESS`, `METALLIC`, `SPECULAR_AMOUNT`,
`DIFFUSE_LIGHT`, `SPECULAR_LIGHT` and the rest) is available, plus two varyings:

| Varying | Meaning |
| --- | --- |
| `vec3 strata_world_position` | the rendered point in world space |
| `float strata_specular` | the `SPECULAR` the terrain wrote: `terrain_specular`, raised towards the water film's value by rain wetness |

The terrain's material is internal to the renderer, so a uniform declared in the include
keeps its default value; values that change at run time belong in global uniforms. Strata's
own shader uniforms are internal as well and may change between versions: do not rely on them.

The code is pasted into a generated shader that has no source file of its own, so an
`#include` inside it needs an absolute `res://` path. Changing the include's code regenerates
the terrain shader: in the editor after half a second without further edits, so typing in the
shader editor does not recompile the terrain at every change, and at once in a running game. A
terrain that loads with an include uses it in its first shader. An include that does not compile is reported, together with Godot's
SHADER ERROR, and the terrain keeps the built-in light model. When the property is empty (the
default) the terrain uses its plain shader unchanged.

The include replaces the built-in light model for the terrain only. Options of the built-in
model that a `BaseMaterial3D` offers, such as clearcoat or rim, do not apply to it. The surface
cache is unaffected: it holds the material, not its lighting, so it keeps its content when
the include changes.

## Files

With a `storage_directory`, a terrain keeps
[one file per layer, per cooked channel, for the bake and for the material controls](index.md#where-the-data-lives).
All are binary `.res` resources, written through a temporary `<name>~.res` file. Baked
surface cache pages, when made, are `surface_cache_pages.bin` beside the runtime data (see
[Surface cache](#surface-cache)).

A contribution layer stores no merged channel. `contributions/<layer_id>/` holds one
`StrataContribution` file per contributor revision (named after its key, a hash of it, the
revision and a random token) and `manifest.json` (format version, layer identity, lattice,
rules, and each contributor's file and revision). The directory is named after the layer's
persistent `layer_id`, not its node name: renaming the layer keeps its contributions, and two
layers whose names map to one file name never share or delete each other's files.
A file is written once and never replaced. A commit writes
the changed contributor's new file, then replaces the manifest in one rename, and only then
deletes files the manifest no longer names. If either write fails, the new file is removed and
the previous manifest and its files stay: a reload gets the previous generation, while the
newer result stays in memory marked unsaved until a later save succeeds. On load the manifest
must name the layer's identity and match its lattice and rules, and every listed file must exist, name its
contributor and hold exactly the revision the manifest records; otherwise the layer loads no
contributions and says why. A rejected load blocks saves and contribution mutations (including
already prepared cooks), preserving the manifest and remaining files. Repair or restore the
saved set, then explicitly call `StrataStorage.reload_contributions(terrain, layer)`; only a
complete successful reload clears the block. A missing manifest alongside contributor files
is also rejected. Format 2 records the immutable revision-file contract; earlier experimental
formats are rejected and retained, with no automatic migration or deletion.
`StrataStorage.save_procedural_fields` saves a contribution layer's
contributions, never its merged result.

A local runtime update names new region files (`region_<i>_<j>.u<revision>.<token>.res`, with
`.lod.res`) in the manifest's `region_files`; full bakes and embedded-to-directory saves use
`region_<i>_<j>.b<token>.res` generations. All published region files are immutable and retained:
other saved scenes, exported/shared manifests and threaded readers may still reference them.
There is no automatic region garbage collection. Reclaim space only by retiring an entire
bake directory after removing every scene/export reference and stopping its readers.

Storage-backed full publication writes the manifest before changing the live bake. A failed
manifest write returns failure and preserves both the prior live bake and its disk generation;
unused files from the attempted full generation may remain. Local updates write the storage
manifest only while it owns the runtime resource path. A scene-embedded resource or a shared
resource saved elsewhere updates in memory and marks the editor scene unsaved; its result
reports `manifest_saved: false`, so callers must save that scene/resource to persist the update.
The previous saved generation remains loadable even if the session is closed without saving.
Independent exports keep their own generation until explicitly exported again.

## Limits

| What | Limit |
| --- | --- |
| Brush dab | 65,536 samples of the layer's grid; radius up to 4096 m |
| Materials | 32 per terrain, at most four blended at any point |
| Terrain bounds | square, with a side of 8 m × a power of two (8 m to 32 km at the default render quality; the factor is the quality's minimum patch size); non-square or other sizes are not drawn |
| Regions | 4096 cells per side at most and at most 1,048,576 regions; resident regions are bounded by the streaming slots (25 near and 256 far by default), which must not exceed the graphics device's texture array layers |
| Precomputed control maps | `editor_control_ids` and `editor_control_weights` are at most 1025 texels per side; region composition has no such limit |
| AO overlay | 255 resident tiles (layers of one `Texture2DArray`), resolution a multiple of 4 |
| Baked tint and AO map | at most 4097 texels per side: the default 4 m spacing covers terrains up to 16 km, a larger terrain needs a coarser `macro` spacing |
| Bake | 512 MiB in total for all regions and their detail levels |
| Heightfield exchanged with Houdini | 128 Mi samples per volume (`StrataProcedural.MAX_TRANSPORT_FIELD_SAMPLES`; an 8193² lattice at 0.5 m is 67 M). One native dense call takes at most 20 Mi (`MAX_FIELD_SAMPLES`), so larger snapshots and results are composed, validated and imported in row bands (`StrataProcedural.row_bands`) |
| One input row | 64 Mi samples including companions; `terrain_max_samples` raises it to 512 Mi |
| One cook's result | 512 Mi samples including ownership companions |
| Contribution layer merge | 512 MiB of retained tiles per merged layer resource, checked before a commit publishes anything |
| One Houdini exchange | 512 Mi samples and 64 volumes in total (the island's 1 m material pass moves 18 volumes of 4097² in and 8 out) |

Volumes from Houdini must be dense, scalar, single-slice heightfields with finite values on
a horizontal grid with perpendicular axes; sheared, tapered or multi-slice volumes are
rejected.
