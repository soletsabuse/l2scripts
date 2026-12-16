#!/usr/bin/env python3
"""PvePanel MCP server: the bots as tools for an LLM agent.

Stdio JSON-RPC (newline-delimited, MCP 2024-11-05), no dependencies - the standard library only.
Talks to the panel's HTTP server at http://127.0.0.1:7800 (PvePanel.exe must be running).
Register in Claude Code:  claude mcp add pve -- python C:/games/andruxa/Library/PvePanel/mcp/pve_mcp.py
"""
import json
import sys
import urllib.error
import urllib.request
import urllib.parse

BASE = "http://127.0.0.1:7800"


def http(method, path, body=None):
    req = urllib.request.Request(BASE + path, data=body.encode("utf-8") if body is not None else None,
                                 method=method, headers={"X-Pve": "1"})
    with urllib.request.urlopen(req, timeout=10) as r:
        return r.read().decode("utf-8", "replace")


TOOLS = [
    {
        "name": "pve_chars",
        "description": "List every known character: tag, online, hp, phase. Start here to learn the tags.",
        "inputSchema": {"type": "object", "properties": {}, "required": []},
    },
    {
        "name": "pve_state",
        "description": ("A character's full live state (rewritten every second): run/phase/what, hp/mp/cp, "
                        "position, the PLAYERS within 3000 (strangers = possible trouble), mobs, rooms, the flow "
                        "state machine (current state, seconds, last transition), ctl (the answer to the last "
                        "command), the log tail."),
        "inputSchema": {"type": "object", "properties": {"char": {"type": "string", "description": "the character tag"}},
                        "required": ["char"]},
    },
    {
        "name": "pve_spots",
        "description": ("The spot book: every farm area of every map (id 'MAP/k') with its telemetry - state (free / taken by a "
                        "stranger / ours = another of our characters / mine / avoid), why, kills_h (null until 3 min farmed), "
                        "farmed_min, visits, deaths, pks, found_taken, who was seen in it and when, the saved location (loc) that "
                        "leads to its map, and a score: the higher, the better to go to NOW. With 'char' the score counts the road "
                        "(dist on his own map; another map costs a town trip). Also the live characters: where each stands."),
        "inputSchema": {"type": "object", "properties": {"char": {"type": "string"}, "map": {"type": "string"},
                                                         "state": {"type": "string", "description": "only spots in this state"}}},
    },
    {
        "name": "pve_spot_history",
        "description": ("The spot events, newest first: enter / leave (with the time and the kills made) / seen (a stranger stands "
                        "in it) / death / pk / avoid / clear. Narrow with 'spot' (MAP/k) or 'char'."),
        "inputSchema": {"type": "object", "properties": {"spot": {"type": "string"}, "char": {"type": "string"}, "n": {"type": "integer"}}},
    },
    {
        "name": "pve_spot_mark",
        "description": ("Mark a spot: state 'avoid' keeps our characters away for 'minutes' (a PK, a watcher, somebody claims "
                        "it) with a 'why'; 'clear' forgets the mark and the stranger seen in it."),
        "inputSchema": {"type": "object", "properties": {"spot": {"type": "string"}, "state": {"type": "string", "enum": ["avoid", "clear"]},
                                                         "minutes": {"type": "integer"}, "why": {"type": "string"}},
                        "required": ["spot", "state"]},
    },
    {
        "name": "pve_spot_go",
        "description": ("Send a character to farm a spot of the book: 'spot' is an id 'MAP/k', or 'best' (the best free spot of any "
                        "map a saved location leads to) / 'best here' (his own map only). On the same map he walks; another map = "
                        "the town, the gatekeeper and the hops of that location's way. Then watch pve_travel."),
        "inputSchema": {"type": "object", "properties": {"char": {"type": "string"}, "spot": {"type": "string"}}, "required": ["char", "spot"]},
    },
    {
        "name": "pve_travel",
        "description": ("Where a character is on its way: the spot it was sent to and from where, how long ago, whether it arrived, "
                        "what it does right now (the hop / teleport step), failed hops and town teleports, the last log lines of the road."),
        "inputSchema": {"type": "object", "properties": {"char": {"type": "string"}}, "required": ["char"]},
    },
    {
        "name": "pve_flow_catalog",
        "description": ("The bricks a flow is built from: every action (do) and condition (on) with its group (fight / place / "
                        "people / chat / other), argument syntax, default and what it does, plus the chat events the AI brain "
                        "reports. Read it before building or editing a flow with pve_flow_put."),
        "inputSchema": {"type": "object", "properties": {}},
    },
    {
        "name": "pve_flow_list",
        "description": "The saved flows (names) and which character runs which.",
        "inputSchema": {"type": "object", "properties": {}},
    },
    {
        "name": "pve_flow_get",
        "description": ("A flow as JSON: {name, start, talk: [rules for how the AI answers people], states: [{id, desc, "
                        "do: ['area next', ...], on: [{when: 'taken 1300', to: 'hunt'}, ...]}]}."),
        "inputSchema": {"type": "object", "properties": {"name": {"type": "string"}}, "required": ["name"]},
    },
    {
        "name": "pve_flow_put",
        "description": ("Create or replace a flow from JSON (the pve_flow_get shape). Every do / when is checked against the "
                        "catalog, every 'to' against the states; nothing is written when something is wrong - the errors come "
                        "back. Transitions of a state are checked top to bottom, the first that holds fires; a transition into "
                        "the same state runs its actions again. A running bot picks the file up within 3 s. Bind a character "
                        "with pve_set_key {char, key: 'flow', value: name}."),
        "inputSchema": {"type": "object", "properties": {"name": {"type": "string"}, "flow": {"type": "object"}},
                        "required": ["name", "flow"]},
    },
    {
        "name": "pve_flow_reset",
        "description": ("Restart a character's flow from its start state: it stops waiting in town (lay-low / rest), "
                        "forgets who was watching and a remembered player kill, and goes farming. Use it to cut a wait short or before a test."),
        "inputSchema": {"type": "object", "properties": {"char": {"type": "string"}}, "required": ["char"]},
    },
    {
        "name": "pve_ctl",
        "description": ("Command a character. One of: 'goto <state>' (jump its flow to that state), "
                        "'reset' (the flow starts over from its start state: lay-low waits, the watch and a remembered death are dropped), "
                        "'spot <k>' (farm round the map's F-spot #k), 'area <k>' (farm inside farm area #k), "
                        "'go <x> <y> [z]' (walk there), 'scout 1|0' (no farming, wait for go / farm again), "
                        "'tell <nick> <text>' (a REAL private message - answer a human), 'chat <text>' (a REAL "
                        "white-chat line), 'say <text>' (trace a line into its log), "
                        "'buff' (the buffer's profile right now, works paused too), 'run 1' / 'run 0' (start / pause the farm). Then poll pve_state until ctl.seq matches "
                        "the returned seq - ctl.ok / ctl.msg say what happened."),
        "inputSchema": {"type": "object", "properties": {"char": {"type": "string"}, "command": {"type": "string"}},
                        "required": ["char", "command"]},
    },
    {
        "name": "pve_get_file",
        "description": ("Read a config entity: '<char>.pve' (the char's settings), 'flow-<name>.pve' (a state "
                        "machine), 'preset-<name>.pve', 'ways.pve', 'friends.pve'."),
        "inputSchema": {"type": "object", "properties": {"name": {"type": "string", "description": "the file name, e.g. botSlayer.pve"}},
                        "required": ["name"]},
    },
    {
        "name": "pve_put_file",
        "description": ("Write a config entity WHOLE (read it first, change the lines you mean, write it back). "
                        "Use it to edit flows (flow-*.pve), presets, or a char's settings. The bots re-read within 3 s."),
        "inputSchema": {"type": "object", "properties": {"name": {"type": "string"}, "text": {"type": "string"}},
                        "required": ["name", "text"]},
    },
    {
        "name": "pve_set_key",
        "description": ("Patch ONE key=value line of a char's .pve safely (read-modify-write). "
                        "E.g. key='flow', value='CORNER_ROOMS' binds a flow; key='grid' picks a map."),
        "inputSchema": {"type": "object", "properties": {"char": {"type": "string"}, "key": {"type": "string"},
                                                           "value": {"type": "string"}},
                        "required": ["char", "key", "value"]},
    },
    {
        "name": "pve_windows",
        "description": ("The Adrenaline GAME WINDOWS as the window agent reports them (hwnd, nick, in-game "
                        "status, whether pve.txt runs there). Needs winagent.txt running in ONE window; "
                        "'no agent' means it is not. Use the hwnd with pve_script."),
        "inputSchema": {"type": "object", "properties": {}, "required": []},
    },
    {
        "name": "pve_script",
        "description": ("Load / unload a script in a game window (by hwnd from pve_windows). "
                        "action 'start' = load pve.txt (the farm) and run it; 'sniff' = load sniffer.txt "
                        "instead (catches clicked bypasses into bypasses.pve - run 'start' again to farm); "
                        "'stop' = stop and unload. Starting / pausing the FARM of a loaded script is "
                        "pve_ctl 'run 1' / 'run 0'. Takes a few seconds; re-check pve_windows after. "
                        "A fresh script always comes up PAUSED - send pve_ctl 'run 1' to farm."),
        "inputSchema": {"type": "object", "properties": {"hwnd": {"type": "integer"},
                                                           "action": {"type": "string", "enum": ["start", "stop", "sniff"]}},
                        "required": ["hwnd", "action"]},
    },
    {
        "name": "pve_look",
        "description": ("START HERE each turn: a COMPACT picture of one character (a few hundred tokens instead "
                        "of the 14 KB full state). What it does now, hp / mp, in combat or not, its target, the toggles "
                        "left on, where it stands, its flow state, the answer "
                        "to your last command, the strangers near it, the mob kinds around with counts and the "
                        "nearest ones with coordinates, who has been around lately (encounters), what was SAID "
                        "to it: the last private messages (pms) and white-chat lines of players next to it (says), "
                        "and the last few log lines. Use pve_state only when you need the skills / items / buffs."),
        "inputSchema": {"type": "object", "properties": {"char": {"type": "string"}}, "required": ["char"]},
    },
    {
        "name": "pve_go",
        "description": ("Walk a character to a point by the panel's route (floors, caves and detours included); "
                        "what attacks it on the way is fought. z = 0 when the level is not known. It is a ctl "
                        "command: the walk takes time - poll pve_look until ctl.msg says 'arrived' / 'not "
                        "reached'. A newer command cuts the walk short. For exploring send pve_ctl 'scout 1' "
                        "first (no farming, it waits for go), 'scout 0' to farm again."),
        "inputSchema": {"type": "object", "properties": {"char": {"type": "string"}, "x": {"type": "integer"},
                                                           "y": {"type": "integer"}, "z": {"type": "integer"}},
                        "required": ["char", "x", "y"]},
    },
    {
        "name": "pve_zones",
        "description": ("The farm zones the bots' mob sightings add up to: clusters of mob spots on one level, "
                        "each with its middle, level z, mob kinds, how many spots and how long ago it was seen, "
                        "and a ready polygon. The panel remembers every mob every bot has seen, across restarts. "
                        "Give x y r to look only round a point; nothing = everything known. Give map = 'NAME.navgrid' "
                        "and every zone also says 'covered' (per cent of it already inside an area of that map on "
                        "its level) and 'by_area': a zone covered 30% or more is NOT new ground - skip it."),
        "inputSchema": {"type": "object", "properties": {"x": {"type": "integer"}, "y": {"type": "integer"},
                                                           "r": {"type": "integer"}, "map": {"type": "string"}}, "required": []},
    },
    {
        "name": "pve_areas",
        "description": "The farm areas a map already has: number k, level z, middle, polygon. map = 'NAME.navgrid'.",
        "inputSchema": {"type": "object", "properties": {"map": {"type": "string"}}, "required": ["map"]},
    },
    {
        "name": "pve_area_add",
        "description": ("Write a farm area into a map (the map is created when it is not there - the areas are "
                        "the boundary of the geodata movement). poly = the corners x,y,x,y,... (take it from "
                        "pve_zones), z = its level (0 = any). Returns the area's number k. Give char to make "
                        "that character reload the map at once. Then 'area k' via pve_ctl farms it, or a flow "
                        "with 'area next' walks them all and leaves a taken one. An area that overlaps another of "
                        "its level by more than 30% is REFUSED (the same ground twice) - pick another zone; "
                        "force = true only when you mean it."),
        "inputSchema": {"type": "object", "properties": {"map": {"type": "string"}, "z": {"type": "integer"},
                                                           "poly": {"type": "array", "items": {"type": "integer"}},
                                                           "char": {"type": "string"}, "force": {"type": "boolean"}},
                        "required": ["map", "poly"]},
    },
    {
        "name": "pve_area_del",
        "description": ("Remove farm area k from a map. The areas after it move up a number (their levels follow). "
                        "Give char to make that character reload the map."),
        "inputSchema": {"type": "object", "properties": {"map": {"type": "string"}, "k": {"type": "integer"},
                                                           "char": {"type": "string"}}, "required": ["map", "k"]},
    },
    {
        "name": "pve_inbox",
        "description": ("Who wrote to our characters and has not been answered. One cheap call for ALL characters "
                        "(or one with char): the dialogs with unread lines - who, the channel (pm = a private "
                        "message, say = white chat spoken next to the bot), how many unread, the last lines both "
                        "ways (them / us, how long ago), and the live context: what our character is doing, "
                        "where, and how far the other one stands (null = not in sight). An empty list = nothing "
                        "new. all = true shows the 20 freshest dialogs, read or not. Server announces, ads and "
                        "the owner's friends never get here."),
        "inputSchema": {"type": "object", "properties": {"char": {"type": "string"}, "all": {"type": "boolean"}},
                        "required": []},
    },
    {
        "name": "pve_reply",
        "description": ("Answer in a dialog. kind 'pm' sends a private message to 'to'; kind 'say' speaks in the "
                        "white chat (everyone near hears it). The line goes out through the bot after a typing "
                        "pause worked out from its length (about a second to read plus five letters a second) "
                        "- pass delay_ms only to override it. The dialog is marked read. Keep it short, in the "
                        "language you were addressed in, lower-case and casual like a player; never explain "
                        "that you are a bot or an AI. Works while the bot is paused or on a long walk."),
        "inputSchema": {"type": "object", "properties": {"char": {"type": "string"}, "to": {"type": "string"},
                                                           "text": {"type": "string"},
                                                           "kind": {"type": "string", "enum": ["pm", "say"]},
                                                           "delay_ms": {"type": "integer"}},
                        "required": ["char", "to", "text"]},
    },
    {
        "name": "pve_chat_read",
        "description": ("Mark a dialog read WITHOUT answering - a person does not answer everything: spam, a line "
                        "not meant for us, a conversation that has ended."),
        "inputSchema": {"type": "object", "properties": {"char": {"type": "string"}, "to": {"type": "string"},
                                                           "kind": {"type": "string", "enum": ["pm", "say"]}},
                        "required": ["char", "to"]},
    },
    {
        "name": "pve_geo_window",
        "description": ("A walkability window cut from the PTS geodata around a point: rows of '.' (walk), "
                        "',' (seen only), '#' (wall). For route sanity checks. half <= 8000."),
        "inputSchema": {"type": "object", "properties": {"x": {"type": "integer"}, "y": {"type": "integer"},
                                                           "z": {"type": "string", "description": "a number or 'auto'"},
                                                           "half": {"type": "integer"}},
                        "required": ["x", "y"]},
    },
]


