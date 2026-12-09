## Licensed end-to-end integration test for HEGo MCP against parameter_types.tscn.
extends SceneTree

const Fixture := preload("res://tests/fixtures/parameters/parameter_types.tscn")
const MCPServer := preload("res://addons/hego_mcp/tcp_server.gd")
const MCPCommands := preload("res://addons/hego_mcp/commands.gd")

var failures := 0
var checks_run := 0


func check(condition: bool, message: String) -> bool:
	checks_run += 1
	if condition:
		print("  ok   ", message)
	else:
		failures += 1
		push_error("FAIL: " + message)
		print("  FAIL ", message)
	return condition


func _initialize() -> void:
	run.call_deferred()


func run() -> void:
	var scene: Node = Fixture.instantiate()
	root.add_child(scene)
	current_scene = scene

	var commands := MCPCommands.new()
	commands.setup(scene)
	commands._scene_root_override = scene

	var pipe := "hego_mcp_live_%d" % OS.get_process_id()
	var started := await commands.handle_command("session", {
		"action": "start",
		"connection_type": "named_pipe",
		"connection_data": pipe,
	})
	if not check(started.ok and started.result.active, "hego_session(start) starts a private Houdini session"):
		scene.free()
		quit(1)
		return

	# Ensure fixture HDAs are installed into this session via cook or load_library.
	var hosts := await commands.handle_command("list_hosts", {})
	check(hosts.ok and hosts.result.count == 2, "hego_list_hosts finds ValuesFixture and StructureFixture")

	# Cook both hosts once so the fixture libraries register themselves.
	var c1 := await commands.handle_command("cook", {"node_path": "ValuesFixture"})
	var c2 := await commands.handle_command("cook", {"node_path": "StructureFixture"})
	check(c1.ok and c1.result.succeeded and c2.ok and c2.result.succeeded, "hego_cook cooks both fixture hosts cleanly")

	# Read compact parameters with filter.
	var gp := await commands.handle_command("get_parms", {"node_path": "ValuesFixture", "filter": "rgb*"})
	check(gp.ok and gp.result.parm_count >= 2, "hego_get_parms filters to RGB/RGBA controls")

	# Batch-set scalar, toggle, HDR color, wide float/int tuples, string tuple, and button callback.
	var sp := await commands.handle_command("set_parms", {
		"node_path": "ValuesFixture",
		"parms": {
			"enabled": false,
			"marker": 37,
			"rgb": [1.5, 0.5, 0.25],
			"rgba": {"r": 0.75, "g": 0.25, "b": 2.0, "a": 0.5},
			"words": ["alpha", "$HIP"],
			"wide_floats": [9, 8, 7, 6, 5, 4, 3, 2, 1],
			"wide_ints": [9, 8, 7, 6, 5, 4],
			"press_action": true,
		},
	})
	check(sp.ok and sp.result.stash_saved, "hego_set_parms writes typed JSON values and snapshots parm_stash")
	if sp.ok:
		check(sp.result.updated_parms["enabled"]["value"] == false, "toggle updated to false")
		check(sp.result.updated_parms["marker"]["value"] == 37, "int updated to 37")
		check(sp.result.updated_parms["words"]["raw_values"] == ["alpha", "$HIP"], "string tuple preserved raw $HIP")

	# Check conditional state & button callback side effect via get_parms.
	var after_values := await commands.handle_command("get_parms", {"node_path": "ValuesFixture", "include_hidden": true})
	var flat_after := {}
	if after_values.ok:
		for item in after_values.result.parms:
			flat_after[item["name"]] = item
	check(flat_after.get("action_count", {}).get("value") == 1, "button write incremented action_count once")
	check(flat_after.get("conditional_amount", {}).get("disabled") == true, "Disable When reflected in live readback")

	# Multiparm insert + nested value + durable node_parm link + cook on StructureFixture.
	var sm := await commands.handle_command("set_parms", {
		"node_path": "StructureFixture",
		"multiparm_ops": [
			{"op": "set_count", "parm": "entries", "count": 1},
			{"op": "insert", "parm": "children1", "position": 2},
		],
		"parms": {
			"radio_mode": 1,
			"child1_name2": "from_mcp",
		},
		"node_parms": {
			"source_node": "ValuesFixture",
		},
		"cook": true,
	})
	check(sm.ok and sm.result.get("cook", {}).get("succeeded", false), "hego_set_parms applies multiparm_ops, parms, durable node_parms, and cooks")
	if sm.ok:
		check(sm.result.updated_parms.get("child1_name2", {}).get("value") == "from_mcp", "nested multiparm child written after insert")
		check(sm.result.applied_node_parms.has("source_node"), "durable scene-node link recorded")

	# Stop session cleanly.
	var stopped := await commands.handle_command("session", {"action": "stop"})
	check(stopped.ok and not stopped.result.active, "hego_session(stop) stops the session")

	scene.free()
	HEGoAPI.get_singleton().clear_completed_task_history()
	check(checks_run >= 10, "executed full live HEGo MCP test suite (%d checks)" % checks_run)
	if failures == 0:
		print("HEGO_MCP_LIVE_TEST_PASS")
	quit(1 if failures else 0)
