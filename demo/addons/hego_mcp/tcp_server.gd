@tool
class_name HEGoMCPServer
extends Node
## Loopback-only TCP server speaking newline-delimited JSON for the HEGo MCP bridge.
##
## Each line is a single JSON object:
##   request:  {"id": "...", "command": "...", "params": {...}}
##   response: {"id": "...", "ok": true, "result": {...}}
##             {"id": "...", "ok": false, "error": {"code": "...", "message": "..."}}
##
## Requests are dispatched sequentially through [member request_handler] so async
## Houdini tasks (parameter edits, multiparm mutations, cooks) never interleave.

const DEFAULT_PORT := 6570
const BIND_ADDRESS := "127.0.0.1"
const MAX_CLIENTS := 16
const MAX_LINE_BYTES := 8 * 1024 * 1024
const IDLE_TIMEOUT_MSEC := 30000
const WRITE_TIMEOUT_MSEC := 10000

## Async handler: func(command: String, params: Dictionary) -> Dictionary
var request_handler: Callable:
	set(value):
		request_handler = value
		var target := value.get_object() if value.is_valid() else null
		_handler_ref = target if target is RefCounted else null

var _handler_ref: RefCounted
var _server: TCPServer
var _clients: Array[Dictionary] = []
var _queue: Array[Dictionary] = []
var _busy := false
var _bound_port := 0


func start_server(port: int = DEFAULT_PORT, bind_address: String = BIND_ADDRESS) -> Error:
	stop_server()
	_server = TCPServer.new()
	var err := _server.listen(port, bind_address)
	if err != OK:
		_server = null
		_bound_port = 0
		return err
	_bound_port = _server.get_local_port()
	return OK


func stop_server() -> void:
	_queue.clear()
	for client in _clients:
		var peer: StreamPeerTCP = client["peer"]
		if peer != null:
			peer.disconnect_from_host()
	_clients.clear()
	if _server != null:
		_server.stop()
		_server = null
	_bound_port = 0
	_busy = false


func is_listening() -> bool:
	return _server != null and _server.is_listening()


func get_port() -> int:
	return _bound_port


func is_busy() -> bool:
	return _busy


func _exit_tree() -> void:
	stop_server()
	_handler_ref = null


func _process(_delta: float) -> void:
	if _server == null:
		return
	_accept_incoming()
	_poll_clients()
	if not _busy and not _queue.is_empty():
		var next_request: Dictionary = _queue.pop_front()
		_dispatch(next_request)


func _accept_incoming() -> void:
	while _server != null and _server.is_connection_available():
		var peer := _server.take_connection()
		if peer == null:
			break
		if _clients.size() >= MAX_CLIENTS:
			peer.disconnect_from_host()
			continue
		peer.set_no_delay(true)
		var now := Time.get_ticks_msec()
		_clients.append({
			"peer": peer,
			"buffer": PackedByteArray(),
			"last_activity_msec": now,
			"in_flight": 0,
			"closed": false,
		})


func _poll_clients() -> void:
	var now := Time.get_ticks_msec()
	var keep: Array[Dictionary] = []
	for client in _clients:
		var peer: StreamPeerTCP = client["peer"]
		if client["closed"] or peer == null:
			continue
		peer.poll()
		var status := peer.get_status()
		if status == StreamPeerTCP.STATUS_ERROR or status == StreamPeerTCP.STATUS_NONE:
			client["closed"] = true
			peer.disconnect_from_host()
			continue
		if status == StreamPeerTCP.STATUS_CONNECTED:
			var available := peer.get_available_bytes()
			if available > 0:
				var chunk := peer.get_data(available)
				if int(chunk[0]) != OK:
					client["closed"] = true
					peer.disconnect_from_host()
					continue
				var bytes: PackedByteArray = chunk[1]
				var buf: PackedByteArray = client["buffer"]
				if buf.size() + bytes.size() > MAX_LINE_BYTES:
					_queue_error_and_close(client, "", "REQUEST_TOO_LARGE", "Request exceeded %d bytes" % MAX_LINE_BYTES)
					continue
				buf.append_array(bytes)
				client["buffer"] = buf
				client["last_activity_msec"] = now
				_extract_lines(client)
		if int(client["in_flight"]) == 0 and now - int(client["last_activity_msec"]) > IDLE_TIMEOUT_MSEC:
			client["closed"] = true
			peer.disconnect_from_host()
			continue
		keep.append(client)
	_clients = keep