def flow_parse(text):
    """flow-<name>.pve -> {name, start, talk, states: [{id, desc, do, on: [{when, to}]}]}"""
    f = {"name": "", "start": "", "talk": [], "states": []}
    st = None
    pos = {}
    for raw in text.splitlines():
        s = raw.strip()
        if not s or s[0] == "#" or "=" not in s:
            continue
        k, v = s.split("=", 1)
        k, v = k.strip().lower(), v.strip()
        if k == "flow":
            f["name"] = v
        elif k == "start":
            f["start"] = v
        elif k == "talk":
            f["talk"].append(v)
        elif k == "state":
            st = {"id": v, "desc": "", "do": [], "on": []}
            f["states"].append(st)
        elif k == "desc" and st is not None:
            st["desc"] = v
        elif k == "do" and st is not None:
            st["do"].append(v)
        elif k == "on" and st is not None and " -> " in v:
            w, to = v.split(" -> ", 1)
            st["on"].append({"when": w.strip(), "to": to.strip()})
    return f


def flow_text(name, f, cat, old_text):
    """The JSON flow -> the file text, checked against the catalog. -> (text, errors)"""
    import re
    errs = []
    if not re.fullmatch(r"[A-Za-z0-9_-]{1,40}", name or ""):
        errs.append("flow name: letters, digits, _ and - only")
    states = f.get("states") or []
    ids = [str(s.get("id", "")) for s in states]
    if not states:
        errs.append("no states")
    for i in ids:
        if not re.fullmatch(r"[A-Za-z0-9_-]{1,40}", i):
            errs.append("state id '%s': letters, digits, _ and - only" % i)
    if len(set(ids)) != len(ids):
        errs.append("state ids repeat")
    start = f.get("start") or (ids[0] if ids else "")
    if start not in ids:
        errs.append("start '%s' is not a state" % start)
    num = r"\d+[sm]?(-\d+[sm]?)?"
    for s in states:
        for d in s.get("do") or []:
            verb, _, arg = str(d).strip().partition(" ")
            m = cat["do"].get(verb.lower())
            if not m:
                errs.append("state %s: unknown action '%s' (known: %s)" % (s.get("id"), verb, ", ".join(cat["do"])))
            elif m["k"] == "none" and arg.strip():
                errs.append("state %s: '%s' takes no argument" % (s.get("id"), verb))
            elif m["k"] in ("enum", "bool") and arg.strip() not in (m.get("o") or ["0", "1"]):
                errs.append("state %s: '%s' wants %s" % (s.get("id"), verb, m["a"]))
            elif m["k"] == "num" and not re.fullmatch(num, arg.strip()):
                errs.append("state %s: '%s' wants a number or a range (%s)" % (s.get("id"), verb, m["a"]))
            elif m["k"] in ("area", "spot") and not re.fullmatch(r"next|\d+", arg.strip()):
                errs.append("state %s: '%s' wants a number or 'next'" % (s.get("id"), verb))
            elif m["k"] == "pick" and not re.fullmatch(r"best|best here|best in [A-Za-z0-9_,-]+|[A-Za-z0-9_-]+/\\d+", arg.strip()):
                errs.append("state %s: '%s' wants best here | best | best in MAP1,MAP2 | MAP/k" % (s.get("id"), verb))
            elif m["k"] in ("text", "loc", "preset") and not arg.strip():
                errs.append("state %s: '%s' needs %s" % (s.get("id"), verb, m["a"]))
        for t in s.get("on") or []:
            w, to = str(t.get("when", "")).strip(), str(t.get("to", "")).strip()
            cw, _, arg = w.partition(" ")
            m = cat["on"].get(cw.lower())
            parts = arg.split()
            if not m:
                errs.append("state %s: unknown condition '%s' (known: %s)" % (s.get("id"), cw, ", ".join(cat["on"])))
            elif m["k"] == "none" and parts:
                errs.append("state %s: '%s' takes no argument" % (s.get("id"), cw))
            elif m["k"] in ("num", "time") and not (len(parts) == 1 and re.fullmatch(num, parts[0])):
                errs.append("state %s: '%s' wants %s" % (s.get("id"), cw, m["a"]))
            elif m["k"] == "dist_time" and not (len(parts) == 2 and parts[0].isdigit() and re.fullmatch(num, parts[1])):
                errs.append("state %s: '%s' wants a number and a time (%s)" % (s.get("id"), cw, m["a"]))
            elif m["k"] == "event" and arg.strip() not in cat["events"]:
                errs.append("state %s: 'event' wants one of %s" % (s.get("id"), ", ".join(cat["events"])))
            if to not in ids:
                errs.append("state %s: '%s' goes to '%s' which is not a state" % (s.get("id"), w, to))
    if errs:
        return "", errs
    # the boxes keep their places on the schema; new ones are spread by the page
    pos = {}
    for ln in old_text.splitlines():
        if ln.lower().startswith("pos="):
            p = ln[4:].split()
            if len(p) == 3:
                pos[p[0]] = (p[1], p[2])
    one = lambda v: " ".join(str(v).split())
    L = ['# flow "%s" - the panel\'s Flows page draws and edits this' % name, "flow=" + name, "start=" + start]
    for t in f.get("talk") or []:
        if one(t):
            L.append("talk=" + one(t))
    for s in states:
        L += ["", "state=" + s["id"]]
        if one(s.get("desc", "")):
            L.append("desc=" + one(s["desc"]))
        L += ["do=" + one(d) for d in s.get("do") or []]
        L += ["on=%s -> %s" % (one(t["when"]), t["to"]) for t in s.get("on") or []]
    L.append("")
    L += ["pos=%s %s %s" % (i, pos[i][0], pos[i][1]) for i in ids if i in pos]
    return "\r\n".join(L) + "\r\n", []


