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

Attribute contract and examples: `docs/strata/houdini.md`; the island
demo's HDAs are documented in `docs/development/island_hda.md`.
