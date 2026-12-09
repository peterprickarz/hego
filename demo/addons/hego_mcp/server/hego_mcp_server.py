#!/usr/bin/env python3
"""Zero-dependency stdio MCP server for the HEGo Godot editor bridge.

Speaks MCP JSON-RPC 2.0 over stdin/stdout and forwards tool calls to the
loopback TCP NDJSON bridge hosted by the HEGo MCP Godot EditorPlugin
(default 127.0.0.1:6570, override with HEGO_MCP_PORT or --port).
"""

from __future__ import annotations

import argparse
import json
import os
import socket
import sys
import uuid
from typing import Any

SERVER_NAME = "hego-mcp"
SERVER_VERSION = "0.1.0"
DEFAULT_HOST = "127.0.0.1"
DEFAULT_PORT = 6570
DEFAULT_TIMEOUT_SEC = 30.0
COOK_TIMEOUT_SEC = 300.0
SUPPORTED_PROTOCOL_VERSIONS = ("2025-06-18", "2025-03-26", "2024-11-05")

TOOL_TO_COMMAND = {
    "hego_session": "session",
    "hego_list_hosts": "list_hosts",
    "hego_get_parms": "get_parms",
    "hego_set_parms": "set_parms",
    "hego_set_inputs": "set_inputs",
    "hego_cook": "cook",
    "hego_presets": "presets",
}

