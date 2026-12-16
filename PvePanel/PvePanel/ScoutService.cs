using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text;
using System.Text.Json;

namespace PvePanel
{
    /// <summary>The scout's memory. Every bot reports the mobs it sees with their places ("around" in
    /// its state json); the panel piles the sightings up (cfg\scout.json, across restarts) and turns the
    /// heaps into farm zones: clusters of mob spots on one level, a polygon round each. A controller
    /// (an AI through MCP) walks the bot about with "go", reads the zones here and writes the ones it
    /// likes into a map as farm areas - nobody draws anything by hand.</summary>
    static class ScoutService
    {
        sealed class Spot
        {
            public int Id; public string Name = "";
            public long SumX, SumY, SumZ; public int N; public long Last;
        }
        static readonly object Gate = new object();
        static readonly Dictionary<long, Spot> Spots = new Dictionary<long, Spot>();
        static readonly Dictionary<string, long> FileMod = new Dictionary<string, long>(StringComparer.OrdinalIgnoreCase);
        static long _scanAt, _saveAt;
        static bool _dirty, _loaded;
        const int CellXY = 256, CellZ = 128;
        static string StorePath => Path.Combine(Paths.CfgDir, "scout.json");
        static long Now => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();

        static long Key(int x, int y, int z, int id) =>
            ((long)((x >> 8) & 0xFFFF) << 48) | ((long)((y >> 8) & 0xFFFF) << 32) | ((long)((z >> 7) & 0xFFF) << 20) | (uint)(id & 0xFFFFF);

        static void Load()
        {
            _loaded = true;
            try
            {
                if (!File.Exists(StorePath)) return;
                using var doc = JsonDocument.Parse(File.ReadAllText(StorePath));
                foreach (var e in doc.RootElement.EnumerateArray())
                {
                    var s = new Spot
                    {
                        Id = e[0].GetInt32(), Name = e[1].GetString() ?? "", N = Math.Max(1, e[5].GetInt32()), Last = e[6].GetInt64()
                    };
                    int x = e[2].GetInt32(), y = e[3].GetInt32(), z = e[4].GetInt32();
                    s.SumX = (long)x * s.N; s.SumY = (long)y * s.N; s.SumZ = (long)z * s.N;
                    Spots[Key(x, y, z, s.Id)] = s;
                }
            }
            catch (Exception) { }
        }

        static void Save()
        {
            var sb = new StringBuilder("[");
            bool first = true;
            foreach (var s in Spots.Values)
            {
                if (!first) sb.Append(',');
                first = false;
                sb.Append('[').Append(s.Id).Append(',').Append(JsonSerializer.Serialize(s.Name)).Append(',')
                  .Append(s.SumX / s.N).Append(',').Append(s.SumY / s.N).Append(',').Append(s.SumZ / s.N).Append(',')
                  .Append(s.N).Append(',').Append(s.Last).Append(']');
            }
            sb.Append(']');
            try { PveServer.WriteSwap(StorePath, Encoding.UTF8.GetBytes(sb.ToString())); } catch (Exception) { }
        }

        /// <summary>Called from the panel's loop: every 2 s the fresh state files give up their "around".</summary>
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
                    if (now - mod > 10000) continue;                       // a bot that is not running
                    if (FileMod.TryGetValue(f, out var old) && old == mod) continue;
                    FileMod[f] = mod;
                    try
                    {
                        string txt;
                        using (var fs = new FileStream(f, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
                        using (var rd = new StreamReader(fs)) txt = rd.ReadToEnd();
                        using var doc = JsonDocument.Parse(txt);
                        if (!doc.RootElement.TryGetProperty("around", out var ar) || ar.ValueKind != JsonValueKind.Array) continue;
                        foreach (var m in ar.EnumerateArray())
                        {
                            if (m.GetArrayLength() < 5) continue;
                            int id = m[0].GetInt32(), x = m[2].GetInt32(), y = m[3].GetInt32(), z = m[4].GetInt32();
                            long k = Key(x, y, z, id);
                            if (!Spots.TryGetValue(k, out var s)) { s = new Spot { Id = id, Name = m[1].GetString() ?? "" }; Spots[k] = s; }
                            // a mob standing there is ONE sighting per half minute, not one per second
                            if (now - s.Last < 30000 && s.N > 0) continue;
                            s.SumX += x; s.SumY += y; s.SumZ += z; s.N++; s.Last = now;
                            _dirty = true;
                        }
                    }
                    catch (Exception) { }                                  // a half-written state: the next one
                }
                if (_dirty && now - _saveAt > 30000) { _saveAt = now; _dirty = false; Save(); }
            }
        }

