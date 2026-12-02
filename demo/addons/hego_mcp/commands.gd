@tool
class_name HEGoMCPCommands
extends RefCounted
## Command handlers for the HEGo MCP editor bridge.
##
## Drives HEGo's live session, host discovery, parameter read/write, input wiring,
## cooking/rebuilding, and named presets directly through HEGo's native and GDScript APIs.

const ParameterLinks := preload("res://addons/hego/core/parameter_links.gd")

const ADDON_VERSION := "0.1"

const PARM_TYPE_NAMES := {
	0: "int",
	1: "multiparm",
	2: "toggle",
	3: "button",
	4: "float",
	5: "color",
	6: "string",
	7: "file",
	8: "geo_file",
	9: "image_file",
	10: "node",
	11: "folder_list",
	12: "radio_list",
	13: "folder",
	14: "label",
	15: "separator",
	16: "directory",
}

const CHOICE_MODE_NAMES := {
	0: "none",
	1: "normal",
	2: "mini",
	3: "replace",
	4: "toggle",
}

const RAMP_TYPE_NAMES := {
	0: "float",
	1: "color",
}

const LOG_LEVELS := {
	"TRACE": 0,
	"DEBUG": 1,
	"INFO": 2,
	"WARNING": 3,
	"ERROR": 4,
}

var _owner: Node
## Optional override used by headless unit/integration tests without EditorInterface.
var _scene_root_override: Node


func setup(owner: Node) -> void:
	_owner = owner


func handle_command(command: String, params: Dictionary) -> Dictionary:
	match command:
		"ping":
			return _cmd_ping()
		"session":
			return await _cmd_session(params)
		"list_hosts":
			return _cmd_list_hosts(params)
		"get_parms":
			return await _cmd_get_parms(params)
		"set_parms":
			return await _cmd_set_parms(params)
		"set_inputs":
			return await _cmd_set_inputs(params)
		"cook":
			return await _cmd_cook(params)
		"presets":
			return await _cmd_presets(params)
		_:
			return _error("UNKNOWN_COMMAND", "Unknown HEGo MCP command: " + command)


# ─────────────────────────────────────────────
# Commands
# ─────────────────────────────────────────────

func _cmd_ping() -> Dictionary:
	var api := HEGoAPI.get_singleton()
	var scene := _scene_root()
	return _ok({
		"addon_version": ADDON_VERSION,
		"godot_version": Engine.get_version_info().get("string", ""),
		"session_active": api != null and api.is_session_active(),
		"scene_path": scene.scene_file_path if scene != null else "",
	})


func _cmd_session(params: Dictionary) -> Dictionary:
	var api := HEGoAPI.get_singleton()
	if api == null:
		return _error("NO_HEGO_API", "HEGoAPI singleton is not available.")
	var action := str(params.get("action", "status")).to_lower()
	var payload := {}

	match action:
		"status":
			pass
		"start":
			var conn_type_name := str(params.get("connection_type", "named_pipe")).to_lower()
			var conn_type := HEGoAPI.SESSION_NAMED_PIPE
			match conn_type_name:
				"named_pipe":
					conn_type = HEGoAPI.SESSION_NAMED_PIPE
				"in_process", "shared_memory":
					conn_type = HEGoAPI.SESSION_IN_PROCESS
				"tcp_socket", "tcp":
					conn_type = HEGoAPI.SESSION_TCP_SOCKET
				_:
					return _error("INVALID_PARAMS", "Unknown connection_type '%s'. Use named_pipe, in_process, or tcp_socket." % conn_type_name)
			var conn_data := str(params.get("connection_data", "hapi"))
			if api.is_session_active():
				if bool(params.get("restart", false)):
					api.stop_session()
				else:
					payload["already_active"] = true
			if not api.is_session_active():
				var log_cursor := _log_cursor()
				var started := api.start_session(conn_type, conn_data)
				_refresh_panel_session_status()
				if not started:
					var errs := _logs_since(log_cursor, HEGoLog.LEVEL_ERROR)
					var detail := "; ".join(errs.map(func(e): return str(e.get("message", "")))) if not errs.is_empty() else "Check Houdini installation path and license."
					return _error("SESSION_START_FAILED", "Could not start Houdini session: " + detail)
		"stop":
			var stopped := api.stop_session()
			_refresh_panel_session_status()
			payload["stopped"] = stopped
		"libraries":
			if not api.is_session_active():
				return _error("NO_SESSION", "No active Houdini session. Start one with hego_session(action='start').")
			payload["libraries"] = to_json_safe(api.get_hda_libraries())
		"load_library":
			if not api.is_session_active():
				return _error("NO_SESSION", "No active Houdini session. Start one with hego_session(action='start').")
			var raw_path := str(params.get("library_path", "")).strip_edges()
			if raw_path.is_empty():
				return _error("INVALID_PARAMS", "'library_path' is required for load_library.")
			var resolved_path := ProjectSettings.globalize_path(raw_path) if raw_path.begins_with("res://") or raw_path.begins_with("user://") else raw_path
			var wait_host := _task_host()
			var loaded := await HEGoNodeUtil.checked_task(wait_host, api.load_hda_library(resolved_path))
			if not loaded.ok:
				return _error("LOAD_LIBRARY_FAILED", str(loaded.message))
			payload["loaded_library"] = resolved_path
			payload["result"] = to_json_safe(loaded.value)
		_:
			return _error("INVALID_PARAMS", "Unknown session action '%s'. Use status, start, stop, libraries, or load_library." % action)

	payload["active"] = api.is_session_active()
	payload["houdini_installation_path"] = api.get_houdini_installation_path()
	payload["pending_tasks"] = api.get_task_pending_count()
	var current_task := api.get_current_task()
	payload["current_task"] = {
		"description": current_task.get_description(),
		"node_id": current_task.get_node_id(),
		"status": current_task.get_status(),
	} if current_task != null else null

	if bool(params.get("include_logs", false)):
		var level_name := str(params.get("log_level", "WARNING")).to_upper()
		var min_level: int = int(LOG_LEVELS.get(level_name, HEGoLog.LEVEL_WARNING))
		var limit := clampi(_as_int(params.get("log_limit", 25), 25), 1, 200)
		var entries := _logs_since(0, min_level)
		if entries.size() > limit:
			entries = entries.slice(entries.size() - limit)
		payload["logs"] = entries
	return _ok(payload)


func _cmd_list_hosts(params: Dictionary) -> Dictionary:
	var scene := _scene_root()
	if scene == null:
		return _error("NO_SCENE", "No scene is currently open in the editor.")
	var root_path := str(params.get("root_path", "")).strip_edges()
	var search_root := scene if root_path.is_empty() else resolve_node_path(scene, root_path)
	if search_root == null:
		return _error("NODE_NOT_FOUND", "Root node not found: " + root_path)

	var hosts: Array = []
	_collect_hosts(search_root, scene, hosts)
	var api := HEGoAPI.get_singleton()
	return _ok({
		"scene_path": scene.scene_file_path,
		"session_active": api != null and api.is_session_active(),
		"count": hosts.size(),
		"hosts": hosts,
	})


func _cmd_get_parms(params: Dictionary) -> Dictionary:
	var node_path := str(params.get("node_path", "")).strip_edges()
	if node_path.is_empty():
		return _error("INVALID_PARAMS", "'node_path' is required.")
	var asset_label := str(params.get("asset_label", ""))
	var auto_instantiate := bool(params.get("auto_instantiate", true))
	var auto_start := bool(params.get("auto_start_session", false))
	var include_hidden := bool(params.get("include_hidden", false))
	var compact := bool(params.get("compact", true))
	var filter_text := str(params.get("filter", "")).strip_edges()
	var include_help_page := bool(params.get("include_help_page", false))

	var resolved := await _resolve_host_asset(node_path, asset_label, auto_instantiate, auto_start)
	if not resolved.ok:
		return resolved
	var host: Node = resolved.host
	var asset: HEGoAssetNode = resolved.asset
	var label: String = resolved.label

	var parms_reply := await HEGoNodeUtil.checked_task(host, asset.get_parms_dict())
	if not parms_reply.ok or not parms_reply.value is Dictionary:
		return _error("PARM_READ_FAILED", str(parms_reply.get("message", "Could not read HDA parameters.")))

	var raw_parms: Dictionary = parms_reply.value
	var formatted: Array = format_parms(raw_parms, compact, include_hidden, filter_text)

	var input_names_reply := await HEGoNodeUtil.checked_task(host, asset.get_input_names())
	var input_names: PackedStringArray = input_names_reply.value if input_names_reply.ok and input_names_reply.value is PackedStringArray else PackedStringArray()

	var result := {
		"node_path": _scene_relative_path(host),
		"asset_label": label,
		"op_name": asset.op_name,
		"node_id": asset.get_id(),
		"parm_count": _count_leaf_parms(formatted),
		"parms": formatted,
		"inputs": _format_inputs(host, input_names),
		"parameter_links": to_json_safe(ParameterLinks.saved(host, ParameterLinks.asset_key(host, asset))),
	}
	if include_help_page:
		var help_reply := await HEGoNodeUtil.checked_task(host, asset.get_help_page())
		if help_reply.ok and help_reply.value is Dictionary:
			result["help_page"] = to_json_safe(help_reply.value)
	return _ok(result)


