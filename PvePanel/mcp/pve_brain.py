#!/usr/bin/env python3
"""The brain: answers the people who write to our characters.

The panel keeps the dialogs (cfg\\chat.json, /api/chat/inbox). This daemon reads the unread ones,
and for a character whose FLOW carries talk= lines (the Flows page, "AI talks to people") asks
Claude what to answer - knowing where the character farms, who stands near and for how long.
The answer goes out through the panel after a typing pause, and WHAT the line was (asked how
long we farm / called us a bot / ...) goes to the bot as the ctl command "event <intent> <nick>":
the flow reacts to it with on=event <intent>.

The model is reached, in this order:
  1. the Anthropic API  - a key in cfg\\brain.json ({"api_key": "sk-ant-..."}) or ANTHROPIC_API_KEY
  2. the Claude Code login (headless claude.exe of the VS Code extension) - no key needed
  3. canned lines by keywords - when neither answers

The panel starts it and keeps it running; it leaves by itself when the panel is gone.
  python pve_brain.py                               the daemon
  python pve_brain.py --test <char> "<line>" [nick] one answer printed, nothing is sent
"""
import glob
import json
import os
import random
import re
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

BASE = "http://127.0.0.1:7800"
HERE = os.path.dirname(os.path.abspath(__file__))
PVE = os.path.dirname(HERE)
CFG = os.path.join(PVE, "cfg")
LOGS = os.path.join(PVE, "Logs")
MODEL = "claude-opus-5-5"
INTENTS = ["ask_time", "accuse", "check", "claim", "hostile", "other", "none"]
STALE_S = 300          # a line older than this is not answered: nobody answers a 5 minute old "hi"
SETTLE_S = 7           # he may still be typing the next line: several lines get ONE answer
MAX_PER_10MIN = 12     # answers to one person: past this we fall silent

SYSTEM = """You are the person playing a character in the MMORPG Lineage 2, in the middle of a long farming session. Another player wrote to you. Answer as that person would, in the game chat.

How a player writes in game chat: a few words, lowercase, no emoji, no quotes, sloppy or no punctuation. One to four words is the norm, six is already long. Never explain yourself, never sound helpful or formal, never mention being an AI, a script or a program. You can only see the chat and what is listed under "The situation".

The owner of the character wrote rules for how this character talks. They come first:
<rules>
{talk}
</rules>

Rudeness, when the rules call for it, is ordinary game trash talk: no slurs, no threats outside the game, nothing about real-life traits.

Called a bot or asked whether you are one: do not discuss it at all - neither "yes" nor "i am human", no proof. Brush him off the way the rules say: two or three words, different every time. That brush-off IS the reply; it is never empty.

Besides the reply, say what the other player's NEW lines were (intent):
- ask_time: asks how long we will farm here / when the spot frees up
- accuse: says or implies we are a bot
- check: tests whether a live person is here ("hello?", "u here?", "say something", "?", a question only a human would answer)
- claim: says the spot is his, asks or tells us to leave
- hostile: threatens to kill us, insults with no question in it
- other: anything else addressed to us (small talk, trade, party invite...)
- none: not addressed to us at all, spam, an advert

Players here often write Russian in Latin letters (translit): "ti bot?" = "are you a bot?", "skolko eshe farmish" = "how long will you farm", "ti tut?" = "are you here?", "syebal" = "get lost". Understand it, answer by the rules.

A private message that asks or tests anything ALWAYS gets a reply - silence is exactly what a bot would give. Leave reply empty only for spam and adverts, and for a line said aloud nearby that is plainly not about us. A person who keeps writing to you keeps getting answers, by the rules."""

SCHEMA = {
    "type": "object",
    "properties": {
        "reply": {"type": "string", "description": "the chat line to send, or empty for no answer"},
        "intent": {"type": "string", "enum": INTENTS},
    },
    "required": ["reply", "intent"],
    "additionalProperties": False,
}

