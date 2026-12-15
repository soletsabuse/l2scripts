# PvePanel: the outside / AI control API

Written for: an outside controller (an LLM agent, a script) steering the bots through the panel.

Everything goes through the panel's HTTP server at `http://127.0.0.1:7800` (PvePanel.exe must run).
The bots re-read their files every 1-3 s, so every effect lands within a few seconds.

## Read a bot

`GET /api/file?name=<char>.pve.json` — the bot's full live state, rewritten every second:

- `run` — on/off, phase, what it is doing right now, kills, the last alert
- `me` — hp/mp/cp (percent), x/y/z, dead, combat
- `players` — the players within 3000: name, dist, party membership
- `mobs`, `rooms`, `tgt` — what it farms
- `flow` — the state machine: current state, seconds in it, the last transition
- `ctl` — the answer to your last command: `{seq, ok, msg}`
- `log` — the last log lines

`GET /api/status` — all known characters in one list (tag, online, hp, phase).
`GET /api/list` — every config file with its mtime.

## Command a bot

`PUT /api/ctl?char=<char>`, the body is ONE command line:

| command | effect |
|---|---|
| `goto <state>` | jump the flow to that state (the char must have a flow bound) |
| `spot <k>` | farm round the map's F-spot #k (0-based) right now |
| `say <text>` | a line into the bot's log (for tracing your decisions) |
| `run 1` / `run 0` | start / pause the farm (patched into the char's .pve, like the panel button) |

The reply is `{"seq":"..."}`; poll the state json until `ctl.seq` matches — `ctl.ok` / `ctl.msg`
say what happened. `goto`/`spot` run on the bot's next farm tick (a paused bot holds them until started).

## Change settings / flows

`GET /api/file?name=<char>.pve` — the char's settings (key=value lines).
`PUT /api/file?name=<char>.pve` — write them back (the WHOLE file; read-modify-write one key).
Flows are files too: `flow-<name>.pve` — states of `do=` primitives and `on=<cond> -> <state>`
transitions (the Flows page of the panel documents the catalog). Bind one with `flow=<name>`
in the char's .pve. Presets: `preset-<name>.pve` + `preset=<name>`.

## Geodata

`GET /api/geowin?x=..&y=..&z=auto&half=2000&slope=40` — a walkability window cut from the
geodata around any point (`.` walk, `,` seen only, `#` wall) — for route sanity checks.

## MCP server

`PvePanel\mcp\pve_mcp.py` wraps all of the above as MCP tools for an LLM agent — see
`PvePanel\mcp\README.md`.