TOOLS: list[dict[str, Any]] = [
    {
        "name": "hego_session",
        "description": (
            "Inspect or manage the Godot editor's Houdini Engine (HEGo) session, "
            "loaded HDA libraries, pending tasks, and recent HEGo log entries."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "action": {
                    "type": "string",
                    "enum": ["status", "start", "stop", "libraries", "load_library"],
                    "default": "status",
                    "description": "Session operation to perform.",
                },
                "connection_type": {
                    "type": "string",
                    "enum": ["named_pipe", "in_process", "tcp_socket"],
                    "default": "named_pipe",
                    "description": "Session transport when action='start'.",
                },
                "connection_data": {
                    "type": "string",
                    "default": "hapi",
                    "description": "Pipe/shared-memory name or TCP port when action='start'.",
                },
                "restart": {
                    "type": "boolean",
                    "default": False,
                    "description": "Stop an existing session before starting a new one when action='start'.",
                },
                "library_path": {
                    "type": "string",
                    "description": "Path (.hda/.otl, res:// or filesystem) when action='load_library'.",
                },
                "include_logs": {
                    "type": "boolean",
                    "default": False,
                    "description": "Include recent HEGoLog entries in the response.",
                },
                "log_level": {
                    "type": "string",
                    "enum": ["TRACE", "DEBUG", "INFO", "WARNING", "ERROR"],
                    "default": "WARNING",
                    "description": "Minimum log level when include_logs=true.",
                },
                "log_limit": {
                    "type": "integer",
                    "default": 25,
                    "minimum": 1,
                    "maximum": 200,
                    "description": "Maximum log entries returned when include_logs=true.",
                },
            },
        },
    },
    {
        "name": "hego_list_hosts",
        "description": (
            "List all HEGo HDA host nodes in the currently open Godot editor scene "
            "(HEGoNode3D and custom hosts implementing hego_use_bottom_panel), with "
            "their asset names, instantiation status, and input counts."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "root_path": {
                    "type": "string",
                    "description": "Optional scene-relative path to narrow discovery under a subtree.",
                },
            },
        },
    },
    {
        "name": "hego_get_parms",
        "description": (
            "Read an HDA host's live Houdini parameter schema, values, menu choices, "
            "ranges, tooltips, multiparm/ramp instances, wired scene inputs, and "
            "node-parameter links. Auto-instantiates from parm_stash without cooking "
            "when the HDA is not live yet."
        ),
        "inputSchema": {
            "type": "object",
            "required": ["node_path"],
            "properties": {
                "node_path": {
                    "type": "string",
                    "description": "Scene-relative path to the HEGo host node (e.g. 'HDA/CoarseCook').",
                },
                "asset_label": {
                    "type": "string",
                    "description": "Optional asset section label for multi-HDA hosts.",
                },
                "auto_instantiate": {
                    "type": "boolean",
                    "default": True,
                    "description": "Instantiate the HDA and restore parm_stash (without cooking) if not live yet.",
                },
                "auto_start_session": {
                    "type": "boolean",
                    "default": False,
                    "description": "Start a default named-pipe Houdini session if none is active.",
                },
                "include_hidden": {
                    "type": "boolean",
                    "default": False,
                    "description": "Include parameters currently hidden by Hide When conditions.",
                },
                "filter": {
                    "type": "string",
                    "description": "Optional substring or glob (*, ?) filter matched against parameter name or label.",
                },
                "compact": {
                    "type": "boolean",
                    "default": True,
                    "description": "Return token-efficient compact descriptors (false returns full HAPI metadata).",
                },
                "include_help_page": {
                    "type": "boolean",
                    "default": False,
                    "description": "Also include the operator's embedded help text and URL.",
                },
            },
        },
    },
    {
        "name": "hego_set_parms",
        "description": (
            "Edit HDA parameter values, insert/remove/resize multiparms or ramp keys, "
            "and bind durable scene-node reference parameters. Automatically converts "
            "JSON arrays/objects to typed Godot vectors, packed arrays, and Colors, "
            "snapshots parm_stash, notifies cook extensions, marks the scene unsaved, "
            "and refreshes the HEGo bottom panel."
        ),
        "inputSchema": {
            "type": "object",
            "required": ["node_path"],
            "properties": {
                "node_path": {
                    "type": "string",
                    "description": "Scene-relative path to the HEGo host node.",
                },
                "asset_label": {
                    "type": "string",
                    "description": "Optional asset section label for multi-HDA hosts.",
                },
                "multiparm_ops": {
                    "type": "array",
                    "description": "Structural multiparm/ramp edits applied before 'parms'.",
                    "items": {
                        "type": "object",
                        "required": ["op", "parm"],
                        "properties": {
                            "op": {"type": "string", "enum": ["insert", "remove", "set_count"]},
                            "parm": {"type": "string", "description": "Multiparm or ramp parameter name."},
                            "position": {"type": "integer", "description": "Instance position (respecting start offset) for insert/remove."},
                            "count": {"type": "integer", "minimum": 0, "description": "Target count for set_count."},
                        },
                    },
                },
                "parms": {
                    "type": "object",
                    "description": (
                        "Map of Houdini parameter name -> value. Use booleans for toggles, "
                        "numbers for ints/floats/radio/menus, strings for text/paths, "
                        "[r,g,b] or [r,g,b,a] for colors, and arrays for tuples."
                    ),
                    "additionalProperties": True,
                },
                "node_parms": {
                    "type": "object",
                    "description": (
                        "Map of Houdini node-reference parameter name -> target scene node path "
                        "string, {node_path, asset_label}, or null to clear."
                    ),
                    "additionalProperties": True,
                },
                "auto_instantiate": {
                    "type": "boolean",
                    "default": True,
                },
                "auto_start_session": {
                    "type": "boolean",
                    "default": False,
                },
                "cook": {
                    "type": "boolean",
                    "default": False,
                    "description": "Immediately cook the host after applying parameter changes.",
                },
                "timeout_sec": {
                    "type": "number",
                    "minimum": 1,
                    "maximum": 1800,
                    "description": "Optional bridge socket timeout in seconds.",
                },
            },
        },
    },
    {
        "name": "hego_set_inputs",
        "description": (
            "Wire scene nodes, Texture2D resources, and per-input settings (such as "
            "include_children or Strata terrain input options) into an HDA host's "
            "input_stash. Automatically notifies cook extensions, marks the scene "
            "unsaved, and refreshes the HEGo bottom panel."
        ),
        "inputSchema": {
            "type": "object",
            "required": ["node_path", "inputs"],
            "properties": {
                "node_path": {
                    "type": "string",
                    "description": "Scene-relative path to the HEGo host node.",
                },
                "mode": {
                    "type": "string",
                    "enum": ["merge", "replace"],
                    "default": "merge",
                    "description": "'merge' updates only listed input slots; 'replace' replaces all input rows.",
                },
                "allow_missing": {
                    "type": "boolean",
                    "default": False,
                    "description": "Allow storing node paths that do not currently resolve in the scene.",
                },
                "inputs": {
                    "type": "array",
                    "description": "List of input row updates.",
                    "items": {
                        "type": "object",
                        "properties": {
                            "index": {"type": "integer", "minimum": 0, "description": "Zero-based HDA input index."},
                            "name": {"type": "string", "description": "Alternative to index: HDA input name (when instantiated)."},
                            "nodes": {
                                "type": "array",
                                "items": {"type": "string"},
                                "description": "Scene-relative or host-relative node paths to wire into this input.",
                            },
                            "textures": {
                                "type": "array",
                                "description": "Texture2D resource paths or {path, encoding: 'linear'|'srgb'} objects.",
                                "items": {},
                            },
                            "settings": {
                                "type": "object",
                                "description": "Per-input settings (set a key to null to remove it when merge_settings=true).",
                                "additionalProperties": True,
                            },
                            "merge_settings": {
                                "type": "boolean",
                                "default": True,
                                "description": "Merge 'settings' into existing row settings instead of replacing them.",
                            },
                        },
                    },
                },
                "cook": {
                    "type": "boolean",
                    "default": False,
                    "description": "Immediately cook the host after updating inputs.",
                },
                "timeout_sec": {
                    "type": "number",
                    "minimum": 1,
                    "maximum": 1800,
                },
            },
        },
    },
    {
        "name": "hego_cook",
        "description": (
            "Cook or rebuild (reload HDA from disk and recook) an HEGo host node in the "
            "editor, returning success status, timing, output summaries, and any HEGo "
            "warnings or errors emitted during the cook."
        ),
        "inputSchema": {
            "type": "object",
            "required": ["node_path"],
            "properties": {
                "node_path": {
                    "type": "string",
                    "description": "Scene-relative path to the HEGo host node.",
                },
                "rebuild": {
                    "type": "boolean",
                    "default": False,
                    "description": "Call hego_rebuild() to reload the HDA definition from disk before cooking.",
                },
                "auto_start_session": {
                    "type": "boolean",
                    "default": False,
                    "description": "Start a default named-pipe Houdini session if none is active.",
                },
                "timeout_sec": {
                    "type": "number",
                    "minimum": 1,
                    "maximum": 1800,
                    "default": 300,
                    "description": "Bridge socket timeout in seconds (default 300 for heavy terrain/procedural cooks).",
                },
            },
        },
    },
    {
        "name": "hego_presets",
        "description": (
            "List, load, save, or create named HEGoHDAPreset presets under "
            "res://hego/presets/ for an HDA host, including durable node-parameter links."
        ),
        "inputSchema": {
            "type": "object",
            "required": ["node_path"],
            "properties": {
                "node_path": {
                    "type": "string",
                    "description": "Scene-relative path to the HEGo host node.",
                },
                "action": {
                    "type": "string",
                    "enum": ["list", "load", "save", "create"],
                    "default": "list",
                },
                "preset_name": {
                    "type": "string",
                    "description": "Preset name (required for load, save, create).",
                },
                "asset_label": {
                    "type": "string",
                    "description": "Optional asset section label for multi-HDA hosts.",
                },
                "auto_instantiate": {
                    "type": "boolean",
                    "default": True,
                },
                "auto_start_session": {
                    "type": "boolean",
                    "default": False,
                },
                "cook": {
                    "type": "boolean",
                    "default": False,
                    "description": "Immediately cook after action='load'.",
                },
                "timeout_sec": {
                    "type": "number",
                    "minimum": 1,
                    "maximum": 1800,
                },
            },
        },
    },
]


