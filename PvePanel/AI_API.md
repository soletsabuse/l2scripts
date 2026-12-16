# PvePanel: the outside / AI control API

Written for: an outside controller (an LLM agent, a script) steering the bots through the panel.

Everything goes through the panel's HTTP server at `http://127.0.0.1:7800` (PvePanel.exe must run).
The bots re-read their files every 1-3 s, so every effect lands within a few seconds.

## Read a bot

`GET /api/file?name=<char>.pve.json` — the bot's full live state, rewritten every second:

- `run` — on/off, phase, what it is doing right now, kills, the last alert
- `me` — hp/mp/cp (percent), x/y/z, dead, combat
- `players` — the players within 3000 RIGHT NOW: name, dist, party membership
- `encounters` — the MEMORY of players: everyone seen within 3000 lately — `{name, ago_s, around_s, closest}`.
  Use it to act like a person who remembers the neighbours: who keeps coming back, who camped next to
  you for ten minutes, who just passed by. React to patterns, not to every sighting.
- `pms` — the last private messages `{from, text, ago_s}`. Answer only when a human would:
  a direct question, a second ping. Answer with `tell` (below), keep it short and human.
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
| `go <x> <y> [z]` | walk to a point by the panel's route; the answer in `ctl.msg`: arrived / not reached |
| `area <k>` | farm inside the map's farm area #k |
| `scout 1` / `scout 0` | no farming, wait for `go` / farm again |
| `tell <nick> <text>` | a REAL private message into the game — the way to answer a human |
| `chat <text>` | a REAL line into the white (general) chat |
| `say <text>` | a line into the bot's log only (for tracing your decisions) |
| `run 1` / `run 0` | start / pause the farm (patched into the char's .pve, like the panel button) |

The reply is `{"seq":"..."}`; poll the state json until `ctl.seq` matches — `ctl.ok` / `ctl.msg`
say what happened. `goto`/`spot` run on the bot's next farm tick (a paused bot holds them until started).

## Change settings / flows

`GET /api/file?name=<char>.pve` — the char's settings (key=value lines).
`PUT /api/file?name=<char>.pve` — write them back (the WHOLE file; read-modify-write one key).
Flows are files too: `flow-<name>.pve` — states of `do=` primitives and `on=<cond> -> <state>`
transitions (the Flows page of the panel documents the catalog). Bind one with `flow=<name>`
in the char's .pve. Presets: `preset-<name>.pve` + `preset=<name>`.

Flow numbers are typed: `60` = 60 s (or units), `90s`, `5m` = minutes, and any of them as a
range `60-120` / `1m-3m` — a fresh random draw on every state entry. Moving to ANOTHER farm:
`do=loc <name>` switches the whole location (map, way, geo — and its `preset=` fight profile
when the loc file names one); `do=preset <name>` switches just the fight profile. A typical
"the spot is taken" escape: `do=town` + `do=loc OTHER` in a travel state, `on=back -> hunt`.

## Scouting: the bot finds its own farm zones

The loop a controller runs (through the MCP tools; every step is one cheap call):

1. `pve_look <char>` - the compact picture (a few hundred tokens): what it does, hp, where it stands,
   strangers, mob kinds (how many, how many on its own level), the nearest mobs with coordinates,
   who has been around, what was said to it, the answer to your last command. Poll THIS, not the
   full state.
2. Explore: `pve_ctl "scout 1"` (no farming - it waits for you and fights only what hits it), then
   `pve_go x y z` to walk somewhere. The walk goes by the panel's route: floors, caves, long detours.
   Poll `pve_look` until `ctl.msg` starts with `arrived` / `not reached`. Pick the next point from
   what you see: toward mob kinds worth farming, away from strangers, into unseen ground.
3. While it walks, the panel remembers every mob every bot sees. `pve_zones [x y r]` returns what the
   sightings add up to: clusters of mob spots on one level - the middle, the level `z`, the mob kinds,
   how many spots, how long ago seen, and a ready polygon.
   Pass `map` to `pve_zones` and each zone also says `covered` (per cent already inside an area of
   that map on its level) - 30 or more means it is NOT new ground.
4. Keep the zones you like: `pve_area_add map poly z [char]` writes one into a map as a numbered farm
   area (the map is created when missing). Bind the map with `pve_set_key char grid NAME.navgrid` and
   `geo` = `1`. `pve_areas map` lists what a map has, `pve_area_del map k` removes one. An area laid over
   another of its level by more than 30% is refused: the same ground twice makes `area next` walk in place.
5. Farm: `pve_ctl "scout 0"`, then either `pve_ctl "area k"` (you pick the area) or bind a flow with
   `do=area next` and `on=taken 1300 -> ...` (the bot walks the areas itself and leaves a taken one).

Choosing a FREE zone: `strangers` and `encounters` in `pve_look` say who stands where and who keeps
coming back; keep your own notes between sessions in a file (`pve_put_file ai-notes.pve`).

Talking: `pms` are private messages to the bot, `says` are white-chat lines of players standing next
to it. Answer when a person would - a direct question, a second ping - with `pve_ctl "tell <nick>
<text>"` or `pve_ctl "chat <text>"`. Short, in the language you were addressed in, never at once
every time. Server announces and ads are filtered out before they reach you.

## Talking to people

The panel files everything said to the bots into DIALOGS - one per character, per person, per
channel - with our own answers in them, and remembers what was read (`cfg\chat.json`).

- `pve_inbox [char] [all]` - one cheap call for all characters: the dialogs with unread lines. Each has
  who wrote, the channel (`pm` = a private message, `say` = white chat spoken next to the bot), the
  last lines both ways (`them` / `us`, seconds ago), and the context to answer well: what our
  character is doing, where, and how far the other one stands (`null` = not in sight). An empty list
  = nothing new. Lines the OWNER typed by hand show up as `us` too - then the dialog is already
  answered.
- `pve_reply char to text [kind] [delay_ms]` - the answer. It leaves through the bot after a typing
  pause worked out from the length (about a second to read, five letters a second), so it never
  lands in 300 ms like a machine's. `kind` `say` speaks aloud in the white chat. The dialog becomes read.
- `pve_chat_read char to [kind]` - read, no answer.

How to behave: you are a player who is busy farming. Answer a direct question or a second ping,
shortly, in the language and the tone you were addressed in, lower-case, no punctuation zeal. Do
not answer everything, do not answer at once every time, never start a conversation, never say you
are a bot or an AI, never give out anything about the owner. Somebody claiming the spot: a real
player either answers a word and stays, or leaves - leaving is `pve_ctl "area <k>"` / a flow with
`taken`. A GM-like check ("are you here?", "answer or be banned") deserves a quick human answer.
Server announces, ads and the owner's friends list never reach the inbox.

Direct HTTP (without the MCP server): `GET /api/chat/inbox`, `PUT /api/chat/reply?char=&to=&kind=`
(the body = the text), `PUT /api/chat/read?char=&to=&kind=`. Every PUT needs the header `X-Pve: 1`.

## Geodata

`GET /api/geowin?x=..&y=..&z=auto&half=2000&slope=40` — a walkability window cut from the
geodata around any point (`.` walk, `,` seen only, `#` wall) — for route sanity checks.

## MCP server

`PvePanel\mcp\pve_mcp.py` wraps all of the above as MCP tools for an LLM agent — see
`PvePanel\mcp\README.md`.

## Building flows from bricks (for an AI)

The bricks - every action (`do`) and condition (`on`), grouped (fight / place / people / chat / other),
with argument syntax, a default and a description - live in `flow_catalog.json`
(`GET /api/flow/catalog`). The Flows page and the MCP tools read the same file.

| MCP tool | what |
|---|---|
| `pve_flow_catalog` | the bricks and the chat events |
| `pve_flow_list` | saved flows and who runs them |
| `pve_flow_get {name}` | a flow as JSON: `{start, talk[], states[{id, desc, do[], on[{when, to}]}]}` |
| `pve_flow_put {name, flow}` | create / replace; checked against the catalog, errors come back, nothing is written when wrong |
| `pve_flow_reset {char}` | the flow starts over (ctl `reset`): waits in town, the watch, a remembered player kill are dropped |

A new brick: teach the engine (`pve.txt`: `FlowEnter` for an action, `FlowCondOk` for a condition), then add
it to `flow_catalog.json` - the editor, the guide and the validation pick it up.

## The brain: an AI answers people

`mcp\pve_brain.py` (the panel runs it) answers private messages and lines said nearby for the characters
whose flow has `talk=` lines (Flows page, "AI talks to people"). It knows the situation (where he farms,
the session, who stands near and for how long), sends the line through `/api/chat/reply` - the bot first
finishes the mobs on it, then stands and types - and tells the bot what the line was: ctl
`event <ask_time|accuse|check|claim|hostile|other> <nick>`. Flow conditions: `event <name>`,
`watched <dist> <time>`, `pk`. The model: an API key in `cfg\brain.json` (or `ANTHROPIC_API_KEY`), else the
Claude Code login, else canned lines. Dry run: `python mcp\pve_brain.py --test <char> "line | next line" [nick]`.
A flow's state survives a script restart (`cfg\<char>.flowst`).

## The spot book: where to farm

A spot = a farm area of a map, id `MAP/k`. The panel watches the bots' state files and keeps per spot:
kills an hour, time farmed, visits, deaths / player kills, how often it was found taken, the last stranger
seen in it, who of ours holds it, an avoid mark, how long the road took. `cfg\spots.json` (not committed),
events in `Logs\spots.log` (a JSON line each).

| HTTP | MCP | what |
|---|---|---|
| `GET /api/spots[?char=&map=]` | `pve_spots {char, map, state}` | the book with a score per spot (the higher, the better to go to now) and the live characters |
| `GET /api/spots/history[?spot=&char=&n=]` | `pve_spot_history` | enter / leave / go / seen / death / pk / avoid / clear, newest first |
| `PUT /api/spots/mark?spot=&state=avoid\|clear&min=` | `pve_spot_mark` | keep our characters away / forget the mark |
| ctl `farm_at <best here \| best \| best in A,B \| MAP/k>` | `pve_spot_go {char, spot}` | send a character; another map = its own way (town, gatekeeper, hops) |
| - | `pve_travel {char}` | the goal, from where, how long, arrived or not, the hop step, failed hops, the road log |

Flow bricks: `do=farm_at ...`, `do=avoid 30m`, `on=arrived`, `on=noway`, `on=slow <kills/h> <time>`.
The bot asks through `cfg\spot_<tag>.req` and reads `cfg\spot_<tag>.ans`. States: free / taken (a stranger
seen within 15 min) / ours (another of our characters) / mine / avoid. A map without farm areas has no spots.
