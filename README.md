# HEGo Strata package

This package is built from source commit 4093430a89ed7849db86a23e2a0d99e42def948d. It cooks Houdini Digital Assets
into Strata layers and requires both other packages from the same source
revision: HEGo at `addons/hego` and Strata at `addons/strata`.
See `PACKAGE.json` for their branches. It contains no native code.

# HEGo Strata

The bridge between HEGo and Strata. It requires both addons from the same source
revision and contains no native code.

HEGo finds both of its handlers through its extension points, so a `HEGoNode3D` needs no
extra child or setup. `HEGoStrataOutput` (an `HEGoOutputHandler`) routes every cooked
heightfield volume that carries a `hegostrata_layer_path` attribute into the procedural
`StrataLayer` it names, usually from the HDA's `target_layer_path` parameter; every channel
the HDA emits is accepted. All targets of one cook publish as one transaction: a rejected
result leaves the previous layer content in place, marks those layers stale with the reason
and logs a warning. `HEGoStrataInput` (an `HEGoInputHandler`) uploads Strata layers (raw or
cumulative) from the host's ordinary input rows and makes its cooks explicit and strict.
Published layers record their producer and inputs; Strata and this plugin's editor watch
mark them stale when either changes, until the host is cooked again.

When the same cook also replaces meshes or other nodes under `Outputs`, an
`HEGoCookExtension.cook_commit(context)` can `return await
HEGoStrataOutput.new().commit_cook(context)` to publish Strata before HEGo clears those
outputs. The returned `{ok, message, ...}` reports fetch, validation and publication
failure; a cook without Strata targets returns success without changing any layer.
The extension must also return `true` from `skips_output_handler` for
`handler is HEGoStrataOutput` on that cook, avoiding duplicate fetch and publication.
`commit_cook` leaves reporting to its caller; the ordinary `handle` entry point still
calls it and logs the result. This guards output replacement against Strata rejection;
it does not roll back a successful Strata publication if a later extension or handler fails.
An extension whose own dependencies can change while the fields are fetched passes a
synchronous `accept_guard` Callable as `commit_cook(context, accept_guard)`. It runs after
every asynchronous fetch and again at the transaction boundary; returning false rejects
every target of the cook.

Attribute contract and examples: `docs/strata/houdini.md`; the island
demo's HDAs are documented in `docs/development/island_hda.md`.


Contribution cooks can opt into verified cache reuse after scene reload. In
`cook_prepare`, after finalizing the ordinary input rows and before uploads, call
`HEGoStrataOutput.prepare_cached_contribution(host, cook_state, definition_path)` and
reject its failure. The path must name the authoritative saved HDA actually used by
that cook. Save Session Sync definition edits first: the file hash cannot attest to
an unsaved Houdini network or undeclared external dependencies. `commit_cook` checks
that graph, mesh and definition bytes stayed unchanged during the cook and stores a receipt
with each contribution. A direct `publish` caller must obtain
`cached_cook_evidence(host, cook_state)` and pass its successful `evidence` as the final
argument; omitting it retains the ordinary recook-on-reload behavior.

Before reusing an unchanged sibling, restore its upstream authoring fields, then call
`HEGoStrataOutput.revalidate_cached_contribution(sibling, layer, definition_path)`.
Success verifies the saved preset, input rows, graph points/connections/attributes,
mesh geometry, transforms, HDA file content, actual bounded terrain value/ownership/coverage images,
target lattice/rules/order, and cached contribution bytes. It restores live source
tokens and cycle-checked dependency read sets without changing samples, revisions or
pending runtime edits. Subsequent checks use those tokens and graph/HDA/host proof;
they do not recompose terrain snapshots again during the same session.

This opt-in supports explicit `HEGoGraph3D`, `MeshInstance3D` and bounded Strata inputs
only; Include Children and other input kinds are rejected. A mesh input is identified by
what the mesh upload sends: per surface its vertex positions, colours and triangle
indices in surface order, plus the instance's material attributes and transform. The
mesh resource's path and identity are not part of it, so an unchanged mesh saved and
reloaded still verifies. A Copia store row (see `hego_copia`) is accepted only as output
bookkeeping: with `copia_replacement_only: true` in its settings, `copia_input`, explicit
whole `sets`, and no `points_of_sets`, `exclude_sets` or `rect`, it may supply nothing but
the names of the cells its result replaces. Its cells change whenever that result is
written, so the proof seals the binding (the store's data directory, its transform and the
sets) rather than their contents. The saved HDA must use such an input for nothing else. Definitions are identified by content,
so the caller supplies the current path again after moving the project. There is no
Houdini session or sibling cook involved in verification. Missing legacy receipts need
one normal cook before saving; edited sources, definitions, producer parameters,
ambiguous/orphaned producers, corrupt output, explicit invalidation and cooks already
in flight fail closed and preserve the previous cache. A genuinely stale sibling still
requires its own recook. Receipts cover terrain contributions, not arbitrary generated
meshes or dependencies that the producer did not declare.