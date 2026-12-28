# Strata addon package

This standalone package is built from source commit d60db444b6a25d6f36973cb4d1bbc3fed277fddc. It depends on Godot
and godot-cpp, but does not require HEGo or Houdini. See `PACKAGE.json` for
the package dependency declaration and `native-build.json` for binary receipts.

# Strata

Layered terrain for Godot 4.7+: hand-painted and procedural layers composed into one
heightfield, a quadtree mesher, a material renderer with up to 32 materials, and a bake
that produces runtime data for collision and navigation. Strata has no dependency on
HEGo or Houdini; the native extension needs only godot-cpp.

- `StrataTerrain3D` holds the layer stack and its `storage_directory`, where every layer
  and cooked channel is one file (`StrataStorage`).
- `StrataLayer` is either manual (brush data) or procedural (channels committed by a
  producer such as the HEGo Strata bridge).
- `StrataBake`, `StrataCollision` and `StrataNavigation` turn the compiled stack into
  gameplay data; the `strata_runtime_*` scripts load that data without the extension.

Documentation: `docs/development/terrain_runtime.md`, `docs/development/terrain_shading.md`,
`docs/development/terrain_material_blending.md` and `docs/development/terrain_macro.md` in the HEGo repository.
Native binaries are receipted in `native-build.json`.

## Surface writers

Any mesh can be written into the surface cache (`StrataSurfaceCache`, see "Surface cache" in
`docs/strata/reference.md`), like an Unreal Runtime Virtual Texture writer: roads, mesh decals,
anything with a writer material. The terrain then shows it, and every shader reading the cache
(rocks, trees, cliffs blending into the ground) picks it up. Needs
`StrataRenderSettings.surface_cache_enabled`; nothing in Strata is specific to roads.

**Authoring.** Add a `StrataSurfaceWriter` (Node3D) with a `mesh` and a writer `material`, or set
its `source` to a MeshInstance3D, or to a node whose MeshInstance3D descendants it should write
(for example a procedural cook's output node; Strata hides those from the main view while it
writes them and rescans when nodes are added under the source). With `material` empty, each
surface uses its own material. `priority` orders overlapping writers (higher on top; within one
priority the material's `render_priority`, then the higher geometry seen from above), and
`channels` picks which outputs it replaces. Moving, editing or freeing a writer refills only its
old and new rectangle, and so do its material's `changed` signal and `invalidate()` (call it
after setting a writer material's shader parameters from a script; ShaderMaterial parameters
do not signal a change; in the editor, writers watch their materials' parameters themselves).

**Materials that change over time.** A writer parameter that drifts slowly, such as rain
wetness set from a script, needs no `invalidate()`: the cache's background refresh
(`StrataRenderSettings.surface_cache_refresh_pages_per_frame`, 2 by default) draws the on-screen
pages that writers touch again in turn whenever no requested page waits, so they catch up
within one pass (`stats.surface_cache.refresh_cycle_frames`). Neighbouring pages are drawn at
different moments: call `invalidate()` for a change that must show at once.

**Writer material contract.** A spatial shader that includes
`res://addons/strata/shaders/strata_surface_writer.gdshaderinc` (which sets its render modes:
unshaded, alpha blended, no depth, and a `vertex()`) and ends `fragment()` with
`strata_writer_emit(o, ALBEDO, ALPHA)`. A writer that needs its own `vertex()` defines
`STRATA_WRITER_CUSTOM_VERTEX` before the include and ends `vertex()` with
`STRATA_WRITER_VERTEX;` (which sets `POSITION`):

```glsl
shader_type spatial;
#define STRATA_WRITER_TERRAIN_MATERIALS  // optional, for strata_writer_terrain_material()
#include "res://addons/strata/shaders/strata_surface_writer.gdshaderinc"
void fragment() {
    StrataWriterOutput o = strata_writer_output();
    o.albedo = ...; o.normal = ...; o.roughness = ...; o.relief = ...; o.alpha = ...;
    strata_writer_emit(o, ALBEDO, ALPHA);
}
```

| `StrataWriterOutput` | Meaning (default) |
| --- | --- |
| `vec3 albedo` | linear albedo (0.5) |
| `vec3 normal` | unit normal in ground space: terrain-local axes, Y up over flat ground. It is laid onto the terrain's slope like a normal map, so (0, 1, 0) keeps the terrain's own lighting normal |
| `float roughness` | (1) |
| `float relief` | material relief in metres along the normal before the renderer's `displacement_strength`, as a `StrataMaterial`'s ORMH height × displacement (0); it drives the terrain's near displacement and the ground height props blend against |
| `float alpha` | coverage 0..1 of every output (1) |

The mesh is drawn from above: one pixel is one cache cell, so `dFdx`/`dFdy` are per cell and
`textureGrad` picks the mip matching the page's. View space is the terrain's frame seen from above
(`VIEW` x = +X, y = -Z, z = +Y); `strata_writer_view_to_ground()` converts it.
`strata_writer_tangent_to_ground(normal, uv_dx, uv_dy)` turns a normal map sampled with the
mesh's own UVs into ground space. With `STRATA_WRITER_TERRAIN_MATERIALS` defined,
`strata_writer_terrain_material(id, uv, uv_dx, uv_dy)` samples a terrain material (its top
projection set) by id with the writer's own UVs (in texture repeats:
`strata_writer_material_scale(id)` per metre) and returns albedo, tangent-space normal,
roughness (after the material's scale and bias), AO (for the writer's own use: the cache
holds none), relief and the ORMH height. The
renderer copies its material textures and arrays into such writer materials on the
RenderingServer (the resources are not modified). A writer material's metadata
`strata_terrain_materials` (Dictionary of int uniform name to material channel name in
`StrataTerrain3D.editor_material_channels`) sets those uniforms to the channels' ids.
Material textures use nearest filtering with mipmaps and texel-centre sampling unless
`STRATA_WRITER_LINEAR_SAMPLING` is defined.