func _cmd_set_parms(params: Dictionary) -> Dictionary:
	var node_path := str(params.get("node_path", "")).strip_edges()
	if node_path.is_empty():
		return _error("INVALID_PARAMS", "'node_path' is required.")
	if _is_panel_cooking():
		return _error("BUSY", "The HEGo bottom panel is currently running a cook. Retry once it finishes.")

	var multiparm_ops: Variant = params.get("multiparm_ops", [])
	var parm_edits: Variant = params.get("parms", {})
	var node_parm_edits: Variant = params.get("node_parms", {})
	if not multiparm_ops is Array:
		return _error("INVALID_PARAMS", "'multiparm_ops' must be an array.")
	if not parm_edits is Dictionary:
		return _error("INVALID_PARAMS", "'parms' must be an object mapping parameter names to values.")
	if not node_parm_edits is Dictionary:
		return _error("INVALID_PARAMS", "'node_parms' must be an object mapping node-parameter names to scene paths or null.")
	if multiparm_ops.is_empty() and parm_edits.is_empty() and node_parm_edits.is_empty():
		return _error("INVALID_PARAMS", "Provide at least one of 'parms', 'multiparm_ops', or 'node_parms'.")

	var asset_label := str(params.get("asset_label", ""))
	var auto_instantiate := bool(params.get("auto_instantiate", true))
	var auto_start := bool(params.get("auto_start_session", false))
	var resolved := await _resolve_host_asset(node_path, asset_label, auto_instantiate, auto_start)
	if not resolved.ok:
		return resolved
	var host: Node = resolved.host
	var asset: HEGoAssetNode = resolved.asset
	var label: String = resolved.label
	var asset_key := ParameterLinks.asset_key(host, asset)

	# 1. Structural multiparm / ramp edits first so newly inserted row parms exist before value writes.
	var applied_ops: Array = []
	var edited_names: Array[String] = []
	for raw_op in multiparm_ops:
		if not raw_op is Dictionary:
			return _error("INVALID_PARAMS", "Each entry in 'multiparm_ops' must be an object.")
		var op_kind := str(raw_op.get("op", "")).to_lower()
		var block_name := str(raw_op.get("parm", "")).strip_edges()
		if block_name.is_empty():
			return _error("INVALID_PARAMS", "Each multiparm op requires 'parm'.")

		var before_reply := await HEGoNodeUtil.checked_task(host, asset.get_parms_dict())
		if not before_reply.ok or not before_reply.value is Dictionary:
			return _error("PARM_READ_FAILED", str(before_reply.get("message", "Could not read parameters before multiparm edit.")))
		var before_map := flatten_parm_descriptors(before_reply.value)
		if not before_map.has(block_name):
			return _error("UNKNOWN_PARM", "Multiparm parameter '%s' was not found." % block_name)
		var desc: Dictionary = before_map[block_name]
		if int(desc.get("type", -1)) != 1:
			return _error("INVALID_PARAMS", "Parameter '%s' is not a multiparm or ramp." % block_name)

		var task: HEGoTask
		var change := {}
		match op_kind:
			"insert":
				var pos := _parse_strict_int(raw_op.get("position"))
				if not pos.ok:
					return _error("INVALID_PARAMS", "Multiparm 'insert' on '%s' requires integer 'position'." % block_name)
				task = asset.insert_multiparm_instance(int(desc["id"]), pos.value)
				change = {"block": block_name, "position": pos.value, "delta": 1}
			"remove":
				var pos := _parse_strict_int(raw_op.get("position"))
				if not pos.ok:
					return _error("INVALID_PARAMS", "Multiparm 'remove' on '%s' requires integer 'position'." % block_name)
				task = asset.remove_multiparm_instance(int(desc["id"]), pos.value)
				change = {"block": block_name, "position": pos.value, "delta": -1}
			"set_count":
				var cnt := _parse_strict_int(raw_op.get("count"))
				if not cnt.ok or cnt.value < 0:
					return _error("INVALID_PARAMS", "Multiparm 'set_count' on '%s' requires non-negative integer 'count'." % block_name)
				task = asset.set_parm(block_name, cnt.value)
				change = {"block": block_name, "position": 0, "delta": 0}
			_:
				return _error("INVALID_PARAMS", "Unknown multiparm op '%s'. Use insert, remove, or set_count." % op_kind)

		var op_res := await HEGoNodeUtil.checked_task(host, task)
		if not op_res.ok:
			return _error("MULTIPARM_EDIT_FAILED", str(op_res.message))

		var links := ParameterLinks.saved(host, asset_key)
		if not links.is_empty():
			var after_reply := await HEGoNodeUtil.checked_task(host, asset.get_parms_dict())
			if after_reply.ok and after_reply.value is Dictionary:
				links = ParameterLinks.remap_instances(links, before_reply.value, after_reply.value, change)
				ParameterLinks.store(host, asset_key, links)
		applied_ops.append(raw_op.duplicate(true))
		if not edited_names.has(block_name):
			edited_names.append(block_name)

	# 2. Value edits via validated atomic batch.
	if not parm_edits.is_empty():
		var current_reply := await HEGoNodeUtil.checked_task(host, asset.get_parms_dict())
		if not current_reply.ok or not current_reply.value is Dictionary:
			return _error("PARM_READ_FAILED", str(current_reply.get("message", "Could not read parameters before write.")))
		var by_name := flatten_parm_descriptors(current_reply.value)
		var coerced := {}
		for raw_key in parm_edits:
			var parm_name := str(raw_key)
			var desc: Dictionary = by_name.get(parm_name, {})
			var conv := coerce_parm_value(parm_name, desc, parm_edits[raw_key])
			if not conv.ok:
				return _error("INVALID_PARM_VALUE", str(conv.message))
			coerced[parm_name] = conv.value
			edited_names.append(parm_name)

		var write_res := await HEGoNodeUtil.checked_task(host, asset.set_parms_batch(coerced))
		if not write_res.ok:
			return _error("PARM_WRITE_FAILED", str(write_res.message))

		# Setting a literal string on a node parameter replaces any saved scene-node link.
		if not asset_key.is_empty():
			var links := ParameterLinks.saved(host, asset_key)
			var links_changed := false
			for parm_name in edited_names:
				if links.has(parm_name):
					links.erase(parm_name)
					links_changed = true
			if links_changed:
				ParameterLinks.store(host, asset_key, links)

	# 3. Durable scene-node reference parameters.
	var applied_node_parms := {}
	if not node_parm_edits.is_empty():
		var scene := _scene_root()
		var links := ParameterLinks.saved(host, asset_key)
		for raw_key in node_parm_edits:
			var parm_name := str(raw_key)
			var spec: Variant = node_parm_edits[raw_key]
			if spec == null or (spec is String and str(spec).strip_edges().is_empty()):
				var clear_res := await HEGoNodeUtil.checked_task(host, asset.set_node_parm(parm_name, null))
				if not clear_res.ok:
					return _error("NODE_PARM_FAILED", str(clear_res.message))
				links.erase(parm_name)
				applied_node_parms[parm_name] = null
				edited_names.append(parm_name)
				continue

			var target_path := ""
			var target_label := ""
			if spec is String:
				target_path = spec.strip_edges()
			elif spec is Dictionary:
				target_path = str(spec.get("node_path", "")).strip_edges()
				target_label = str(spec.get("asset_label", ""))
			else:
				return _error("INVALID_PARAMS", "Node parameter '%s' expects a scene node path string, {node_path, asset_label}, or null." % parm_name)

			if scene == null:
				return _error("NO_SCENE", "No open scene to resolve node parameter target '%s'." % target_path)
			var source_resolved := await _resolve_host_asset(target_path, target_label, auto_instantiate, auto_start)
			if not source_resolved.ok:
				return source_resolved
			var source_host: Node = source_resolved.host
			var source_asset: HEGoAssetNode = source_resolved.asset
			var source_label: String = source_resolved.label

			var set_res := await HEGoNodeUtil.checked_task(host, asset.set_node_parm(parm_name, source_asset))
			if not set_res.ok:
				return _error("NODE_PARM_FAILED", str(set_res.message))
			var binding := {
				"path": host.get_path_to(source_host),
				"label": source_label,
				"op": source_asset.op_name,
			}
			links[parm_name] = binding
			applied_node_parms[parm_name] = to_json_safe(binding)
			edited_names.append(parm_name)
		if not asset_key.is_empty():
			ParameterLinks.store(host, asset_key, links)

	# 4. Sync parm_stash, notify cook extensions, mark unsaved, refresh panel.
	var stash_saved := await _snapshot_parm_stash(host, asset)
	if host.has_method("hego_notify_cook_inputs_changed"):
		host.hego_notify_cook_inputs_changed()
	_mark_scene_unsaved(host)
	await _refresh_panel_if_showing(host)

	# 5. Optionally cook right away.
	var cook_payload: Variant = null
	if bool(params.get("cook", false)):
		var cook_reply := await _cmd_cook({"node_path": _scene_relative_path(host), "rebuild": false})
		if not cook_reply.get("ok", false):
			return cook_reply
		cook_payload = cook_reply.get("result")

	# 6. Read back updated values for all edited parameters.
	var readback := {}
	var after_parms := await HEGoNodeUtil.checked_task(host, asset.get_parms_dict())
	if after_parms.ok and after_parms.value is Dictionary:
		var flat := flatten_parm_descriptors(after_parms.value)
		var by_id := _index_parm_descriptors_by_id(after_parms.value)
		for parm_name in edited_names:
			if flat.has(parm_name):
				readback[parm_name] = _format_parm_node(flat[parm_name], true, true, "", by_id)

	var result := {
		"node_path": _scene_relative_path(host),
		"asset_label": label,
		"op_name": asset.op_name,
		"stash_saved": stash_saved,
		"applied_multiparm_ops": applied_ops.size(),
		"applied_node_parms": applied_node_parms,
		"updated_parms": readback,
	}
	if not stash_saved:
		result["note"] = "Host does not expose hego_set_parm_stash/hego_set_asset_parm_stash; run hego_cook to persist changes."
	if cook_payload != null:
		result["cook"] = cook_payload
	return _ok(result)