        static List<int[]> Hull(List<int[]> p)
        {
            var pts = p.OrderBy(q => q[0]).ThenBy(q => q[1]).ToList();
            if (pts.Count < 3) return pts;
            long Cross(int[] o, int[] a, int[] b) => (long)(a[0] - o[0]) * (b[1] - o[1]) - (long)(a[1] - o[1]) * (b[0] - o[0]);
            var h = new List<int[]>();
            foreach (var q in pts) { while (h.Count >= 2 && Cross(h[h.Count - 2], h[h.Count - 1], q) <= 0) h.RemoveAt(h.Count - 1); h.Add(q); }
            int lower = h.Count + 1;
            for (int i = pts.Count - 2; i >= 0; i--)
            {
                var q = pts[i];
                while (h.Count >= lower && Cross(h[h.Count - 2], h[h.Count - 1], q) <= 0) h.RemoveAt(h.Count - 1);
                h.Add(q);
            }
            h.RemoveAt(h.Count - 1);
            return h;
        }

        /// <summary>The farm zones the sightings add up to, within r of x y (r = 0: everywhere): mob
        /// spots closer than 700 on one level (250) hang together; a heap of 4+ spots is a zone, a
        /// heap wider than 4500 is cut into tiles. Each: the middle, the level, the polygon, its mobs.</summary>
        public static string ZonesJson(int x, int y, int r, string mapPath = "")
        {
            lock (Gate)
            {
                if (!_loaded) Load();
                var have = mapPath != "" ? ReadAreas(mapPath) : new List<(int[] Poly, int Z)>();
                var sp = new List<Spot>();
                foreach (var s in Spots.Values)
                {
                    if (s.N <= 0) continue;
                    if (r > 0)
                    {
                        double dx = s.SumX / s.N - x, dy = s.SumY / s.N - y;
                        if (dx * dx + dy * dy > (double)r * r) continue;
                    }
                    sp.Add(s);
                }
                int n = sp.Count;
                var px = new int[n]; var py = new int[n]; var pz = new int[n];
                for (int i = 0; i < n; i++) { px[i] = (int)(sp[i].SumX / sp[i].N); py[i] = (int)(sp[i].SumY / sp[i].N); pz[i] = (int)(sp[i].SumZ / sp[i].N); }
                var par = Enumerable.Range(0, n).ToArray();
                int Find(int a) { while (par[a] != a) { par[a] = par[par[a]]; a = par[a]; } return a; }
                for (int i = 0; i < n; i++)
                    for (int j = i + 1; j < n; j++)
                    {
                        if (Math.Abs(pz[i] - pz[j]) > 250) continue;
                        long dx = px[i] - px[j], dy = py[i] - py[j];
                        if (dx * dx + dy * dy <= 700L * 700) par[Find(i)] = Find(j);
                    }
                var groups = new Dictionary<long, List<int>>();
                var rootBox = new Dictionary<int, int[]>();
                for (int i = 0; i < n; i++)
                {
                    int rt = Find(i);
                    if (!rootBox.TryGetValue(rt, out var b)) rootBox[rt] = new[] { px[i], py[i], px[i], py[i] };
                    else { b[0] = Math.Min(b[0], px[i]); b[1] = Math.Min(b[1], py[i]); b[2] = Math.Max(b[2], px[i]); b[3] = Math.Max(b[3], py[i]); }
                }
                for (int i = 0; i < n; i++)
                {
                    int rt = Find(i);
                    var b = rootBox[rt];
                    long tile = 0;
                    if (b[2] - b[0] > 4500 || b[3] - b[1] > 4500) tile = ((long)((px[i] - b[0]) / 3000) << 8) | (uint)((py[i] - b[1]) / 3000);
                    long gk = ((long)rt << 20) | tile;
                    if (!groups.TryGetValue(gk, out var g)) groups[gk] = g = new List<int>();
                    g.Add(i);
                }
                long now = Now;
                var sb = new StringBuilder("[");
                int zi = 0;
                foreach (var g in groups.Values.OrderByDescending(v => v.Count))
                {
                    if (g.Count < 4) continue;
                    var corners = new List<int[]>();
                    foreach (int i in g)
                        for (int k = 0; k < 4; k++)
                            corners.Add(new[] { px[i] + (k % 2 == 0 ? 250 : -250), py[i] + (k < 2 ? 250 : -250) });
                    var hull = Hull(corners);
                    var zs = g.Select(i => pz[i]).OrderBy(v => v).ToList();
                    var mobs = g.GroupBy(i => sp[i].Id).Select(q => new { Id = q.Key, Name = sp[q.First()].Name, N = q.Count() }).OrderByDescending(q => q.N).Take(4);
                    long last = g.Max(i => sp[i].Last);
                    if (zi++ > 0) sb.Append(',');
                    sb.Append("{\"cx\":").Append((int)g.Average(i => px[i])).Append(",\"cy\":").Append((int)g.Average(i => py[i]))
                      .Append(",\"z\":").Append(zs[zs.Count / 2]).Append(",\"spots\":").Append(g.Count)
                      .Append(",\"seen_ago_s\":").Append((now - last) / 1000).Append(",\"mobs\":[");
                    bool f2 = true;
                    foreach (var m in mobs)
                    {
                        if (!f2) sb.Append(',');
                        f2 = false;
                        sb.Append("{\"id\":").Append(m.Id).Append(",\"name\":").Append(JsonSerializer.Serialize(m.Name)).Append(",\"spots\":").Append(m.N).Append('}');
                    }
                    sb.Append("],\"poly\":[");
                    for (int i = 0; i < hull.Count; i++) { if (i > 0) sb.Append(','); sb.Append(hull[i][0]).Append(',').Append(hull[i][1]); }
                    sb.Append(']');
                    if (have.Count > 0)
                    {
                        // the zone against the areas the map has on this level: mostly covered = nothing new
                        var hp = new int[hull.Count * 2];
                        for (int i = 0; i < hull.Count; i++) { hp[2 * i] = hull[i][0]; hp[2 * i + 1] = hull[i][1]; }
                        int bestK = -1, bestPct = 0, zz = zs[zs.Count / 2];
                        for (int k = 0; k < have.Count; k++)
                        {
                            if (!SameLevel(zz, have[k].Z)) continue;
                            int pc = CoverPct(hp, have[k].Poly);
                            if (pc > bestPct) { bestPct = pc; bestK = k; }
                        }
                        sb.Append(",\"covered\":").Append(bestPct).Append(",\"by_area\":").Append(bestK);
                    }
                    sb.Append('}');
                    if (zi >= 40) break;
                }
                return sb.Append(']').ToString();
            }
        }