def look(d):
    """The compact picture of a character for a controller: only what a decision needs."""
    me, run = d.get("me", {}), d.get("run", {})
    ux, uy, uz = me.get("x", 0), me.get("y", 0), me.get("z", 0)
    around = d.get("around") or []

    def dist(m):                         # 3D: a cave shows the mobs of every level, one over another
        return int(((m[2] - ux) ** 2 + (m[3] - uy) ** 2 + (m[4] - uz) ** 2) ** 0.5)
    kinds = {}
    for m in around:
        mine = abs(m[4] - uz) <= 250     # on my level
        k = kinds.setdefault(m[1], [0, 0, 10 ** 9])
        k[0] += 1
        k[1] += 1 if mine else 0
        k[2] = min(k[2], dist(m))
    near = sorted(around, key=dist)[:8]
    out = {
        "char": d.get("char"),
        "on": run.get("on"), "doing": run.get("what"), "phase": run.get("phase"), "kills": run.get("kills"),
        "hp": me.get("hp"), "mp": me.get("mp"), "dead": me.get("dead"), "combat": me.get("combat"),
        "at": [ux, uy, me.get("z", 0)],
        "target": d.get("tgt"),
        # a toggle left on (its time is endless) may be eating hp / mp: Arcane Power bled a scout to 1 hp
        "toggles_on": [b[1] for b in (d.get("buffs") or []) if len(b) > 2 and b[2] >= 4000000],
        "map": (d.get("map") or {}).get("msg"), "areas": (d.get("map") or {}).get("areas"),
        "flow": d.get("flow"),
        "ctl": d.get("ctl"),
        "strangers": [{"name": p["name"], "dist": p["dist"], "at": [p.get("x"), p.get("y"), p.get("z")]}
                      for p in (d.get("players") or []) if not p.get("member")],
        "mob_kinds": [{"name": n, "count": c, "on_my_level": lv, "nearest": dd}
                      for n, (c, lv, dd) in sorted(kinds.items(), key=lambda kv: -kv[1][0])],
        "mobs_near": [{"name": m[1], "at": [m[2], m[3], m[4]], "dist": dist(m), "hp": m[5]} for m in near],
        "encounters": d.get("encounters") or [],
        "pms": d.get("pms") or [],
        "says": d.get("says") or [],
        "alert": run.get("alert"),
        "log": [s for _, s in (d.get("log") or []) if "[Geo]" not in s and "Loading geo" not in s and "[Map] geo" not in s][-6:],
    }
    return json.dumps(out, ensure_ascii=False)


