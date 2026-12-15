#!/usr/bin/env python3
"""PvePanel MCP server: the bots as tools for an LLM agent.

Stdio JSON-RPC (newline-delimited, MCP 2024-11-05), no dependencies - the standard library only.
Talks to the panel's HTTP server at http://127.0.0.1:7800 (PvePanel.exe must be running).
Register in Claude Code:  claude mcp add pve -- python C:/games/andruxa/Library/PvePanel/mcp/pve_mcp.py
"""
import json
import sys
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
        "name": "pve_ctl",
        "description": ("Command a character. One of: 'goto <state>' (jump its flow to that state), "
                        "'spot <k>' (farm round the map's F-spot #k), 'say <text>' (trace a line into its log), "
                        "'run 1' / 'run 0' (start / pause the farm). Then poll pve_state until ctl.seq matches "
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
        "name": "pve_geo_window",
        "description": ("A walkability window cut from the PTS geodata around a point: rows of '.' (walk), "
                        "',' (seen only), '#' (wall). For route sanity checks. half <= 8000."),
        "inputSchema": {"type": "object", "properties": {"x": {"type": "integer"}, "y": {"type": "integer"},
                                                           "z": {"type": "string", "description": "a number or 'auto'"},
                                                           "half": {"type": "integer"}},
                        "required": ["x", "y"]},
    },
]


def call(name, a):
    if name == "pve_chars":
        return http("GET", "/api/status")
    if name == "pve_state":
        return http("GET", "/api/file?name=" + urllib.parse.quote(a["char"] + ".pve.json"))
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
