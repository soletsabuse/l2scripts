using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text;
using System.Text.Json;

namespace PvePanel
{
    /// <summary>The conversations of the bots. Every bot reports the private messages it got ("pms")
    /// and the white-chat lines of players next to it ("says"); the panel files them into DIALOGS -
    /// one per character, per person, per channel - together with what we answered, and remembers
    /// what was read (cfg\chat.json, across restarts). A controller asks "anything new?" in one
    /// cheap call, reads a whole dialog with its context, and answers; the answer goes out through
    /// the bot after a typing pause, like a person's.</summary>
    static class ChatService
    {
        sealed class Msg { public long T; public bool In; public string Text = ""; public bool Read; }
        sealed class Dialog
        {
            public string Char = "", With = "", Kind = "pm";      // pm = private, say = white chat near the bot
            public List<Msg> Msgs = new List<Msg>();
        }
        sealed class Live { public string Doing = ""; public int X, Y, Z; public long At; public Dictionary<string, int> Near = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase); }

        static readonly object Gate = new object();
        static readonly Dictionary<string, Dialog> Dialogs = new Dictionary<string, Dialog>(StringComparer.OrdinalIgnoreCase);
        static readonly Dictionary<string, long> FileMod = new Dictionary<string, long>(StringComparer.OrdinalIgnoreCase);
        static readonly Dictionary<string, Live> Lives = new Dictionary<string, Live>(StringComparer.OrdinalIgnoreCase);
        static readonly Random Rnd = new Random();
        static long _scanAt, _saveAt;
        static bool _dirty, _loaded;
        static string StorePath => Path.Combine(Paths.CfgDir, "chat.json");
        static long Now => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        static string Key(string ch, string kind, string with) => ch + "|" + kind + "|" + with;

        static void Load()
        {
            _loaded = true;
            try
            {
                if (!File.Exists(StorePath)) return;
                using var doc = JsonDocument.Parse(File.ReadAllText(StorePath));
                foreach (var e in doc.RootElement.EnumerateArray())
                {
                    var d = new Dialog { Char = e.GetProperty("char").GetString() ?? "", With = e.GetProperty("with").GetString() ?? "", Kind = e.GetProperty("kind").GetString() ?? "pm" };
                    foreach (var m in e.GetProperty("msgs").EnumerateArray())
                        d.Msgs.Add(new Msg { T = m[0].GetInt64(), In = m[1].GetInt32() == 1, Read = m[2].GetInt32() == 1, Text = m[3].GetString() ?? "" });
                    // "->Nick" dialogs are our own outgoing lines an older script took for incoming ones
                    if (d.Char != "" && d.With != "" && !d.With.StartsWith("->")) Dialogs[Key(d.Char, d.Kind, d.With)] = d;
                }
            }
            catch (Exception) { }
        }

        static void Save()
        {
            var sb = new StringBuilder("[");
            bool first = true;
            foreach (var d in Dialogs.Values)
            {
                if (!first) sb.Append(',');
                first = false;
                sb.Append("{\"char\":").Append(JsonSerializer.Serialize(d.Char)).Append(",\"with\":").Append(JsonSerializer.Serialize(d.With))
                  .Append(",\"kind\":\"").Append(d.Kind).Append("\",\"msgs\":[");
                for (int i = 0; i < d.Msgs.Count; i++)
                {
                    var m = d.Msgs[i];
                    if (i > 0) sb.Append(',');
                    sb.Append('[').Append(m.T).Append(',').Append(m.In ? 1 : 0).Append(',').Append(m.Read ? 1 : 0).Append(',').Append(JsonSerializer.Serialize(m.Text)).Append(']');
                }
                sb.Append("]}");
            }
            sb.Append(']');
            try { PveServer.WriteSwap(StorePath, Encoding.UTF8.GetBytes(sb.ToString())); } catch (Exception) { }
        }

        static Dialog Get(string ch, string kind, string with)
        {
            var k = Key(ch, kind, with);
            if (!Dialogs.TryGetValue(k, out var d))
            {
                // the store stays small: the dialog silent the longest goes when there are 300
                if (Dialogs.Count >= 300)
                {
                    var old = Dialogs.OrderBy(q => q.Value.Msgs.Count == 0 ? 0 : q.Value.Msgs[q.Value.Msgs.Count - 1].T).First().Key;
                    Dialogs.Remove(old);
                }
                Dialogs[k] = d = new Dialog { Char = ch, With = with, Kind = kind };
            }
            return d;
        }