func _extract_lines(client: Dictionary) -> void:
	var buf: PackedByteArray = client["buffer"]
	var search_from := 0
	while true:
		var newline_index := buf.find(10, search_from)
		if newline_index < 0:
			break
		var slice := buf.slice(search_from, newline_index)
		search_from = newline_index + 1
		var line := slice.get_string_from_utf8().strip_edges(false, true)
		if line.is_empty():
			continue
		client["in_flight"] = int(client["in_flight"]) + 1
		_queue.append({"client": client, "raw": line})
	if search_from > 0:
		client["buffer"] = buf.slice(search_from)


func _queue_error_and_close(client: Dictionary, id: String, code: String, message: String) -> void:
	var peer: StreamPeerTCP = client["peer"]
	if peer != null and peer.get_status() == StreamPeerTCP.STATUS_CONNECTED:
		var payload := (JSON.stringify(_error_envelope(id, code, message)) + "\n").to_utf8_buffer()
		peer.put_partial_data(payload)
		peer.disconnect_from_host()
	client["closed"] = true


func _dispatch(entry: Dictionary) -> void:
	_busy = true
	var client: Dictionary = entry["client"]
	var raw: String = entry["raw"]
	var response := await _execute_line(raw)
	if not client["closed"]:
		var peer: StreamPeerTCP = client["peer"]
		var payload := (JSON.stringify(response) + "\n").to_utf8_buffer()
		var ok := await _send_all(peer, payload)
		if not ok:
			client["closed"] = true
			if peer != null:
				peer.disconnect_from_host()
		else:
			client["last_activity_msec"] = Time.get_ticks_msec()
	client["in_flight"] = maxi(0, int(client["in_flight"]) - 1)
	_busy = false


func _execute_line(raw: String) -> Dictionary:
	var parser := JSON.new()
	if parser.parse(raw) != OK:
		return _error_envelope("", "PARSE_ERROR", "Invalid JSON: " + parser.get_error_message())
	if not parser.data is Dictionary:
		return _error_envelope("", "INVALID_FORMAT", "Request must be a JSON object.")
	var req: Dictionary = parser.data
	var id := str(req.get("id", ""))
	var command := str(req.get("command", ""))
	if command.is_empty():
		return _error_envelope(id, "INVALID_FORMAT", "Request is missing 'command'.")
	var params: Variant = req.get("params", {})
	if not params is Dictionary:
		return _error_envelope(id, "INVALID_FORMAT", "'params' must be a JSON object.")
	if not request_handler.is_valid():
		return _error_envelope(id, "NO_HANDLER", "HEGo MCP server has no command handler.")
	var result: Variant = await request_handler.call(command, params)
	if not result is Dictionary:
		return _error_envelope(id, "INTERNAL_ERROR", "Command handler returned a non-dictionary response.")
	var reply: Dictionary = result.duplicate()
	reply["id"] = id
	return reply


func _send_all(peer: StreamPeerTCP, payload: PackedByteArray) -> bool:
	if peer == null:
		return false
	var offset := 0
	var started := Time.get_ticks_msec()
	while offset < payload.size():
		if not is_inside_tree():
			return false
		peer.poll()
		if peer.get_status() != StreamPeerTCP.STATUS_CONNECTED:
			return false
		var chunk := payload.slice(offset) if offset > 0 else payload
		var res := peer.put_partial_data(chunk)
		var err: int = int(res[0])
		var sent: int = int(res[1])
		if err != OK and err != ERR_BUSY:
			return false
		offset += sent
		if offset < payload.size():
			if Time.get_ticks_msec() - started > WRITE_TIMEOUT_MSEC:
				return false
			await get_tree().process_frame
	return true


static func _error_envelope(id: String, code: String, message: String) -> Dictionary:
	return {
		"id": id,
		"ok": false,
		"error": {
			"code": code,
			"message": message,
		},
	}
