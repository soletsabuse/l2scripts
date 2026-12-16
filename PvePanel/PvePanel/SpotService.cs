using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace PvePanel
{
    /// <summary>The spot book. A spot = a farm area of a map ("MAP/k"). The panel watches the state
    /// files of the bots and keeps, per spot, what a person choosing where to farm would want to
    /// know: how it feeds (kills an hour), how often we died there, who was seen standing in it and
    /// when, which of our characters holds it, and whether it is to be avoided for a while. Stored in
    /// cfg\spots.json; every event also goes to Logs\spots.log (a JSON line each) and to
    /// /api/spots/history. Read by the Spots page, the MCP tools and (later) the flow's "spot best".</summary>
    static class SpotService
    {
        sealed class Spot
        {
            public string Map = ""; public int K, Z, Cx, Cy, R; public int[] Poly = Array.Empty<int>();
            public bool Gone;                       // the map no longer has this area (the numbers are kept)
            public int Visits, Kills, Deaths, Pks, FoundTaken;
            public long TimeMs, LastVisit, TakenAt, FreeAt, AvoidUntil;
            public int Trips; public long TripMs;                  // how long the road here took, when the book sent somebody
            public string HeldBy = ""; public long HeldUntil;       // promised to one of ours who is on the way
            public string TakenBy = "", AvoidWhy = "";
            public string Id => Map + "/" + K;
        }
        sealed class Track
        {
            public string Map = "", Spot = ""; public int X, Y, Z, Kills = -1, Area = -1; public bool Dead, On; public long At, EnterAt; public int EnterKills;
            public string Doing = "";
            public string Last = ""; public long LastAt;            // the spot he was in last (an avoid mark right after leaving still finds it)
            public string Goal = "", GoalFrom = ""; public long GoalAt;   // sent there by the book, not arrived yet
            public string ReqSeq = "";
        }
        sealed class Ev { public long T; public string Kind = "", Spot = "", Char = "", Text = ""; }

        static readonly object Gate = new object();
        static readonly Dictionary<string, Spot> Spots = new Dictionary<string, Spot>(StringComparer.OrdinalIgnoreCase);
        static readonly Dictionary<string, Track> Tracks = new Dictionary<string, Track>(StringComparer.OrdinalIgnoreCase);
        static readonly Dictionary<string, long> FileMod = new Dictionary<string, long>();
        static readonly Dictionary<string, long> MapMod = new Dictionary<string, long>(StringComparer.OrdinalIgnoreCase);
        static readonly Dictionary<string, string> MapLoc = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        static readonly HashSet<string> MapWay = new HashSet<string>(StringComparer.OrdinalIgnoreCase);   // maps that carry their own way (K way / teleport / gk)
        static readonly List<Ev> Events = new List<Ev>();
        static bool _loaded, _dirty;
        static long _scanAt, _mapsAt, _saveAt;
        static readonly Regex InsideRe = new Regex(@"inside ([^:]+?)\.navgrid", RegexOptions.IgnoreCase);

        const int TakenForMs = 15 * 60000;          // a stranger seen in a spot keeps it "taken" this long
        static long Now => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        static string StorePath => Path.Combine(Paths.CfgDir, "spots.json");

        // ------------------------------------------------------------ the store
        static void Load()
        {
            _loaded = true;
            try
            {
                if (!File.Exists(StorePath)) return;
                using var doc = JsonDocument.Parse(File.ReadAllText(StorePath));
                foreach (var e in doc.RootElement.GetProperty("spots").EnumerateArray())
                {
                    var s = new Spot { Map = e.GetProperty("map").GetString() ?? "", K = e.GetProperty("k").GetInt32(), Gone = true };
                    int I(string n) => e.TryGetProperty(n, out var v) ? v.GetInt32() : 0;
                    long L(string n) => e.TryGetProperty(n, out var v) ? v.GetInt64() : 0;
                    string S(string n) => e.TryGetProperty(n, out var v) ? (v.GetString() ?? "") : "";
                    s.Visits = I("visits"); s.Kills = I("kills"); s.Deaths = I("deaths"); s.Pks = I("pks"); s.FoundTaken = I("found_taken");
                    s.TimeMs = L("time_ms"); s.LastVisit = L("last_visit"); s.TakenAt = L("taken_at"); s.FreeAt = L("free_at"); s.AvoidUntil = L("avoid_until");
                    s.TakenBy = S("taken_by"); s.AvoidWhy = S("avoid_why"); s.Trips = I("trips"); s.TripMs = L("trip_ms");
                    if (s.Map != "") Spots[s.Id] = s;
                }
            }
            catch (Exception e) { GeoService.Log("spots: the book did not load: " + e.Message); }
        }

        static void Save()
        {
            var sb = new StringBuilder("{\"spots\":[");
            bool first = true;
            foreach (var s in Spots.Values.OrderBy(q => q.Map).ThenBy(q => q.K))
            {
                if (s.Visits == 0 && s.TakenAt == 0 && s.AvoidUntil == 0) continue;      // nothing known yet
                if (!first) sb.Append(',');
                first = false;
                sb.Append("\r\n {\"map\":").Append(JsonSerializer.Serialize(s.Map)).Append(",\"k\":").Append(s.K)
                  .Append(",\"visits\":").Append(s.Visits).Append(",\"kills\":").Append(s.Kills).Append(",\"deaths\":").Append(s.Deaths)
                  .Append(",\"pks\":").Append(s.Pks).Append(",\"found_taken\":").Append(s.FoundTaken).Append(",\"time_ms\":").Append(s.TimeMs)
                  .Append(",\"last_visit\":").Append(s.LastVisit).Append(",\"taken_at\":").Append(s.TakenAt).Append(",\"free_at\":").Append(s.FreeAt)
                  .Append(",\"taken_by\":").Append(JsonSerializer.Serialize(s.TakenBy)).Append(",\"avoid_until\":").Append(s.AvoidUntil)
                  .Append(",\"avoid_why\":").Append(JsonSerializer.Serialize(s.AvoidWhy)).Append(",\"trips\":").Append(s.Trips).Append(",\"trip_ms\":").Append(s.TripMs).Append('}');
            }
            sb.Append("\r\n]}\r\n");
            try { PveServer.WriteSwap(StorePath, Encoding.UTF8.GetBytes(sb.ToString())); } catch (Exception) { }
        }

        static void Event(string kind, string spot, string ch, string text)
        {
            var e = new Ev { T = Now, Kind = kind, Spot = spot, Char = ch, Text = text };
            Events.Add(e);
            if (Events.Count > 400) Events.RemoveRange(0, Events.Count - 400);
            try
            {
                Directory.CreateDirectory(Paths.LogsDir);
                File.AppendAllText(Path.Combine(Paths.LogsDir, "spots.log"),
                    "{\"t\":\"" + DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + "\",\"kind\":\"" + kind + "\",\"spot\":" + JsonSerializer.Serialize(spot) +
                    ",\"char\":" + JsonSerializer.Serialize(ch) + ",\"text\":" + JsonSerializer.Serialize(text) + "}\r\n");
            }
            catch (Exception) { }
        }

        // ------------------------------------------------------------ the maps: where the spots are
        static void ScanMaps()
        {
            string[] files;
            try { files = Directory.GetFiles(Paths.NavDir, "*.navgrid"); } catch (IOException) { return; }
            var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            foreach (var f in files)
            {
                var name = Path.GetFileNameWithoutExtension(f);
                if (name.StartsWith("geo_", StringComparison.OrdinalIgnoreCase) || name.StartsWith("zone_", StringComparison.OrdinalIgnoreCase)) continue;
                seen.Add(name);
                long mod;
                try { mod = File.GetLastWriteTimeUtc(f).Ticks; } catch (IOException) { continue; }
                if (MapMod.TryGetValue(name, out var old) && old == mod) continue;
                MapMod[name] = mod;
                List<(int[] Poly, int Z)> ar;
                try { ar = ScoutService.ReadAreas(f); } catch (IOException) { continue; }
                try { if (File.ReadLines(f).Any(l => l.StartsWith("K way ") || l.StartsWith("K teleport ") || l.StartsWith("K gk"))) MapWay.Add(name); else MapWay.Remove(name); } catch (IOException) { }
                foreach (var s in Spots.Values) if (s.Map.Equals(name, StringComparison.OrdinalIgnoreCase)) s.Gone = true;
                for (int k = 0; k < ar.Count; k++)
                {
                    var id = name + "/" + k;
                    if (!Spots.TryGetValue(id, out var s)) Spots[id] = s = new Spot { Map = name, K = k };
                    var p = ar[k].Poly;
                    long sx = 0, sy = 0;
                    for (int i = 0; i < p.Length; i += 2) { sx += p[i]; sy += p[i + 1]; }
                    s.Cx = (int)(sx / (p.Length / 2)); s.Cy = (int)(sy / (p.Length / 2));
                    double r = 0;
                    for (int i = 0; i < p.Length; i += 2) r = Math.Max(r, Math.Sqrt(Math.Pow(p[i] - s.Cx, 2) + Math.Pow(p[i + 1] - s.Cy, 2)));
                    s.R = (int)r; s.Poly = p; s.Z = ar[k].Z; s.Gone = false;
                }
            }
            foreach (var s in Spots.Values) if (!seen.Contains(s.Map)) s.Gone = true;
            // which saved location (loc-<name>.pve) leads to which map
            MapLoc.Clear();
            try
            {
                foreach (var f in Directory.GetFiles(Paths.CfgDir, "loc-*.pve"))
                    foreach (var ln in File.ReadLines(f))
                        if (ln.StartsWith("grid=", StringComparison.OrdinalIgnoreCase))
                        {
                            var g = ln.Substring(5).Trim();
                            if (g.EndsWith(".navgrid", StringComparison.OrdinalIgnoreCase)) g = g.Substring(0, g.Length - 8);
                            var nm = Path.GetFileNameWithoutExtension(f).Substring(4);
                            if (g != "" && !MapLoc.ContainsKey(g)) MapLoc[g] = nm;
                            break;
                        }
            }
            catch (IOException) { }
        }

        static Spot? SpotAt(string map, int x, int y, int z)
        {
            foreach (var s in Spots.Values)
                if (!s.Gone && s.Map.Equals(map, StringComparison.OrdinalIgnoreCase) && Math.Abs(x - s.Cx) <= s.R && Math.Abs(y - s.Cy) <= s.R
                    && ScoutService.SameLevel(z, s.Z) && ScoutService.PointIn(x, y, s.Poly)) return s;
            return null;
        }

        // ------------------------------------------------------------ the watch
        /// <summary>Called from the panel's loop: once a second the fresh state files are read.</summary>
        public static void Tick()
        {
            long now = Now;
            if (now - _scanAt < 1000) return;
            _scanAt = now;
            lock (Gate)
            {
                if (!_loaded) Load();
                if (now - _mapsAt > 15000) { _mapsAt = now; ScanMaps(); }
                string[] files;
                try { files = Directory.GetFiles(Paths.CfgDir, "*.pve.json"); } catch (IOException) { return; }
                var ours = new HashSet<string>(files.Select(f => { var n = Path.GetFileName(f); return n.Substring(0, n.Length - 9); }), StringComparer.OrdinalIgnoreCase);
                foreach (var f in files)
                {
                    long mod;
                    try { mod = new DateTimeOffset(File.GetLastWriteTimeUtc(f)).ToUnixTimeMilliseconds(); } catch (IOException) { continue; }
                    if (now - mod > 10000) continue;
                    if (FileMod.TryGetValue(f, out var old) && old == mod) continue;
                    FileMod[f] = mod;
                    var ch = Path.GetFileName(f);
                    ch = ch.Substring(0, ch.Length - 9);
                    try { Watch(ch, f, mod, ours); }
                    catch (Exception e) when (e is IOException || e is JsonException || e is InvalidOperationException || e is KeyNotFoundException) { }
                }
                ScanReq(now);
                // a character that went silent leaves its spot
                foreach (var kv in Tracks)
                    if (kv.Value.Spot != "" && now - kv.Value.At > 30000) Leave(kv.Key, kv.Value, "went silent");
                if (_dirty && now - _saveAt > 5000) { _saveAt = now; _dirty = false; Save(); }
            }
        }

        // ------------------------------------------------------------ the bots ask where to farm
        static void ScanReq(long now)
        {
            string[] reqs;
            try { reqs = Directory.GetFiles(Paths.CfgDir, "spot_*.req"); } catch (IOException) { return; }
            foreach (var f in reqs)
            {
                var tag = Path.GetFileNameWithoutExtension(f).Substring(5);
                string line;
                try { using var fs = new FileStream(f, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete); using var sr = new StreamReader(fs); line = (sr.ReadLine() ?? "").Trim(); }
                catch (IOException) { continue; }
                var p = line.Split('|');
                if (p.Length < 3 || p[0] == "") continue;
                if (!Tracks.TryGetValue(tag, out var t)) Tracks[tag] = t = new Track();
                if (t.ReqSeq == p[0]) continue;
                t.ReqSeq = p[0];
                string ans;
                if (p[1] == "avoid") { Avoid(tag, t, p[2], now); continue; }
                if (p.Length > 3 && p[3].Trim() != "") Avoid(tag, t, p[3], now);     // "leave this one alone, and where to now?"
                var pick = Pick(tag, t, p[2].Trim(), now, out var why);
                if (pick == null) ans = p[0] + "|0|" + why;
                else
                {
                    MapLoc.TryGetValue(pick.Map, out var loc);
                    bool same = t.Map.Equals(pick.Map, StringComparison.OrdinalIgnoreCase);
                    ans = p[0] + "|1|" + pick.Map + "|" + pick.K + "|" + (same ? "" : loc ?? "@") + "|" + why;
                    t.GoalFrom = t.Spot != "" ? t.Spot : (now - t.LastAt < 600000 ? t.Last : t.Map);
                    t.Goal = pick.Id; t.GoalAt = now;
                    pick.HeldBy = tag; pick.HeldUntil = now + 20 * 60000;
                    Event("go", pick.Id, tag, "from " + t.GoalFrom + " - " + why);
                }
                try { PveServer.WriteSwap(Path.Combine(Paths.CfgDir, "spot_" + tag + ".ans"), Encoding.ASCII.GetBytes(ans + "\r\n")); } catch (Exception) { }
            }
        }

        static void Avoid(string tag, Track t, string arg, long now)
        {
            var a = arg.Trim();
            int sp = a.IndexOf(' ');
            int min = int.TryParse(sp < 0 ? a : a.Substring(0, sp), out var mn) ? mn : 30;
            var id = t.Spot != "" ? t.Spot : (now - t.LastAt < 300000 ? t.Last : "");      // the one he stands in, or just left (died in)
            if (id == "" || !Spots.TryGetValue(id, out var s)) return;
            s.AvoidUntil = now + Math.Min(24 * 60, Math.Max(1, min)) * 60000L; s.AvoidWhy = sp < 0 ? "" : a.Substring(sp + 1).Trim();
            _dirty = true;
            Event("avoid", id, tag, min + " min" + (s.AvoidWhy != "" ? ": " + s.AvoidWhy : ""));
        }

        /// <summary>Where this character should farm. want: "best" (any map a saved location leads to),
        /// "best here" (his own map only), or a spot id "MAP/k". null = nowhere, why says so.</summary>
        static Spot? Pick(string ch, Track t, string want, long now, out string why)
        {
            if (now - _mapsAt > 15000) { _mapsAt = now; ScanMaps(); }
            if (want.Contains('/'))
            {
                if (!Spots.TryGetValue(want, out var s) || s.Gone) { why = "no spot " + want; return null; }
                if (!s.Map.Equals(t.Map, StringComparison.OrdinalIgnoreCase) && !MapLoc.ContainsKey(s.Map) && !MapWay.Contains(s.Map)) { why = want + " is on another map that has no way (K way / teleport) and no saved location"; return null; }
                why = "asked for";
                return s;
            }
            bool here = want.EndsWith(" here", StringComparison.OrdinalIgnoreCase);
            // "best in MAP1,MAP2": only these maps (a warlord has nothing to do on a mage's ground)
            HashSet<string>? only = null;
            int ini = want.IndexOf(" in ", StringComparison.OrdinalIgnoreCase);
            if (ini > 0) only = new HashSet<string>(want.Substring(ini + 4).Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries), StringComparer.OrdinalIgnoreCase);
            Spot? best = null;
            double bestScore = 0;
            string bestWhy = "";
            foreach (var s in Spots.Values)
            {
                if (s.Gone || s.Id.Equals(t.Spot, StringComparison.OrdinalIgnoreCase)) continue;      // not the one he stands in
                if (t.Area == s.K && s.Map.Equals(t.Map, StringComparison.OrdinalIgnoreCase) && t.Spot == "") continue;   // nor the one he was heading to
                bool same = s.Map.Equals(t.Map, StringComparison.OrdinalIgnoreCase);
                if (only != null && !only.Contains(s.Map)) continue;
                if (!same && (here || !(MapLoc.ContainsKey(s.Map) || MapWay.Contains(s.Map)))) continue;
                var st = StateOf(s, now, out var w, ch);
                if (st == "avoid" || st == "ours") continue;
                double sc = Score(s, st, now, t, same, out _);
                if (sc > bestScore) { bestScore = sc; best = s; bestWhy = "score " + (int)sc + ", " + (s.TimeMs >= 180000 ? (int)(s.Kills * 3600000.0 / s.TimeMs) + " kills/h" : "not farmed yet") + ", " + w; }
            }
            why = best == null ? (here ? "no other free spot on this map" : only != null ? "no free spot on the maps named" : "no free spot anywhere") : bestWhy;
            return best;
        }

        static double AvgKph()
        {
            var rated = Spots.Values.Where(s => !s.Gone && s.TimeMs >= 180000).ToList();
            return rated.Count > 0 ? rated.Average(s => s.Kills * 3600000.0 / s.TimeMs) : 0;
        }

        // the score: what the spot feeds (an unknown one counts as the average - worth a look), cut by
        // the trouble it gave, by a stranger seen in it, and by the road
        static double Score(Spot s, string st, long now, Track? me, bool same, out int dist)
        {
            bool known = s.TimeMs >= 180000;
            double score = known ? s.Kills * 3600000.0 / s.TimeMs : Math.Max(AvgKph(), 100);
            dist = same && me != null ? (int)Math.Sqrt(Math.Pow(me.X - s.Cx, 2) + Math.Pow(me.Y - s.Cy, 2)) : -1;
            if (s.Visits >= 3 && s.TimeMs > 0) score *= 1.0 - Math.Min(0.6, 0.04 * s.Deaths / Math.Max(0.25, s.TimeMs / 3600000.0));
            if (st == "taken") score *= 0.15 + 0.6 * Math.Min(1.0, (now - s.TakenAt) / (double)TakenForMs);
            if (st == "avoid" || st == "ours") score = 0;
            if (me != null && !same) score *= 0.6;                        // another location: a town trip and teleports
            else if (dist > 0) score *= 1.0 - Math.Min(0.3, dist / 100000.0);
            return score;
        }

        static void Leave(string ch, Track t, string why)
        {
            if (t.Spot == "") return;
            long secs = (t.At - t.EnterAt) / 1000;
            int kills = Math.Max(0, t.Kills - t.EnterKills);
            Event("leave", t.Spot, ch, "after " + Dur(secs) + ", " + kills + " kills" + (secs >= 120 ? " (" + (kills * 3600 / Math.Max(1, secs)) + "/h)" : "") + (why != "" ? " - " + why : ""));
            t.Last = t.Spot; t.LastAt = t.At;
            t.Spot = "";
        }

        static string Dur(long s) => s < 90 ? s + " s" : s < 5400 ? (s / 60) + " min" : (s / 3600.0).ToString("0.0") + " h";

        static void Watch(string ch, string file, long mod, HashSet<string> ours)
        {
            byte[] raw;
            using (var fs = new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
            using (var ms = new MemoryStream()) { fs.CopyTo(ms); raw = ms.ToArray(); }
            using var doc = JsonDocument.Parse(PveServer.DecodeText(raw));
            var root = doc.RootElement;
            if (!Tracks.TryGetValue(ch, out var t)) Tracks[ch] = t = new Track { At = mod };
            long dt = Math.Min(5000, Math.Max(0, mod - t.At));
            t.At = mod;
            string map = "";
            int area = -1;
            if (root.TryGetProperty("map", out var mp))
            {
                if (mp.TryGetProperty("grid", out var mg)) map = mg.GetString() ?? "";
                if (map == "" && mp.TryGetProperty("msg", out var mm)) { var m = InsideRe.Match(mm.GetString() ?? ""); if (m.Success) map = m.Groups[1].Value; }
                if (mp.TryGetProperty("area", out var ma) && ma.ValueKind == JsonValueKind.Number) area = ma.GetInt32();
            }
            if (map.EndsWith(".navgrid", StringComparison.OrdinalIgnoreCase)) map = map.Substring(0, map.Length - 8);
            var me = root.GetProperty("me");
            t.X = me.GetProperty("x").GetInt32(); t.Y = me.GetProperty("y").GetInt32(); t.Z = me.GetProperty("z").GetInt32();
            bool dead = me.TryGetProperty("dead", out var md) && md.GetBoolean();
            var run = root.GetProperty("run");
            t.On = run.TryGetProperty("on", out var ro) && ro.GetBoolean();
            t.Doing = run.TryGetProperty("what", out var rw) ? (rw.GetString() ?? "") : "";
            int kills = run.TryGetProperty("kills", out var rk) ? rk.GetInt32() : 0;
            bool pk = root.TryGetProperty("social", out var so) && so.TryGetProperty("pk", out var sp) && sp.GetBoolean();
            t.Map = map; t.Area = area;
            if (map == "") { Leave(ch, t, "no map"); t.Kills = kills; t.Dead = dead; return; }

            // the strangers our character sees: whoever stands in a spot of this map marks it taken
            var inSpot = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            if (root.TryGetProperty("players", out var pl) && pl.ValueKind == JsonValueKind.Array)
                foreach (var p in pl.EnumerateArray())
                {
                    if (p.TryGetProperty("member", out var pm) && pm.GetBoolean()) continue;
                    var nm = p.TryGetProperty("name", out var pn) ? (pn.GetString() ?? "") : "";
                    if (nm == "" || ours.Contains(nm) || !p.TryGetProperty("x", out var px)) continue;
                    var s = SpotAt(map, px.GetInt32(), p.GetProperty("y").GetInt32(), p.GetProperty("z").GetInt32());
                    if (s == null) continue;
                    inSpot.Add(s.Id);
                    if (!s.TakenBy.Equals(nm, StringComparison.OrdinalIgnoreCase) || mod - s.TakenAt > 300000)
                        Event("seen", s.Id, ch, nm + " stands in it");
                    s.TakenAt = mod; s.TakenBy = nm; _dirty = true;
                }

            var here = dead ? null : SpotAt(map, t.X, t.Y, t.Z);
            var hereId = here?.Id ?? "";
            if (hereId != t.Spot)
            {
                Leave(ch, t, "");
                if (here != null && t.On)
                {
                    t.Spot = hereId; t.EnterAt = mod; t.EnterKills = kills;
                    here.Visits++; here.LastVisit = mod; _dirty = true;
                    bool taken = inSpot.Contains(hereId);
                    if (taken) here.FoundTaken++;
                    string trip = "";
                    if (t.Goal.Equals(hereId, StringComparison.OrdinalIgnoreCase))
                    {
                        long ms = mod - t.GoalAt;
                        here.Trips++; here.TripMs += ms; here.HeldBy = ""; here.HeldUntil = 0;
                        trip = "arrived in " + Dur(ms / 1000) + (t.GoalFrom != "" ? " from " + t.GoalFrom : "");
                        t.Goal = "";
                    }
                    Event("enter", hereId, ch, (trip != "" ? trip : "") + (taken ? (trip != "" ? "; " : "") + "found it taken by " + here.TakenBy : ""));
                }
            }
            else if (here != null && t.On)
            {
                here.TimeMs += dt; here.LastVisit = mod;
                if (t.Kills >= 0 && kills > t.Kills && kills - t.Kills < 50) here.Kills += kills - t.Kills;
                if (!inSpot.Contains(hereId)) here.FreeAt = mod;           // we stand in it and nobody else does
                _dirty = true;
            }
            if (dead && !t.Dead)
            {
                // the death belongs to the spot he was in (or just left)
                var s = t.Spot != "" && Spots.TryGetValue(t.Spot, out var cur) ? cur : SpotAt(map, t.X, t.Y, t.Z);
                if (s != null)
                {
                    s.Deaths++; if (pk) s.Pks++;
                    _dirty = true;
                    Event(pk ? "pk" : "death", s.Id, ch, pk ? "killed with a player in it" : "died");
                }
                Leave(ch, t, "died");
            }
            t.Kills = kills; t.Dead = dead;
        }

        // ------------------------------------------------------------ what the readers get
        static string StateOf(Spot s, long now, out string why, string forChar)
        {
            foreach (var kv in Tracks)
            {
                var t = kv.Value;
                if (now - t.At > 15000 || !t.On) continue;
                bool holds = t.Spot.Equals(s.Id, StringComparison.OrdinalIgnoreCase) || (t.Area == s.K && t.Map.Equals(s.Map, StringComparison.OrdinalIgnoreCase));
                if (holds) { why = kv.Key + (t.Spot.Equals(s.Id, StringComparison.OrdinalIgnoreCase) ? " farms it" : " is heading to it"); return kv.Key.Equals(forChar, StringComparison.OrdinalIgnoreCase) ? "mine" : "ours"; }
            }
            if (s.HeldBy != "" && now < s.HeldUntil && Tracks.TryGetValue(s.HeldBy, out var hb) && now - hb.At < 30000)
            { why = s.HeldBy + " is on the way to it"; return s.HeldBy.Equals(forChar, StringComparison.OrdinalIgnoreCase) ? "mine" : "ours"; }
            if (now < s.AvoidUntil) { why = "avoid for " + Dur((s.AvoidUntil - now) / 1000) + (s.AvoidWhy != "" ? ": " + s.AvoidWhy : ""); return "avoid"; }
            if (s.TakenAt > s.FreeAt && now - s.TakenAt < TakenForMs) { why = s.TakenBy + " was in it " + Dur((now - s.TakenAt) / 1000) + " ago"; return "taken"; }
            why = s.FreeAt > 0 ? "seen free " + Dur((now - s.FreeAt) / 1000) + " ago" : "never visited";
            return "free";
        }

        /// <summary>The book: every spot with its numbers, its state and a score (the higher, the better
        /// to go to now). ?map= narrows to one map, ?char= scores for that character (distance on his
        /// own map, "another location" otherwise).</summary>
        public static string BookJson(string mapFilter, string forChar)
        {
            lock (Gate)
            {
                if (!_loaded) Load();
                long now = Now;
                if (now - _mapsAt > 15000) { _mapsAt = now; ScanMaps(); }
                Tracks.TryGetValue(forChar, out var me);
                double avg = AvgKph();
                var sb = new StringBuilder("{\"spots\":[");
                bool first = true;
                foreach (var s in Spots.Values.Where(q => !q.Gone && (mapFilter == "" || q.Map.Equals(mapFilter, StringComparison.OrdinalIgnoreCase)))
                             .OrderBy(q => q.Map, StringComparer.OrdinalIgnoreCase).ThenBy(q => q.K))
                {
                    var st = StateOf(s, now, out var why, forChar);
                    bool known = s.TimeMs >= 180000;
                    double kph = known ? s.Kills * 3600000.0 / s.TimeMs : -1;
                    bool same = me != null && me.Map.Equals(s.Map, StringComparison.OrdinalIgnoreCase);
                    int dist = same ? (int)Math.Sqrt(Math.Pow(me!.X - s.Cx, 2) + Math.Pow(me.Y - s.Cy, 2)) : -1;
                    double score = Score(s, st, now, me, same, out _);
                    if (!first) sb.Append(',');
                    first = false;
                    sb.Append("{\"id\":").Append(JsonSerializer.Serialize(s.Id)).Append(",\"map\":").Append(JsonSerializer.Serialize(s.Map)).Append(",\"k\":").Append(s.K)
                      .Append(",\"z\":").Append(s.Z).Append(",\"cx\":").Append(s.Cx).Append(",\"cy\":").Append(s.Cy)
                      .Append(",\"loc\":").Append(MapLoc.TryGetValue(s.Map, out var loc) ? JsonSerializer.Serialize(loc) : "null")
                      .Append(",\"way\":").Append(MapWay.Contains(s.Map) ? "true" : "false")
                      .Append(",\"state\":\"").Append(st).Append("\",\"why\":").Append(JsonSerializer.Serialize(why))
                      .Append(",\"score\":").Append((int)score)
                      .Append(",\"kills_h\":").Append(known ? ((int)kph).ToString() : "null")
                      .Append(",\"farmed_min\":").Append(s.TimeMs / 60000).Append(",\"visits\":").Append(s.Visits).Append(",\"kills\":").Append(s.Kills)
                      .Append(",\"deaths\":").Append(s.Deaths).Append(",\"pks\":").Append(s.Pks).Append(",\"found_taken\":").Append(s.FoundTaken)
                      .Append(",\"visited_ago_s\":").Append(s.LastVisit > 0 ? ((now - s.LastVisit) / 1000).ToString() : "null");
                    if (s.TakenAt > 0) sb.Append(",\"stranger\":").Append(JsonSerializer.Serialize(s.TakenBy)).Append(",\"stranger_ago_s\":").Append((now - s.TakenAt) / 1000);
                    if (s.Trips > 0) sb.Append(",\"trip_s\":").Append(s.TripMs / s.Trips / 1000);
                    if (me != null) sb.Append(",\"same_map\":").Append(same ? "true" : "false").Append(",\"dist\":").Append(dist);
                    sb.Append('}');
                }
                sb.Append("],\"chars\":[");
                first = true;
                foreach (var kv in Tracks.Where(q => now - q.Value.At < 15000).OrderBy(q => q.Key))
                {
                    var t = kv.Value;
                    if (!first) sb.Append(',');
                    first = false;
                    sb.Append("{\"char\":").Append(JsonSerializer.Serialize(kv.Key)).Append(",\"on\":").Append(t.On ? "true" : "false")
                      .Append(",\"map\":").Append(JsonSerializer.Serialize(t.Map)).Append(",\"in_spot\":").Append(t.Spot == "" ? "null" : JsonSerializer.Serialize(t.Spot))
                      .Append(",\"heading_area\":").Append(t.Area).Append(",\"doing\":").Append(JsonSerializer.Serialize(t.Doing));
                    if (t.Goal != "") sb.Append(",\"going_to\":").Append(JsonSerializer.Serialize(t.Goal)).Append(",\"going_s\":").Append((now - t.GoalAt) / 1000).Append(",\"going_from\":").Append(JsonSerializer.Serialize(t.GoalFrom));
                    if (t.Spot != "") sb.Append(",\"in_it_s\":").Append((t.At - t.EnterAt) / 1000).Append(",\"kills_here\":").Append(Math.Max(0, t.Kills - t.EnterKills));
                    sb.Append('}');
                }
                return sb.Append("],\"avg_kills_h\":").Append((int)avg).Append('}').ToString();
            }
        }

        /// <summary>The last events (newest first), all or of one spot / one character.</summary>
        public static string HistoryJson(string spot, string ch, int n)
        {
            lock (Gate)
            {
                long now = Now;
                var sb = new StringBuilder("[");
                bool first = true;
                for (int i = Events.Count - 1; i >= 0 && n > 0; i--)
                {
                    var e = Events[i];
                    if (spot != "" && !e.Spot.Equals(spot, StringComparison.OrdinalIgnoreCase)) continue;
                    if (ch != "" && !e.Char.Equals(ch, StringComparison.OrdinalIgnoreCase)) continue;
                    if (!first) sb.Append(',');
                    first = false; n--;
                    sb.Append("{\"ago_s\":").Append((now - e.T) / 1000).Append(",\"kind\":\"").Append(e.Kind).Append("\",\"spot\":").Append(JsonSerializer.Serialize(e.Spot))
                      .Append(",\"char\":").Append(JsonSerializer.Serialize(e.Char)).Append(",\"text\":").Append(JsonSerializer.Serialize(e.Text)).Append('}');
                }
                return sb.Append(']').ToString();
            }
        }

        /// <summary>avoid: keep away from the spot for some minutes (a PK, a watcher, a claim); clear:
        /// forget the avoid mark and the stranger seen in it. "" = done, else the error.</summary>
        public static string Mark(string spot, string state, int minutes, string why, string by)
        {
            lock (Gate)
            {
                if (!_loaded) Load();
                if (Now - _mapsAt > 15000) { _mapsAt = Now; ScanMaps(); }
                if (!Spots.TryGetValue(spot, out var s) || s.Gone) return "no such spot (ids look like MAP/k - see /api/spots)";
                if (state == "avoid")
                {
                    minutes = Math.Min(24 * 60, Math.Max(1, minutes));
                    s.AvoidUntil = Now + minutes * 60000L; s.AvoidWhy = why;
                    Event("avoid", s.Id, by, minutes + " min" + (why != "" ? ": " + why : ""));
                }
                else if (state == "clear")
                {
                    s.AvoidUntil = 0; s.AvoidWhy = ""; s.FreeAt = Now;
                    Event("clear", s.Id, by, why);
                }
                else return "state is avoid or clear";
                _dirty = true;
                return "";
            }
        }
    }
}
