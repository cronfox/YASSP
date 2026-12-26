// SHIORI-EXE for windows_media.ps1. Never persist request bodies or media values.
using System;
using System.IO;
using System.Text;
using System.Collections.Generic;

static class MediaPeer
{
    const string Empty = "SHIORI/3.0 204 No Content\r\nCharset: UTF-8\r\n\r\n";
    const string Script = "SHIORI/3.0 200 OK\r\nCharset: UTF-8\r\nValue: ";
    static int step;

    static void Check(bool valid, string what)
    {
        if (!valid) throw new InvalidDataException(what);
    }

    static string Request(string request)
    {
        var lines = request.Split(new[] { "\r\n" }, StringSplitOptions.RemoveEmptyEntries);
        var fields = new Dictionary<string, string>();
        for (int i = 1; i < lines.Length; i++) {
            int colon = lines[i].IndexOf(':');
            fields.Add(lines[i].Substring(0, colon), lines[i].Substring(colon + 1).TrimStart(' '));
        }
        string id = fields["ID"];
        if (id == "OnSecondChange" && File.Exists("stop")) return Script + "\\-\r\n\r\n";
        Check(id != "OnVideoPlayEx", "Music misclassified as video");
        if (id != "OnMusicPlayEx" && id != "OnMusicPlay") return Empty;

        // A: Ex declined -> fallback. B: Ex handled -> no fallback or duplicates.
        Check(step < 3 && id == (step == 1 ? "OnMusicPlay" : "OnMusicPlayEx"), "Unexpected media event order or duplicate");
        Check(lines[0] == "GET SHIORI/3.0" && fields["SecurityLevel"] == "external", "Expected external GET");
        string title = Environment.GetEnvironmentVariable("YASSP_MEDIA_TOKEN") + (step == 2 ? " B" : " A");
        Check(fields["Reference0"] == title && fields["Reference1"] == "Fixture \u96ea", "Wrong title or artist");
        var extra = new HashSet<string>();
        foreach (var entry in fields) {
            if (entry.Key.StartsWith("Reference", StringComparison.Ordinal) && entry.Key != "Reference0" && entry.Key != "Reference1")
                extra.Add(entry.Value);
        }
        if (step == 1) {
            Check(extra.Count == 0, "Fallback leaked extended references");
            File.WriteAllText("fallback", "");
        } else {
            Check(fields["BaseID"] == "OnMusicPlay", "Missing Ex base ID");
            Check(extra.Contains("album\u0001Fixture album"), "Missing album");
            Check(extra.Contains("source\u0001" + Environment.GetEnvironmentVariable("YASSP_MEDIA_SOURCE")), "Wrong source");
        }
        if (++step != 3) return Empty;
        File.WriteAllText("handled", "");
        return Script + "\\e\r\n\r\n";
    }

    static int Main()
    {
        try {
            var input = new BinaryReader(Console.OpenStandardInput());
            var output = Console.OpenStandardOutput();
            for (;;) {
                var header = new StringBuilder();
                byte b;
                while ((b = input.ReadByte()) != '\r') header.Append((char)b);
                Check(input.ReadByte() == '\n', "Bad frame header");
                var parts = header.ToString().Split(':');
                int size = int.Parse(parts[1]);
                var body = input.ReadBytes(size);
                Check(body.Length == size, "Truncated frame");
                string verb = parts[0];
                Check(verb == "load" || verb == "request" || verb == "unload", "Unknown frame");
                string reply = verb == "request" ? Request(Encoding.UTF8.GetString(body)) : "1\r\n\r\n";
                var frame = Encoding.ASCII.GetBytes(verb + ":" + reply.Length + "\r\n" + reply);
                output.Write(frame, 0, frame.Length);
                output.Flush();
                if (verb == "unload") {
                    Check(step == 3, "Incomplete media sequence");
                    File.WriteAllText("unloaded", "");
                    return 0;
                }
            }
        } catch (Exception e) {
            File.WriteAllText("failed", e is InvalidDataException ? e.Message : e.GetType().Name);
            return 1;
        }
    }
}
