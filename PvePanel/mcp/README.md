# pve_mcp.py — the bots as MCP tools

An MCP (stdio) server over the panel's HTTP API: an LLM agent reads the bots' live state and
commands them. No dependencies — python 3 standard library. PvePanel.exe must be running.

## Register

Claude Code:

    claude mcp add pve -- python C:/games/andruxa/Library/PvePanel/mcp/pve_mcp.py

Any other MCP client: command `python`, args `C:/games/andruxa/Library/PvePanel/mcp/pve_mcp.py`,
transport stdio.

## Tools

| tool | what it does |
|---|---|
| `pve_chars` | every known character: tag, online, hp, phase |
| `pve_state(char)` | the full live state: hp, position, players around, mobs, flow state, log |
| `pve_ctl(char, command)` | `goto <state>` / `spot <k>` / `say <text>` / `run 0|1` |
| `pve_get_file(name)` | read a config entity (`<char>.pve`, `flow-*.pve`, `preset-*.pve`, `ways.pve`) |
| `pve_put_file(name, text)` | write one back whole (the bots re-read within 3 s) |
| `pve_set_key(char, key, value)` | patch one key of a char's settings safely |
| `pve_windows` | the Adrenaline game windows (hwnd, nick, script on/off) — needs winagent.txt in one window |
| `pve_script(hwnd, action)` | `start` = load pve.txt into that window and run it; `stop` = stop and unload |
| `pve_geo_window(x, y, z?, half?)` | a geodata walkability window around a point |

## The shepherd pattern

Poll `pve_state` of every char every 20-60 s. A stranger shows up in `players` → `pve_ctl goto hide`
(a flow state that farms the far spot), or `spot 2`. He leaves → `goto farm`. HP troubles, a full
bag, a dead bot — all visible in the same json; `say` your reasoning into the bot's log so the
human can follow. The flows themselves (states + transitions) are plain text in `flow-*.pve` —
the agent may design new ones with `pve_put_file`.

## Scouting tools

`pve_look` (the compact picture - poll this), `pve_go` (walk to a point), `pve_zones` (farm zones from the
mob sightings the panel piles up in `cfg\scout.json`), `pve_areas` / `pve_area_add` (the farm areas of a map).
The playbook is in `PvePanel\AI_API.md`, section "Scouting". A running Claude Code session must be restarted
to see tools added to this server.

## Conversation tools

`pve_inbox` (who wrote and has not been answered, all characters in one call), `pve_reply` (the answer, sent
through the bot after a typing pause), `pve_chat_read` (read, no answer). The rules of behaviour are in
`PvePanel\AI_API.md`, section "Talking to people".
