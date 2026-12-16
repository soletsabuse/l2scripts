using System;
using System.Collections.Generic;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;

namespace PvePanel
{
    /// <summary>Movement by geodata, with no drawn map. pve.txt writes geo_&lt;tag&gt;.req
    /// ("seq|tag|x|y|z|half"); this service cuts the walkable window round that point out of
    /// Library\PvePanel\data\geodata and writes it as Nav\geo_&lt;tag&gt;.navgrid (cell 16, V = seq) -
    /// the bot loads it like any map and asks for a new window when the character nears the edge.
    ///
    /// The geodata files are *_conv.dat (L2OFF layout, verified byte-exact against the drawn maps):
    /// an 18-byte header, then 65536 blocks x-major ((bx &lt;&lt; 8) | by), each 8x8 cells of 16 units.
    /// Block: ushort type; 0 = flat (+ 2 height shorts, the second is used), 0x40 = complex
    /// (+ 64 cell shorts, x-major), anything else = multilayer (per cell: ushort count + count
    /// shorts). Cell short: height = signed(v &amp; 0xFFF0) &gt;&gt; 1, NSWE = v &amp; 15 (0 = standable but
    /// walled in - not walkable for us).</summary>
    static partial class GeoService
    {
        const int Cell = 16, WorldX0 = -294912, WorldY0 = -262144, ZRange = 400;
        static readonly Regex TagRe = new Regex(@"^[A-Za-z0-9_-]{1,40}$");
        static readonly Regex MapRe = new Regex(@"^[A-Za-z0-9 _.-]{1,60}\.navgrid$", RegexOptions.IgnoreCase);
        static readonly Dictionary<string, string> Done = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        static readonly Dictionary<int, byte[]?> Data = new Dictionary<int, byte[]?>();     // region -> raw (null = no file)
        static readonly Dictionary<int, int[]> Offs = new Dictionary<int, int[]>();         // region -> block offsets
        static readonly LinkedList<int> Lru = new LinkedList<int>();
        static CancellationTokenSource? _cts;
        static readonly object Gate = new object();      // the region cache: the loop and the HTTP preview share it

        public static string GeoDir => Path.Combine(Paths.DataDir, "geodata");

        public static void Start()
        {
            if (_cts != null) return;
            _cts = new CancellationTokenSource();
            var ct = _cts.Token;
            _ = Task.Run(() => Loop(ct));
        }

        public static void Stop()
        {
            try { _cts?.Cancel(); } catch (ObjectDisposedException) { }
        }

        static async Task Loop(CancellationToken ct)
        {
            while (!ct.IsCancellationRequested)
            {
                try { Scan(); }
                catch (Exception e) { Log("scan: " + e); }
                try { await Task.Delay(80, ct); } catch (OperationCanceledException) { }   // a route answer should not wait a quarter second
            }
        }