**How it is drawn.** `strata_surface_writer_pass.gd` (an internal child of `StrataRenderer`)
draws writers into tiles, one SubViewport each with an orthographic top-down camera over a
private `World3D` (`StrataSurfaceWriterRegistry`), linear float output and premultiplied
over-blending. The viewport is three tiles wide: every writer has one instance per output
(albedo; normal + roughness; relief), and the include moves each into its third,
so a tile costs one viewport render. A tile covers one page slot of the cache (the page and its
border, 136² cells for 128-cell pages, plus one cell of apron) at the page's mip. The cache asks
for a tile when it needs a page that a writer touches, waits for it, and evaluates the page
once: the terrain material with the writers composited over it, after the terrain tint map.
A page therefore never shows its ground first and its road a moment later. The height cache
(below) has a writer pass of its own, which draws tiles for its own, coarser pages and takes
their relief. At most `tiles_per_frame` (12) tiles are drawn per
frame; the rest queue, and tiles of pages no longer wanted are dropped. A moved or edited
writer keeps the old content of its pages until their new tiles are drawn, so nothing
flickers.

Whether a writer touches a page is decided from the writers' mesh boxes: the registry keeps a
16 m grid of the cells they cover (`StrataSurfaceWriterRegistry.FOOTPRINT_CELL`), so a writer
of many meshes spread over the terrain does not claim the ground between them. The test is
conservative: a page beside a writer may get a tile that turns out empty.

**Terrain.** With cache shading (`StrataRenderSettings.surface_cache_shading`) the terrain
takes its albedo, normal and roughness from the pages on every slope, writers included; while
a page is on its way it reads the finest coarser page that is resident. Writers are in every
mip of the cache, so they show at any distance. Without cache shading the terrain shades
itself and shows no writers: only shaders that read the cache do.

The cache is a projection from above, so its cells stretch on steep ground; such ground is
meant to be covered by cliff meshes. Materials with custom fragment code are evaluated into
the pages with the view straight down, so what they derive from the view direction (a glossy
rim, for example) is fixed in the page.

