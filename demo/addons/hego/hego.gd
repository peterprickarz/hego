@tool
extends EditorPlugin

var bottom_panel
var import_plugin
var editor_selection: EditorSelection
var graph_editor: HEGoGraphEditor
var graph_gizmo_plugin: EditorNode3DGizmoPlugin

const ImportPlugin = preload("hda_import_plugin.gd")
const GraphGizmoPlugin = preload("res://addons/hego/graph_input/editor/graph_gizmo_plugin.gd")

## Log level settings, and the dropdown Godot shows for them.
const LOG_LEVEL_NAMES := "TRACE,DEBUG,INFO,WARNING,ERROR"
const SETTING_STORE_LEVEL := "hego/logging/store_level"
const SETTING_OUTPUT_LEVEL := "hego/logging/output_level"
const SETTING_ENABLE_FILE_LOGGING := "hego/logging/enable_file_logging"
const SETTING_LOG_PATH := "hego/logging/log_path"
const SETTING_MAX_LOG_FILES := "hego/logging/max_log_files"


func _enter_tree():
	# Initialization of the plugin goes here.
	bottom_panel = preload("res://addons/hego/hego_control.tscn").instantiate()
	bottom_panel.add_to_group(&"_hego_bottom_panel")
	add_control_to_bottom_panel(bottom_panel, "HEGo")
	bottom_panel.get_node("TabContainer/HDA").input_visibility_undo_redo = get_undo_redo()
	
	editor_selection = get_editor_interface().get_selection()
	editor_selection.selection_changed.connect(_on_selection_changed)
	
	import_plugin = ImportPlugin.new()
	add_import_plugin(import_plugin)

	graph_editor = HEGoGraphEditor.new()
	graph_editor.plugin = self
	graph_gizmo_plugin = GraphGizmoPlugin.new()
	graph_gizmo_plugin.editor = graph_editor
	graph_editor.gizmo_plugin = graph_gizmo_plugin
	add_node_3d_gizmo_plugin(graph_gizmo_plugin)

	graph_editor.toolbar = preload("res://addons/hego/graph_input/editor/graph_toolbar.tscn").instantiate()
	graph_editor.attrib_panel = preload("res://addons/hego/graph_input/editor/graph_attrib_panel.tscn").instantiate()
	add_control_to_container(CONTAINER_SPATIAL_EDITOR_MENU, graph_editor.toolbar)
	add_control_to_container(CONTAINER_SPATIAL_EDITOR_BOTTOM, graph_editor.attrib_panel)
	graph_editor.toolbar.visible = false
	graph_editor.attrib_panel.visible = false
	graph_editor.toolbar.mode_changed.connect(graph_editor.on_mode_changed)
	graph_editor.toolbar.placement_changed.connect(graph_editor.on_placement_changed)
	graph_editor.toolbar.world_axis_changed.connect(graph_editor.on_world_axis_changed)
	graph_editor.toolbar.world_offset_changed.connect(graph_editor.on_world_offset_changed)
	graph_editor.attrib_panel.attrib_changed.connect(graph_editor.on_attrib_changed)
	
	# Add HEGo project settings
	_add_project_settings()
	_add_logging_property_info()


## Prints whatever the scheduler thread logged since the last frame.
##
## Log entries are recorded from whichever thread produced them, but only the main
## thread may call into Godot, so the actual printing happens here.
func _process(_delta):
	var log := HEGoLog.get_singleton()
	if log:
		log.flush()


func _exit_tree():
	# Clean-up of the plugin goes here.
	HEGoLog.get_singleton().info("session", "Plugin exiting, cleaning up Houdini session...")
	
	# Stop any active Houdini session
	_cleanup_houdini_session()
	
	if editor_selection and editor_selection.selection_changed.is_connected(_on_selection_changed):
		editor_selection.selection_changed.disconnect(_on_selection_changed)
	
	if graph_editor:
		graph_editor.cleanup()
		if graph_editor.toolbar:
			remove_control_from_container(CONTAINER_SPATIAL_EDITOR_MENU, graph_editor.toolbar)
			graph_editor.toolbar.queue_free()
		if graph_editor.attrib_panel:
			remove_control_from_container(CONTAINER_SPATIAL_EDITOR_BOTTOM, graph_editor.attrib_panel)
			graph_editor.attrib_panel.queue_free()
	if graph_gizmo_plugin:
		remove_node_3d_gizmo_plugin(graph_gizmo_plugin)
		graph_gizmo_plugin = null
	graph_editor = null

	remove_import_plugin(import_plugin)
	import_plugin = null
	
	# Remove bottom panel
	if bottom_panel:
		remove_control_from_bottom_panel(bottom_panel)
		bottom_panel.queue_free()
		bottom_panel = null
	
	HEGoLog.get_singleton().info("session", "Plugin cleanup completed")