        static void Scan()
        {
            SweepStaleCmd();
            ScanRoutes();
            try { ScoutService.Tick(); } catch (Exception e) { Log("scout: " + e.Message); }
            try { ChatService.Tick(); } catch (Exception e) { Log("chat: " + e.Message); }
            try { BrainService.Tick(); } catch (Exception e) { Log("brain: " + e.Message); }
            try { SpotService.Tick(); } catch (Exception e) { Log("spots: " + e.Message); }
            string[] reqs;
            try { reqs = Directory.GetFiles(Paths.CfgDir, "geo_*.req"); }
            catch (IOException) { return; }
            foreach (var f in reqs)
            {
                string line = "";
                try
                {
                    using var fs = new FileStream(f, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
                    using var rd = new StreamReader(fs);
                    line = (rd.ReadLine() ?? "").Trim();
                }
                catch (IOException) { continue; }
                catch (UnauthorizedAccessException) { continue; }
                // seq|tag|x|y|z|half[|boundary map][|slope]
                var p = line.Split('|');
                if (p.Length < 6 || !TagRe.IsMatch(p[1])) continue;
                var seq = p[0];
                var tag = p[1];
                if (!int.TryParse(p[2], out var x) || !int.TryParse(p[3], out var y) ||
                    !int.TryParse(p[4], out var z) || !int.TryParse(p[5], out var half)) continue;
                if (Done.TryGetValue(tag, out var old) && old == seq) continue;
                Done[tag] = seq;
                var bname = p.Length > 6 && MapRe.IsMatch(p[6]) ? p[6] : "";
                if (bname.StartsWith("geo_", StringComparison.OrdinalIgnoreCase)) bname = "";   // never clip by an own window
                int slope = 64;                                           // the game's own step limit
                if (p.Length > 7 && int.TryParse(p[7], out var s7)) slope = Math.Min(64, Math.Max(16, s7));
                var t0 = Environment.TickCount;
                lock (Gate) Build(tag, seq, x, y, z, half, bname, slope);
                Log("window for " + tag + " seq " + seq + (bname != "" ? " inside " + bname : "") + " slope " + slope + " in " + (Environment.TickCount - t0) + " ms");
            }
        }

        /// <summary>The window as a navgrid, walked the way the game walks it: a BFS over the geodata
        /// layers from where the character stands - a neighbour cell is entered when it has a layer
        /// within StepUp of the current surface (so ramps into pits go, cliffs do not). '.' = reachable;
        /// ',' = not reachable but the surface is at or below us (a pit, a ledge: seen and shot across,
        /// never run over - pve_nav's sight cells); '#' = a wall above us or nothing there.</summary>
        /// <summary>A drawn map used as the farm boundary (geo=1 with a map picked): its walk cells
        /// say WHERE to farm, the geodata says where one CAN step. Its K/Q/F/S/W/N/X lines (teleport,
        /// rooms, farm spots, safe point, rails, nodes) are carried into the window as they are.</summary>
        sealed class Boundary
        {
            public int X0, Y0, Cell, W, H;
            public byte[] Walk = Array.Empty<byte>();
            public List<string> Extras = new List<string>();
            public List<int[]> AreaXs = new List<int[]>();   // the farm-area polygons (A lines):
            public List<int[]> AreaYs = new List<int[]>();   // inside one = inside the farm boundary
            public List<int[]> AreaBox = new List<int[]>();  // minx,miny,maxx,maxy per polygon

            public bool Inside(int wx, int wy)
            {
                if (wx >= X0 && wy >= Y0)
                {
                    int cx = (wx - X0) / Cell, cy = (wy - Y0) / Cell;
                    if (cx < W && cy < H && Walk[cy * W + cx] != 0) return true;
                }
                for (int a = 0; a < AreaXs.Count; a++)
                {
                    var bb = AreaBox[a];
                    if (wx < bb[0] || wy < bb[1] || wx > bb[2] || wy > bb[3]) continue;
                    var xs = AreaXs[a];
                    var ys = AreaYs[a];
                    bool r = false;
                    for (int i = 0, j = xs.Length - 1; i < xs.Length; j = i++)
                        if ((ys[i] > wy) != (ys[j] > wy) &&
                            wx < (double)(xs[j] - xs[i]) * (wy - ys[i]) / (ys[j] - ys[i]) + xs[i]) r = !r;
                    if (r) return true;
                }
                return false;
            }
        }

        static Boundary? LoadBoundary(string name)
        {
            var p = Path.Combine(Paths.NavDir, name);
            if (!File.Exists(p)) return null;
            var b = new Boundary();
            var rows = new List<string>();
            try
            {
                foreach (var raw in File.ReadLines(p))
                {
                    if (raw.StartsWith("G "))
                    {
                        var f = raw.Split(' ', StringSplitOptions.RemoveEmptyEntries);
                        if (f.Length < 6) return null;
                        b.X0 = int.Parse(f[1]); b.Y0 = int.Parse(f[2]); b.Cell = int.Parse(f[3]);
                        b.W = int.Parse(f[4]); b.H = int.Parse(f[5]);
                    }
                    else if (raw.StartsWith("R ")) rows.Add(raw.Substring(2));
                    else if (raw.Length > 2 && "KQFSWNXA".IndexOf(raw[0]) >= 0 && raw[1] == ' ')
                    {
                        b.Extras.Add(raw.TrimEnd());
                        if (raw[0] == 'A')
                        {
                            var f = raw.Split(' ', StringSplitOptions.RemoveEmptyEntries);
                            int n = (f.Length - 1) / 2;
                            if (n >= 3)
                            {
                                var xs = new int[n];
                                var ys = new int[n];
                                var bb = new[] { int.MaxValue, int.MaxValue, int.MinValue, int.MinValue };
                                bool ok = true;
                                for (int i = 0; i < n && ok; i++)
                                    if (int.TryParse(f[1 + i * 2], out xs[i]) && int.TryParse(f[2 + i * 2], out ys[i]))
                                    {
                                        bb[0] = Math.Min(bb[0], xs[i]); bb[1] = Math.Min(bb[1], ys[i]);
                                        bb[2] = Math.Max(bb[2], xs[i]); bb[3] = Math.Max(bb[3], ys[i]);
                                    }
                                    else ok = false;
                                if (ok) { b.AreaXs.Add(xs); b.AreaYs.Add(ys); b.AreaBox.Add(bb); }
                            }
                        }
                    }
                }
            }
            catch (Exception e) when (e is IOException || e is FormatException) { return null; }
            if (b.Cell <= 0 || b.W <= 0 || rows.Count != b.H) return null;
            b.Walk = new byte[b.W * b.H];
            for (int cy = 0; cy < b.H; cy++)
            {
                var r = rows[cy];
                for (int cx = 0; cx < b.W && cx < r.Length; cx++)
                    if (r[cx] == '.') b.Walk[cy * b.W + cx] = 1;
            }
            return b;
        }

        static void Build(string tag, string seq, int x, int y, int z, int half, string bname, int slope)
        {
            int StepUp = slope;                    // per 16-unit cell; 64 = the game's limit, less = flat ground preferred
            const int EdgeCells = 38;              // ~600 units past the boundary stay visible (shot / taunted into)
            if (half < 1000) half = 1000;
            if (half > 8000) half = 8000;
            int x0 = WorldX0 + (x - half - WorldX0) / Cell * Cell;
            int y0 = WorldY0 + (y - half - WorldY0) / Cell * Cell;
            int w = half * 2 / Cell, h = half * 2 / Cell;
            var sb = new StringBuilder(w * h + h * 4 + 200);
            sb.Append("# geo window for ").Append(tag).Append(": cut out of data\\geodata by the panel, cell 16\r\n");
            sb.Append("G ").Append(x0).Append(' ').Append(y0).Append(' ').Append(Cell).Append(' ')
              .Append(w).Append(' ').Append(h).Append(' ').Append(z).Append("\r\n");
            sb.Append("V ").Append(seq).Append("\r\n");
            var hgt = new int[w * h];
            var nsw = new byte[w * h];
            var seen = new bool[w * h];
            var queue = new int[w * h];
            var par = new int[w * h];          // BFS parents: the corridor to the zone walks back on them
            for (int i0 = 0; i0 < par.Length; i0++) par[i0] = -1;
            int qh = 0, qt = 0;
            // the start: the layer under the character (a few cells around him if his own is bare)
            int scx = Math.Min(w - 1, Math.Max(0, (x - x0) / Cell));
            int scy = Math.Min(h - 1, Math.Max(0, (y - y0) / Cell));
            for (int r = 0; r < 4 && qt == 0; r++)
                for (int dy = -r; dy <= r && qt == 0; dy++)
                    for (int dx = -r; dx <= r && qt == 0; dx++)
                    {
                        int cx = scx + dx, cy = scy + dy;
                        if (cx < 0 || cy < 0 || cx >= w || cy >= h) continue;
                        if (Best(x0 + cx * Cell + Cell / 2, y0 + cy * Cell + Cell / 2, z, 250, out var sh, out var sn) && sn != 0)
                        {
                            int i = cy * w + cx;
                            seen[i] = true;
                            hgt[i] = sh;
                            nsw[i] = (byte)sn;
                            queue[qt++] = i;
                        }
                    }
            if (qt == 0) Log("no ground under " + tag + " at " + x + " " + y + " " + z);
            // NSWE (PTS): bit 1 = EAST (+X), 2 = WEST (-X), 4 = SOUTH (+Y), 8 = NORTH (-Y) -
            // the SOURCE cell's flag must allow the direction (thin walls live in these flags)
            while (qh < qt)
            {
                int i = queue[qh++];
                int cy = i / w, cx = i - cy * w, ch = hgt[i], cn = nsw[i];
                for (int d = 0; d < 4; d++)
                {
                    if ((cn & (d == 0 ? 1 : d == 1 ? 2 : d == 2 ? 4 : 8)) == 0) continue;
                    int nx = cx + (d == 0 ? 1 : d == 1 ? -1 : 0), ny = cy + (d == 2 ? 1 : d == 3 ? -1 : 0);
                    if (nx < 0 || ny < 0 || nx >= w || ny >= h) continue;
                    int j = ny * w + nx;
                    if (seen[j]) continue;
                    if (Best(x0 + nx * Cell + Cell / 2, y0 + ny * Cell + Cell / 2, ch, StepUp, out var nh, out var nn) && nn != 0)
                    {
                        seen[j] = true;
                        hgt[j] = nh;
                        nsw[j] = (byte)nn;
                        par[j] = i;
                        queue[qt++] = j;
                    }
                }
            }
            // thin walls: an NSWE edge or a floor jump between two SEEN cells - the grid alone cannot
            // say "both walk, no crossing", and the nav graph would link straight through the wall
            // (fort walls live in those edges). Both cells of the edge turn ',' - seen, never run
            var thin = new bool[w * h];
            for (int k = 0; k < qt; k++)
            {
                int i = queue[k];
                int cy = i / w, cx = i - cy * w;
                for (int d = 0; d < 4; d++)
                {
                    int nx = cx + (d == 0 ? 1 : d == 1 ? -1 : 0), ny = cy + (d == 2 ? 1 : d == 3 ? -1 : 0);
                    if (nx < 0 || ny < 0 || nx >= w || ny >= h) continue;
                    int j = ny * w + nx;
                    if (!seen[j]) continue;
                    bool blocked = (nsw[i] & (d == 0 ? 1 : d == 1 ? 2 : d == 2 ? 4 : 8)) == 0
                        || Math.Abs(hgt[j] - hgt[i]) > StepUp;
                    if (!blocked) continue;
                    // BOTH sides turn ',': a one-sided ribbon zigzags between the rows and a line
                    // sampled every half cell threads the diagonal joints - straight through the wall
                    thin[i] = true;
                    thin[j] = true;
                }
            }
            // the boundary map (geo with a map picked): inside its walk area the geodata rules; a strip
            // of EdgeCells past it stays visible (',' - shot and taunted into, never run); farther - '#'
            var B = bname != "" ? LoadBoundary(bname) : null;
            bool[]? inside = null, near = null;
            if (B != null)
            {
                inside = new bool[w * h];
                for (int cy = 0; cy < h; cy++)
                {
                    int wy = y0 + cy * Cell + Cell / 2, bi = cy * w;
                    for (int cx = 0; cx < w; cx++)
                        inside[bi + cx] = B.Inside(x0 + cx * Cell + Cell / 2, wy);
                }
                var horiz = new bool[w * h];
                for (int cy = 0; cy < h; cy++)
                {
                    int cnt = 0, bi = cy * w;
                    for (int k = 0; k < EdgeCells && k < w; k++) if (inside[bi + k]) cnt++;
                    for (int cx = 0; cx < w; cx++)
                    {
                        int add = cx + EdgeCells;
                        if (add < w && inside[bi + add]) cnt++;
                        horiz[bi + cx] = cnt > 0;
                        int rem = cx - EdgeCells;
                        if (rem >= 0 && inside[bi + rem]) cnt--;
                    }
                }
                near = new bool[w * h];
                for (int cx = 0; cx < w; cx++)
                {
                    int cnt = 0;
                    for (int k = 0; k < EdgeCells && k < h; k++) if (horiz[k * w + cx]) cnt++;
                    for (int cy = 0; cy < h; cy++)
                    {
                        int add = cy + EdgeCells;
                        if (add < h && horiz[add * w + cx]) cnt++;
                        near[cy * w + cx] = cnt > 0;
                        int rem = cy - EdgeCells;
                        if (rem >= 0 && horiz[rem * w + cx]) cnt--;
                    }
                }
            }
            // the character outside the zone: the corridor along the BFS parents from him to the nearest
            // reached zone cell stays walkable - the roam anchor below pulls him along it into the zone
            bool[]? corr = null;
            bool far = false, outsideZone = false;
            var corridorNodes = new List<string>();
            int farX = 0, farY = 0;
            int ccx = Math.Min(w - 1, Math.Max(0, (x - x0) / Cell)), ccy = Math.Min(h - 1, Math.Max(0, (y - y0) / Cell));
            if (inside != null && !inside[ccy * w + ccx])
            {
                outsideZone = true;
                int target = -1;
                for (int k = 0; k < qt; k++)
                    if (inside[queue[k]] ) { target = queue[k]; break; }   // BFS order: the nearest zone cell
                if (target < 0)
                {
                    Log(tag + " cannot reach " + bname + " inside this window - a free window + K geo_far (the way back takes him there)");
                    inside = null;
                    near = null;
                    // the zone is beyond this window: mark the window (K geo_far) and point at the zone
                    // (an F spot at its centroid cell) - the bot's "far from the map" then fires and the
                    // way back (teleport / hops) runs; without this he roams the free window forever
                    far = true;
                    long sx2 = 0, sy2 = 0;
                    int cnt2 = 0;
                    for (int cy2 = 0; cy2 < B!.H; cy2++)
                        for (int cx2 = 0; cx2 < B.W; cx2++)
                            if (B.Walk[cy2 * B.W + cx2] != 0) { sx2 += cx2; sy2 += cy2; cnt2++; }
                    if (cnt2 > 0)
                    {
                        long acx2 = sx2 / cnt2, acy2 = sy2 / cnt2, bd2 = long.MaxValue;
                        int bi2 = -1;
                        for (int cy2 = 0; cy2 < B.H; cy2++)
                            for (int cx2 = 0; cx2 < B.W; cx2++)
                                if (B.Walk[cy2 * B.W + cx2] != 0)
                                {
                                    long dx2 = cx2 - acx2, dy2 = cy2 - acy2, dd2 = dx2 * dx2 + dy2 * dy2;
                                    if (dd2 < bd2) { bd2 = dd2; bi2 = cy2 * B.W + cx2; }
                                }
                        if (bi2 >= 0)
                        {
                            farX = B.X0 + bi2 % B.W * B.Cell + B.Cell / 2;
                            farY = B.Y0 + bi2 / B.W * B.Cell + B.Cell / 2;
                        }
                        else far = false;
                    }
                    else if (B.AreaBox.Count > 0)
                    {
                        // a map of farm AREAS only (no painted cells): the first area's middle is the zone
                        var ab = B.AreaBox[0];
                        farX = (ab[0] + ab[2]) / 2;
                        farY = (ab[1] + ab[3]) / 2;
                    }
                    else far = false;
                }
                else
                {
                    corr = new bool[w * h];
                    // the plain BFS path scrapes every corner (the wave hugs the walls) and the
                    // character snagged on them - half the Aden round trips came from that. A
                    // clearance map (cells to the nearest wall, capped at 6 = ~96 units) + a
                    // Dijkstra that pays dearly for wall-hugging makes the corridor round the
                    // corners WIDE where there is room
                    var clr = new byte[w * h];          // 1 = at a wall .. 6; 0 = roomy (7+)
                    var cq = new int[w * h];
                    int cqt = 0;
                    for (int k = 0; k < qt; k++)
                    {
                        int i = queue[k];
                        int cy2 = i / w, cx2 = i - cy2 * w;
                        bool wall = thin[i] || cx2 == 0 || cy2 == 0 || cx2 == w - 1 || cy2 == h - 1;
                        for (int d = 0; d < 4 && !wall; d++)
                        {
                            int nx2 = cx2 + (d == 0 ? 1 : d == 1 ? -1 : 0), ny2 = cy2 + (d == 2 ? 1 : d == 3 ? -1 : 0);
                            if (!seen[ny2 * w + nx2]) wall = true;
                        }
                        if (wall) { clr[i] = 1; cq[cqt++] = i; }
                    }
                    for (int cqh2 = 0; cqh2 < cqt; cqh2++)
                    {
                        int i = cq[cqh2];
                        if (clr[i] >= 6) continue;
                        int cy2 = i / w, cx2 = i - cy2 * w;
                        for (int d = 0; d < 4; d++)
                        {
                            int nx2 = cx2 + (d == 0 ? 1 : d == 1 ? -1 : 0), ny2 = cy2 + (d == 2 ? 1 : d == 3 ? -1 : 0);
                            if (nx2 < 0 || ny2 < 0 || nx2 >= w || ny2 >= h) continue;
                            int j = ny2 * w + nx2;
                            if (seen[j] && clr[j] == 0) { clr[j] = (byte)(clr[i] + 1); cq[cqt++] = j; }
                        }
                    }
                    var par2 = new int[w * h];
                    var dst2 = new int[w * h];
                    for (int i0 = 0; i0 < par2.Length; i0++) { par2[i0] = -1; dst2[i0] = int.MaxValue; }
                    var pq = new PriorityQueue<int, int>();
                    int st2 = seen[ccy * w + ccx] ? ccy * w + ccx : queue[0];
                    dst2[st2] = 0;
                    pq.Enqueue(st2, 0);
                    while (pq.TryDequeue(out int i, out int di))
                    {
                        if (di != dst2[i]) continue;
                        if (i == target) break;
                        int cy2 = i / w, cx2 = i - cy2 * w, cn2 = nsw[i], ch2 = hgt[i];
                        for (int d = 0; d < 4; d++)
                        {
                            if ((cn2 & (d == 0 ? 1 : d == 1 ? 2 : d == 2 ? 4 : 8)) == 0) continue;
                            int nx2 = cx2 + (d == 0 ? 1 : d == 1 ? -1 : 0), ny2 = cy2 + (d == 2 ? 1 : d == 3 ? -1 : 0);
                            if (nx2 < 0 || ny2 < 0 || nx2 >= w || ny2 >= h) continue;
                            int j = ny2 * w + nx2;
                            if (!seen[j] || thin[j]) continue;
                            if (Math.Abs(hgt[j] - ch2) > StepUp) continue;
                            int nd = di + 10 + (clr[j] == 1 ? 120 : clr[j] == 2 ? 70 : clr[j] == 3 ? 40 :
                                clr[j] == 4 ? 20 : clr[j] == 5 ? 9 : clr[j] == 6 ? 3 : 0);
                            if (nd < dst2[j]) { dst2[j] = nd; par2[j] = i; pq.Enqueue(j, nd); }
                        }
                    }
                    bool wide = dst2[target] != int.MaxValue;   // a thin-walled target falls back to the BFS path
                    var path = new List<int>();                 // start -> target order
                    for (int c2 = target; c2 >= 0; c2 = wide ? par2[c2] : par[c2]) path.Add(c2);
                    path.Reverse();
                    foreach (int c2 in path)
                    {
                        int cy2 = c2 / w, cx2 = c2 - cy2 * w;
                        for (int dy = -3; dy <= 3; dy++)
                            for (int dx = -3; dx <= 3; dx++)
                            {
                                int nx2 = cx2 + dx, ny2 = cy2 + dy;
                                if (nx2 >= 0 && ny2 >= 0 && nx2 < w && ny2 < h) corr[ny2 * w + nx2] = true;
                            }
                    }
                    // graph nodes by STRING-PULLING: the bot walks the corridor node to node with
                    // straight clicks, and the SERVER paths each click by its own geodata - a long
                    // leg lets it cut the corner however it likes. Greedy pulls give a node at every
                    // real turn of the corridor (the wide-arc Dijkstra bends included) and legs are
                    // capped at 45 cells (~720 u), so every click is short and hugs the drawn arc
                    bool LegOk(int a, int b)
                    {
                        int ax = a % w, ay = a / w, bx2 = b % w, by2 = b / w;
                        double dx3 = bx2 - ax, dy3 = by2 - ay;
                        double len = Math.Sqrt(dx3 * dx3 + dy3 * dy3);
                        if (len > 45) return false;
                        int steps = (int)(len * 2) + 1;
                        for (int s2 = 1; s2 < steps; s2++)
                        {
                            int px = (int)Math.Round(ax + dx3 * s2 / steps), py = (int)Math.Round(ay + dy3 * s2 / steps);
                            int pi = py * w + px;
                            // a chord may cut INSIDE the arc the path drew: 4+ cells off the walls
                            // (64 u) or it is no chord - the "2 cells is fine" pull hugged the wall
                            // right AFTER every turn while the arc before it looked lovely
                            if (!seen[pi] || thin[pi] || (clr[pi] != 0 && clr[pi] < 4)) return false;
                        }
                        return true;
                    }
                    int anchor = 0;
                    while (anchor < path.Count - 1)
                    {
                        int reach = -1;
                        for (int k2 = path.Count - 1; k2 > anchor; k2--)
                            if (LegOk(path[anchor], path[k2])) { reach = k2; break; }
                        // a narrow pass never satisfies the chord margin: short hops along the raw
                        // path itself instead of a node on every single cell
                        if (reach < 0) reach = Math.Min(anchor + 8, path.Count - 1);
                        int nc = path[reach];
                        corridorNodes.Add("N " + (x0 + nc % w * Cell + Cell / 2) + " " + (y0 + nc / w * Cell + Cell / 2));
                        anchor = reach;
                    }
                    // a free bubble round the character: the window lags behind him (re-anchors at 2600),
                    // and a fight / a knockback takes him off the thin corridor - wherever he actually
                    // stands must stay walkable, or he is stranded in red between two windows
                    for (int dy = -48; dy <= 48; dy++)
                        for (int dx = -48; dx <= 48; dx++)
                        {
                            if (dx * dx + dy * dy > 48 * 48) continue;
                            int nx2 = ccx + dx, ny2 = ccy + dy;
                            if (nx2 >= 0 && ny2 >= 0 && nx2 < w && ny2 < h) corr[ny2 * w + nx2] = true;
                        }
                }
            }
            var row = new char[w + 2];
            row[0] = 'R';
            row[1] = ' ';
            for (int cy = 0; cy < h; cy++)
            {
                int wy = y0 + cy * Cell + Cell / 2;
                for (int cx = 0; cx < w; cx++)
                {
                    int i = cy * w + cx;
                    char g;
                    if (seen[i]) g = thin[i] ? ',' : '.';
                    // unreachable: a surface up to a chest above us or below is open air (seen into), higher is a wall
                    else g = Best(x0 + cx * Cell + Cell / 2, wy, z - 475, 725, out var hh, out _) && hh <= z + 250 ? ',' : '#';
                    if (inside != null && g != '#' && !inside[i])
                    {
                        if (corr != null && corr[i] && g == '.') { }       // the corridor into the zone stays walkable
                        else g = near![i] || (corr != null && corr[i]) ? ',' : '#';
                    }
                    row[cx + 2] = g;
                }
                sb.Append(row).Append("\r\n");
            }
            if (B != null)
                foreach (var ln in B.Extras) sb.Append(ln).Append("\r\n");   // teleport, rooms, spots, safe, rails, nodes
            if (outsideZone)
                sb.Append("K geo_out 1\r\n");   // travelling: the bot takes NO new targets out here
            foreach (var nl in corridorNodes) sb.Append(nl).Append("\r\n");
            if (far)
            {
                sb.Append("K geo_far 1\r\n");
                // the boundary's own F spot rode along in the extras; none there - the zone centroid stands in
                if (B != null && !B.Extras.Exists(e => e.StartsWith("F ")))
                    sb.Append("F ").Append(farX).Append(' ').Append(farY).Append(" 0\r\n");
            }
            // the roam anchor: a farm spot inside the zone when the boundary map has none of its own -
            // "no target" then walks him to it (and along the corridor from outside into the zone)
            if (B != null && inside != null && !B.Extras.Exists(e => e.StartsWith("F ")))
            {
                long sx = 0, sy = 0;
                int cnt = 0;
                for (int i2 = 0; i2 < w * h; i2++)
                    if (inside[i2] && seen[i2] && !thin[i2]) { sx += i2 % w; sy += i2 / w; cnt++; }
                if (cnt > 0)
                {
                    int acx = (int)(sx / cnt), acy = (int)(sy / cnt), bestI = -1;
                    long bd = long.MaxValue;
                    for (int i2 = 0; i2 < w * h; i2++)
                        if (inside[i2] && seen[i2] && !thin[i2])
                        {
                            long dx2 = i2 % w - acx, dy2 = i2 / w - acy, dd = dx2 * dx2 + dy2 * dy2;
                            if (dd < bd) { bd = dd; bestI = i2; }
                        }
                    if (bestI >= 0)
                        sb.Append("F ").Append(x0 + bestI % w * Cell + Cell / 2).Append(' ')
                          .Append(y0 + bestI / w * Cell + Cell / 2).Append(" 0\r\n");
                }
            }
            var text = sb.ToString();
            // the graph cache goes out FIRST: when the script sees the new window its graph is
            // already there and the 0.8-1.5 s interpreted build (a frozen bot) becomes a file load
            try { WriteNavCache("geo_" + tag + ".navgrid", text); }
            catch (Exception e) { Log("navcache: " + e.Message); }
            try { PveServer.WriteSwap(Path.Combine(Paths.NavDir, "geo_" + tag + ".navgrid"), Encoding.ASCII.GetBytes(text)); }
            catch (Exception e) { Log("write: " + e.Message); }
        }

        // ---- the nav graph of a window, built HERE instead of in the script's interpreter ----
        // Mirrors pve_nav.pas NavBuild for a .navgrid (no rails): the same corner nodes, the same
        // links, the same run-margin cells, written as Nav\cache\<grid>.navcache in the script's own
        // cache format - NmLoadCache takes it and skips the build. The numbers below are the
        // script's constants; a mismatch only makes the key differ and the script builds as before
        const int NcFmt = 2, NcRunClear = 72, NcNavClear = 40, NcNodeGap = 64, NcBanR = 40, NcLinkMax = 2500, NcMaxNodes = 600;

        static void WriteNavCache(string gridFile, string text)
        {
            // the kill switch: cfg\navcache.off = the script builds its graphs itself, as before
            if (File.Exists(Path.Combine(Paths.CfgDir, "navcache.off"))) return;
            int x0 = 0, y0 = 0, cell = 0, w = 0, h = 0, cnt = 0, total = 0;
            string ver = "";
            var rows = new List<string>();
            var nx = new List<int>();
            var ny = new List<int>();
            var bx = new List<int>();
            var by = new List<int>();
            int userN = 0;
            foreach (var raw in text.Split('\n'))
            {
                var s = raw.EndsWith("\r") ? raw.Substring(0, raw.Length - 1) : raw;
                if (s.Length < 2) continue;
                var k2 = s.Substring(0, 2);
                if (k2 == "R " || k2 == "G " || k2 == "N " || k2 == "X " || k2 == "W ") { total += s.Length; cnt++; }
                if (k2 == "R ") { rows.Add(s); continue; }
                if (k2 == "W ") return;                       // rails: the script's own build knows them
                var f = s.Split(' ', StringSplitOptions.RemoveEmptyEntries);
                if (f[0] == "G" && f.Length >= 6)
                {
                    x0 = int.Parse(f[1]); y0 = int.Parse(f[2]); cell = int.Parse(f[3]);
                    w = int.Parse(f[4]); h = int.Parse(f[5]);
                }
                else if (f[0] == "V" && f.Length >= 2) ver = f[1];
                else if (f[0] == "N" && f.Length >= 3 && userN < NcMaxNodes)
                {
                    nx.Add(int.Parse(f[1])); ny.Add(int.Parse(f[2])); userN++;
                }
                else if (f[0] == "X" && f.Length >= 3) { bx.Add(int.Parse(f[1])); by.Add(int.Parse(f[2])); }
            }
            if (w <= 0 || h <= 0 || cell <= 0 || ver == "") return;
            int n = w * h;
            var free = new bool[n];
            var view = new bool[n];
            bool hasView = false;
            for (int cy = 0; cy < h && cy < rows.Count; cy++)
            {
                var r = rows[cy];
                int len = Math.Min(w, r.Length - 2);
                for (int cx = 0; cx < len; cx++)
                {
                    char c = r[cx + 2];
                    if (c == '.') { free[cy * w + cx] = true; view[cy * w + cx] = true; }
                    else if (c == ',') { view[cy * w + cx] = true; hasView = true; }
                }
            }
            bool Safe(int cx, int cy) => cx >= 0 && cy >= 0 && cx < w && cy < h && free[cy * w + cx];
            // corner nodes: a free cell whose diagonal neighbour is a wall while both side neighbours
            // are free, stepped off the corner by up to NAV_CLEAR where there is room
            int erode = Math.Max(1, (NcNavClear + cell / 2) / cell);
            for (int cy = 0; cy < h; cy++)
                for (int cx = 0; cx < w; cx++)
                {
                    if (!free[cy * w + cx]) continue;
                    for (int k = 0; k < 4; k++)
                    {
                        int dx = k % 2 == 0 ? 1 : -1, dy = k < 2 ? 1 : -1;
                        if (Safe(cx + dx, cy + dy) || !Safe(cx + dx, cy) || !Safe(cx, cy + dy)) continue;
                        int px = cx, py = cy;
                        for (int j = 1; j <= erode; j++)
                        {
                            if (Safe(cx - dx * j, cy - dy * j) && Safe(cx - dx * j + dx, cy - dy * j) && Safe(cx - dx * j, cy - dy * j + dy))
                            { px = cx - dx * j; py = cy - dy * j; }
                            else break;
                        }
                        int X = x0 + px * cell + cell / 2, Y = y0 + py * cell + cell / 2;
                        bool near = false;
                        for (int i = 0; i < nx.Count && !near; i++)
                            if (Math.Abs(nx[i] - X) <= NcNodeGap && Math.Abs(ny[i] - Y) <= NcNodeGap) near = true;
                        for (int i = 0; i < bx.Count && !near; i++)
                            if (Math.Abs(bx[i] - X) <= NcBanR && Math.Abs(by[i] - Y) <= NcBanR) near = true;
                        if (!near && nx.Count < NcMaxNodes) { nx.Add(X); ny.Add(Y); }
                        break;
                    }
                }
            int N = nx.Count;
            // links: every pair within NAV_LINK_MAX with a free straight line (sampled every half cell,
            // outside the grid = free - NmLineFree(Safe) to the letter)
            bool FreeAt(int X, int Y)
            {
                if (X < x0 || Y < y0) return true;
                int cx = (X - x0) / cell, cy = (Y - y0) / cell;
                if (cx >= w || cy >= h) return true;
                return free[cy * w + cx];
            }
            var links = new List<int>[N];
            for (int i = 0; i < N; i++)
                for (int j = i + 1; j < N; j++)
                {
                    double ddx = nx[j] - nx[i], ddy = ny[j] - ny[i];
                    double L = Math.Sqrt(ddx * ddx + ddy * ddy);
                    if (L > NcLinkMax) continue;
                    int m = cell >= 16 ? (int)(L / (cell * 0.5)) + 1 : (int)(L / 8) + 1;
                    bool ok = true;
                    for (int k = 0; k <= m && ok; k++)
                    {
                        double t = (double)k / m;
                        if (!FreeAt((int)Math.Round(nx[i] + ddx * t), (int)Math.Round(ny[i] + ddy * t))) ok = false;
                    }
                    if (ok) (links[i] ??= new List<int>()).Add(j);
                }
            // the run margin: a cell with every cell of the (2R+1) square free and inside the grid
            int R = (NcRunClear + cell - 1) / cell;
            var sum = new int[(w + 1) * (h + 1)];
            for (int cy = 0; cy < h; cy++)
            {
                int acc = 0;
                for (int cx = 0; cx < w; cx++)
                {
                    if (free[cy * w + cx]) acc++;
                    sum[(cy + 1) * (w + 1) + cx + 1] = sum[cy * (w + 1) + cx + 1] + acc;
                }
            }
            var run = new bool[n];
            int full = (2 * R + 1) * (2 * R + 1);
            for (int cy = R; cy < h - R; cy++)
                for (int cx = R; cx < w - R; cx++)
                {
                    int a = sum[(cy + R + 1) * (w + 1) + cx + R + 1] - sum[(cy - R) * (w + 1) + cx + R + 1]
                          - sum[(cy + R + 1) * (w + 1) + cx - R] + sum[(cy - R) * (w + 1) + cx - R];
                    run[cy * w + cx] = a == full;
                }
            var o = new StringBuilder(n / 4 + N * 40 + 256);
            o.Append("NAVCACHE ").Append(NcFmt).Append(' ').Append(ver).Append(' ').Append(cnt).Append('.').Append(total)
             .Append(' ').Append(NcRunClear).Append(' ').Append(x0).Append(' ').Append(y0).Append(' ').Append(cell)
             .Append(' ').Append(w).Append(' ').Append(h).Append(' ').Append(userN).Append(' ').Append(bx.Count).Append("\r\n");
            for (int i = 0; i < N; i++)
                o.Append("N ").Append(nx[i]).Append(' ').Append(ny[i]).Append(" -1 0\r\n");
            for (int i = 0; i < N; i++)
            {
                if (links[i] == null) continue;
                o.Append('L').Append(i.ToString("D5"));
                foreach (int j in links[i]) o.Append(j.ToString("D5"));
                o.Append("\r\n");
            }
            void Runs(char kind, Func<int, bool> on)
            {
                for (int cy = 0; cy < h; cy++)
                {
                    int a = -1;
                    bool any = false;
                    for (int cx = 0; cx <= w; cx++)
                    {
                        bool fr = cx < w && on(cy * w + cx);
                        if (fr && a < 0) a = cx;
                        else if (!fr && a >= 0)
                        {
                            if (!any) { o.Append(kind).Append(cy.ToString("D5")); any = true; }
                            o.Append(a.ToString("D5")).Append((cx - 1).ToString("D5"));
                            a = -1;
                        }
                    }
                    if (any) o.Append("\r\n");
                }
            }
            Runs('F', i => free[i]);
            Runs('R', i => run[i]);
            if (hasView) Runs('V', i => view[i] && !free[i]);
            o.Append("END\r\n");
            var dir = Path.Combine(Paths.NavDir, "cache");
            Directory.CreateDirectory(dir);
            PveServer.WriteSwap(Path.Combine(dir, gridFile + ".navcache"), Encoding.ASCII.GetBytes(o.ToString()));
        }

        /// <summary>A stale agent.cmd is a replay bomb: a re-initialized window agent that lost its
        /// baseline would run the old command again and kill a travelling script. The seq is unix ms -
        /// anything older than a minute is swept.</summary>
        static void SweepStaleCmd()
        {
            var cp = Path.Combine(Paths.PveDir, "agent.cmd");
            try
            {
                if (!File.Exists(cp)) return;
                string first;
                using (var sr = new StreamReader(cp)) first = sr.ReadLine() ?? "";
                var p = first.IndexOf('|');
                if (p > 0 && long.TryParse(first.Substring(0, p), out var seqMs)
                    && DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() - seqMs > 60000)
                    File.Delete(cp);
            }
            catch (Exception e) when (e is IOException || e is UnauthorizedAccessException || e is FormatException) { }
        }

        /// <summary>The layer of the cell nearest to refZ within maxD, with its NSWE. False = none there.</summary>
        static bool Best(int wx, int wy, int refZ, int maxD, out int height, out int nswe)
        {
            height = 0;
            nswe = 0;
            int gx = (wx - WorldX0) / Cell, gy = (wy - WorldY0) / Cell;
            int key = (gx >> 11) * 100 + (gy >> 11);
            if (!Data.TryGetValue(key, out var d))
            {
                LoadRegion(key, gx >> 11, gy >> 11);
                d = Data[key];
            }
            if (d == null) return false;
            var off = Offs[key];
            int lx = gx & 2047, ly = gy & 2047;
            int bidx = ((lx >> 3) << 8) | (ly >> 3);
            int cidx = ((lx & 7) << 3) | (ly & 7);
            int pos = off[bidx];
            int type = BitConverter.ToUInt16(d, pos);
            pos += 2;
            int bestD = int.MaxValue, bestN = -1, bestH = 0;
            if (type == 0)
            {
                // flat: two heights (high, low), the walkable surface is the higher one; open ground
                int hh = Math.Max((int)BitConverter.ToInt16(d, pos), BitConverter.ToInt16(d, pos + 2));
                if (Math.Abs(hh - refZ) > maxD) return false;
                height = hh;
                nswe = 15;
                return true;
            }
            if (type == 0x0040)
            {
                Layer(BitConverter.ToUInt16(d, pos + cidx * 2), refZ, maxD, ref bestD, ref bestN, ref bestH);
            }
            else
                for (int c = 0; c < 64; c++)
                {
                    int n = BitConverter.ToUInt16(d, pos);
                    pos += 2;
                    if (c == cidx)
                    {
                        for (int k = 0; k < n; k++)
                            Layer(BitConverter.ToUInt16(d, pos + k * 2), refZ, maxD, ref bestD, ref bestN, ref bestH);
                        break;
                    }
                    pos += n * 2;
                }
            if (bestN < 0) return false;
            height = bestH;
            nswe = bestN;
            return true;
        }

        static void Layer(int v, int refZ, int maxD, ref int bestD, ref int bestN, ref int bestH)
        {
            int hh = v & 0xFFF0;
            if (hh >= 0x8000) hh -= 0x10000;
            hh >>= 1;
            int dd = Math.Abs(hh - refZ);
            if (dd <= maxD && dd < bestD)
            {
                bestD = dd;
                bestN = v & 15;
                bestH = hh;
            }
        }

        static void LoadRegion(int key, int rx, int ry)
        {
            byte[]? d = null;
            var p = Path.Combine(GeoDir, (rx + 11) + "_" + (ry + 10) + "_conv.dat");
            try { if (File.Exists(p)) d = File.ReadAllBytes(p); }
            catch (IOException) { }
            int[] off = Array.Empty<int>();
            if (d != null)
            {
                off = new int[65536];
                int pos = 18;
                try
                {
                    for (int b = 0; b < 65536; b++)
                    {
                        off[b] = pos;
                        int type = BitConverter.ToUInt16(d, pos);
                        pos += 2;
                        if (type == 0) pos += 4;
                        else if (type == 0x0040) pos += 128;
                        else
                            for (int c = 0; c < 64; c++)
                            {
                                pos += 2 + BitConverter.ToUInt16(d, pos) * 2;
                            }
                    }
                }
                catch (ArgumentOutOfRangeException)
                {
                    Log("bad region file " + p);
                    d = null;
                    off = Array.Empty<int>();
                }
            }
            Data[key] = d;
            Offs[key] = off;
            Lru.AddLast(key);
            while (Lru.Count > 8)
            {
                var k = Lru.First!.Value;
                Lru.RemoveFirst();
                if (k != key) { Data.Remove(k); Offs.Remove(k); }
            }
        }

        /// <summary>The editor's geo preview: the same reachability window (no boundary, no anchor),
        /// returned as navgrid text - the page lights it up inside the drawn farm area.</summary>
        /// <summary>All layer heights of a cell (for the auto floor pick of the preview).</summary>
        static void AllHeights(int wx, int wy, List<int> outH)
        {
            // the full column: Best() with a huge tolerance walks the same data but returns one layer,
            // so the block is decoded here once more, collecting every layer
            int gx = (wx - WorldX0) / Cell, gy = (wy - WorldY0) / Cell;
            int key = (gx >> 11) * 100 + (gy >> 11);
            if (!Data.TryGetValue(key, out var d)) { LoadRegion(key, gx >> 11, gy >> 11); d = Data[key]; }
            if (d == null) return;
            var off = Offs[key];
            int lx = gx & 2047, ly = gy & 2047;
            int pos = off[((lx >> 3) << 8) | (ly >> 3)];
            int cidx = ((lx & 7) << 3) | (ly & 7);
            int type = BitConverter.ToUInt16(d, pos);
            pos += 2;
            void Add(int v)
            {
                int hh = v & 0xFFF0;
                if (hh >= 0x8000) hh -= 0x10000;
                outH.Add(hh >> 1);
            }
            if (type == 0) { outH.Add(Math.Max((int)BitConverter.ToInt16(d, pos), BitConverter.ToInt16(d, pos + 2))); return; }
            if (type == 0x0040) { Add(BitConverter.ToUInt16(d, pos + cidx * 2)); return; }
            for (int c = 0; c < 64; c++)
            {
                int n = BitConverter.ToUInt16(d, pos);
                pos += 2;
                if (c == cidx)
                {
                    for (int k = 0; k < n; k++) Add(BitConverter.ToUInt16(d, pos + k * 2));
                    return;
                }
                pos += n * 2;
            }
        }

        /// <summary>No z given (the character is far away): the floor most of the centre cells share.</summary>
        static int ResolveZ(int x, int y)
        {
            var hs = new List<int>();
            for (int dy = -2; dy <= 2; dy++)
                for (int dx = -2; dx <= 2; dx++)
                    AllHeights(x + dx * Cell, y + dy * Cell, hs);
            if (hs.Count == 0) return 0;
            int best = hs[0], bestN = -1;
            foreach (var h in hs)
            {
                int n = 0;
                foreach (var h2 in hs) if (Math.Abs(h - h2) <= 64) n++;
                if (n > bestN) { bestN = n; best = h; }
            }
            return best;
        }

        public static string Preview(int x, int y, int z, int half, int slope)
        {
            lock (Gate)
            {
                if (z == int.MinValue) z = ResolveZ(x, y);
                if (half < 1000) half = 1000;
                if (half > 8000) half = 8000;
                if (slope < 16) slope = 16;
                if (slope > 64) slope = 64;
                int x0 = WorldX0 + (x - half - WorldX0) / Cell * Cell;
                int y0 = WorldY0 + (y - half - WorldY0) / Cell * Cell;
                int w = half * 2 / Cell, h = half * 2 / Cell;
                var hgt = new int[w * h];
                var seen = new bool[w * h];
                var queue = new int[w * h];
                var nsw = new byte[w * h];
                int qh = 0, qt = 0;
                int scx = Math.Min(w - 1, Math.Max(0, (x - x0) / Cell));
                int scy = Math.Min(h - 1, Math.Max(0, (y - y0) / Cell));
                for (int r = 0; r < 4 && qt == 0; r++)
                    for (int dy = -r; dy <= r && qt == 0; dy++)
                        for (int dx = -r; dx <= r && qt == 0; dx++)
                        {
                            int cx = scx + dx, cy = scy + dy;
                            if (cx < 0 || cy < 0 || cx >= w || cy >= h) continue;
                            if (Best(x0 + cx * Cell + Cell / 2, y0 + cy * Cell + Cell / 2, z, 250, out var sh, out var sn) && sn != 0)
                            {
                                int i = cy * w + cx;
                                seen[i] = true;
                                hgt[i] = sh;
                                nsw[i] = (byte)sn;
                                queue[qt++] = i;
                            }
                        }
                while (qh < qt)
                {
                    int i = queue[qh++];
                    int cy = i / w, cx = i - cy * w, ch = hgt[i], cn = nsw[i];
                    for (int d = 0; d < 4; d++)
                    {
                        if ((cn & (d == 0 ? 1 : d == 1 ? 2 : d == 2 ? 4 : 8)) == 0) continue;
                        int nx = cx + (d == 0 ? 1 : d == 1 ? -1 : 0), ny = cy + (d == 2 ? 1 : d == 3 ? -1 : 0);
                        if (nx < 0 || ny < 0 || nx >= w || ny >= h) continue;
                        int j = ny * w + nx;
                        if (seen[j]) continue;
                        if (Best(x0 + nx * Cell + Cell / 2, y0 + ny * Cell + Cell / 2, ch, slope, out var nh, out var nn) && nn != 0)
                        {
                            seen[j] = true;
                            hgt[j] = nh;
                            nsw[j] = (byte)nn;
                            queue[qt++] = j;
                        }
                    }
                }
                var sb = new StringBuilder(w * h + h * 4 + 100);
                sb.Append("G ").Append(x0).Append(' ').Append(y0).Append(' ').Append(Cell).Append(' ')
                  .Append(w).Append(' ').Append(h).Append(' ').Append(z).Append("\r\nV preview\r\n");
                var row = new char[w + 2];
                row[0] = 'R';
                row[1] = ' ';
                for (int cy = 0; cy < h; cy++)
                {
                    int wy = y0 + cy * Cell + Cell / 2;
                    for (int cx = 0; cx < w; cx++)
                    {
                        int i = cy * w + cx;
                        if (seen[i]) { row[cx + 2] = '.'; continue; }
                        row[cx + 2] = Best(x0 + cx * Cell + Cell / 2, wy, z - 475, 725, out var hh, out _) && hh <= z + 250 ? ',' : '#';
                    }
                    sb.Append(row).Append("\r\n");
                }
                return sb.ToString();
            }
        }

        internal static void Log(string s)
        {
            try
            {
                File.AppendAllText(Path.Combine(Paths.LogsDir, "pve_panel.log"),
                    DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss ") + "[Geo] " + s + Environment.NewLine);
            }
            catch (IOException) { }
        }
    }
}