**Cost** (RX 9070 XT, 2386 × 1200; measured in a 4 km island level of a game using Strata,
whose roads are 209 writer meshes, not in this repository's demo):

- With `surface_cache_refresh_pages_per_frame` at 0, writers that do not change cost nothing
  per frame. At 2, frames took 36.0 and 37.2 ms against 34.0 and 35.7 ms with it off (two views
  at 1280 × 720, one run each; runs vary by a few ms, so this is an upper bound).
- A tile is one viewport render: 0.04 ms GPU and 0.04 to 0.1 ms CPU. The first tiles after
  load took about 1 ms CPU each.
- A cold start over a road drew 314 tiles for 631 pages in under 120 frames (at 8 tiles per
  frame).
- A writer change over a 40 m square redrew the 24 pages on screen there.
- Memory: writer viewports take about 1 MB each for 128-cell pages, at most `max_viewports`
  (16) per pass; they are created on demand and freed after `idle_release_seconds` (5 in
  the editor, 300 in a game) unused, one kept.

## Surface cache layout

Two sparse virtual textures over the same pages (`StrataSurfaceCache`; a page key names the
same ground in both):

| Cache | Holds | Format | Bytes per cell |
| --- | --- | --- | --- |
| Surface | albedo with roughness in alpha; normal x and z | BC3; BC5 | 2 |
| Heights | base height; material relief (±8 m) | RG16 | 4, at a sixteenth of the cells by default |

There is no ambient occlusion, metallic or writer coverage in the cache.

**Compression** (`surface_cache_compression`, on by default). A page is filled into
uncompressed scratch layers, a compute shader encodes each 4 × 4 cells into a BC3 and a BC5
block, and the blocks are copied into the compressed atlases. Off, or on a device without the
formats or the copy, the atlases are RGBA8 and RG16 (8 bytes per cell). Godot reads an RG8
texture made on the RenderingDevice as luminance and alpha, so the normal is never RG8.
Shaders decode the albedo's sRGB themselves: Godot samples these textures without the
hardware decode.

**Heights** (`surface_cache_height_pool_pages`, 256; `surface_cache_height_min_mip`, 2). The
height cache follows the surface pages the screen asks for. Within the parallax radius (or the
displacement radius) it holds the page of the same mip, no finer than the minimum mip: at 2,
heights and relief have a quarter of the surface's texels per metre. Beyond that radius it
holds the base height only as fine as the terrain's height lattice (cells of half its
spacing), which is all that readers of the ground height (contact blends, the page feedback's
on-terrain test) need. Its page table starts at the minimum mip.

**Baked pages** (`surface_cache_baked_pages`, on by default; `surface_cache_baked_path`). The
coarse mips can come from disk, like the streaming low mips of an Unreal runtime virtual
texture. `StrataSurfaceCacheBaker` (a node: add it to the running scene and call `start()`)
moves the camera over the terrain tile by tile so that each tile is covered by full terrain
data, has the cache fill the pages of the mips from `first_mip` up with their writers, reads
their BC3 and BC5 blocks back from the atlases and writes them, Zstandard compressed with an
index, to `surface_cache_pages.bin` beside the runtime data (`StrataSurfaceCachePages`). A
renderer showing runtime data opens that file, and the cache then reads a missing page of
those mips on a worker thread and copies its blocks into the slot: no page fill and no writer
tile. Such a page is static: it is not evaluated again when terrain regions change residency
tier around the camera, when a writer changes, or by the background refresh, so a writer
material that changes over time (rain on a road) shows that only in the finer mips.

The file is used only while it matches (`stats.surface_cache.baked_status` says so, or why
not): the same cache layout with compression on, the same material settings and custom
fragment code, and the runtime data's bake revision. With distance UVs on, a page's far blend
follows the pixel footprint, so a mip is used only where the blend baked into it is the
current one (the coarsest mips are fully far at any resolution; bake at the game's window
height and field of view for the finest). Not detected, so bake again after: changed
textures, and added, moved or edited surface writers. A page that cannot be read is filled
instead. An exported game must include the file (an export filter such as `*.bin`).

**Measured** (RTX 4090 Laptop GPU, 1920 × 1200; in the same 4 km island level of a game using
Strata, not in this repository's demo, at 256 texels per metre, 256-cell pages, 1,125 surface
slots): the surface cache takes 203 MB and the heights 79 MB (288
pages), against 1,015 MB when one pool held 13 bytes per cell (albedo, normal, roughness, AO,
metallic, relief, base height and writer coverage). The encode and copy add about 5 % to the
GPU time of a page fill. Compressed and uncompressed captures differ by 0.8 to 2.0 of 255 per
channel on average. Baked from mip 7 (cells of 0.5 m), the file holds 1,364 pages in 144 MB
and took 3 minutes to bake with only the terrain and its road writer loaded. Until the first
view was complete, the cache then spent 52 ms of GPU time (35 filling pages, 17 drawing 305
writer tiles) instead of 350 ms (111 and 240, 630 tiles), because the coarsest pages cover
every road of the level; over a camera path of seven views, 470 ms instead of 800 ms. Frame
times and the picture are the same.