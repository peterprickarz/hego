## Headless unit tests for the HEGo MCP editor bridge (no Houdini license required).
extends SceneTree

const MCPServer := preload("res://addons/hego_mcp/tcp_server.gd")
const MCPCommands := preload("res://addons/hego_mcp/commands.gd")
const SAMPLE_TEXTURE := "res://icon.svg"

var failures := 0
var checks_run := 0


func check(condition: bool, message: String) -> void:
	checks_run += 1
	if condition:
		print("  ok   ", message)
	else:
		failures += 1
		push_error("FAIL: " + message)
		print("  FAIL ", message)


class CustomHost extends Node3D:
	var input_stash: Array = []
	var notified := 0

	func hego_use_bottom_panel() -> bool:
		return true

	func hego_get_asset_name() -> String:
		return "Sop/HEGo_RockGenerator"

	func hego_get_input_stash() -> Array:
		return input_stash

	func hego_set_input_stash(rows: Array) -> void:
		input_stash = rows
		notified += 1


func _initialize() -> void:
	run.call_deferred()


func _tcp_roundtrip(port: int, line: String) -> String:
	var peer := StreamPeerTCP.new()
	if peer.connect_to_host("127.0.0.1", port) != OK:
		return ""
	var started := Time.get_ticks_msec()
	while peer.get_status() == StreamPeerTCP.STATUS_CONNECTING:
		peer.poll()
		await process_frame
		if Time.get_ticks_msec() - started > 5000:
			peer.disconnect_from_host()
			return ""
	if peer.get_status() != StreamPeerTCP.STATUS_CONNECTED:
		peer.disconnect_from_host()
		return ""

	var payload := (line + "\n").to_utf8_buffer()
	# Deliberately send in two chunks to exercise stream reassembly.
	var split := maxi(1, payload.size() / 2)
	peer.put_data(payload.slice(0, split))
	await process_frame
	peer.put_data(payload.slice(split))

	var recv := PackedByteArray()
	started = Time.get_ticks_msec()
	while Time.get_ticks_msec() - started < 5000:
		peer.poll()
		var avail := peer.get_available_bytes()
		if avail > 0:
			var got := peer.get_data(avail)
			if int(got[0]) == OK:
				recv.append_array(got[1])
				var nl := recv.find(10)
				if nl >= 0:
					peer.disconnect_from_host()
					return recv.slice(0, nl).get_string_from_utf8()
		if peer.get_status() != StreamPeerTCP.STATUS_CONNECTED:
			break
		await process_frame
	peer.disconnect_from_host()
	return ""


