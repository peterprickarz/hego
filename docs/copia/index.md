# Copia

Copia is an instancing store for large worlds: tens of thousands to millions of instances of
meshes such as rocks, plants and props, kept on disk in cells and drawn only near the camera. It
needs no Houdini. Points are written into it from GDScript, from native code, or from HEGo cooks
through the separate HEGo Copia bridge (`addons/hego_copia`; see {doc}`/bridges/index`).

```{note}
Copia is a standalone addon with no dependency on HEGo or Houdini and is planned to move into its
own repository in the future. While it is developed on HEGo's `next` channel, its package and full
documentation live here.
```

Pages: [Getting started](getting_started.md) (install, a first store, the demo scene),
[Reference](reference.md) (every property and method) and [Copia and Houdini](houdini.md) (the
HEGo bridge).

## Who needs it

Use Copia when a scene has more instances than a `MultiMeshInstance3D` or a set of nodes can
carry: the instances must be loaded by area, drawn in batches that cull well, and given colliders
only where the player can reach them. A level with a few hundred props does not need it.

## Parts

**Store.** A `CopiaStore3D` node with a data directory and a cell size (default 64 m). Points
are in the node's local space.

**Object.** A [`CopiaObject`](reference.md#copiaobject) resource is the thing to instance: a
mesh, a material override, render settings, optional physics settings and an optional impostor.
A point names its object by resource path. A path to a `Mesh` is also accepted and drawn with
default settings, so a first test needs no object. A game can extend `CopiaObject` in GDScript
and override its hooks to derive values from its own conventions.

**Render settings.** A [`CopiaRenderSettings`](reference.md#copiarendersettings) resource says
how an object is drawn: as MultiMesh batches or as single instances, the visibility range, fade,
shadows, LOD bias, batch size and render layers. Variations of one thing share one resource.

**Physics settings.** A [`CopiaPhysicsSettings`](reference.md#copiaphysicssettings) resource
says what collider an object gets: listed shapes, the convex hull or triangle mesh of the mesh,
or one primitive fitted to its bounds, with a collision layer and mask, a smallest instance
scale and the distance within which colliders exist. An object without it has no collider.

**Source.** A [`CopiaSource3D`](reference.md#copiasource3d) node marks another place the store
streams around, for games with several views of the same world (a preview or monitor camera),
with its own range scale, density, colliders and shadows. The store's own camera is its default
source.

**Cell.** A square of the store's grid on the local XZ plane. Cell `(cx, cz)` covers
`[cx * size, (cx + 1) * size)` on each axis; Y is unbounded.

**Set.** A named input of the store. Whoever writes set `a` adds to set `a`; a point without a
set is in `default`. Each set has one file per cell, which is the editor data and the source of
truth.

**Instance group.** A `CopiaInstanceGroup3D` owns a local `CopiaInstanceData` snapshot.
Use one per independent generator or repeated subscene. Enable **Instance Groups Enabled**
on the destination store. An empty group **Store** path binds to the only enabled store
in the same world. Use an explicit path for multiple stores. The snapshot is authoritative
and can be embedded in a scene or saved as a resource. Duplicates share it until replaced.

**Build.** A native step that turns the set files of a cell into one built cell: finished
batches with the instance buffers MultiMesh takes as they are, single-instance transforms, and
collider transforms. Impostors are built into a coarser far grid. The build reads each object as
a plain *descriptor* (see [the reference](reference.md#the-build-descriptor)), so it never loads
a resource. The running game reads built cells only.

**Drawing.** The store node reads the cells around the camera on worker threads and creates the
`RenderingServer` and `PhysicsServer3D` objects on the main thread, nearest first, within a
frame budget. They are freed when the camera has left. Ranges, shadows, materials and collision
shapes apply here, which is why changing them needs no build.

**HEGo bridge.** Writes cooked points into a store and sends its content back to HDAs; see
[Copia and Houdini](houdini.md).

## What a change costs

A change to the mesh's bounds, an object's default colour or custom data, the draw mode, the
batch size, the physics minimum scale, whether an object has a collider or an impostor, or the
impostor settings changes the build descriptor, so the cells that used the object are rebuilt.
Everything else (ranges, shadows, fade, LOD bias, materials, layers, GI mode, collision layers
and shapes) is applied when a cell loads. The resources tell you which: they emit
`build_inputs_changed` for the first group and only `changed` for the second.
[The reference](reference.md) lists every property.

## Enabling the addon

Copy `addons/copia` into the project and enable the plugin in Project Settings. The plugin adds
a panel to the inspector of the store node; the node and the resource classes are available as
soon as the files are in the project. [Getting started](getting_started.md) goes on from there.

## Scene-owned placements

Create the group beneath the object that owns the placements. Its Inspector shows the
instance count, referenced objects and bounds of the origins. Use a separate data directory
for each world. One store must see all the groups belonging to that directory.

```gdscript
var snapshot := CopiaInstanceData.new()
snapshot.points = {
    "object_paths": PackedStringArray(["res://props/post.tres"]),
    "object": PackedInt32Array([0]),
    "transform": PackedFloat32Array([1, 0, 0, 0, 1, 0, 0, 0, 1, 4, 0, 2])
}
$Fence/Instances.data = snapshot
```

The example uses a placeholder post path. Supply your own CopiaObject or mesh.
The point table accepts the same optional columns as `write`. Transforms are local to
the group. Keep the same types for extra attributes across all groups. Replace the
snapshot to recook a duplicate independently. For an in-place edit of shared data,
call `emit_changed()` on the resource.

Moving, hiding, replacing or removing groups updates the affected cells in the editor.
Moving a group moves its saved placements and does not run terrain fitting. A command-line
tool should call `store.sync_instance_groups()` once after loading the complete scene or
editing it. Check the returned `ok` and `error`. Surround multiple generator calls with
`begin_instance_group_batch()` and `end_instance_group_batch()`, balancing them on error
too. The outermost end publishes all accepted groups.

The store reserves one derived set, `_copia_scene_groups`, to feed the normal cell builder.
Do not paint or write into this cache. To retire it, remove the groups and sync before
disabling collection. Rebuilding from scratch requires the complete authored scene.
The first sync reconciles previous cells with the scene. Subsequent syncs collect neighbours
only in affected cells. Ordinary sets keep their own ownership. A running game streams
the built cells and does not write scene changes to disk automatically.