func _cleanup_houdini_session():
	if HEGoAPI.get_singleton() and HEGoAPI.get_singleton().is_session_active():
		var log := HEGoLog.get_singleton()
		log.info("session", "Stopping active Houdini session...")
		if HEGoAPI.get_singleton().stop_session():
			log.info("session", "Houdini session stopped successfully")
		else:
			log.warning("session", "Failed to stop Houdini session")


## Tells the panel what is selected, including when that is nothing.
##
## It used to be told only about nodes that opted in, so selecting anything else, or nothing,
## left it driving the node from before: that node's parameter widgets stayed on screen, and
## Recook still cooked it.
func _handles(object: Object) -> bool:
	return object is HEGoGraph3D


func _edit(object: Object) -> void:
	if graph_editor:
		graph_editor.edit(object)


func _make_visible(visible: bool) -> void:
	if graph_editor:
		graph_editor.set_visible(visible)


func _input(event: InputEvent) -> void:
	if graph_editor and graph_editor.handle_key_anywhere(event):
		get_viewport().set_input_as_handled()


func _forward_3d_gui_input(viewport_camera: Camera3D, event: InputEvent) -> int:
	if graph_editor:
		return graph_editor.handle_input(viewport_camera, event)
	return AFTER_GUI_INPUT_PASS


func _forward_3d_draw_over_viewport(overlay: Control) -> void:
	if graph_editor:
		graph_editor.draw_overlay(overlay)


func _on_selection_changed():
	if not bottom_panel:
		return

	var selected_nodes = editor_selection.get_selected_nodes()
	var selected_node: Node = selected_nodes[0] if selected_nodes.size() > 0 else null
	if selected_node != null and not selected_node.has_method("hego_use_bottom_panel"):
		selected_node = null
	if selected_node != null and not selected_node.hego_use_bottom_panel():
		selected_node = null

	bottom_panel.set_selected_node(selected_node)


func _add_project_settings():
	# Add Houdini installation path setting if it doesn't exist
	var setting_name = "hego/houdini_installation_path"
	if not ProjectSettings.has_setting(setting_name):
		ProjectSettings.set_setting(setting_name, _default_houdini_path())

		# Set up property info for better UI in project settings
		var property_info = {
			"name": setting_name,
			"type": TYPE_STRING,
			"hint": PROPERTY_HINT_GLOBAL_DIR,
			"hint_string": ""
		}
		ProjectSettings.add_property_info(property_info)

		# Save the project settings
		ProjectSettings.save()

	# The setting is stored in project.godot, so a project set up on another OS
	# carries that machine's path. Point it out instead of letting the session fail
	# with a path that cannot exist here.
	var configured_path = str(ProjectSettings.get_setting(setting_name, ""))
	if not configured_path.is_empty() and not DirAccess.dir_exists_absolute(configured_path):
		push_warning(
			"[HEGo]: Houdini installation path '%s' does not exist. Set 'hego/houdini_installation_path' in Project Settings (%s expects something like '%s')."
			% [configured_path, OS.get_name(), _default_houdini_path()]
		)


## Gives the hego/logging/* settings proper editors in the Project Settings dialog.
## The settings themselves are registered by the extension, which reads them before
## the plugin is loaded.
func _add_logging_property_info():
	ProjectSettings.add_property_info({
		"name": SETTING_STORE_LEVEL,
		"type": TYPE_INT,
		"hint": PROPERTY_HINT_ENUM,
		"hint_string": LOG_LEVEL_NAMES,
	})
	ProjectSettings.add_property_info({
		"name": SETTING_OUTPUT_LEVEL,
		"type": TYPE_INT,
		"hint": PROPERTY_HINT_ENUM,
		"hint_string": LOG_LEVEL_NAMES,
	})
	ProjectSettings.add_property_info({
		"name": SETTING_LOG_PATH,
		"type": TYPE_STRING,
		"hint": PROPERTY_HINT_SAVE_FILE,
		"hint_string": "*.log",
	})
	ProjectSettings.add_property_info({
		"name": SETTING_MAX_LOG_FILES,
		"type": TYPE_INT,
		"hint": PROPERTY_HINT_RANGE,
		"hint_string": "0,100,1",
	})
	ProjectSettings.save()


## Stock install location of the Houdini version HEGo is built against.
## Kept in sync with SConstruct's default_hfs and HEGoPlatform::get_default_houdini_path().
func _default_houdini_path() -> String:
	match OS.get_name():
		"Linux":
			# The symlink SideFX maintains, so a new production build needs no change here.
			return "/opt/hfs22.0"
		"macOS":
			return "/Applications/Houdini/Houdini22.0.429/Frameworks/Houdini.framework/Versions/Current/Resources"
	return "C:/Program Files/Side Effects Software/Houdini 22.0.429"