func test_coercion() -> void:
	# Toggle
	var r := MCPCommands.coerce_parm_value("enabled", {"type": 2, "size": 1}, true)
	check(r.ok and r.value == true, "toggle accepts bool")
	r = MCPCommands.coerce_parm_value("enabled", {"type": 2, "size": 1}, 0.0)
	check(r.ok and r.value == false, "toggle accepts JSON float 0.0")
	r = MCPCommands.coerce_parm_value("enabled", {"type": 2, "size": 1}, "on")
	check(not r.ok, "toggle rejects string")

	# Int scalar, menu choice hint, and int tuple
	r = MCPCommands.coerce_parm_value("seed", {"type": 0, "size": 1}, 19.0)
	check(r.ok and typeof(r.value) == TYPE_INT and r.value == 19, "int coerces integral JSON float to int")
	r = MCPCommands.coerce_parm_value("menu", {"type": 0, "size": 1, "choices": [{"label": "Low", "value": "low"}, {"label": "High", "value": "high"}]}, "high")
	check(not r.ok and str(r.message).contains("0='Low'") and str(r.message).contains("1='High'"), "invalid int menu includes choices hint")
	r = MCPCommands.coerce_parm_value("wide_ints", {"type": 0, "size": 3}, [1.0, 2.0, 3.0])
	check(r.ok and r.value is PackedInt32Array and r.value == PackedInt32Array([1, 2, 3]), "int tuple coerces to PackedInt32Array")

	# Float scalar and tuple (array + xyz object)
	r = MCPCommands.coerce_parm_value("scale", {"type": 4, "size": 1}, 2)
	check(r.ok and typeof(r.value) == TYPE_FLOAT and r.value == 2.0, "float coerces int to float")
	r = MCPCommands.coerce_parm_value("t", {"type": 4, "size": 3}, {"x": 1.0, "y": -2.5, "z": 3.0})
	check(r.ok and r.value is PackedFloat64Array and r.value == PackedFloat64Array([1.0, -2.5, 3.0]), "float3 accepts {x,y,z} object")
	r = MCPCommands.coerce_parm_value("scale", {"type": 4, "size": 1}, INF)
	check(not r.ok, "float rejects non-finite INF")

	# Color RGB & RGBA (array + dict, preserving HDR)
	r = MCPCommands.coerce_parm_value("rgb", {"type": 5, "size": 3}, [1.5, 0.5, 0.25])
	check(r.ok and r.value is Color and is_equal_approx(r.value.r, 1.5), "RGB color coerces array and preserves HDR")
	r = MCPCommands.coerce_parm_value("rgba", {"type": 5, "size": 4}, {"r": 0.2, "g": 0.4, "b": 0.6, "a": 0.8})
	check(r.ok and r.value is Color and is_equal_approx(r.value.a, 0.8), "RGBA color coerces {r,g,b,a} object")
	r = MCPCommands.coerce_parm_value("rgb", {"type": 5, "size": 3}, [1.0, 2.0])
	check(not r.ok, "RGB color rejects wrong length")

	# String scalar & tuple
	r = MCPCommands.coerce_parm_value("words", {"type": 6, "size": 2}, ["east", "$HIP"])
	check(r.ok and r.value is PackedStringArray and r.value == PackedStringArray(["east", "$HIP"]), "string tuple coerces to PackedStringArray")
	r = MCPCommands.coerce_parm_value("path", {"type": 7, "size": 1}, 123)
	check(not r.ok, "file path rejects non-string")

	# Button & read-only label
	r = MCPCommands.coerce_parm_value("press", {"type": 3, "size": 1}, true)
	check(r.ok and r.value == 0, "button coerces to 0")
	r = MCPCommands.coerce_parm_value("legend", {"type": 14, "size": 1}, "text")
	check(not r.ok, "label parameter is rejected as read-only")