func _cmd_set_inputs(params: Dictionary) -> Dictionary:
	var node_path := str(params.get("node_path", "")).strip_edges()
	if node_path.is_empty():
		return _error("INVALID_PARAMS", "'node_path' is required.")
	if _is_panel_cooking():
		return _error("BUSY", "The HEGo bottom panel is currently running a cook. Retry once it finishes.")

	var host := _resolve_host(node_path)
	if host == null:
		return _error("NODE_NOT_FOUND", "HEGo host node not found: " + node_path)
	if not host.has_method("hego_set_input_stash"):
		return _error("UNSUPPORTED_HOST", "Host '%s' does not implement hego_set_input_stash()." % _scene_relative_path(host))

	var mode := str(params.get("mode", "merge")).to_lower()
	if mode != "merge" and mode != "replace":
		return _error("INVALID_PARAMS", "'mode' must be 'merge' or 'replace'.")
	var allow_missing := bool(params.get("allow_missing", false))
	var raw_updates: Variant = params.get("inputs")
	if not raw_updates is Array:
		return _error("INVALID_PARAMS", "'inputs' must be an array of input row objects.")

	var rows: Array = []
	if mode == "merge" and host.has_method("hego_get_input_stash"):
		var existing: Variant = host.hego_get_input_stash()
		if existing is Array:
			rows = existing.duplicate(true)

	# Optionally resolve input names if the primary asset is already instantiated.
	var input_names := PackedStringArray()
	var panel_entries := ParameterLinks.panel_assets(host)
	if not panel_entries.is_empty():
		var primary: Variant = panel_entries[0].get("asset")
		if primary is HEGoAssetNode and primary.get_id() >= 0:
			var names_reply := await HEGoNodeUtil.checked_task(host, primary.get_input_names())
			if names_reply.ok and names_reply.value is PackedStringArray:
				input_names = names_reply.value

	var scene := _scene_root()
	for entry in raw_updates:
		if not entry is Dictionary:
			return _error("INVALID_PARAMS", "Each entry in 'inputs' must be an object.")
		var idx := -1
		if entry.has("index"):
			var parsed_idx := _parse_strict_int(entry["index"])
			if not parsed_idx.ok or parsed_idx.value < 0:
				return _error("INVALID_PARAMS", "Input row 'index' must be a non-negative integer.")
			idx = parsed_idx.value
		elif entry.has("name"):
			var wanted_name := str(entry["name"])
			idx = input_names.find(wanted_name)
			if idx < 0:
				return _error("UNKNOWN_INPUT", "Input name '%s' not found on live HDA (available: %s). Instantiate/cook first or specify integer 'index'." % [wanted_name, ", ".join(input_names)])
		else:
			return _error("INVALID_PARAMS", "Each input row object requires 'index' (or 'name' when instantiated).")

		while rows.size() <= idx:
			rows.append({"inputs": [], "settings": {}})
		var current_row: Dictionary = rows[idx].duplicate(true) if rows[idx] is Dictionary else {"inputs": [], "settings": {}}

		if entry.has("nodes"):
			var raw_nodes: Variant = entry["nodes"]
			if not raw_nodes is Array:
				return _error("INVALID_PARAMS", "Input row %d 'nodes' must be an array of node path strings." % idx)
			var normalized_paths: Array = []
			for raw_path in raw_nodes:
				var path_str := str(raw_path).strip_edges()
				if path_str.is_empty():
					continue
				var resolved_path := _normalize_input_node_path(host, scene, path_str, allow_missing)
				if not resolved_path.ok:
					return _error("NODE_NOT_FOUND", str(resolved_path.message))
				normalized_paths.append(resolved_path.value)
			current_row["inputs"] = normalized_paths

		if entry.has("textures"):
			var raw_textures: Variant = entry["textures"]
			if not raw_textures is Array:
				return _error("INVALID_PARAMS", "Input row %d 'textures' must be an array." % idx)
			var textures: Array = []
			for tex_spec in raw_textures:
				var parsed_tex := _parse_texture_spec(tex_spec)
				if not parsed_tex.ok:
					return _error("INVALID_TEXTURE", str(parsed_tex.message))
				textures.append(parsed_tex.value)
			if textures.is_empty():
				current_row.erase("textures")
			else:
				current_row["textures"] = textures

		if entry.has("settings"):
			var new_settings: Variant = entry["settings"]
			if not new_settings is Dictionary:
				return _error("INVALID_PARAMS", "Input row %d 'settings' must be an object." % idx)
			var merge_settings := bool(entry.get("merge_settings", true))
			var settings: Dictionary = current_row.get("settings", {}).duplicate(true) if merge_settings and current_row.get("settings") is Dictionary else {}
			for k in new_settings:
				if new_settings[k] == null:
					settings.erase(k)
				else:
					settings[k] = new_settings[k]
			current_row["settings"] = settings
		elif not current_row.has("settings") or not current_row["settings"] is Dictionary:
			current_row["settings"] = {}

		rows[idx] = current_row

	host.hego_set_input_stash(rows)
	_mark_scene_unsaved(host)
	await _refresh_panel_if_showing(host)

	var cook_payload: Variant = null
	if bool(params.get("cook", false)):
		var cook_reply := await _cmd_cook({"node_path": _scene_relative_path(host), "rebuild": false})
		if not cook_reply.get("ok", false):
			return cook_reply
		cook_payload = cook_reply.get("result")

	var result := {
		"node_path": _scene_relative_path(host),
		"inputs": _format_inputs(host, input_names),
	}
	if cook_payload != null:
		result["cook"] = cook_payload
	return _ok(result)