# the canned lines: when no model answers at all
CANNED = {
    "ask_time": ["1-2 hours", "like 1-2 hours more", "hour or two i think", "1-2h"],
    "accuse": ["stfu noob", "cry more lol", "mad kid?", "cope lmao", "gtfo kek", "u mad bro"],
    "check": ["?", "yes?", "what", "here"],
    "claim": ["i was here first", "spot taken sry"],
}
KEYS = [
    ("accuse", r"\bbots?\b|\bbot\?|бот|macro|script|autofarm|adrenalin"),
    ("ask_time", r"how long|how much (time|longer)|till when|when (u|you|will).*(leave|done|finish|go)|сколько.*(ещ|фарм|тут|будешь)|надолго|долго (еще|ещё|тут)|skolko|nadolgo|dolgo"),
    ("claim", r"my spot|moi spot|мой спот|моего спот|moego spota|leave|go away|уйди|свали|уходи|syebal|svali"),
    ("check", r"^\W*$|^(hi|hello|hey|yo|ku|ау|привет|ало|алло|ey|e)\W*$|u (here|there|afk)|you (here|there|afk)|ты тут|ti tut|afk\?"),
]


def log(msg):
    line = time.strftime("%H:%M:%S ") + msg
    try:
        os.makedirs(LOGS, exist_ok=True)
        p = os.path.join(LOGS, "brain.log")
        if os.path.exists(p) and os.path.getsize(p) > 400000:
            os.replace(p, p + ".old")
        with open(p, "a", encoding="utf-8") as f:
            f.write(line + "\n")
    except OSError:
        pass
    try:
        print(line, flush=True)
    except Exception:
        pass