class BridgeError(Exception):
    """Raised when the localhost TCP bridge cannot be reached or returns invalid framing."""


def resolve_port(cli_port: int | None) -> int:
    if cli_port is not None:
        return cli_port
    env_val = os.environ.get("HEGO_MCP_PORT", "").strip()
    if env_val.isdigit():
        parsed = int(env_val)
        if 1024 <= parsed <= 65535:
            return parsed
    return DEFAULT_PORT


def compute_timeout(command: str, params: dict[str, Any]) -> float:
    raw = params.get("timeout_sec")
    if isinstance(raw, (int, float)) and 1 <= raw <= 1800:
        return float(raw)
    if command == "cook" or params.get("cook") is True:
        return COOK_TIMEOUT_SEC
    if command == "session" and str(params.get("action", "")).lower() in ("start", "load_library"):
        return 90.0
    return DEFAULT_TIMEOUT_SEC


def call_bridge(host: str, port: int, command: str, params: dict[str, Any], timeout_sec: float | None = None) -> dict[str, Any]:
    timeout = timeout_sec if timeout_sec is not None else compute_timeout(command, params)
    req_id = uuid.uuid4().hex[:12]
    payload = (json.dumps({"id": req_id, "command": command, "params": params}, ensure_ascii=False) + "\n").encode("utf-8")
    try:
        with socket.create_connection((host, port), timeout=min(5.0, timeout)) as sock:
            sock.settimeout(timeout)
            sock.sendall(payload)
            chunks: list[bytes] = []
            while True:
                data = sock.recv(65536)
                if not data:
                    break
                newline = data.find(b"\n")
                if newline >= 0:
                    chunks.append(data[:newline])
                    break
                chunks.append(data)
    except ConnectionRefusedError as exc:
        raise BridgeError(
            f"Could not connect to the HEGo MCP bridge on {host}:{port}. "
            "Open the Godot project in the editor and enable the 'HEGo MCP' plugin in Project Settings > Plugins."
        ) from exc
    except socket.timeout as exc:
        raise BridgeError(
            f"Timed out after {timeout:.0f}s waiting for HEGo MCP command '{command}' on {host}:{port}. "
            "For long cooks, pass a larger timeout_sec."
        ) from exc
    except OSError as exc:
        raise BridgeError(f"Socket error talking to HEGo MCP bridge on {host}:{port}: {exc}") from exc

    raw_line = b"".join(chunks).decode("utf-8", errors="replace").strip()
    if not raw_line:
        raise BridgeError(f"HEGo MCP bridge on {host}:{port} closed the connection without a response.")
    try:
        reply = json.loads(raw_line)
    except json.JSONDecodeError as exc:
        raise BridgeError(f"HEGo MCP bridge returned invalid JSON: {exc}") from exc
    if not isinstance(reply, dict):
        raise BridgeError("HEGo MCP bridge returned a non-object JSON payload.")
    return reply


