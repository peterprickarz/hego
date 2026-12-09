# HEGo MCP

Localhost MCP editor bridge for [HEGo](https://github.com/peterprickarz/hego). Lets AI coding agents inspect, edit, wire inputs for, manage presets on, and cook Houdini Digital Assets directly inside a running Godot editor without touching binary `parm_stash` blobs.

## Requirements

- Godot 4.7+ with the **HEGo** addon installed at `addons/hego/`
- Python 3 (standard library only — no `pip install` or `npm install`)
- Houdini 22 / Houdini Engine license for live session, parameter, and cook operations

## Setup

1. Copy `hego_mcp/` into your Godot project's `addons/` directory (`addons/hego_mcp/`).
2. In Godot, enable **HEGo MCP** under **Project → Project Settings → Plugins**.
   - The plugin listens on `127.0.0.1:6570` by default (configurable via `hego_mcp/port` in Project Settings or the `HEGO_MCP_PORT` environment variable).
   - No autoloads are registered; the plugin runs in the editor only and adds nothing to exported games.
3. Point your MCP client at `addons/hego_mcp/server/hego_mcp_server.py`:

### Claude Code / Antigravity / `.mcp.json`

```json
{
  "mcpServers": {
    "hego": {
      "type": "stdio",
      "command": "python3",
      "args": ["/path/to/project/addons/hego_mcp/server/hego_mcp_server.py"],
      "env": {
        "HEGO_MCP_PORT": "6570"
      }
    }
  }
}
```

### Codex (`config.toml`)

```toml
[mcp_servers.hego]
command = "python3"
args = ["/path/to/project/addons/hego_mcp/server/hego_mcp_server.py"]
env = { HEGO_MCP_PORT = "6570" }
```

On Windows, use `"python"` instead of `"python3"` if `python3` is not on `PATH`.

### Verify Connectivity from the Terminal

```bash
python3 addons/hego_mcp/server/hego_mcp_server.py --check
python3 addons/hego_mcp/server/hego_mcp_server.py --call list_hosts
```

## Available Tools

| Tool | Purpose |
| --- | --- |
| `hego_session` | Check status, start/stop Houdini Engine sessions, list or load HDA libraries, read recent `HEGoLog` entries. |
| `hego_list_hosts` | Find all HEGo host nodes (`HEGoNode3D` and custom `hego_use_bottom_panel()` nodes) in the open scene. |
| `hego_get_parms` | Read live parameter schema, values, raw expressions, menu choices, ranges, tooltips, multiparms/ramps, wired inputs, and node links. Auto-instantiates from `parm_stash` without cooking when not yet live. |
| `hego_set_parms` | Edit scalar/tuple/color/toggle/button/string parameters, apply structural `multiparm_ops` (`insert`, `remove`, `set_count`), and bind durable `node_parms`. Snapshots `parm_stash`, notifies cook extensions, marks the scene unsaved, refreshes the HEGo bottom panel, and optionally cooks. |
| `hego_set_inputs` | Wire scene nodes, `Texture2D` resources (`linear`/`srgb`), and per-input `settings` into `input_stash` (merge or replace mode), notify cook extensions, mark the scene unsaved, refresh the panel, and optionally cook. |
| `hego_cook` | Run `cook()` or `hego_rebuild()` on a host node and return timing, output summaries, and any `HEGoLog` warnings/errors emitted during the cook. |
| `hego_presets` | List, load (with rollback on failure), save, or create named `HEGoHDAPreset` resources under `res://hego/presets/`. |

## Architecture & Security

- The Godot `EditorPlugin` binds strictly to `127.0.0.1` (`TCPServer`) and processes newline-delimited JSON requests sequentially so async `HEGoTask` operations never interleave.
- The bridge exposes typed, validated HEGo operations only — there is no arbitrary GDScript `eval`.
- Houdini sessions are never started implicitly unless the caller invokes `hego_session(action="start")` or passes `auto_start_session=true`, keeping Houdini Engine license usage explicit.