func _cmd_cook(params: Dictionary) -> Dictionary:
	var node_path := str(params.get("node_path", "")).strip_edges()
	if node_path.is_empty():
		return _error("INVALID_PARAMS", "'node_path' is required.")
	if _is_panel_cooking():
		return _error("BUSY", "The HEGo bottom panel is currently running a cook. Retry once it finishes.")

	var host := _resolve_host(node_path)
	if host == null:
		return _error("NODE_NOT_FOUND", "HEGo host node not found: " + node_path)

	var rebuild := bool(params.get("rebuild", false))
	if rebuild and not host.has_method("hego_rebuild"):
		return _error("UNSUPPORTED_HOST", "Host '%s' does not implement hego_rebuild()." % _scene_relative_path(host))
	if not rebuild and not host.has_method("cook"):
		return _error("UNSUPPORTED_HOST", "Host '%s' does not implement cook()." % _scene_relative_path(host))

	var api := HEGoAPI.get_singleton()
	if api == null:
		return _error("NO_HEGO_API", "HEGoAPI singleton is not available.")
	if not api.is_session_active():
		if bool(params.get("auto_start_session", false)):
			if not api.start_session(HEGoAPI.SESSION_NAMED_PIPE, "hapi"):
				return _error("SESSION_START_FAILED", "Could not start Houdini session before cooking.")
			_refresh_panel_session_status()
		else:
			return _error("NO_SESSION", "No active Houdini session. Start one with hego_session(action='start') or pass auto_start_session=true.")

	var log_cursor := _log_cursor()
	var started_usec := Time.get_ticks_usec()
	var rebuild_ok := true
	if rebuild:
		rebuild_ok = bool(await host.hego_rebuild())
	else:
		await host.cook()
	var elapsed_ms := float(Time.get_ticks_usec() - started_usec) / 1000.0

	if not is_instance_valid(host):
		return _error("HOST_FREED", "Host node was removed during the cook.")

	var succeeded := rebuild_ok
	if host.has_method("hego_did_last_cook_succeed"):
		succeeded = succeeded and bool(host.hego_did_last_cook_succeed())

	var outputs := []
	if succeeded:
		for entry in ParameterLinks.panel_assets(host):
			var asset: Variant = entry.get("asset")
			if asset is HEGoAssetNode and asset.get_id() >= 0:
				var summary_reply := await HEGoNodeUtil.checked_task(host, asset.get_output_summary())
				outputs.append({
					"label": str(entry.get("label", "")),
					"op_name": asset.op_name,
					"summary": to_json_safe(summary_reply.value) if summary_reply.ok and summary_reply.value is Dictionary else {},
				})
		if host.has_method("hego_set_parm_stash"):
			var entries := ParameterLinks.panel_assets(host)
			if not entries.is_empty() and entries[0].get("asset") is HEGoAssetNode and entries[0]["asset"].get_id() >= 0:
				await _snapshot_parm_stash(host, entries[0]["asset"])
		_mark_scene_unsaved(host)

	await _refresh_panel_if_showing(host)

	var entries_since := _logs_since(log_cursor, HEGoLog.LEVEL_WARNING)
	var warnings: Array = []
	var errors: Array = []
	for log_entry in entries_since:
		if int(log_entry.get("level", 0)) >= HEGoLog.LEVEL_ERROR:
			errors.append(log_entry)
		else:
			warnings.append(log_entry)

	return _ok({
		"node_path": _scene_relative_path(host),
		"rebuild": rebuild,
		"succeeded": succeeded,
		"elapsed_ms": snappedf(elapsed_ms, 0.1),
		"outputs": outputs,
		"warnings": warnings,
		"errors": errors,
	})


func _cmd_presets(params: Dictionary) -> Dictionary:
	var node_path := str(params.get("node_path", "")).strip_edges()
	if node_path.is_empty():
		return _error("INVALID_PARAMS", "'node_path' is required.")
	var action := str(params.get("action", "list")).to_lower()
	var preset_name := str(params.get("preset_name", "")).strip_edges()
	var asset_label := str(params.get("asset_label", ""))

	var host := _resolve_host(node_path)
	if host == null:
		return _error("NODE_NOT_FOUND", "HEGo host node not found: " + node_path)
	if not host.has_method("hego_get_asset_name"):
		return _error("UNSUPPORTED_HOST", "Host '%s' does not implement hego_get_asset_name()." % _scene_relative_path(host))

	var operator := str(host.hego_get_asset_name())
	if operator.is_empty():
		return _error("NO_ASSET_NAME", "Host '%s' has no asset_name assigned." % _scene_relative_path(host))
	var res_path := HEGoHDAPreset.preset_res_path(operator)

	if action == "list":
		var names: Array = []
		if ResourceLoader.exists(res_path):
			var res := ResourceLoader.load(res_path)
			if res is HEGoHDAPreset and res.presets is Dictionary:
				for k in res.presets.keys():
					names.append(str(k))
				names.sort()
		return _ok({
			"node_path": _scene_relative_path(host),
			"asset_name": operator,
			"resource_path": res_path,
			"presets": names,
		})

	if preset_name.is_empty():
		return _error("INVALID_PARAMS", "'preset_name' is required for preset action '%s'." % action)
	if _is_panel_cooking():
		return _error("BUSY", "The HEGo bottom panel is currently running a cook. Retry once it finishes.")

	var auto_instantiate := bool(params.get("auto_instantiate", true))
	var auto_start := bool(params.get("auto_start_session", false))
	var resolved := await _resolve_host_asset(node_path, asset_label, auto_instantiate, auto_start)
	if not resolved.ok:
		return resolved
	var asset: HEGoAssetNode = resolved.asset
	var asset_key := ParameterLinks.asset_key(host, asset)

	match action:
		"load":
			if not ResourceLoader.exists(res_path):
				return _error("PRESET_NOT_FOUND", "No preset resource exists at " + res_path)
			var res := ResourceLoader.load(res_path)
			if not (res is HEGoHDAPreset and res.presets is Dictionary) or not res.presets.has(preset_name):
				return _error("PRESET_NOT_FOUND", "Preset '%s' not found in %s." % [preset_name, res_path])
			var previous_reply := await HEGoNodeUtil.checked_task(host, asset.get_preset())
			if not previous_reply.ok or not previous_reply.value is PackedByteArray:
				return _error("PRESET_READ_FAILED", str(previous_reply.get("message", "Could not capture rollback preset.")))
			var old_links := ParameterLinks.saved(host, asset_key)
			var new_links: Dictionary = res.parameter_links.get(preset_name, {}) if res.parameter_links is Dictionary else {}

			var apply_res := await HEGoNodeUtil.checked_task(host, asset.set_preset(res.presets[preset_name]))
			var applied: bool = apply_res.ok
			var error_msg := str(apply_res.get("message", ""))
			if applied and not new_links.is_empty():
				applied = await ParameterLinks.restore(host, asset, new_links)
				if not applied:
					error_msg = "Failed to restore saved scene-node parameter links for preset '%s'." % preset_name
			if not applied:
				# Roll back partial HAPI preset writes just like hda_tab.gd.
				var rolled := await HEGoNodeUtil.checked_task(host, asset.set_preset(previous_reply.value))
				if rolled.ok:
					await ParameterLinks.restore(host, asset, old_links)
				return _error("PRESET_LOAD_FAILED", error_msg)

			ParameterLinks.store(host, asset_key, new_links)
			await _snapshot_parm_stash(host, asset)
			if host.has_method("hego_notify_cook_inputs_changed"):
				host.hego_notify_cook_inputs_changed()
			_mark_scene_unsaved(host)
			await _refresh_panel_if_showing(host)

			var cook_payload: Variant = null
			if bool(params.get("cook", false)):
				var cook_reply := await _cmd_cook({"node_path": _scene_relative_path(host), "rebuild": false})
				if not cook_reply.get("ok", false):
					return cook_reply
				cook_payload = cook_reply.get("result")

			var out := {
				"node_path": _scene_relative_path(host),
				"preset_name": preset_name,
				"resource_path": res_path,
				"loaded": true,
			}
			if cook_payload != null:
				out["cook"] = cook_payload
			return _ok(out)

		"create", "save":
			var snapshot := await HEGoNodeUtil.checked_task(host, asset.get_preset())
			if not snapshot.ok or not snapshot.value is PackedByteArray or snapshot.value.is_empty():
				return _error("PRESET_READ_FAILED", str(snapshot.get("message", "Could not read preset from Houdini.")))
			var dir_path := res_path.get_base_dir()
			if not dir_path.is_empty() and not DirAccess.dir_exists_absolute(dir_path):
				var mk_err := DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(dir_path))
				if mk_err != OK:
					return _error("PRESET_SAVE_FAILED", "Could not create preset directory %s (%s)." % [dir_path, error_string(mk_err)])
			var res: HEGoHDAPreset
			if ResourceLoader.exists(res_path):
				var loaded_res := ResourceLoader.load(res_path)
				if not loaded_res is HEGoHDAPreset:
					return _error("PRESET_SAVE_FAILED", "File at %s is not a HEGoHDAPreset." % res_path)
				res = loaded_res
				if action == "create" and res.presets.has(preset_name):
					return _error("PRESET_EXISTS", "Preset '%s' already exists. Use action='save' to overwrite it." % preset_name)
				if action == "save" and not res.presets.has(preset_name):
					return _error("PRESET_NOT_FOUND", "Preset '%s' does not exist in %s. Use action='create' to add a new preset." % [preset_name, res_path])
			else:
				if action == "save":
					return _error("PRESET_NOT_FOUND", "No preset file exists at %s. Use action='create' first." % res_path)
				res = HEGoHDAPreset.new()
				res.presets = {}
			res.presets[preset_name] = snapshot.value
			if not res.parameter_links is Dictionary:
				res.parameter_links = {}
			res.parameter_links[preset_name] = ParameterLinks.saved(host, asset_key)
			var save_err := ResourceSaver.save(res, res_path)
			if save_err != OK:
				return _error("PRESET_SAVE_FAILED", "ResourceSaver.save failed (%s)." % error_string(save_err))
			await _refresh_panel_if_showing(host)
			return _ok({
				"node_path": _scene_relative_path(host),
				"preset_name": preset_name,
				"resource_path": res_path,
				"saved": true,
			})

		_:
			return _error("INVALID_PARAMS", "Unknown preset action '%s'. Use list, load, save, or create." % action)