def _jsonrpc_result(msg_id: Any, result: dict[str, Any]) -> dict[str, Any]:
    return {"jsonrpc": "2.0", "id": msg_id, "result": result}


def _jsonrpc_error(msg_id: Any, code: int, message: str) -> dict[str, Any]:
    return {"jsonrpc": "2.0", "id": msg_id, "error": {"code": code, "message": message}}


def handle_jsonrpc_message(msg: dict[str, Any], host: str, port: int) -> dict[str, Any] | None:
    method = msg.get("method")
    msg_id = msg.get("id")
    is_notification = "id" not in msg or msg_id is None

    if method == "initialize":
        params = msg.get("params") if isinstance(msg.get("params"), dict) else {}
        requested = str(params.get("protocolVersion", ""))
        negotiated = requested if requested in SUPPORTED_PROTOCOL_VERSIONS else SUPPORTED_PROTOCOL_VERSIONS[1]
        return _jsonrpc_result(
            msg_id,
            {
                "protocolVersion": negotiated,
                "capabilities": {"tools": {}},
                "serverInfo": {"name": SERVER_NAME, "version": SERVER_VERSION},
            },
        )

    if method in ("notifications/initialized", "notifications/cancelled"):
        return None

    if method == "ping":
        return None if is_notification else _jsonrpc_result(msg_id, {})

    if method == "tools/list":
        return _jsonrpc_result(msg_id, {"tools": TOOLS})

    if method == "tools/call":
        params = msg.get("params")
        if not isinstance(params, dict):
            return _jsonrpc_error(msg_id, -32602, "Invalid params for tools/call.")
        tool_name = str(params.get("name", ""))
        arguments = params.get("arguments")
        if arguments is None:
            arguments = {}
        if not isinstance(arguments, dict):
            return _jsonrpc_error(msg_id, -32602, "Tool arguments must be a JSON object.")
        command = TOOL_TO_COMMAND.get(tool_name)
        if command is None:
            return _jsonrpc_error(msg_id, -32602, f"Unknown tool: {tool_name}")

        try:
            reply = call_bridge(host, port, command, arguments)
        except BridgeError as exc:
            return _jsonrpc_result(
                msg_id,
                {"content": [{"type": "text", "text": str(exc)}], "isError": True},
            )

        if reply.get("ok"):
            body = json.dumps(reply.get("result", {}), indent=2, ensure_ascii=False)
            return _jsonrpc_result(
                msg_id,
                {"content": [{"type": "text", "text": body}], "isError": False},
            )

        err = reply.get("error", {})
        if isinstance(err, dict):
            code = err.get("code", "ERROR")
            message = err.get("message", "Unknown bridge error")
            text = f"[{code}] {message}"
        else:
            text = str(err)
        return _jsonrpc_result(
            msg_id,
            {"content": [{"type": "text", "text": text}], "isError": True},
        )

    if is_notification:
        return None
    return _jsonrpc_error(msg_id, -32601, f"Method not found: {method}")


