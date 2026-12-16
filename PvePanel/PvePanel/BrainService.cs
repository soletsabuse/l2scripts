using System;
using System.Diagnostics;
using System.IO;
using System.Text;
using System.Text.Json;

namespace PvePanel
{
    /// <summary>The brain (mcp\pve_brain.py): the AI that answers the people who write to our
    /// characters. The panel starts it, starts it again when it falls, and stops it on exit. Its key
    /// lives in cfg\brain.json (never committed), its status in Logs\brain.status.json.</summary>
    static class BrainService
    {
        static Process? _p;
        static long _nextTry;
        static string _why = "";
        static readonly object Gate = new object();

        static string Script => Path.Combine(Paths.PveDir, "mcp", "pve_brain.py");
        static string CfgFile => Path.Combine(Paths.CfgDir, "brain.json");
        static string StatusFile => Path.Combine(Paths.LogsDir, "brain.status.json");

        /// <summary>Called from the service loop: keeps the brain alive (a look every 5 s).</summary>
        public static void Tick()
        {
            long now = Environment.TickCount64;
            if (now < _nextTry) return;
            _nextTry = now + 5000;
            lock (Gate)
            {
                if (_p != null && !_p.HasExited) return;
                _p?.Dispose();
                _p = null;
                if (File.Exists(Path.Combine(Paths.CfgDir, "brain.off"))) { _why = "switched off (cfg\\brain.off)"; return; }
                if (!File.Exists(Script)) { _why = "mcp\\pve_brain.py is missing"; return; }
                try
                {
                    var si = new ProcessStartInfo("python", "-u \"" + Script + "\"")
                    {
                        UseShellExecute = false, CreateNoWindow = true, WorkingDirectory = Paths.PveDir,
                    };
                    _p = Process.Start(si);
                    _why = "";
                }
                catch (Exception e)
                {
                    _why = "python did not start: " + e.Message;
                    _nextTry = now + 60000;
                }
            }
        }

        public static void Stop()
        {
            lock (Gate)
            {
                try { if (_p != null && !_p.HasExited) _p.Kill(); } catch (Exception) { }
                _p?.Dispose();
                _p = null;
            }
        }

        static string Masked(string key) => key.Length < 12 ? (key == "" ? "" : "…") : key.Substring(0, 7) + "…" + key.Substring(key.Length - 4);

        static string Key()
        {
            try
            {
                if (!File.Exists(CfgFile)) return "";
                using var d = JsonDocument.Parse(File.ReadAllText(CfgFile));
                return d.RootElement.TryGetProperty("api_key", out var k) ? (k.GetString() ?? "") : "";
            }
            catch (Exception) { return ""; }
        }

        /// <summary>{running, via: api|cli|keywords, model, key (masked), last, why}.</summary>
        public static string StatusJson()
        {
            bool running = false;
            string via = "", model = "", last = "";
            try
            {
                if (File.Exists(StatusFile))
                {
                    using var d = JsonDocument.Parse(File.ReadAllText(StatusFile));
                    var r = d.RootElement;
                    long at = r.TryGetProperty("at", out var a) ? a.GetInt64() : 0;
                    running = DateTimeOffset.UtcNow.ToUnixTimeSeconds() - at < 20;
                    via = r.TryGetProperty("via", out var v) ? (v.GetString() ?? "") : "";
                    model = r.TryGetProperty("model", out var m) ? (m.GetString() ?? "") : "";
                    last = r.TryGetProperty("last", out var l) ? (l.GetString() ?? "") : "";
                }
            }
            catch (Exception) { }
            return "{\"running\":" + (running ? "true" : "false") + ",\"via\":" + JsonSerializer.Serialize(via) +
                   ",\"model\":" + JsonSerializer.Serialize(model) + ",\"key\":" + JsonSerializer.Serialize(Masked(Key())) +
                   ",\"last\":" + JsonSerializer.Serialize(last) + ",\"why\":" + JsonSerializer.Serialize(running ? "" : _why) + "}";
        }

        /// <summary>The body {"api_key": "..."} ("" removes the key); the other settings of the file stay.</summary>
        public static string Save(string body)
        {
            string key;
            try
            {
                using var d = JsonDocument.Parse(body);
                key = d.RootElement.TryGetProperty("api_key", out var k) ? (k.GetString() ?? "").Trim() : "";
            }
            catch (Exception) { return "bad json"; }
            if (key != "" && (key.Length < 20 || key.Length > 300 || key.Contains(' ') || key.Contains('"') || key.Contains('\\'))) return "this does not look like an API key";
            var keep = new StringBuilder();
            try
            {
                if (File.Exists(CfgFile))
                {
                    using var d = JsonDocument.Parse(File.ReadAllText(CfgFile));
                    foreach (var p in d.RootElement.EnumerateObject())
                        if (p.Name != "api_key") keep.Append(",\r\n  ").Append(JsonSerializer.Serialize(p.Name)).Append(": ").Append(p.Value.GetRawText());
                }
            }
            catch (Exception) { }
            try { File.WriteAllText(CfgFile, "{\r\n  \"api_key\": " + JsonSerializer.Serialize(key) + keep + "\r\n}\r\n"); }
            catch (Exception e) when (e is IOException || e is UnauthorizedAccessException) { return "not written: " + e.Message; }
            return "";
        }
    }
}