def http(method, path, body=None, timeout=6):
    data = body.encode("utf-8") if isinstance(body, str) else body
    req = urllib.request.Request(BASE + path, data=data, method=method, headers={"X-Pve": "1"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read().decode("utf-8", "replace")


def read_json(path, default):
    try:
        with open(path, encoding="utf-8-sig") as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def config():
    c = read_json(os.path.join(CFG, "brain.json"), {})
    return c if isinstance(c, dict) else {}


def api_key():
    return (config().get("api_key") or os.environ.get("ANTHROPIC_API_KEY") or "").strip()


def own_chars():
    """Our characters that are answered FOR (their flow has talk rules). A line from one of them
    is never answered: two brains would talk to each other for ever. Our other characters are
    people like any other - the owner tests the talk by writing from one of them."""
    out = set()
    for p in glob.glob(os.path.join(CFG, "*.pve.json")):
        if flow_talk(read_json(p, {})):
            out.add(os.path.basename(p)[:-len(".pve.json")].lower())
    return out


def flow_talk(state):
    """The talk= lines of the flow the character runs ('' = this character is not answered for)."""
    fl = state.get("flow") or {}
    name = fl.get("name") or ""
    if not re.fullmatch(r"[A-Za-z0-9_-]{1,40}", name):
        return ""
    out = []
    try:
        with open(os.path.join(CFG, "flow-" + name + ".pve"), encoding="utf-8", errors="replace") as f:
            for ln in f:
                ln = ln.strip()
                if ln.lower().startswith("talk="):
                    out.append(ln[5:].strip())
    except OSError:
        return ""
    return "\n".join(x for x in out if x)


def mins(s):
    s = int(s)
    if s < 90:
        return "%d s" % s
    if s < 5400:
        return "%d min" % round(s / 60)
    return "%.1f h" % (s / 3600)


def situation(state, dlg):
    """What the person at the keyboard would know: where he is, what he does, who is around."""
    who = dlg["with"]
    run, me = state.get("run") or {}, state.get("me") or {}
    mp = state.get("map") or {}
    m = re.search(r"inside ([^:]+?)\.navgrid", mp.get("msg") or "")
    place = (m.group(1) if m else (mp.get("file") or "").replace(".navgrid", "")).replace("_", " ")
    L = ["Your character: %s, level %s." % (state.get("char", dlg["char"]), me.get("lvl", "?"))]
    if me.get("dead"):
        L.append("You are dead right now.")
    phase = run.get("phase") or ""
    if not run.get("on"):
        L.append("You are standing idle.")
    elif phase == "farm":
        L.append("You are farming at %s (hunting ground), doing: %s." % (place or "the spot", run.get("what") or "fighting"))
    else:
        L.append("Right now: %s (%s)." % (run.get("what") or phase, phase))
    if run.get("secs"):
        L.append("This session: %s so far, %s mobs killed." % (mins(run["secs"]), run.get("kills", 0)))
    kinds = [k[1] for k in (state.get("mobs") or [])[:4] if isinstance(k, list) and len(k) > 1]
    if kinds:
        L.append("Mobs here: %s." % ", ".join(dict.fromkeys(kinds)))
    fl = state.get("flow") or {}
    if fl.get("pause"):
        L.append("You are resting, not fighting (for %s already)." % mins(fl.get("secs", 0)))

    players = [p for p in (state.get("players") or []) if not p.get("member")]
    near = next((p for p in players if p.get("name", "").lower() == who.lower()), None)
    enc = next((e for e in (state.get("encounters") or []) if e.get("name", "").lower() == who.lower()), None)
    if near:
        s = "%s stands %d away from you right now (you can see him)" % (who, near.get("dist", 0))
        if enc and enc.get("around_s", 0) >= 20:
            s += " and has been around for %s, closest %d" % (mins(enc["around_s"]), enc.get("closest", 0))
        L.append(s + ".")
    elif enc:
        L.append("%s is not in sight now; you saw him near %s ago (he was around for %s, closest %d)."
                 % (who, mins(enc.get("ago_s", 0)), mins(enc.get("around_s", 0)), enc.get("closest", 0)))
    else:
        L.append("%s is not in sight and you have not seen him near." % who)
    others = [p for p in players if p.get("name", "").lower() != who.lower()]
    if others:
        L.append("Other players in sight: %s." % ", ".join("%s (%d)" % (p.get("name"), p.get("dist", 0)) for p in others[:5]))
    else:
        L.append("No other players in sight.")
    so = state.get("social") or {}
    if so.get("watch") and so.get("watch", "").lower() == who.lower():
        L.append("He already checked on you %s ago and is still here." % mins(so.get("watch_s", 0)))
    return "\n".join(L)


def prompt_for(state, dlg):
    lines = []
    for m in dlg.get("msgs", []):
        tag = "you" if m.get("who") == "us" else dlg["with"]
        lines.append("[%s ago] %s: %s%s" % (mins(m.get("ago_s", 0)), tag, m.get("text", ""), "   <- NEW" if m.get("new") else ""))
    chan = ("a private message (whisper) to you" if dlg.get("kind") == "pm"
            else "said aloud in the open chat next to you (it may or may not be meant for you)")
    return ("The situation:\n%s\n\nThe channel: %s.\n\nThe conversation with %s, oldest first:\n%s\n\n"
            "Answer the lines marked NEW. Several NEW lines get ONE reply, the way a person who looked at the chat "
            "late answers the whole lot at once (usually just the last or the main one), not line by line.") % (situation(state, dlg), chan, dlg["with"], "\n".join(lines))


# ---------------------------------------------------------------- the model

_client = None
_client_key = ""


def ask_api(system, prompt):
    """The Anthropic API (the official SDK), structured output: {reply, intent}."""
    global _client, _client_key
    import anthropic
    key = api_key()
    if _client is None or key != _client_key:
        _client = anthropic.Anthropic(api_key=key, timeout=40.0, max_retries=1)
        _client_key = key
    model = config().get("model") or MODEL
    try:
        r = _client.messages.create(
            model=model,
            max_tokens=2000,
            system=system,
            output_config={"effort": "low", "format": {"type": "json_schema", "schema": SCHEMA}},
            messages=[{"role": "user", "content": prompt}],
        )
    except anthropic.AuthenticationError:
        raise RuntimeError("the API key is not accepted")
    except anthropic.PermissionDeniedError as e:
        raise RuntimeError("the API key may not use %s: %s" % (model, e.message))
    except anthropic.RateLimitError:
        raise RuntimeError("rate limited")
    except anthropic.APIStatusError as e:
        raise RuntimeError("API %s: %s" % (e.status_code, e.message))
    except anthropic.APIConnectionError:
        raise RuntimeError("no connection to the API")
    if r.stop_reason == "refusal":
        raise RuntimeError("the model declined")
    text = next((b.text for b in r.content if b.type == "text"), "")
    return json.loads(text)


def claude_exe():
    c = config().get("claude_exe")
    if c and os.path.exists(c):
        return c
    found = glob.glob(os.path.join(os.path.expanduser("~"), ".vscode", "extensions",
                                   "anthropic.claude-code-*", "resources", "native-binary", "claude.exe"))

    def ver(p):
        m = re.search(r"claude-code-(\d+)\.(\d+)\.(\d+)", p)
        return tuple(int(x) for x in m.groups()) if m else (0, 0, 0)
    return max(found, key=ver) if found else ""


def ask_cli(system, prompt):
    """The Claude Code login, headless: no tools, no settings, no session - one answer."""
    exe = claude_exe()
    if not exe:
        raise RuntimeError("no claude.exe")
    sysp = system + '\n\nOutput ONLY a JSON object: {"reply": "<the chat line or empty>", "intent": "<one of: %s>"}' % ", ".join(INTENTS)
    p = subprocess.run([exe, "-p", "--model", "opus", "--output-format", "json", "--system-prompt", sysp,
                        "--tools", "", "--strict-mcp-config", "--setting-sources", "", "--no-session-persistence"],
                       input=prompt.encode("utf-8"), capture_output=True, timeout=90,
                       creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
    out = json.loads(p.stdout.decode("utf-8", "replace"))
    if out.get("is_error"):
        raise RuntimeError("claude.exe: " + str(out.get("result"))[:120])
    res = out.get("result") or ""
    i = res.find("{")
    if i < 0:
        raise RuntimeError("claude.exe: no json in the answer")
    return json.JSONDecoder().raw_decode(res[i:])[0]            # the first object; whatever follows is dropped


def ask_keywords(dlg):
    new = " ".join(m.get("text", "") for m in dlg.get("msgs", []) if m.get("new")).lower().strip()
    for intent, rx in KEYS:
        if re.search(rx, new):
            if dlg.get("kind") != "pm" and intent == "check":
                return {"reply": "", "intent": "none"}          # a "hi" aloud is not ours to answer blind
            return {"reply": random.choice(CANNED[intent]), "intent": intent}
    return {"reply": "", "intent": "other" if dlg.get("kind") == "pm" else "none"}


VIA = "keywords"
CLI_BAD_UNTIL = 0.0
API_BAD_UNTIL = 0.0


def think(state, dlg, talk):
    """-> ({reply, intent}, via). Never raises: the worst case is a canned line."""
    global CLI_BAD_UNTIL, API_BAD_UNTIL
    system, prompt = SYSTEM.format(talk=talk), prompt_for(state, dlg)
    now = time.time()
    if api_key() and now >= API_BAD_UNTIL:
        try:
            return clean(ask_api(system, prompt), dlg), "api"
        except Exception as e:                                   # noqa: BLE001 - any failure falls through
            log("api failed: %s" % e)
            API_BAD_UNTIL = now + 60
    if now >= CLI_BAD_UNTIL:
        try:
            return clean(ask_cli(system, prompt), dlg), "cli"
        except Exception as e:                                   # noqa: BLE001
            log("claude.exe failed: %s" % e)
            CLI_BAD_UNTIL = now + 120
    return ask_keywords(dlg), "keywords"


def clean(a, dlg=None):
    reply = re.sub(r"\s+", " ", str(a.get("reply") or "")).strip().strip('"')
    intent = a.get("intent") if a.get("intent") in INTENTS else "other"
    # a whisper that asks or tests something is never left without a line: silence reads as a bot
    if not reply and intent in CANNED and dlg and dlg.get("kind") == "pm":
        reply = random.choice(CANNED[intent])
    return {"reply": reply[:180], "intent": intent}


def reachable():
    if api_key() and time.time() >= API_BAD_UNTIL:
        return "api"
    if claude_exe() and time.time() >= CLI_BAD_UNTIL:
        return "cli"
    return "keywords"


# ---------------------------------------------------------------- the loop

LAST = ""
sent = {}          # dialog key -> [times of our answers]
busy_until = {}    # dialog key -> our line is still being "typed"
handled = {}       # dialog key -> last_in marker we already dealt with


def status(extra=None):
    st = {"at": int(time.time()), "pid": os.getpid(), "via": reachable(), "model": config().get("model") or MODEL, "last": LAST}
    if extra:
        st.update(extra)
    try:
        os.makedirs(LOGS, exist_ok=True)
        tmp = os.path.join(LOGS, "brain.status.tmp")
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(st, f)
        os.replace(tmp, os.path.join(LOGS, "brain.status.json"))
    except OSError:
        pass


def handle(dlg, ours):
    global LAST
    ch, who, kind = dlg["char"], dlg["with"], dlg.get("kind", "pm")
    key = "%s|%s|%s" % (ch, kind, who)
    if who.lower() in ours or not dlg.get("char_online"):
        return
    age = dlg.get("last_in_ago_s", -1)
    if age < 0 or age > STALE_S or age < SETTLE_S + (hash(key) % 4):
        return
    now = time.time()
    if now < busy_until.get(key, 0):
        return
    state = json.loads(http("GET", "/api/file?name=" + urllib.parse.quote(ch + ".pve.json")))
    talk = flow_talk(state)
    if not talk:
        return                                                  # no talk rules: the owner answers himself
    # our last line is not out yet (he finishes the mobs, then types): what comes meanwhile piles
    # up and gets one answer after it - nobody answers line by line
    if (state.get("chat") or {}).get("out", 0) > 0:
        return
    q = "char=%s&to=%s&kind=%s" % (urllib.parse.quote(ch), urllib.parse.quote(who), kind)
    times = [t for t in sent.get(key, []) if now - t < 600]
    sent[key] = times
    if len(times) >= MAX_PER_10MIN:
        http("PUT", "/api/chat/read?" + q, "")
        log("%s <- %s: too many answers already, silent" % (ch, who))
        return
    ans, via = think(state, dlg, talk)
    new = " / ".join(m.get("text", "") for m in dlg.get("msgs", []) if m.get("new"))
    if ans["reply"]:
        r = json.loads(http("PUT", "/api/chat/reply?" + q, ans["reply"]))
        times.append(now)
        busy_until[key] = now + (r.get("goes_in_ms", 6000) / 1000.0) + 25   # + the fight he finishes first
    else:
        http("PUT", "/api/chat/read?" + q, "")
    if ans["intent"] != "none":
        http("PUT", "/api/ctl?char=" + urllib.parse.quote(ch), "event %s %s" % (ans["intent"], who))
    LAST = '%s %s <- %s: "%s" -> %s%s [%s]' % (time.strftime("%H:%M"), ch, who, new[:60], ans["intent"],
                                             (' "%s"' % ans["reply"]) if ans["reply"] else " (no answer)", via)
    log(LAST)


def main():
    # one brain only: the second one finds the port taken and leaves
    lock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        lock.bind(("127.0.0.1", 7801))
        lock.listen(1)
    except OSError:
        print("the brain is already running")
        return
    log("brain up (pid %d), answers through: %s" % (os.getpid(), reachable()))
    down_since = 0.0
    while True:
        try:
            inbox = json.loads(http("GET", "/api/chat/inbox"))
            down_since = 0.0
        except (urllib.error.URLError, OSError, ValueError):
            down_since = down_since or time.time()
            if time.time() - down_since > 30:
                log("the panel is gone: leaving")
                return
            time.sleep(3)
            continue
        ours = own_chars()
        for dlg in inbox:
            try:
                handle(dlg, ours)
            except Exception as e:                               # noqa: BLE001 - one bad dialog never stops the rest
                log("dialog %s/%s: %s" % (dlg.get("char"), dlg.get("with"), e))
        status()
        time.sleep(3)


def test(char, line, nick):
    state = read_json(os.path.join(CFG, char + ".pve.json"), {})
    talk = flow_talk(state)
    dlg = {"char": char, "with": nick, "kind": "pm", "msgs": []}
    print("--- talk rules ---\n" + (talk or "(none: this character's flow has no talk= lines - he would not be answered)"))
    print("--- the situation ---\n" + situation(state, dlg))
    for part in line.split(" | "):                               # several lines = a conversation, turn by turn
        for m in dlg["msgs"]:
            m.pop("new", None)
            m["ago_s"] += 20
        dlg["msgs"].append({"who": "them", "ago_s": 5, "text": part, "new": True})
        ans, via = think(state, dlg, talk or "English only.")
        print("%s: %s\n   -> [%s, %s] %s" % (nick, part, via, ans["intent"], ans["reply"] or "(silent)"))
        if ans["reply"]:
            dlg["msgs"].append({"who": "us", "ago_s": 1, "text": ans["reply"]})


if __name__ == "__main__":
    for s in (sys.stdout, sys.stderr):
        try:
            s.reconfigure(encoding="utf-8", errors="replace")
        except Exception:
            pass
    if len(sys.argv) >= 4 and sys.argv[1] == "--test":
        test(sys.argv[2], sys.argv[3], sys.argv[4] if len(sys.argv) > 4 else "Stranger")
    else:
        main()
