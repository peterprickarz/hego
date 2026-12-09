# HEGo MCP editor bridge

The demo project includes the standalone `hego_mcp` editor addon at `demo/addons/hego_mcp/`. It lets an AI agent inspect and drive HEGo HDA hosts inside the running Godot editor — reading live parameter schemas and tooltips, editing parameters/multiparms/ramps/node links, wiring inputs, managing named presets, and cooking or rebuilding HDAs — while keeping `parm_stash` in Houdini's native preset format.

See [`demo/addons/hego_mcp/README.md`](../../demo/addons/hego_mcp/README.md) for the complete tool reference and client setup instructions.

## How it fits alongside `godot_mcp`

- `godot_mcp` (`127.0.0.1:6560` in `demo/project.godot`) inspects/edits general Godot scenes, nodes, screenshots, logs, and running games.
- `hego_mcp` (`127.0.0.1:6570` by default, configurable via `hego_mcp/port` or `HEGO_MCP_PORT`) exposes async HEGo/Houdini Engine operations directly in the editor without modifying upstream `@satelliteoflove/godot-mcp`.
- The addon is self-contained under `demo/addons/hego_mcp/` (including its zero-dependency Python 3 stdio MCP server at `demo/addons/hego_mcp/server/hego_mcp_server.py`) so it can later be split into its own repository without restructuring.
- Dependencies remain strictly one-way (`hego_mcp` → `hego`), enforced by `scripts/tests/test_addon_boundaries.py`.

## Quick client entry

```json
{
  "mcpServers": {
    "hego": {
      "type": "stdio",
      "command": "python",
      "args": ["<repo>/demo/addons/hego_mcp/server/hego_mcp_server.py"],
      "env": { "HEGO_MCP_PORT": "6570" }
    }
  }
}
```

## Tests

- Python MCP server & protocol tests: `python -m unittest scripts/tests/test_hego_mcp_server.py`
- Addon boundary checks: `python scripts/tests/test_addon_boundaries.py`
- Headless Godot tests (no Houdini license needed): `hego_mcp_test.gd`
- Licensed live Houdini test (against `parameter_types.tscn`): `hego_mcp_live_test.gd`
