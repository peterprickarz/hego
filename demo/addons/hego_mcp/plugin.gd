@tool
extends EditorPlugin
## Localhost MCP bridge for driving HEGo HDAs from AI tools in the Godot editor.
##
## Exposes HEGo's live parameter, input, preset, session, and cook APIs over a
## loopback-only TCP NDJSON server (default 127.0.0.1:6570). A companion zero-dep
## Python stdio MCP server at addons/hego_mcp/server/hego_mcp_server.py translates
## MCP tool calls to this bridge.
##
## Nothing here names a class from addons/hego directly, so the plugin still loads
## and reports a clear message when HEGo is not installed.

const REQUIRED := {
	"name": "HEGo",
	"folder": "hego",
	"script": "res://addons/hego/HEGoNode3D.gd",
	"native_class": "HEGoAPI",
}
const SERVER_SCRIPT := "res://addons/hego_mcp/tcp_server.gd"
const COMMANDS_SCRIPT := "res://addons/hego_mcp/commands.gd"

const SETTING_PORT := "hego_mcp/port"
const SETTING_AUTO_START := "hego_mcp/auto_start"
const DEFAULT_PORT := 6570

var _server: Node
var _commands: RefCounted


func _enter_tree() -> void:
	_register_settings()
	if not FileAccess.file_exists(REQUIRED.script) or not ClassDB.class_exists(REQUIRED.native_class):
		push_error("HEGo MCP requires the %s addon at addons/%s, including its native library. Install it, or disable HEGo MCP." % [REQUIRED.name, REQUIRED.folder])
		return
	if not EditorInterface.is_plugin_enabled(REQUIRED.folder):
		push_warning("HEGo MCP: the %s plugin is installed but not enabled. Enable it in Project Settings > Plugins for the HEGo bottom panel." % REQUIRED.name)

	var server_script := load(SERVER_SCRIPT) as Script
	var commands_script := load(COMMANDS_SCRIPT) as Script
	if server_script == null or commands_script == null:
		push_error("HEGo MCP could not load its server or command scripts.")
		return

	_commands = commands_script.new()
	_commands.call(&"setup", self)

	_server = server_script.new()
	_server.name = "HEGoMCPServer"
	_server.set(&"request_handler", Callable(_commands, &"handle_command"))
	add_child(_server)

	if bool(ProjectSettings.get_setting(SETTING_AUTO_START, true)):
		var port := _configured_port()
		var err: int = int(_server.call(&"start_server", port))
		if err == OK:
			print("[HEGo MCP]: Listening on 127.0.0.1:%d" % int(_server.call(&"get_port")))
		else:
			push_error("[HEGo MCP]: Failed to listen on 127.0.0.1:%d (%s). Change '%s' in Project Settings if another editor uses this port." % [port, error_string(err), SETTING_PORT])


func _exit_tree() -> void:
	if _server != null:
		_server.call(&"stop_server")
		_server.queue_free()
		_server = null
	_commands = null


func _configured_port() -> int:
	var env_port := OS.get_environment("HEGO_MCP_PORT").strip_edges()
	if env_port.is_valid_int():
		var parsed := env_port.to_int()
		if parsed >= 1024 and parsed <= 65535:
			return parsed
	var configured := int(ProjectSettings.get_setting(SETTING_PORT, DEFAULT_PORT))
	if configured < 1024 or configured > 65535:
		return DEFAULT_PORT
	return configured


func _register_settings() -> void:
	var changed := false
	if not ProjectSettings.has_setting(SETTING_PORT):
		ProjectSettings.set_setting(SETTING_PORT, DEFAULT_PORT)
		changed = true
	ProjectSettings.add_property_info({
		"name": SETTING_PORT,
		"type": TYPE_INT,
		"hint": PROPERTY_HINT_RANGE,
		"hint_string": "1024,65535,1",
	})
	if not ProjectSettings.has_setting(SETTING_AUTO_START):
		ProjectSettings.set_setting(SETTING_AUTO_START, true)
		changed = true
	ProjectSettings.add_property_info({
		"name": SETTING_AUTO_START,
		"type": TYPE_BOOL,
	})
	if changed:
		ProjectSettings.save()