# ─────────────────────────────────────────────
# Host / Asset resolution & panel sync
# ─────────────────────────────────────────────

func _scene_root() -> Node:
	if is_instance_valid(_scene_root_override):
		return _scene_root_override
	if Engine.is_editor_hint():
		var ei := Engine.get_singleton("EditorInterface")
		if ei != null:
			var edited: Variant = ei.call("get_edited_scene_root")
			if edited is Node:
				return edited
	var tree := _tree()
	return tree.current_scene if tree != null else null


func _tree() -> SceneTree:
	if is_instance_valid(_owner) and _owner.is_inside_tree():
		return _owner.get_tree()
	return Engine.get_main_loop() as SceneTree


func _task_host() -> Node:
	var scene := _scene_root()
	if is_instance_valid(scene) and scene.is_inside_tree():
		return scene
	if is_instance_valid(_owner) and _owner.is_inside_tree():
		return _owner
	var tree := _tree()
	return tree.root if tree != null else null


func _bottom_panel() -> Node:
	var tree := _tree()
	if tree == null:
		return null
	return tree.get_first_node_in_group(&"_hego_bottom_panel")


func _hda_tab() -> Control:
	var panel := _bottom_panel()
	if panel != null and panel.has_method("get_hda_tab"):
		return panel.call("get_hda_tab") as Control
	return null


func _is_panel_cooking() -> bool:
	var tab := _hda_tab()
	return tab != null and tab.has_method("is_cooking") and bool(tab.call("is_cooking"))


func _refresh_panel_session_status() -> void:
	var panel := _bottom_panel()
	if panel != null and panel.has_method("refresh_session_status"):
		panel.call("refresh_session_status")


func _refresh_panel_if_showing(host: Node) -> void:
	var tab := _hda_tab()
	if tab != null and tab.has_method("refresh_if_showing"):
		await tab.call("refresh_if_showing", host)


func _mark_scene_unsaved(host: Node) -> void:
	if not Engine.is_editor_hint() or not is_instance_valid(host):
		return
	var scene := _scene_root()
	var ei := Engine.get_singleton("EditorInterface")
	if scene != null and ei != null and (host == scene or scene.is_ancestor_of(host)):
		ei.call("mark_scene_as_unsaved")


func _scene_relative_path(node: Node) -> String:
	var scene := _scene_root()
	if scene == null:
		return str(node.get_path())
	if node == scene:
		return "."
	return str(scene.get_path_to(node))


static func resolve_node_path(scene: Node, raw_path: String) -> Node:
	if scene == null:
		return null
	var path := raw_path.strip_edges()
	if path.is_empty() or path == "." or path == "/" or path == "/root" or path == str(scene.get_path()):
		return scene
	if path.begins_with("/root/"):
		var parts := path.split("/")
		if parts.size() >= 3 and parts[2] == str(scene.name):
			var rel := "/".join(parts.slice(3))
			return scene if rel.is_empty() else scene.get_node_or_null(rel)
	if path.begins_with("/"):
		path = path.substr(1)
	return scene.get_node_or_null(path)


func _resolve_host(node_path: String) -> Node:
	var scene := _scene_root()
	if scene == null:
		return null
	return resolve_node_path(scene, node_path)


func _collect_hosts(node: Node, scene: Node, out: Array) -> void:
	if node.has_method("hego_use_bottom_panel") and bool(node.hego_use_bottom_panel()):
		var asset_name := str(node.hego_get_asset_name()) if node.has_method("hego_get_asset_name") else ""
		var assets_info: Array = []
		for entry in ParameterLinks.panel_assets(node):
			var asset: Variant = entry.get("asset")
			if asset is HEGoAssetNode:
				assets_info.append({
					"label": str(entry.get("label", "")),
					"op_name": asset.op_name,
					"instantiated": asset.get_id() >= 0,
					"node_id": asset.get_id(),
				})
		if assets_info.is_empty() and not asset_name.is_empty():
			assets_info.append({
				"label": "",
				"op_name": asset_name,
				"instantiated": false,
				"node_id": -1,
			})
		var stash: Variant = node.get("parm_stash")
		var inputs: Variant = node.hego_get_input_stash() if node.has_method("hego_get_input_stash") else []
		var script_res: Variant = node.get_script()
		var cls := ""
		if script_res is Script:
			cls = str(script_res.get_global_name())
		if cls.is_empty():
			cls = node.get_class()
		out.append({
			"node_path": "." if node == scene else str(scene.get_path_to(node)),
			"name": str(node.name),
			"class": cls,
			"asset_name": asset_name,
			"assets": assets_info,
			"has_parm_stash": stash is PackedByteArray and not stash.is_empty(),
			"input_count": inputs.size() if inputs is Array else 0,
			"requires_explicit_cook": bool(node.hego_requires_explicit_cook()) if node.has_method("hego_requires_explicit_cook") else false,
		})
	for child in node.get_children():
		_collect_hosts(child, scene, out)