        /// <summary>Called from the panel's loop: every 2 s the fresh state files give up what was said.</summary>
        public static void Tick()
        {
            long now = Now;
            if (now - _scanAt < 2000) return;
            _scanAt = now;
            lock (Gate)
            {
                if (!_loaded) Load();
                string[] files;
                try { files = Directory.GetFiles(Paths.CfgDir, "*.pve.json"); } catch (IOException) { return; }
                foreach (var f in files)
                {
                    long mod;
                    try { mod = new DateTimeOffset(File.GetLastWriteTimeUtc(f)).ToUnixTimeMilliseconds(); } catch (IOException) { continue; }
                    if (now - mod > 10000) continue;
                    if (FileMod.TryGetValue(f, out var old) && old == mod) continue;
                    FileMod[f] = mod;
                    var ch = Path.GetFileName(f);
                    ch = ch.Substring(0, ch.Length - ".pve.json".Length);
                    try
                    {
                        byte[] raw;
                        using (var fs = new FileStream(f, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
                        using (var ms = new MemoryStream()) { fs.CopyTo(ms); raw = ms.ToArray(); }
                        using var doc = JsonDocument.Parse(PveServer.DecodeText(raw));
                        var root = doc.RootElement;
                        var lv = new Live { At = mod };
                        if (root.TryGetProperty("run", out var run) && run.TryGetProperty("what", out var wh)) lv.Doing = wh.GetString() ?? "";
                        if (root.TryGetProperty("me", out var me))
                        {
                            if (me.TryGetProperty("x", out var vx)) lv.X = vx.GetInt32();
                            if (me.TryGetProperty("y", out var vy)) lv.Y = vy.GetInt32();
                            if (me.TryGetProperty("z", out var vz)) lv.Z = vz.GetInt32();
                        }
                        if (root.TryGetProperty("players", out var pl) && pl.ValueKind == JsonValueKind.Array)
                            foreach (var p in pl.EnumerateArray())
                                if (p.TryGetProperty("name", out var pn) && p.TryGetProperty("dist", out var pd)) lv.Near[pn.GetString() ?? ""] = pd.GetInt32();
                        Lives[ch] = lv;
                        Take(ch, "pm", root, "pms", mod);
                        Take(ch, "say", root, "says", mod);
                    }
                    catch (Exception) { }                                  // a half-written state: the next one
                }
                if (_dirty && now - _saveAt > 5000) { _saveAt = now; _dirty = false; Save(); }
            }
        }

        static void Take(string ch, string kind, JsonElement root, string prop, long mod)
        {
            if (!root.TryGetProperty(prop, out var arr) || arr.ValueKind != JsonValueKind.Array) return;
            foreach (var m in arr.EnumerateArray())
            {
                if (!m.TryGetProperty("from", out var fr) || !m.TryGetProperty("text", out var tx)) continue;
                string from = (fr.GetString() ?? "").Trim(), text = tx.GetString() ?? "";
                if (from == "" || text == "") continue;
                // our own line (typed by the owner, or the controller's reply echoed back by the game)
                bool ours = m.TryGetProperty("out", out var ou) && ou.ValueKind == JsonValueKind.True;
                if (from.StartsWith("->")) { ours = true; from = from.Substring(2).Trim(); }   // an older script
                if (from == "") continue;
                long ago = m.TryGetProperty("ago_s", out var ag) ? ag.GetInt64() : 0;
                long ts = mod - ago * 1000;
                var d = Get(ch, kind, from);
                if (ours)
                {
                    // the reply we logged when we sent it is this very line (its time was a guess: the
                    // typing pause) - only a line we did not send ourselves is new: the owner typed it
                    bool known = false;
                    for (int i = d.Msgs.Count - 1; i >= 0 && i >= d.Msgs.Count - 12; i--)
                        if (!d.Msgs[i].In && d.Msgs[i].Text == text && Math.Abs(d.Msgs[i].T - ts) < 30000) { known = true; break; }
                    if (known) continue;
                    foreach (var q in d.Msgs) if (q.In) q.Read = true;     // answered by hand: nothing left to answer
                    d.Msgs.Add(new Msg { T = ts, In = false, Text = text, Read = true });
                    _dirty = true;
                    continue;
                }
                // the bot repeats its last few lines every second: the same text within a few seconds
                // of one we have is that very line
                bool dup = false;
                for (int i = d.Msgs.Count - 1; i >= 0 && i >= d.Msgs.Count - 12; i--)
                    if (d.Msgs[i].In && d.Msgs[i].Text == text && Math.Abs(d.Msgs[i].T - ts) < 8000) { dup = true; break; }
                if (dup) continue;
                d.Msgs.Add(new Msg { T = ts, In = true, Text = text });
                if (d.Msgs.Count > 60) d.Msgs.RemoveRange(0, d.Msgs.Count - 60);
                _dirty = true;
            }
        }

        /// <summary>The dialogs with something unread (all = the 20 freshest, read or not). Each: who,
        /// the channel, how many unread, the last lines both ways, and the live context - what our
        /// character does, where, and how far the other one stands (null = not in sight).</summary>
        public static string InboxJson(string charFilter, bool all)
        {
            lock (Gate)
            {
                if (!_loaded) Load();
                long now = Now;
                var list = Dialogs.Values.Where(d => d.Msgs.Count > 0 && (charFilter == "" || d.Char.Equals(charFilter, StringComparison.OrdinalIgnoreCase)))
                    .Select(d => new { D = d, Unread = d.Msgs.Count(m => m.In && !m.Read), Last = d.Msgs[d.Msgs.Count - 1].T })
                    .Where(q => all || q.Unread > 0).OrderByDescending(q => q.Last).Take(20).ToList();
                var sb = new StringBuilder("[");
                for (int i = 0; i < list.Count; i++)
                {
                    var d = list[i].D;
                    if (i > 0) sb.Append(',');
                    Lives.TryGetValue(d.Char, out var lv);
                    bool live = lv != null && now - lv.At < 15000;
                    var lastIn = d.Msgs.LastOrDefault(m => m.In);
                    var lastOut = d.Msgs.LastOrDefault(m => !m.In);
                    sb.Append("{\"char\":").Append(JsonSerializer.Serialize(d.Char)).Append(",\"with\":").Append(JsonSerializer.Serialize(d.With))
                      .Append(",\"kind\":\"").Append(d.Kind).Append("\",\"unread\":").Append(list[i].Unread)
                      .Append(",\"last_in_ago_s\":").Append(lastIn == null ? -1 : (now - lastIn.T) / 1000)
                      .Append(",\"we_answered_ago_s\":").Append(lastOut == null ? -1 : (now - lastOut.T) / 1000)
                      .Append(",\"char_online\":").Append(live ? "true" : "false");
                    if (live)
                    {
                        sb.Append(",\"char_doing\":").Append(JsonSerializer.Serialize(lv!.Doing)).Append(",\"char_at\":[").Append(lv.X).Append(',').Append(lv.Y).Append(',').Append(lv.Z).Append(']')
                          .Append(",\"they_are_near\":").Append(lv.Near.TryGetValue(d.With, out var nd) ? nd.ToString() : "null");
                    }
                    sb.Append(",\"msgs\":[");
                    int from = Math.Max(0, d.Msgs.Count - 12);
                    for (int j = from; j < d.Msgs.Count; j++)
                    {
                        var m = d.Msgs[j];
                        if (j > from) sb.Append(',');
                        sb.Append("{\"who\":\"").Append(m.In ? "them" : "us").Append("\",\"ago_s\":").Append((now - m.T) / 1000)
                          .Append(",\"text\":").Append(JsonSerializer.Serialize(m.Text));
                        if (m.In && !m.Read) sb.Append(",\"new\":true");
                        sb.Append('}');
                    }
                    sb.Append("]}");
                }
                return sb.Append(']').ToString();
            }
        }

        /// <summary>The dialog is read (the controller chose not to answer, or answered).</summary>
        public static bool MarkRead(string ch, string kind, string with)
        {
            lock (Gate)
            {
                if (!_loaded) Load();
                if (!Dialogs.TryGetValue(Key(ch, kind, with), out var d)) return false;
                foreach (var m in d.Msgs) if (m.In && !m.Read) { m.Read = true; _dirty = true; }
                return true;
            }
        }

        /// <summary>Our answer: through the bot, after a typing pause (delayMs &lt; 0: worked out from the
        /// length - about a second to read, five letters a second, a little chance on top). The dialog
        /// is marked read. kind pm = a private message to "with", say = the white chat. Returns the
        /// pause used and the command's seq.</summary>
        public static string Reply(string ch, string kind, string with, string text, int delayMs, out string err)
        {
            err = "";
            text = text.Replace('\r', ' ').Replace('\n', ' ').Trim();
            if (text == "") { err = "empty text"; return ""; }
            if (text.Length > 200) text = text.Substring(0, 200);
            if (kind != "pm" && kind != "say") { err = "kind is pm or say"; return ""; }
            if (kind == "pm" && (with == "" || with.Contains(' '))) { err = "a private message needs the nick"; return ""; }
            lock (Gate)
            {
                if (!_loaded) Load();
                if (delayMs < 0) delayMs = Math.Min(20000, 1200 + text.Length * 190 + Rnd.Next(0, 1800));
                string seq;
                try { seq = PveServer.QueueCmd(ch, kind == "pm" ? "telld " + delayMs + " " + with + " " + text : "chatd " + delayMs + " " + text); }
                catch (Exception e) { err = e.Message; return ""; }
                if (with != "")
                {
                    var d = Get(ch, kind, with);
                    foreach (var m in d.Msgs) if (m.In) m.Read = true;
                    d.Msgs.Add(new Msg { T = Now + delayMs, In = false, Text = text, Read = true });
                    if (d.Msgs.Count > 60) d.Msgs.RemoveRange(0, d.Msgs.Count - 60);
                    _dirty = true;
                }
                return "{\"seq\":\"" + seq + "\",\"goes_in_ms\":" + delayMs + "}";
            }
        }
    }
}
