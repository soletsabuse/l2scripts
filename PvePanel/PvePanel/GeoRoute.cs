using System;
using System.Collections.Generic;
using System.IO;
using System.Text;

namespace PvePanel
{
    /// <summary>Routes over the geodata LAYERS: one whole path from the character to a goal, floors
    /// included. A window is flat (one height per cell), so a staircase that winds over its own floor
    /// never fits into it and a long leg is stitched from windows. Here a node is a cell AND its
    /// layer: the walk enters a neighbour cell on the layer within the step limit of the surface it
    /// stands on - exactly how the window walks, only "been here" is kept per layer.
    ///
    /// pve.txt writes cfg\route_&lt;tag&gt;.req ("seq|tag|x|y|z|tx|ty|tz|slope", tz = 0: any floor) and
    /// reads cfg\route_&lt;tag&gt;.rte: "seq|ok|n|reached|ms" + n lines "x y z" - short straight legs,
    /// pulled off the walls, to be clicked one after another.</summary>
    static partial class GeoService
    {
        const int RtLegCells = 30;        // a leg at most ~480 units: the server paths a click only that far
        const int RtMaxNodes = 3500000;   // the walk gives up past this (a runaway box)
        static readonly Dictionary<string, string> RouteDone = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);

        static void ScanRoutes()
        {
            string[] reqs;
            try { reqs = Directory.GetFiles(Paths.CfgDir, "route_*.req"); }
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
                var p = line.Split('|');
                if (p.Length < 8 || !TagRe.IsMatch(p[1])) continue;
                if (RouteDone.TryGetValue(p[1], out var old) && old == p[0]) continue;
                var v = new int[6];
                bool ok = true;
                for (int i = 0; i < 6; i++) ok &= int.TryParse(p[2 + i], out v[i]);
                if (!ok) continue;
                RouteDone[p[1]] = p[0];
                int slope = 40;
                if (p.Length > 8 && int.TryParse(p[8], out var s8)) slope = Math.Min(64, Math.Max(16, s8));
                string txt;
                try { txt = Route(p[0], v[0], v[1], v[2], v[3], v[4], v[5] == 0 ? int.MinValue : v[5], slope); }
                catch (Exception e) { Log("route: " + e); txt = p[0] + "|0|0|0|0\r\n"; }
                try { PveServer.WriteSwap(Path.Combine(Paths.CfgDir, "route_" + p[1] + ".rte"), Encoding.ASCII.GetBytes(txt)); }
                catch (Exception e) { Log("route write: " + e.Message); }
            }
        }

        /// <summary>The route as the answer text. tz = int.MinValue: the goal's floor is not known -
        /// the floor reached first wins.</summary>
        public static string Route(string seq, int x, int y, int z, int tx, int ty, int tz, int slope)
        {
            lock (Gate)
            {
                var t0 = Environment.TickCount64;
                double len = Math.Sqrt((double)(tx - x) * (tx - x) + (double)(ty - y) * (ty - y));
                List<int[]>? pts = null;
                bool reached = false;
                int nodes = 0;
                // a slim capsule round the straight line first; a detour (a wall, a lake) gets a fat one,
                // then the game's own step limit - stairs are steeper than the flat-path slope
                foreach (var (margin, sl) in new[] { (2500, slope), (6500, slope), (6500, 64), (14000, 64), (26000, 64) })
                {
                    pts = RouteIn(x, y, z, tx, ty, tz, sl, margin, out reached, out nodes);
                    if (reached) break;
                }
                var sb = new StringBuilder();
                int n = pts?.Count ?? 0;
                sb.Append(seq).Append('|').Append(pts != null ? 1 : 0).Append('|').Append(n).Append('|').Append(reached ? 1 : 0)
                  .Append('|').Append(Environment.TickCount64 - t0).Append("\r\n");
                if (pts != null)
                    foreach (var q in pts) sb.Append(q[0]).Append(' ').Append(q[1]).Append(' ').Append(q[2]).Append("\r\n");
                Log("route " + seq + ": " + (int)len + " u, " + n + " points, reached " + reached + ", " + nodes + " nodes, " +
                    (Environment.TickCount64 - t0) + " ms");
                return sb.ToString();
            }
        }

        static List<int[]>? RouteIn(int x, int y, int z, int tx, int ty, int tz, int stepUp, int margin, out bool reached, out int nodeCount)
        {
            reached = false;
            nodeCount = 0;
            // the box: both ends + the margin, cell-aligned to the world grid
            int bx0 = WorldX0 + (Math.Min(x, tx) - margin - WorldX0) / Cell * Cell;
            int by0 = WorldY0 + (Math.Min(y, ty) - margin - WorldY0) / Cell * Cell;
            int w = (Math.Max(x, tx) + margin - bx0) / Cell + 1, h = (Math.Max(y, ty) + margin - by0) / Cell + 1;
            if ((long)w * h > 40000000) return null;
            double sx = x, sy = y, ex = tx, ey = ty, sdx = ex - sx, sdy = ey - sy, sl2 = sdx * sdx + sdy * sdy;
            double m2 = (double)margin * margin;
            bool InCapsule(int cx, int cy)
            {
                double px = bx0 + cx * Cell + Cell / 2, py = by0 + cy * Cell + Cell / 2;
                double t = sl2 > 0 ? ((px - sx) * sdx + (py - sy) * sdy) / sl2 : 0;
                t = t < 0 ? 0 : t > 1 ? 1 : t;
                double qx = sx + sdx * t - px, qy = sy + sdy * t - py;
                return qx * qx + qy * qy <= m2;
            }
            var index = new Dictionary<long, int>(1 << 16);
            var nCell = new List<int>(1 << 16);
            var nH = new List<int>(1 << 16);
            var nN = new List<byte>(1 << 16);
            var nb = new List<int>(1 << 18);           // 4 neighbours per node (-1 = no step that way)
            int Add(int cell, int hh, int nn)
            {
                long key = ((long)cell << 16) | (uint)((hh >> 3) & 0xFFFF);
                if (index.TryGetValue(key, out var id)) return id;
                id = nCell.Count;
                index[key] = id;
                nCell.Add(cell); nH.Add(hh); nN.Add((byte)nn);
                nb.Add(-1); nb.Add(-1); nb.Add(-1); nb.Add(-1);
                return id;
            }
            // the start: the layer under the character (a few cells round him if his own is bare)
            int scx = (x - bx0) / Cell, scy = (y - by0) / Cell, start = -1;
            for (int r = 0; r < 4 && start < 0; r++)
                for (int dy = -r; dy <= r && start < 0; dy++)
                    for (int dx = -r; dx <= r && start < 0; dx++)
                    {
                        int cx = scx + dx, cy = scy + dy;
                        if (cx < 0 || cy < 0 || cx >= w || cy >= h) continue;
                        if (Best(bx0 + cx * Cell + Cell / 2, by0 + cy * Cell + Cell / 2, z, 250, out var sh, out var sn) && sn != 0)
                            start = Add(cy * w + cx, sh, sn);
                    }
            if (start < 0) return null;
            // the walk: every node's four steps, a new node per (cell, layer) met
            for (int i = 0; i < nCell.Count && nCell.Count < RtMaxNodes; i++)
            {
                int cell = nCell[i], cy = cell / w, cx = cell - cy * w, ch = nH[i], cn = nN[i];
                for (int d = 0; d < 4; d++)
                {
                    if ((cn & (d == 0 ? 1 : d == 1 ? 2 : d == 2 ? 4 : 8)) == 0) continue;
                    int nx = cx + (d == 0 ? 1 : d == 1 ? -1 : 0), ny = cy + (d == 2 ? 1 : d == 3 ? -1 : 0);
                    if (nx < 0 || ny < 0 || nx >= w || ny >= h || !InCapsule(nx, ny)) continue;
                    if (Best(bx0 + nx * Cell + Cell / 2, by0 + ny * Cell + Cell / 2, ch, stepUp, out var nh, out var nn) && nn != 0)
                        nb[i * 4 + d] = Add(ny * w + nx, nh, nn);
                }
            }
            int N = nCell.Count;
            nodeCount = N;
            // how far each node is from a wall (a missing step), capped at 6 - the path pays for
            // hugging walls and rounds the corners wide where there is room
            var clr = new byte[N];
            var cq = new int[N];
            int cqt = 0;
            for (int i = 0; i < N; i++)
                if (nb[i * 4] < 0 || nb[i * 4 + 1] < 0 || nb[i * 4 + 2] < 0 || nb[i * 4 + 3] < 0) { clr[i] = 1; cq[cqt++] = i; }
            for (int q = 0; q < cqt; q++)
            {
                int i = cq[q];
                if (clr[i] >= 6) continue;
                for (int d = 0; d < 4; d++)
                {
                    int j = nb[i * 4 + d];
                    if (j >= 0 && clr[j] == 0) { clr[j] = (byte)(clr[i] + 1); cq[cqt++] = j; }
                }
            }
            // A* to the goal cell (its floor when known), the cheapest floor first when not
            int gcx = (tx - bx0) / Cell, gcy = (ty - by0) / Cell;
            var dist = new int[N];
            var par = new int[N];
            for (int i = 0; i < N; i++) { dist[i] = int.MaxValue; par[i] = -1; }
            var pq = new PriorityQueue<int, int>();
            dist[start] = 0;
            pq.Enqueue(start, (Math.Abs(nCell[start] % w - gcx) + Math.Abs(nCell[start] / w - gcy)) * 10);
            int goal = -1, bestNear = start;
            long bestNearD = long.MaxValue;
            while (pq.TryDequeue(out int i, out int pri))
            {
                int cell = nCell[i], cy = cell / w, cx = cell - cy * w;
                int hx = Math.Abs(cx - gcx), hy = Math.Abs(cy - gcy);
                if (pri - (hx + hy) * 10 != dist[i]) continue;        // a stale entry
                int dz = tz == int.MinValue ? 0 : Math.Abs(nH[i] - tz);
                long nd2 = (long)(hx + hy) * Cell + dz * 4L;
                if (nd2 < bestNearD) { bestNearD = nd2; bestNear = i; }
                if (hx <= 2 && hy <= 2 && dz <= 200) { goal = i; break; }
                for (int d = 0; d < 4; d++)
                {
                    int j = nb[i * 4 + d];
                    if (j < 0) continue;
                    int c = clr[j];
                    int nd = dist[i] + 10 + (c == 1 ? 120 : c == 2 ? 70 : c == 3 ? 40 : c == 4 ? 20 : c == 5 ? 9 : c == 6 ? 3 : 0);
                    if (nd < dist[j])
                    {
                        dist[j] = nd;
                        par[j] = i;
                        int jc = nCell[j], jy = jc / w, jx = jc - jy * w;
                        pq.Enqueue(j, nd + (Math.Abs(jx - gcx) + Math.Abs(jy - gcy)) * 10);
                    }
                }
            }
            reached = goal >= 0;
            int end = reached ? goal : bestNear;
            if (end == start) return reached ? new List<int[]>() : null;
            var path = new List<int>();
            for (int c2 = end; c2 >= 0; c2 = par[c2]) path.Add(c2);
            path.Reverse();
            // string-pulling, floors aware: a straight leg is fine when every cell under it has a layer
            // that continues the surface (no jump between floors) and keeps off the walls
            int NodeAt(int cell, int nearH)
            {
                int best = -1, bd = int.MaxValue;
                // the layers of a cell differ by >= a storey: probing the few plausible keys is enough
                for (int dh = -96; dh <= 96; dh += 8)
                {
                    long key = ((long)cell << 16) | (uint)(((nearH + dh) >> 3) & 0xFFFF);
                    if (index.TryGetValue(key, out var id) && Math.Abs(dh) < bd) { bd = Math.Abs(dh); best = id; }
                }
                return best;
            }
            bool LegOk(int a, int b, int minClr)
            {
                int ac = nCell[a], ay = ac / w, ax = ac - ay * w, bc = nCell[b], bY = bc / w, bX = bc - bY * w;
                double dx = bX - ax, dy = bY - ay, ln = Math.Sqrt(dx * dx + dy * dy);
                if (ln > RtLegCells) return false;
                int steps = (int)(ln * 2) + 1, curH = nH[a];
                for (int s = 1; s <= steps; s++)
                {
                    int px = (int)Math.Round(ax + dx * s / steps), py = (int)Math.Round(ay + dy * s / steps);
                    int id = NodeAt(py * w + px, curH);
                    if (id < 0) return false;
                    if (clr[id] != 0 && clr[id] < minClr) return false;
                    curH = nH[id];
                }
                return Math.Abs(curH - nH[b]) <= 64;
            }
            var pts = new List<int[]>();
            int anchor = 0;
            while (anchor < path.Count - 1)
            {
                int reach = -1;
                int far = Math.Min(path.Count - 1, anchor + RtLegCells * 2);
                // off the walls where there is room (4 cells), closer in a tunnel (2), along the wall
                // itself in a crack (1) - a cave is long: a leg must not shrink to a step for lack of air
                foreach (int mc in new[] { 4, 2, 1 })
                {
                    for (int k = far; k > anchor; k--)
                        if (LegOk(path[anchor], path[k], mc)) { reach = k; break; }
                    if (reach >= 0) break;
                }
                if (reach < 0) reach = Math.Min(anchor + 6, path.Count - 1);   // a narrow pass / stairs: short hops along the path
                int id = path[reach], c3 = nCell[id];
                pts.Add(new[] { bx0 + c3 % w * Cell + Cell / 2, by0 + c3 / w * Cell + Cell / 2, nH[id] });
                anchor = reach;
            }
            return pts;
        }
    }
}