def call(name, a):
    if name == "pve_chars":
        return http("GET", "/api/status")
    if name == "pve_state":
        return http("GET", "/api/file?name=" + urllib.parse.quote(a["char"] + ".pve.json"))
    if name == "pve_spots":
        q = []
        if a.get("char"):
            q.append("char=" + urllib.parse.quote(a["char"]))
        if a.get("map"):
            q.append("map=" + urllib.parse.quote(a["map"]))
        book = json.loads(http("GET", "/api/spots" + ("?" + "&".join(q) if q else "")))
        if a.get("state"):
            book["spots"] = [s for s in book["spots"] if s["state"] == a["state"]]
        book["spots"].sort(key=lambda s: -s["score"])
        return json.dumps(book, ensure_ascii=False)
    if name == "pve_spot_history":
        q = "n=%d" % int(a.get("n", 40))
        if a.get("spot"):
            q += "&spot=" + urllib.parse.quote(a["spot"])
        if a.get("char"):
            q += "&char=" + urllib.parse.quote(a["char"])
        return http("GET", "/api/spots/history?" + q)
    if name == "pve_spot_mark":
        return http("PUT", "/api/spots/mark?spot=%s&state=%s&min=%d&by=ai" % (urllib.parse.quote(a["spot"]), a["state"], int(a.get("minutes", 30))),
                    a.get("why", ""))
    if name == "pve_spot_go":
        return http("PUT", "/api/ctl?char=" + urllib.parse.quote(a["char"]), "farm_at " + a["spot"].strip())
    if name == "pve_travel":
        st = json.loads(http("GET", "/api/file?name=" + urllib.parse.quote(a["char"] + ".pve.json")))
        book = json.loads(http("GET", "/api/spots?char=" + urllib.parse.quote(a["char"])))
        me = next((c for c in book.get("chars", []) if c["char"].lower() == a["char"].lower()), {})
        so, run, mp = st.get("social") or {}, st.get("run") or {}, st.get("map") or {}
        road = [l for l in (st.get("log") or []) if any(k in l[1] for k in ("[Return]", "[Spot]", "[Flow]", "[Nav]", "[Route]"))][-8:]
        return json.dumps({"char": a["char"], "goal": so.get("goal") or me.get("going_to"), "arrived": so.get("arrived"),
                           "going_from": me.get("going_from"), "going_s": me.get("going_s"), "in_spot": me.get("in_spot"),
                           "map": mp.get("grid"), "area": mp.get("area"), "phase": run.get("phase"), "doing": run.get("what"),
                           "hop_fail": so.get("hop_fail"), "aden_fail": so.get("aden_fail"), "dead": (st.get("me") or {}).get("dead"),
                           "at": [(st.get("me") or {}).get(k) for k in ("x", "y", "z")], "road_log": road}, ensure_ascii=False)
    if name == "pve_flow_catalog":
        return http("GET", "/api/flow/catalog")
    if name == "pve_flow_list":
        files = json.loads(http("GET", "/api/list"))
        names = [f["name"] if isinstance(f, dict) else f for f in files]
        flows = sorted(n[5:-4] for n in names if n.lower().startswith("flow-") and n.lower().endswith(".pve"))
        used = {}
        for n in names:
            if "-" in n or not n.lower().endswith(".pve"):
                continue
            for ln in http("GET", "/api/file?name=" + urllib.parse.quote(n)).splitlines():
                if ln.lower().startswith("flow=") and ln[5:].strip():
                    used.setdefault(ln[5:].strip(), []).append(n[:-4])
        return json.dumps({"flows": [{"name": f, "chars": used.get(f, [])} for f in flows]})
    if name == "pve_flow_get":
        return json.dumps(flow_parse(http("GET", "/api/file?name=" + urllib.parse.quote("flow-" + a["name"] + ".pve"))), ensure_ascii=False)
    if name == "pve_flow_put":
        cat = json.loads(http("GET", "/api/flow/catalog"))
        old = ""
        try:
            old = http("GET", "/api/file?name=" + urllib.parse.quote("flow-" + a["name"] + ".pve"))
        except Exception:
            pass
        text, errs = flow_text(a["name"], a["flow"], cat, old)
        if errs:
            return json.dumps({"ok": False, "errors": errs})
        http("PUT", "/api/file?name=" + urllib.parse.quote("flow-" + a["name"] + ".pve"), text)
        return json.dumps({"ok": True, "file": "flow-" + a["name"] + ".pve", "states": len(a["flow"].get("states", []))})
    if name == "pve_flow_reset":
        return http("PUT", "/api/ctl?char=" + urllib.parse.quote(a["char"]), "reset")
    if name == "pve_ctl":
        return http("PUT", "/api/ctl?char=" + urllib.parse.quote(a["char"]), a["command"])
    if name == "pve_get_file":
        return http("GET", "/api/file?name=" + urllib.parse.quote(a["name"]))
    if name == "pve_put_file":
        return http("PUT", "/api/file?name=" + urllib.parse.quote(a["name"]), a["text"])
    if name == "pve_set_key":
        fn = a["char"] + ".pve"
        text = http("GET", "/api/file?name=" + urllib.parse.quote(fn))
        lines = text.splitlines()
        key = a["key"].strip().lower()
        hit = False
        for i, ln in enumerate(lines):
            if ln.lower().startswith(key + "="):
                lines[i] = a["key"] + "=" + a["value"]
                hit = True
                break
        if not hit:
            lines.append(a["key"] + "=" + a["value"])
        http("PUT", "/api/file?name=" + urllib.parse.quote(fn), "\r\n".join(lines) + "\r\n")
        return json.dumps({"ok": True, "replaced": hit})
    if name == "pve_windows":
        try:
            out = http("GET", "/api/windows")
        except Exception as e:
            return "no agent (winagent.txt is not running in any window): " + str(e)
        return out if out.strip() else "no agent (winagent.txt is not running in any window)"
    if name == "pve_script":
        act = a["action"]
        if act not in ("start", "stop", "sniff"):
            raise ValueError("action must be start, stop or sniff")
        import time
        cmd = "%d|%s|%d" % (int(time.time() * 1000), act, int(a["hwnd"]))
        return http("PUT", "/api/wincmd", cmd)
    if name == "pve_look":
        return look(json.loads(http("GET", "/api/file?name=" + urllib.parse.quote(a["char"] + ".pve.json"))))
    if name == "pve_go":
        return http("PUT", "/api/ctl?char=" + urllib.parse.quote(a["char"]),
                    "go %d %d %d" % (int(a["x"]), int(a["y"]), int(a.get("z", 0))))
    if name == "pve_zones":
        q = "/api/zones?x=%d&y=%d&r=%d" % (int(a.get("x", 0)), int(a.get("y", 0)), int(a.get("r", 0)))
        if a.get("map"):
            q += "&map=" + urllib.parse.quote(a["map"])
        return http("GET", q)
    if name == "pve_areas":
        return http("GET", "/api/areas?map=" + urllib.parse.quote(a["map"]))
    if name == "pve_area_add":
        poly = [int(v) for v in a["poly"]]
        if len(poly) < 6 or len(poly) % 2:
            raise ValueError("poly = x,y pairs, 3 corners at least")
        q = "/api/area?map=" + urllib.parse.quote(a["map"])
        if a.get("char"):
            q += "&char=" + urllib.parse.quote(a["char"])
        if a.get("force"):
            q += "&force=1"
        try:
            return http("PUT", q, " ".join(str(v) for v in [int(a.get("z", 0))] + poly))
        except urllib.error.HTTPError as e:            # a refusal carries its reason in the body
            return "NOT ADDED: " + e.read().decode("utf-8", "replace")
    if name == "pve_area_del":
        q = "/api/area?map=" + urllib.parse.quote(a["map"]) + "&del=%d" % int(a["k"])
        if a.get("char"):
            q += "&char=" + urllib.parse.quote(a["char"])
        try:
            return http("PUT", q, "")
        except urllib.error.HTTPError as e:
            return "NOT REMOVED: " + e.read().decode("utf-8", "replace")
    if name == "pve_inbox":
        q = "/api/chat/inbox?x=1"
        if a.get("char"):
            q += "&char=" + urllib.parse.quote(a["char"])
        if a.get("all"):
            q += "&all=1"
        return http("GET", q)
    if name == "pve_reply":
        q = "/api/chat/reply?char=%s&to=%s&kind=%s" % (urllib.parse.quote(a["char"]), urllib.parse.quote(a["to"]),
                                                      a.get("kind", "pm"))
        if a.get("delay_ms") is not None:
            q += "&delay=%d" % int(a["delay_ms"])
        try:
            return http("PUT", q, a["text"])
        except urllib.error.HTTPError as e:
            return "NOT SENT: " + e.read().decode("utf-8", "replace")
    if name == "pve_chat_read":
        return http("PUT", "/api/chat/read?char=%s&to=%s&kind=%s" % (urllib.parse.quote(a["char"]),
                                                                    urllib.parse.quote(a["to"]), a.get("kind", "pm")), "")
    if name == "pve_geo_window":
        q = "x=%d&y=%d&z=%s&half=%d&slope=40" % (a["x"], a["y"], str(a.get("z", "auto")), a.get("half", 2000))
        return http("GET", "/api/geowin?" + q)
    raise ValueError("unknown tool " + name)