        internal static List<(int[] Poly, int Z)> ReadAreas(string mapPath)
        {
            var res = new List<(int[] Poly, int Z)>();
            if (!File.Exists(mapPath)) return res;
            var az = new Dictionary<int, int>();
            var polys = new List<int[]>();
            foreach (var raw in File.ReadAllLines(mapPath))
            {
                if (raw.StartsWith("K area_z "))
                {
                    var f = raw.Split(' ', StringSplitOptions.RemoveEmptyEntries);
                    if (f.Length >= 4 && int.TryParse(f[2], out var k) && int.TryParse(f[3], out var z)) az[k] = z;
                }
                else if (raw.StartsWith("A "))
                {
                    var f = raw.Split(' ', StringSplitOptions.RemoveEmptyEntries);
                    var p = new List<int>();
                    for (int i = 1; i + 1 < f.Length; i += 2)
                        if (int.TryParse(f[i], out var ax) && int.TryParse(f[i + 1], out var ay)) { p.Add(ax); p.Add(ay); }
                    if (p.Count >= 6) polys.Add(p.ToArray());
                }
            }
            for (int k = 0; k < polys.Count; k++) res.Add((polys[k], az.TryGetValue(k, out var z) ? z : 0));
            return res;
        }

        internal static bool PointIn(double x, double y, int[] p)
        {
            bool r = false;
            int n = p.Length / 2;
            for (int i = 0, j = n - 1; i < n; j = i++)
            {
                double xi = p[2 * i], yi = p[2 * i + 1], xj = p[2 * j], yj = p[2 * j + 1];
                if ((yi > y) != (yj > y) && x < (xj - xi) * (y - yi) / (yj - yi) + xi) r = !r;
            }
            return r;
        }

