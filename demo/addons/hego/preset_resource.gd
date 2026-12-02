## Named parameter presets for one Houdini operator in the HEGo bottom panel.
##
## The panel stores one resource per operator under [code]res://hego/presets/[/code]. For example, [code]Sop/sample[/code] uses [code]sample.tres[/code].
## Names that require encoding for Windows, such as [code]acme::sample::2.0[/code], use [code]encoded/<SHA-256>.tres[/code]. Existing namespaced preset files on Linux retain their original paths.
## Loading a named preset restores the Houdini parameter values and resolves its saved scene-node references in the current session.
@tool
extends Resource
class_name HEGoHDAPreset

## Maps each preset name to the binary [PackedByteArray] returned by [method HEGoAssetNode.get_preset].
@export var presets: Dictionary

func _init():
	presets = Dictionary()

## Maps each preset name to its Houdini node-reference parameters. Each binding records the source host's relative scene path, operator name and asset label so the panel can reconnect the source after a session restart.
@export_storage var parameter_links: Dictionary


## Returns the [code]res://hego/presets/[/code] resource path for [param operator].
static func preset_res_path(operator: String) -> String:
	var name := operator.trim_prefix("Sop/")
	var directory := "res://hego/presets/"
	var legacy := directory + name + ".tres"
	for part in name.split("/"):
		var stem := part.get_slice(".", 0).to_upper()
		var device := stem in ["CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$"] or (
				stem.length() == 4 and stem.left(3) in ["COM", "LPT"] and stem.right(1) in "123456789¹²³")
		if part in [".", ".."] or not part.is_valid_filename() or device:
			# Existing Linux users can still load their namespaced library file.
			if OS.get_name() != "Windows" and not name.contains("/") and FileAccess.file_exists(legacy):
				return legacy
			# A separate directory avoids collisions with existing valid operator names.
			return directory + "encoded/" + name.sha256_text() + ".tres"
	return legacy
