"""Unit tests for the zero-dependency HEGo MCP Python stdio server."""

import importlib.util
import json
import socket
import subprocess
import sys
import threading
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SERVER_PATH = ROOT / "demo" / "addons" / "hego_mcp" / "server" / "hego_mcp_server.py"

spec = importlib.util.spec_from_file_location("hego_mcp_server", SERVER_PATH)
hego_mcp = importlib.util.module_from_spec(spec)
assert spec.loader is not None
spec.loader.exec_module(hego_mcp)


class _MockBridgeServer:
    """Minimal loopback TCP NDJSON server mimicking HEGoMCPServer in Godot."""

    def __init__(self, handler):
        self.handler = handler
        self.received = []
        self._sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self._sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self._sock.bind(("127.0.0.1", 0))
        self.port = self._sock.getsockname()[1]
        self._sock.listen(8)
        self._sock.settimeout(0.1)
        self._stop = threading.Event()
        self._thread = threading.Thread(target=self._serve, daemon=True)

    def __enter__(self):
        self._thread.start()
        return self

    def __exit__(self, *_exc):
        self._stop.set()
        self._thread.join(timeout=2.0)
        self._sock.close()

    def _serve(self):
        while not self._stop.is_set():
            try:
                conn, _ = self._sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            with conn:
                conn.settimeout(2.0)
                buf = b""
                while b"\n" not in buf:
                    chunk = conn.recv(65536)
                    if not chunk:
                        break
                    buf += chunk
                if not buf:
                    continue
                line = buf.split(b"\n", 1)[0].decode("utf-8")
                req = json.loads(line)
                self.received.append(req)
                reply = self.handler(req)
                reply.setdefault("id", req.get("id", ""))
                conn.sendall((json.dumps(reply) + "\n").encode("utf-8"))


class HEGoMCPServerTests(unittest.TestCase):
    def test_initialize_and_list_tools(self):
        init = hego_mcp.handle_jsonrpc_message(
            {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-03-26"}},
            "127.0.0.1",
            6570,
        )
        self.assertEqual(init["id"], 1)
        self.assertEqual(init["result"]["protocolVersion"], "2025-03-26")
        self.assertEqual(init["result"]["serverInfo"]["name"], "hego-mcp")

        notif = hego_mcp.handle_jsonrpc_message({"jsonrpc": "2.0", "method": "notifications/initialized"}, "127.0.0.1", 6570)
        self.assertIsNone(notif)

        listing = hego_mcp.handle_jsonrpc_message({"jsonrpc": "2.0", "id": 2, "method": "tools/list"}, "127.0.0.1", 6570)
        names = [t["name"] for t in listing["result"]["tools"]]
        self.assertEqual(
            names,
            [
                "hego_session",
                "hego_list_hosts",
                "hego_get_parms",
                "hego_set_parms",
                "hego_set_inputs",
                "hego_cook",
                "hego_presets",
            ],
        )

    def test_tool_call_forwards_and_formats_success_and_error(self):
        def handler(req):
            if req["command"] == "set_parms":
                return {"ok": True, "result": {"updated_parms": {"seed": {"value": 42}}, "large": "x" * 120000}}
            return {"ok": False, "error": {"code": "NO_SESSION", "message": "Start a session first"}}

        with _MockBridgeServer(handler) as mock:
            ok_resp = hego_mcp.handle_jsonrpc_message(
                {
                    "jsonrpc": "2.0",
                    "id": 10,
                    "method": "tools/call",
                    "params": {"name": "hego_set_parms", "arguments": {"node_path": "HDA/CoarseCook", "parms": {"seed": 42}}},
                },
                "127.0.0.1",
                mock.port,
            )
            self.assertFalse(ok_resp["result"]["isError"])
            body = json.loads(ok_resp["result"]["content"][0]["text"])
            self.assertEqual(body["updated_parms"]["seed"]["value"], 42)
            self.assertEqual(len(body["large"]), 120000)
            self.assertEqual(mock.received[0]["command"], "set_parms")
            self.assertEqual(mock.received[0]["params"]["parms"]["seed"], 42)

            err_resp = hego_mcp.handle_jsonrpc_message(
                {
                    "jsonrpc": "2.0",
                    "id": 11,
                    "method": "tools/call",
                    "params": {"name": "hego_get_parms", "arguments": {"node_path": "HDA/CoarseCook"}},
                },
                "127.0.0.1",
                mock.port,
            )
            self.assertTrue(err_resp["result"]["isError"])
            self.assertIn("[NO_SESSION]", err_resp["result"]["content"][0]["text"])

    def test_unknown_tool_and_unreachable_bridge(self):
        unk = hego_mcp.handle_jsonrpc_message(
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "hego_bogus", "arguments": {}}},
            "127.0.0.1",
            6570,
        )
        self.assertEqual(unk["error"]["code"], -32602)

        # Grab an ephemeral unused port so connect fails immediately.
        probe = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        probe.bind(("127.0.0.1", 0))
        unused_port = probe.getsockname()[1]
        probe.close()

        down = hego_mcp.handle_jsonrpc_message(
            {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "hego_list_hosts", "arguments": {}}},
            "127.0.0.1",
            unused_port,
        )
        self.assertTrue(down["result"]["isError"])
        self.assertIn("HEGo MCP", down["result"]["content"][0]["text"])

    def test_timeout_defaults(self):
        self.assertEqual(hego_mcp.compute_timeout("list_hosts", {}), 30.0)
        self.assertEqual(hego_mcp.compute_timeout("cook", {}), 300.0)
        self.assertEqual(hego_mcp.compute_timeout("set_parms", {"cook": True}), 300.0)
        self.assertEqual(hego_mcp.compute_timeout("set_parms", {"timeout_sec": 75}), 75.0)

    def test_stdio_subprocess_roundtrip_and_cli_check(self):
        def handler(req):
            if req["command"] == "ping":
                return {"ok": True, "result": {"addon_version": "0.1", "session_active": False}}
            if req["command"] == "list_hosts":
                return {"ok": True, "result": {"count": 1, "hosts": [{"node_path": "CoarseCook"}]}}
            return {"ok": False, "error": {"code": "UNKNOWN", "message": req["command"]}}

        with _MockBridgeServer(handler) as mock:
            # 1. --check CLI mode
            check_proc = subprocess.run(
                [sys.executable, str(SERVER_PATH), "--port", str(mock.port), "--check"],
                capture_output=True,
                text=True,
                timeout=10,
                check=False,
            )
            self.assertEqual(check_proc.returncode, 0, check_proc.stderr)
            self.assertTrue(json.loads(check_proc.stdout)["ok"])

            # 2. Full stdio JSON-RPC session
            stdin_lines = "\n".join(
                [
                    json.dumps({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-03-26"}}),
                    json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}),
                    json.dumps({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "hego_list_hosts", "arguments": {}}}),
                ]
            ) + "\n"
            proc = subprocess.run(
                [sys.executable, str(SERVER_PATH), "--port", str(mock.port)],
                input=stdin_lines,
                capture_output=True,
                text=True,
                timeout=10,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            replies = [json.loads(line) for line in proc.stdout.splitlines() if line.strip()]
            self.assertEqual(len(replies), 2)
            self.assertEqual(replies[0]["id"], 1)
            self.assertEqual(replies[1]["id"], 2)
            body = json.loads(replies[1]["result"]["content"][0]["text"])
            self.assertEqual(body["count"], 1)


if __name__ == "__main__":
    unittest.main()