        /// <summary>How much of polygon a (per cent of its own surface) lies inside polygon b.</summary>
        static int CoverPct(int[] a, int[] b)
        {
            int minX = int.MaxValue, minY = int.MaxValue, maxX = int.MinValue, maxY = int.MinValue;
            for (int i = 0; i < a.Length; i += 2) { minX = Math.Min(minX, a[i]); maxX = Math.Max(maxX, a[i]); minY = Math.Min(minY, a[i + 1]); maxY = Math.Max(maxY, a[i + 1]); }
            int n = 0, hit = 0;
            for (int i = 0; i < 48; i++)
                for (int j = 0; j < 48; j++)
                {
                    double x = minX + (maxX - minX) * (i + 0.5) / 48, y = minY + (maxY - minY) * (j + 0.5) / 48;
                    if (!PointIn(x, y, a)) continue;
                    n++;
                    if (PointIn(x, y, b)) hit++;
                }
            return n == 0 ? 0 : 100 * hit / n;
        }

        internal static bool SameLevel(int z1, int z2) => z1 == 0 || z2 == 0 || Math.Abs(z1 - z2) <= 250;

        /// <summary>The farm areas a map already has: [{k, z, cx, cy, poly}].</summary>
        public static string AreasJson(string mapPath)
        {
            var sb = new StringBuilder("[");
            var ar = ReadAreas(mapPath);
            for (int k = 0; k < ar.Count; k++)
            {
                var p = ar[k].Poly;
                long sx = 0, sy = 0;
                for (int i = 0; i < p.Length; i += 2) { sx += p[i]; sy += p[i + 1]; }
                if (k > 0) sb.Append(',');
                sb.Append("{\"k\":").Append(k).Append(",\"z\":").Append(ar[k].Z)
                  .Append(",\"cx\":").Append(sx / (p.Length / 2)).Append(",\"cy\":").Append(sy / (p.Length / 2))
                  .Append(",\"poly\":[").Append(string.Join(",", p)).Append("]}");
            }
            return sb.Append(']').ToString();
        }

        /// <summary>Area k out of a map; the ones after it move up a number (their floors follow).
        /// Returns how many areas are left, or -1 and why.</summary>
        public static int DelArea(string mapPath, int k, out string err)
        {
            err = "";
            lock (Gate)
            {
                if (!File.Exists(mapPath)) { err = "no such map"; return -1; }
                var lines = File.ReadAllLines(mapPath).ToList();
                var ar = ReadAreas(mapPath);
                if (k < 0 || k >= ar.Count) { err = "no area " + k + " (the map has " + ar.Count + ")"; return -1; }
                int seen = -1;
                var outL = new List<string>();
                foreach (var l in lines)
                {
                    if (l.StartsWith("K area_z ")) continue;                 // written again below, renumbered
                    if (l.StartsWith("A ")) { seen++; if (seen == k) continue; }
                    outL.Add(l);
                }
                int nk = 0;
                for (int i = 0; i < ar.Count; i++)
                {
                    if (i == k) continue;
                    if (ar[i].Z != 0) outL.Add("K area_z " + nk + " " + ar[i].Z);
                    nk++;
                }
                try { PveServer.WriteSwap(mapPath, Encoding.ASCII.GetBytes(string.Join("\r\n", outL) + "\r\n")); }
                catch (Exception e) { err = e.Message; return -1; }
                return nk;
            }
        }