def reply(rid, result=None, error=None):
    msg = {"jsonrpc": "2.0", "id": rid}
    if error is not None:
        msg["error"] = error
    else:
        msg["result"] = result
    sys.stdout.write(json.dumps(msg) + "\n")
    sys.stdout.flush()


def main():
    # JSON-RPC is UTF-8; a Windows console page (cp1252 here) would turn Cyrillic into garbage
    sys.stdin.reconfigure(encoding="utf-8", errors="replace")
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            m = json.loads(line)
        except ValueError:
            continue
        rid = m.get("id")
        method = m.get("method", "")
        if method == "initialize":
            reply(rid, {"protocolVersion": "2024-11-05", "capabilities": {"tools": {}},
                        "serverInfo": {"name": "pve-panel", "version": "1.0"}})
        elif method == "notifications/initialized":
            pass
        elif method == "ping":
            reply(rid, {})
        elif method == "tools/list":
            reply(rid, {"tools": TOOLS})
        elif method == "tools/call":
            p = m.get("params", {})
            try:
                out = call(p.get("name", ""), p.get("arguments", {}) or {})
                reply(rid, {"content": [{"type": "text", "text": out}]})
            except Exception as e:  # the agent sees the failure as text, the server lives on
                reply(rid, {"content": [{"type": "text", "text": "error: " + str(e)}], "isError": True})
        elif rid is not None:
            reply(rid, error={"code": -32601, "message": "method not found: " + method})


if __name__ == "__main__":
    main()