func _resolve_host_asset(node_path: String, asset_label: String, auto_instantiate: bool, auto_start_session: bool) -> Dictionary:
	var host := _resolve_host(node_path)
	if host == null:
		return _error("NODE_NOT_FOUND", "HEGo host node not found: " + node_path)

	var entries := ParameterLinks.panel_assets(host)
	var chosen_asset: HEGoAssetNode = null
	var chosen_label := asset_label

	if not asset_label.is_empty():
		for entry in entries:
			if str(entry.get("label", "")) == asset_label and entry.get("asset") is HEGoAssetNode:
				chosen_asset = entry["asset"]
				chosen_label = asset_label
				break
	else:
		for entry in entries:
			if entry.get("asset") is HEGoAssetNode:
				chosen_asset = entry["asset"]
				chosen_label = str(entry.get("label", ""))
				break

	if chosen_asset != null and chosen_asset.get_id() >= 0:
		return {"ok": true, "host": host, "asset": chosen_asset, "label": chosen_label}

	if not auto_instantiate:
		return _error("NOT_INSTANTIATED", "HDA on '%s' is not instantiated yet. Pass auto_instantiate=true or run hego_cook first." % _scene_relative_path(host))

	var api := HEGoAPI.get_singleton()
	if api == null:
		return _error("NO_HEGO_API", "HEGoAPI singleton is not available.")
	if not api.is_session_active():
		if auto_start_session:
			if not api.start_session(HEGoAPI.SESSION_NAMED_PIPE, "hapi"):
				return _error("SESSION_START_FAILED", "Could not start Houdini session.")
			_refresh_panel_session_status()
		else:
			return _error("NO_SESSION", "No active Houdini session. Start one with hego_session(action='start') or pass auto_start_session=true.")

	var host_agent: Variant = host.get("agent")
	var stash_raw: Variant = host.get("parm_stash")
	var stash := stash_raw if stash_raw is PackedByteArray else PackedByteArray()

	if chosen_asset == null and host_agent is HEGoAssetAgent and host.has_method("hego_get_asset_name"):
		var op := str(host.hego_get_asset_name())
		if op.is_empty():
			return _error("NO_ASSET_NAME", "Host '%s' has no asset_name assigned." % _scene_relative_path(host))
		chosen_asset = host_agent.asset(op)
		chosen_label = ""

	if chosen_asset == null:
		return _error("NOT_INSTANTIATED", "Host '%s' has no instantiated asset%s. Run hego_cook first." % [
			_scene_relative_path(host),
			(" matching label '%s'" % asset_label) if not asset_label.is_empty() else "",
		])

	if host_agent is HEGoAssetAgent:
		var use_stash := stash if entries.size() <= 1 else PackedByteArray()
		var ok: bool = await host_agent.instantiate(chosen_asset, use_stash, false)
		if not ok or chosen_asset.get_id() < 0:
			return _error("INSTANTIATE_FAILED", "Could not instantiate '%s' on '%s'." % [chosen_asset.op_name, _scene_relative_path(host)])
	else:
		var inst := await HEGoNodeUtil.checked_task(host, chosen_asset.instantiate())
		if not inst.ok or chosen_asset.get_id() < 0:
			return _error("INSTANTIATE_FAILED", str(inst.get("message", "Could not instantiate HDA.")))
		if not stash.is_empty() and entries.size() <= 1:
			var restored := await HEGoNodeUtil.checked_task(host, chosen_asset.set_preset(stash))
			if not restored.ok:
				return _error("PRESET_RESTORE_FAILED", str(restored.message))
		var key := ParameterLinks.asset_key(host, chosen_asset)
		var saved_links := ParameterLinks.saved(host, key)
		if not saved_links.is_empty():
			await ParameterLinks.restore(host, chosen_asset, saved_links)

	return {"ok": true, "host": host, "asset": chosen_asset, "label": chosen_label}


func _snapshot_parm_stash(host: Node, asset: HEGoAssetNode) -> bool:
	var entries := ParameterLinks.panel_assets(host)
	var primary: bool = not entries.is_empty() and entries[0].get("asset") == asset
	if not host.has_method("hego_set_asset_parm_stash") and not (primary and host.has_method("hego_set_parm_stash")):
		return false
	var snapshot := await HEGoNodeUtil.checked_task(host, asset.get_preset())
	if not snapshot.ok or not snapshot.value is PackedByteArray:
		return false
	if host.has_method("hego_set_asset_parm_stash"):
		host.hego_set_asset_parm_stash(asset, snapshot.value)
	else:
		host.hego_set_parm_stash(snapshot.value)
	return true


# ─────────────────────────────────────────────
# Formatting & JSON <-> Variant coercion
# ─────────────────────────────────────────────

static func flatten_parm_descriptors(parm_dict: Dictionary) -> Dictionary:
	var flat := {}
	for row in parm_dict.values():
		if row is Dictionary:
			_collect_descriptor(row, flat)
	return flat


static func _collect_descriptor(row: Dictionary, out: Dictionary) -> void:
	if row.has("name"):
		out[str(row["name"])] = row
	for child in row.get("children", []):
		if child is Dictionary:
			_collect_descriptor(child, out)
	for instance in row.get("instances", []):
		if instance is Array:
			for child in instance:
				if child is Dictionary:
					_collect_descriptor(child, out)


static func _index_parm_descriptors_by_id(parm_dict: Dictionary) -> Dictionary:
	var by_id := {}
	for row in parm_dict.values():
		if row is Dictionary:
			_collect_descriptor_by_id(row, by_id)
	return by_id


static func _collect_descriptor_by_id(row: Dictionary, out: Dictionary) -> void:
	if row.has("id"):
		out[int(row["id"])] = row
	for child in row.get("children", []):
		if child is Dictionary:
			_collect_descriptor_by_id(child, out)
	for instance in row.get("instances", []):
		if instance is Array:
			for child in instance:
				if child is Dictionary:
					_collect_descriptor_by_id(child, out)


static func format_parms(parm_dict: Dictionary, compact: bool, include_hidden: bool, filter_text: String) -> Array:
	var by_id := _index_parm_descriptors_by_id(parm_dict)
	var out: Array = []
	var filter_lower := filter_text.to_lower()
	for row in parm_dict.values():
		if not row is Dictionary:
			continue
		var formatted := _format_parm_node(row, compact, include_hidden, filter_lower, by_id)
		if not formatted.is_empty():
			out.append(formatted)
	return out


static func _format_parm_node(row: Dictionary, compact: bool, include_hidden: bool, filter_lower: String, by_id: Dictionary = {}) -> Dictionary:
	var visible := bool(row.get("visible", true))
	if not visible and not include_hidden:
		return {}
	var ptype := int(row.get("type", -1))
	if compact and ptype == 15:
		return {}

	var self_matches := filter_lower.is_empty() or _matches_filter(row, filter_lower)
	var child_filter := "" if (not filter_lower.is_empty() and self_matches) else filter_lower

	var formatted_children: Array = []
	if row.has("children") and row["children"] is Array:
		for child in row["children"]:
			if child is Dictionary:
				var fc := _format_parm_node(child, compact, include_hidden, child_filter, by_id)
				if not fc.is_empty():
					formatted_children.append(fc)

	var formatted_instances: Array = []
	var has_matching_instance := false
	if row.has("instances") and row["instances"] is Array:
		for inst in row["instances"]:
			var inst_out: Array = []
			if inst is Array:
				for child in inst:
					if child is Dictionary:
						var fc := _format_parm_node(child, compact, include_hidden, child_filter, by_id)
						if not fc.is_empty():
							inst_out.append(fc)
			if not inst_out.is_empty():
				has_matching_instance = true
			formatted_instances.append(inst_out)

	if not filter_lower.is_empty() and not self_matches and formatted_children.is_empty() and not has_matching_instance:
		return {}

	var out := _format_single_parm(row, compact, by_id)
	if row.has("children") and (not compact or not formatted_children.is_empty()):
		out["children"] = formatted_children
	if row.has("instances"):
		out["instances"] = formatted_instances
	return out


static func _matches_filter(row: Dictionary, filter_lower: String) -> bool:
	var pname := str(row.get("name", "")).to_lower()
	var plabel := str(row.get("label", "")).to_lower()
	if filter_lower.contains("*") or filter_lower.contains("?"):
		return pname.matchn(filter_lower) or plabel.matchn(filter_lower)
	return pname.contains(filter_lower) or plabel.contains(filter_lower)