        /// <summary>A farm area into a map: body = "z x y x y ..." (z = 0: any level). The map is made
        /// when it is not there (an empty grid, the geodata movement on - the areas are the boundary).
        /// Returns the area's number, or -1 and why.</summary>
        public static int AddArea(string mapPath, string body, out string err, bool force = false)
        {
            err = "";
            var f = body.Split(new[] { ' ', ',', '\r', '\n', '\t' }, StringSplitOptions.RemoveEmptyEntries);
            var v = new List<int>();
            foreach (var t in f) { if (!int.TryParse(t, out var q)) { err = "numbers only: z x y x y ..."; return -1; } v.Add(q); }
            if (v.Count < 7 || v.Count % 2 == 0) { err = "z and 3+ corners: z x y x y x y ..."; return -1; }
            int z = v[0];
            var pts = v.Skip(1).ToList();
            lock (Gate)
            {
                var lines = new List<string>();
                if (File.Exists(mapPath)) lines.AddRange(File.ReadAllLines(mapPath));
                else
                {
                    int minX = int.MaxValue, minY = int.MaxValue, maxX = int.MinValue, maxY = int.MinValue;
                    for (int i = 0; i < pts.Count; i += 2) { minX = Math.Min(minX, pts[i]); maxX = Math.Max(maxX, pts[i]); minY = Math.Min(minY, pts[i + 1]); maxY = Math.Max(maxY, pts[i + 1]); }
                    const int cell = 40, pad = 800;
                    int x0 = (minX - pad) / cell * cell, y0 = (minY - pad) / cell * cell;
                    int w = (maxX + pad - x0) / cell + 1, h = (maxY + pad - y0) / cell + 1;
                    lines.Add("# navgrid: . walkable, # not");
                    lines.Add("G " + x0 + " " + y0 + " " + cell + " " + w + " " + h + " 0");
                    lines.Add("V " + Now.ToString("x"));
                    var row = "R " + new string('?', w);
                    for (int i = 0; i < h; i++) lines.Add(row);
                    lines.Add("K geo_slope 40");
                    lines.Add("K geo 1");
                }
                int k = lines.Count(l => l.StartsWith("A "));
                if (k >= 24) { err = "the map has 24 areas already"; return -1; }
                // an area laid over another of its level is the same ground twice ("area next" would
                // walk in a circle on one spot): refused unless forced
                if (!force)
                {
                    var np = pts.ToArray();
                    var have = ReadAreas(mapPath);
                    for (int i = 0; i < have.Count; i++)
                    {
                        if (!SameLevel(z, have[i].Z)) continue;
                        int a1 = CoverPct(np, have[i].Poly), a2 = CoverPct(have[i].Poly, np);
                        if (a1 > 30 || a2 > 30)
                        {
                            err = "overlaps area " + i + " of this level (" + a1 + "% of the new one inside it, " + a2 + "% of it inside the new one) - not added; pick another zone or pass force=1";
                            return -1;
                        }
                    }
                }
                lines.Add("A " + string.Join(" ", pts));
                if (z != 0) lines.Add("K area_z " + k + " " + z);
                try { PveServer.WriteSwap(mapPath, Encoding.ASCII.GetBytes(string.Join("\r\n", lines) + "\r\n")); }
                catch (Exception e) { err = e.Message; return -1; }
                return k;
            }
        }
    }
}