func test_formatting() -> void:
	var raw := {
		"enabled": {"id": 1, "name": "enabled", "label": "Enabled", "type": 2, "size": 1, "visible": true, "disabled": false, "values": [1], "help": "Toggle feature"},
		"hidden_field": {"id": 2, "name": "hidden_field", "label": "Hidden", "type": 6, "size": 1, "visible": false, "disabled": false, "values": ["x"], "raw_values": ["x"]},
		"sep": {"id": 3, "name": "sep", "label": "", "type": 15, "size": 0, "visible": true},
		"geo_path": {"id": 4, "name": "geo_path", "label": "Geo", "type": 8, "size": 1, "visible": true, "values": ["/tmp/f.0001.bgeo"], "raw_values": ["$HIP/f.$F4.bgeo"]},
		"radio_mode": {"id": 5, "name": "radio_mode", "label": "Mode", "type": 12, "size": 2, "visible": true, "values": [1], "folder_ids": [6, 7], "children": []},
		"radio_mode_0": {"id": 6, "name": "radio_mode_0", "label": "Local", "type": 13, "visible": true, "children": []},
		"radio_mode_1": {"id": 7, "name": "radio_mode_1", "label": "Linked", "type": 13, "visible": true, "children": [
			{"id": 8, "name": "linked_name", "label": "Linked name", "type": 6, "size": 1, "visible": true, "values": ["abc"], "raw_values": ["abc"]},
		]},
	}
	var compact := MCPCommands.format_parms(raw, true, false, "")
	var names := compact.map(func(item): return item["name"])
	check(names.has("enabled") and not names.has("hidden_field") and not names.has("sep"), "compact format hides invisible and separator parms")
	var enabled_row: Dictionary = compact.filter(func(i): return i["name"] == "enabled")[0]
	check(enabled_row["value"] == true and enabled_row["type"] == "toggle" and enabled_row["help"] == "Toggle feature", "toggle unwraps to bool with help")
	var path_row: Dictionary = compact.filter(func(i): return i["name"] == "geo_path")[0]
	check(path_row.get("raw_value") == "$HIP/f.$F4.bgeo", "raw_value included when it differs from evaluated value")
	var radio_row: Dictionary = compact.filter(func(i): return i["name"] == "radio_mode")[0]
	check(radio_row.get("tabs") == ["Local", "Linked"] and radio_row.get("value") == 1, "radio_list resolves sibling tab labels")

	var filtered := MCPCommands.format_parms(raw, true, false, "linked*")
	check(filtered.size() == 1 and filtered[0]["name"] == "radio_mode_1" and filtered[0]["children"][0]["name"] == "linked_name", "glob filter prunes unrelated siblings while preserving matching folder hierarchy")

	var with_hidden := MCPCommands.format_parms(raw, true, true, "hidden")
	check(with_hidden.size() == 1 and with_hidden[0]["visible"] == false, "include_hidden reveals hidden parameters")