def run_stdio_server(host: str, port: int) -> int:
    stdin = sys.stdin.buffer
    stdout = sys.stdout.buffer
    for raw_line in stdin:
        line = raw_line.decode("utf-8", errors="replace").strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except json.JSONDecodeError as exc:
            out = _jsonrpc_error(None, -32700, f"Parse error: {exc}")
            stdout.write((json.dumps(out, ensure_ascii=False) + "\n").encode("utf-8"))
            stdout.flush()
            continue
        if not isinstance(msg, dict):
            out = _jsonrpc_error(None, -32600, "Invalid Request: expected JSON object.")
            stdout.write((json.dumps(out, ensure_ascii=False) + "\n").encode("utf-8"))
            stdout.flush()
            continue
        response = handle_jsonrpc_message(msg, host, port)
        if response is not None:
            stdout.write((json.dumps(response, ensure_ascii=False) + "\n").encode("utf-8"))
            stdout.flush()
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="HEGo MCP stdio server")
    parser.add_argument("--host", default=os.environ.get("HEGO_MCP_HOST", DEFAULT_HOST))
    parser.add_argument("--port", type=int, default=None, help="Bridge TCP port (default: HEGO_MCP_PORT or 6570)")
    parser.add_argument("--check", action="store_true", help="Ping the running Godot HEGo MCP bridge and exit")
    parser.add_argument("--call", metavar="COMMAND", help="Run one bridge command directly and print JSON")
    parser.add_argument("--params", default="{}", help="JSON object params for --call")
    args = parser.parse_args(argv)

    port = resolve_port(args.port)
    if args.check:
        try:
            reply = call_bridge(args.host, port, "ping", {}, timeout_sec=5.0)
        except BridgeError as exc:
            print(str(exc), file=sys.stderr)
            return 1
        print(json.dumps(reply, indent=2, ensure_ascii=False))
        return 0 if reply.get("ok") else 1

    if args.call:
        try:
            params = json.loads(args.params)
            if not isinstance(params, dict):
                raise ValueError("--params must be a JSON object")
            reply = call_bridge(args.host, port, args.call, params)
        except (ValueError, BridgeError) as exc:
            print(str(exc), file=sys.stderr)
            return 1
        print(json.dumps(reply, indent=2, ensure_ascii=False))
        return 0 if reply.get("ok") else 1

    return run_stdio_server(args.host, port)


if __name__ == "__main__":
    raise SystemExit(main())