static func _format_single_parm(row: Dictionary, compact: bool, by_id: Dictionary = {}) -> Dictionary:
	var ptype := int(row.get("type", -1))
	if not compact:
		var full: Dictionary = to_json_safe(row)
		full["type_name"] = PARM_TYPE_NAMES.get(ptype, "unknown")
		return full

	var out := {
		"name": str(row.get("name", "")),
		"label": str(row.get("label", "")),
		"type": PARM_TYPE_NAMES.get(ptype, "unknown"),
	}
	var size := int(row.get("size", 1))
	if size > 1 and ptype not in [11, 12, 13]:
		out["size"] = size
	if not bool(row.get("visible", true)):
		out["visible"] = false
	if bool(row.get("disabled", false)):
		out["disabled"] = true
	var help := str(row.get("help", "")).strip_edges()
	if not help.is_empty():
		out["help"] = help

	if row.has("values") and row["values"] is Array:
		var vals: Array = row["values"]
		if ptype == 2 and vals.size() == 1:
			out["value"] = bool(vals[0])
		elif vals.size() == 1:
			out["value"] = to_json_safe(vals[0])
		else:
			out["values"] = to_json_safe(vals)
	if row.has("raw_values") and row["raw_values"] is Array:
		var raw_vals: Array = row["raw_values"]
		var eval_vals: Array = row.get("values", [])
		if raw_vals != eval_vals:
			if raw_vals.size() == 1:
				out["raw_value"] = str(raw_vals[0])
			else:
				out["raw_values"] = to_json_safe(raw_vals)

	var bounds := {}
	if bool(row.get("has_min", false)):
		bounds["min"] = row.get("min")
	if bool(row.get("has_max", false)):
		bounds["max"] = row.get("max")
	if bool(row.get("has_ui_min", false)):
		bounds["ui_min"] = row.get("ui_min")
	if bool(row.get("has_ui_max", false)):
		bounds["ui_max"] = row.get("ui_max")
	if not bounds.is_empty():
		out["range"] = bounds

	if row.has("choices") and row["choices"] is Array and not row["choices"].is_empty():
		out["choices"] = to_json_safe(row["choices"])
		var mode := int(row.get("choice_list_type", 0))
		if mode != 0:
			out["choice_mode"] = CHOICE_MODE_NAMES.get(mode, str(mode))
		if bool(row.get("use_menu_item_token_as_value", false)):
			out["use_token_as_value"] = true

	if ptype == 1:
		out["instance_count"] = int(row.get("instance_count", 0))
		out["instance_start_offset"] = int(row.get("instance_start_offset", 1))
		var rtype := int(row.get("ramp_type", -1))
		if RAMP_TYPE_NAMES.has(rtype):
			out["ramp_type"] = RAMP_TYPE_NAMES[rtype]
	elif ptype == 10:
		out["node_id"] = int(row.get("node_id", -1))
	elif ptype == 11 or ptype == 12:
		if row.has("folder_ids") and row["folder_ids"] is Array:
			var tabs: Array = []
			for fid in row["folder_ids"]:
				var folder_row: Variant = by_id.get(int(fid))
				if folder_row is Dictionary:
					tabs.append(str(folder_row.get("label", folder_row.get("name", ""))))
			if not tabs.is_empty():
				out["tabs"] = tabs

	return out


static func _count_leaf_parms(items: Array) -> int:
	var count := 0
	for item in items:
		if not item is Dictionary:
			continue
		var has_nested: bool = item.has("children") or item.has("instances")
		if not has_nested:
			count += 1
		if item.has("children") and item["children"] is Array:
			count += _count_leaf_parms(item["children"])
		if item.has("instances") and item["instances"] is Array:
			for inst in item["instances"]:
				if inst is Array:
					count += _count_leaf_parms(inst)
	return count


static func coerce_parm_value(parm_name: String, descriptor: Dictionary, raw_value: Variant) -> Dictionary:
	# Hidden top-level parameters are omitted from get_parms_dict(); pass simple JSON
	# values straight to set_parms_batch so HAPI validates them directly.
	if descriptor.is_empty():
		if raw_value is bool or raw_value is int or raw_value is float or raw_value is String:
			return {"ok": true, "value": raw_value}
		if raw_value is Array:
			return _coerce_untyped_array(parm_name, raw_value)
		return {"ok": false, "message": "Parameter '%s' is not visible in the interface and its JSON value could not be inferred." % parm_name}

	var ptype := int(descriptor.get("type", -1))
	var size := int(descriptor.get("size", 1))

	match ptype:
		2: # TOGGLE
			if raw_value is bool:
				return {"ok": true, "value": raw_value}
			var parsed := _parse_strict_int(raw_value)
			if parsed.ok and (parsed.value == 0 or parsed.value == 1):
				return {"ok": true, "value": parsed.value == 1}
			return {"ok": false, "message": "Parameter '%s' (toggle) expects bool, 0, or 1." % parm_name}

		3: # BUTTON
			return {"ok": true, "value": 0}

		0, 1, 12: # INT, MULTIPARM count, FOLDERLIST_RADIO
			var arity := 1 if ptype == 12 else size
			if arity == 1:
				var parsed := _parse_strict_int(raw_value)
				if not parsed.ok:
					var hint := _choices_hint(descriptor)
					return {"ok": false, "message": "Parameter '%s' expects an integer%s." % [parm_name, hint]}
				return {"ok": true, "value": parsed.value}
			var elems := _extract_numeric_tuple(raw_value, arity)
			if not elems.ok:
				return {"ok": false, "message": "Parameter '%s' expects %d integers: %s" % [parm_name, arity, elems.message]}
			var packed := PackedInt32Array()
			packed.resize(arity)
			for i in arity:
				var item := _parse_strict_int(elems.value[i])
				if not item.ok:
					return {"ok": false, "message": "Parameter '%s' component %d must be an integer." % [parm_name, i]}
				packed[i] = item.value
			return {"ok": true, "value": packed}

		4: # FLOAT
			if size == 1:
				var parsed := _parse_finite_float(raw_value)
				if not parsed.ok:
					return {"ok": false, "message": "Parameter '%s' expects a finite number." % parm_name}
				return {"ok": true, "value": parsed.value}
			var elems := _extract_numeric_tuple(raw_value, size)
			if not elems.ok:
				return {"ok": false, "message": "Parameter '%s' expects %d numbers: %s" % [parm_name, size, elems.message]}
			var packed := PackedFloat64Array()
			packed.resize(size)
			for i in size:
				var item := _parse_finite_float(elems.value[i])
				if not item.ok:
					return {"ok": false, "message": "Parameter '%s' component %d must be a finite number." % [parm_name, i]}
				packed[i] = item.value
			return {"ok": true, "value": packed}

		5: # COLOR
			var color_res := _extract_color(raw_value, size)
			if not color_res.ok:
				return {"ok": false, "message": "Parameter '%s' (color, %d channels): %s" % [parm_name, size, color_res.message]}
			return color_res

		6, 7, 8, 9, 10, 16: # STRING, FILE, GEO_FILE, IMAGE_FILE, NODE, DIRECTORY
			if size == 1:
				if raw_value is String:
					return {"ok": true, "value": raw_value}
				return {"ok": false, "message": "Parameter '%s' expects a string." % parm_name}
			if not raw_value is Array or raw_value.size() != size:
				return {"ok": false, "message": "Parameter '%s' expects an array of %d strings." % [parm_name, size]}
			var packed := PackedStringArray()
			packed.resize(size)
			for i in size:
				if not raw_value[i] is String:
					return {"ok": false, "message": "Parameter '%s' component %d must be a string." % [parm_name, i]}
				packed[i] = raw_value[i]
			return {"ok": true, "value": packed}

		_:
			return {"ok": false, "message": "Parameter '%s' (type '%s') is read-only or not directly writable." % [parm_name, PARM_TYPE_NAMES.get(ptype, str(ptype))]}


static func _coerce_untyped_array(parm_name: String, items: Array) -> Dictionary:
	if items.is_empty():
		return {"ok": false, "message": "Parameter '%s' cannot accept an empty array." % parm_name}
	var all_strings := true
	var all_numbers := true
	for v in items:
		if not v is String:
			all_strings = false
		if not (v is int or v is float):
			all_numbers = false
	if all_strings:
		var ps := PackedStringArray()
		for v in items:
			ps.append(v)
		return {"ok": true, "value": ps}
	if all_numbers:
		var pf := PackedFloat64Array()
		for v in items:
			if not is_finite(float(v)):
				return {"ok": false, "message": "Parameter '%s' contains a non-finite number." % parm_name}
			pf.append(float(v))
		return {"ok": true, "value": pf}
	return {"ok": false, "message": "Parameter '%s' array elements must all be strings or all be numbers." % parm_name}


static func _extract_numeric_tuple(raw_value: Variant, arity: int) -> Dictionary:
	if raw_value is Array:
		if raw_value.size() != arity:
			return {"ok": false, "message": "got %d elements instead of %d" % [raw_value.size(), arity]}
		return {"ok": true, "value": raw_value}
	if raw_value is Dictionary and arity >= 2 and arity <= 4:
		var keys := ["x", "y", "z", "w"].slice(0, arity)
		var out: Array = []
		for k in keys:
			if not raw_value.has(k):
				return {"ok": false, "message": "object is missing '%s'" % k}
			out.append(raw_value[k])
		return {"ok": true, "value": out}
	return {"ok": false, "message": "expected a %d-element array" % arity}