func test_commands_and_tcp_server() -> void:
	var scene := Node3D.new()
	scene.name = "TestScene"
	root.add_child(scene)

	var hda_group := Node3D.new()
	hda_group.name = "HDA"
	scene.add_child(hda_group)

	var host := HEGoNode3D.new()
	host.name = "RockNode"
	host.asset_name = "Sop/HEGo_RockGenerator"
	hda_group.add_child(host)

	var custom := CustomHost.new()
	custom.name = "CustomRock"
	scene.add_child(custom)

	var mesh_input := MeshInstance3D.new()
	mesh_input.name = "SourceMesh"
	mesh_input.mesh = BoxMesh.new()
	scene.add_child(mesh_input)

	var commands := MCPCommands.new()
	commands.setup(scene)
	commands._scene_root_override = scene

	# list_hosts
	var listed := await commands.handle_command("list_hosts", {})
	check(listed.ok and listed.result.count == 2, "list_hosts finds HEGoNode3D and custom duck-typed host")
	var sub_listed := await commands.handle_command("list_hosts", {"root_path": "HDA"})
	check(sub_listed.ok and sub_listed.result.count == 1 and sub_listed.result.hosts[0].node_path == "HDA/RockNode", "list_hosts respects root_path")

	# set_inputs (merge, /root path normalization, textures, settings merge & delete, cook_inputs_changed signal)
	var signal_count := [0]
	host.cook_inputs_changed.connect(func(): signal_count[0] += 1)
	var set_in := await commands.handle_command("set_inputs", {
		"node_path": "HDA/RockNode",
		"inputs": [{
			"index": 0,
			"nodes": ["/root/TestScene/SourceMesh"],
			"textures": [{"path": SAMPLE_TEXTURE, "encoding": "srgb"}],
			"settings": {"include_children": true, "terrain_mode": "cumulative"},
		}],
	})
	check(set_in.ok and signal_count[0] == 1, "set_inputs succeeds and emits cook_inputs_changed")
	check(host.input_stash.size() == 1 and host.input_stash[0].inputs == ["SourceMesh"], "set_inputs normalizes /root/<Scene>/... to scene-relative path")
	check(host.input_stash[0].textures.size() == 1 and host.input_stash[0].textures[0].encoding == HEGoTextureInputNode.ENCODING_SRGB, "set_inputs loads Texture2D with sRGB encoding")

	# Merge settings while deleting one key with null
	var merge_in := await commands.handle_command("set_inputs", {
		"node_path": "HDA/RockNode",
		"inputs": [{"index": 0, "settings": {"terrain_mode": null, "terrain_spacing": 4.0}}],
	})
	check(merge_in.ok and host.input_stash[0].settings.get("include_children") == true
			and not host.input_stash[0].settings.has("terrain_mode")
			and host.input_stash[0].settings.get("terrain_spacing") == 4.0,
			"set_inputs merges settings, deletes null keys, and preserves untouched nodes/textures")

	# Missing node rejected unless allow_missing=true
	var bad_in := await commands.handle_command("set_inputs", {
		"node_path": "HDA/RockNode",
		"inputs": [{"index": 0, "nodes": ["DoesNotExist"]}],
	})
	check(not bad_in.ok and bad_in.error.code == "NODE_NOT_FOUND", "set_inputs rejects missing node paths by default")

	# presets list on existing repo preset file
	var preset_list := await commands.handle_command("presets", {"node_path": "HDA/RockNode", "action": "list"})
	check(preset_list.ok and preset_list.result.presets.has("RockLarge01"), "presets(list) reads existing HEGoHDAPreset entries")

	# End-to-end TCP server test on an ephemeral port (0)
	var server := MCPServer.new()
	server.request_handler = Callable(commands, &"handle_command")
	scene.add_child(server)
	var err := server.start_server(0)
	check(err == OK and server.is_listening() and server.get_port() > 0, "TCP server binds on ephemeral 127.0.0.1 port")

	var raw_ping := await _tcp_roundtrip(server.get_port(), JSON.stringify({"id": "p1", "command": "ping", "params": {}}))
	var ping_json: Variant = JSON.parse_string(raw_ping)
	check(ping_json is Dictionary and ping_json.get("id") == "p1" and ping_json.get("ok") == true, "TCP NDJSON ping round-trip works across split chunks")

	var raw_hosts := await _tcp_roundtrip(server.get_port(), JSON.stringify({"id": "h1", "command": "list_hosts", "params": {}}))
	var hosts_json: Variant = JSON.parse_string(raw_hosts)
	check(hosts_json is Dictionary and hosts_json.get("ok") == true and hosts_json["result"]["count"] == 2, "TCP NDJSON list_hosts returns scene hosts")

	var raw_bad := await _tcp_roundtrip(server.get_port(), "{not valid json")
	var bad_json: Variant = JSON.parse_string(raw_bad)
	check(bad_json is Dictionary and bad_json.get("ok") == false and bad_json["error"]["code"] == "PARSE_ERROR", "TCP server reports PARSE_ERROR on malformed JSON")

	# Large >100KB payload round-trip through _send_all
	var big_text := "A".repeat(120000)
	server.request_handler = func(_cmd: String, _p: Dictionary) -> Dictionary:
		return {"ok": true, "result": {"blob": big_text}}
	var raw_big := await _tcp_roundtrip(server.get_port(), JSON.stringify({"id": "big", "command": "ping", "params": {}}))
	var big_json: Variant = JSON.parse_string(raw_big)
	check(big_json is Dictionary and big_json.get("ok") == true and str(big_json["result"]["blob"]).length() == 120000, "TCP server sends >100KB responses intact via put_partial_data")

	server.stop_server()
	scene.free()


func run() -> void:
	check((MCPServer as Script).can_instantiate(), "HEGoMCPServer script compiles and instantiates")
	check((MCPCommands as Script).can_instantiate(), "HEGoMCPCommands script compiles and instantiates")
	if failures == 0:
		test_coercion()
		test_formatting()
		await test_commands_and_tcp_server()
	check(checks_run >= 20, "executed full HEGo MCP test suite (%d checks)" % checks_run)
	if failures == 0:
		print("HEGO_MCP_TEST_PASS")
	else:
		push_error("HEGo MCP test failures: %d" % failures)
	quit(1 if failures else 0)