static func _extract_color(raw_value: Variant, channels: int) -> Dictionary:
	if channels != 3 and channels != 4:
		return {"ok": false, "message": "unsupported color channel count"}
	var comps: Array = []
	if raw_value is Array:
		if raw_value.size() != channels:
			return {"ok": false, "message": "expected %d-element [r, g, b%s] array" % [channels, ", a" if channels == 4 else ""]}
		comps = raw_value
	elif raw_value is Dictionary:
		if not (raw_value.has("r") and raw_value.has("g") and raw_value.has("b")):
			return {"ok": false, "message": "expected {r, g, b%s}" % (", a" if channels == 4 else "")}
		comps = [raw_value["r"], raw_value["g"], raw_value["b"]]
		if channels == 4:
			comps.append(raw_value.get("a", 1.0))
	else:
		return {"ok": false, "message": "expected [r, g, b%s] array or {r, g, b} object" % (", a" if channels == 4 else "")}
	var vals: Array[float] = []
	for c in comps:
		var parsed := _parse_finite_float(c)
		if not parsed.ok:
			return {"ok": false, "message": "color channels must be finite numbers"}
		vals.append(parsed.value)
	var color := Color(vals[0], vals[1], vals[2], vals[3] if channels == 4 else 1.0)
	return {"ok": true, "value": color}


static func _choices_hint(descriptor: Dictionary) -> String:
	var choices: Variant = descriptor.get("choices", [])
	if not choices is Array or choices.is_empty():
		return ""
	var use_token := bool(descriptor.get("use_menu_item_token_as_value", false))
	var parts: PackedStringArray = []
	for i in mini(choices.size(), 8):
		var c: Dictionary = choices[i]
		var val_str := str(c.get("value", i)) if use_token else str(i)
		parts.append("%s='%s'" % [val_str, str(c.get("label", ""))])
	return " (choices: %s)" % ", ".join(parts)


static func _parse_strict_int(v: Variant) -> Dictionary:
	if v is int:
		return {"ok": true, "value": v}
	if v is float and is_finite(v) and floor(v) == v and v >= -2147483648.0 and v <= 2147483647.0:
		return {"ok": true, "value": int(v)}
	return {"ok": false}


static func _parse_finite_float(v: Variant) -> Dictionary:
	if v is int:
		return {"ok": true, "value": float(v)}
	if v is float and is_finite(v):
		return {"ok": true, "value": v}
	return {"ok": false}


static func _as_int(v: Variant, fallback: int) -> int:
	var parsed := _parse_strict_int(v)
	return parsed.value if parsed.ok else fallback


func _format_inputs(host: Node, input_names: PackedStringArray) -> Array:
	var stashed: Array = []
	if host.has_method("hego_get_input_stash"):
		var raw: Variant = host.hego_get_input_stash()
		if raw is Array:
			stashed = raw
	var count := maxi(input_names.size(), stashed.size())
	var out: Array = []
	for i in count:
		var row: Dictionary = stashed[i] if i < stashed.size() and stashed[i] is Dictionary else {}
		var textures_out: Array = []
		var raw_textures: Variant = row.get("textures", [])
		if raw_textures is Array:
			for tex_entry in raw_textures:
				if tex_entry is Dictionary:
					var res: Variant = tex_entry.get("texture")
					var enc := int(tex_entry.get("encoding", HEGoTextureInputNode.ENCODING_LINEAR))
					textures_out.append({
						"path": res.resource_path if res is Resource else "",
						"encoding": "srgb" if enc == HEGoTextureInputNode.ENCODING_SRGB else "linear",
					})
		var item := {
			"index": i,
			"name": input_names[i] if i < input_names.size() else "",
			"nodes": to_json_safe(row.get("inputs", [])),
			"settings": to_json_safe(row.get("settings", {})),
		}
		if not textures_out.is_empty():
			item["textures"] = textures_out
		out.append(item)
	return out


func _normalize_input_node_path(host: Node, scene: Node, path_str: String, allow_missing: bool) -> Dictionary:
	# Accept /root/<SceneRoot>/... paths just like godot_mcp, converting to scene-relative.
	var candidate := path_str
	if scene != null and path_str.begins_with("/root/"):
		var target := resolve_node_path(scene, path_str)
		if target != null:
			candidate = "." if target == scene else str(scene.get_path_to(target))
			return {"ok": true, "value": candidate}
		if not allow_missing:
			return {"ok": false, "message": "Input scene node not found: " + path_str}
		return {"ok": true, "value": candidate}
	var resolved := HEGoInputNodes.resolve_input_node(host, candidate)
	if resolved == null and not allow_missing:
		return {"ok": false, "message": "Input scene node not found: " + path_str}
	return {"ok": true, "value": candidate}


static func _parse_texture_spec(spec: Variant) -> Dictionary:
	var path := ""
	var encoding := HEGoTextureInputNode.ENCODING_LINEAR
	if spec is String:
		path = spec.strip_edges()
	elif spec is Dictionary:
		path = str(spec.get("path", spec.get("texture", ""))).strip_edges()
		var raw_enc: Variant = spec.get("encoding", "linear")
		if raw_enc is String:
			match raw_enc.to_lower():
				"linear":
					encoding = HEGoTextureInputNode.ENCODING_LINEAR
				"srgb":
					encoding = HEGoTextureInputNode.ENCODING_SRGB
				_:
					return {"ok": false, "message": "Unknown texture encoding '%s'. Use 'linear' or 'srgb'." % raw_enc}
		else:
			var parsed_enc := _parse_strict_int(raw_enc)
			if not parsed_enc.ok or parsed_enc.value not in [HEGoTextureInputNode.ENCODING_LINEAR, HEGoTextureInputNode.ENCODING_SRGB]:
				return {"ok": false, "message": "Texture encoding must be 'linear' (0) or 'srgb' (1)."}
			encoding = parsed_enc.value
	else:
		return {"ok": false, "message": "Texture entry must be a resource path string or {path, encoding}."}

	if path.is_empty():
		return {"ok": false, "message": "Texture entry is missing 'path'."}
	if not ResourceLoader.exists(path):
		return {"ok": false, "message": "Texture resource does not exist: " + path}
	var loaded := ResourceLoader.load(path)
	if not loaded is Texture2D:
		return {"ok": false, "message": "Resource '%s' is not a Texture2D." % path}
	return {"ok": true, "value": {"texture": loaded, "encoding": encoding}}


func _log_cursor() -> int:
	var log := HEGoLog.get_singleton()
	return log.get_cursor() if log != null else 0


func _logs_since(cursor: int, min_level: int) -> Array:
	var log := HEGoLog.get_singleton()
	if log == null:
		return []
	log.flush()
	return to_json_safe(log.get_entries_since(cursor, min_level))


static func to_json_safe(value: Variant) -> Variant:
	match typeof(value):
		TYPE_NIL, TYPE_BOOL, TYPE_INT, TYPE_STRING:
			return value
		TYPE_FLOAT:
			return value if is_finite(value) else null
		TYPE_STRING_NAME, TYPE_NODE_PATH:
			return str(value)
		TYPE_VECTOR2:
			return [value.x, value.y]
		TYPE_VECTOR2I:
			return [value.x, value.y]
		TYPE_VECTOR3:
			return [value.x, value.y, value.z]
		TYPE_VECTOR3I:
			return [value.x, value.y, value.z]
		TYPE_VECTOR4:
			return [value.x, value.y, value.z, value.w]
		TYPE_VECTOR4I:
			return [value.x, value.y, value.z, value.w]
		TYPE_COLOR:
			return [value.r, value.g, value.b, value.a]
		TYPE_ARRAY, TYPE_PACKED_STRING_ARRAY, TYPE_PACKED_INT32_ARRAY, TYPE_PACKED_INT64_ARRAY, TYPE_PACKED_FLOAT32_ARRAY, TYPE_PACKED_FLOAT64_ARRAY, TYPE_PACKED_BYTE_ARRAY:
			var arr: Array = []
			for item in value:
				arr.append(to_json_safe(item))
			return arr
		TYPE_DICTIONARY:
			var dict := {}
			for k in value:
				dict[str(k)] = to_json_safe(value[k])
			return dict
		TYPE_OBJECT:
			if value == null:
				return null
			if value is Resource:
				return value.resource_path if not value.resource_path.is_empty() else str(value)
			return str(value)
		_:
			return str(value)


static func _ok(result: Dictionary) -> Dictionary:
	return {"ok": true, "result": result}


static func _error(code: String, message: String) -> Dictionary:
	return {
		"ok": false,
		"error": {
			"code": code,
			"message": message,
		},
	}
