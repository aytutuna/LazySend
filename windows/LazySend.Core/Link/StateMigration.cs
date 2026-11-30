using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace LazySend.Core;

/// <summary>
/// Takes the state an earlier development build kept in C# files into the Rust core's folder (<see cref="SendPaths.RustDirectory"/>).
/// Both name their fields alike; the C# files hold times as ISO text and the Rust ones as milliseconds. The devices, history,
/// outbox and unfinished receives are copied whole and the gallery ids as a union. hosts.json, pending.json and guest-index are the
/// same for the Rust core and are not touched, and the C# files are left where they are. It runs once: <c>migrated.txt</c> in the
/// Rust folder is written last, so a run that stopped half way starts again, and a run after that does nothing. State that an earlier
/// build already kept in the Rust folder (its old <c>link-mode.txt</c> says "rust") is the current one and is not overwritten.
/// Known limit: going back to an older development build that runs the C# core uses the C# files, which stopped changing here, and a
/// later build of this one does not take them over again, because the marker says it was done.
/// </summary>
public static class StateMigration
{
    private const string Done = "migrated.txt";
    private const string OldModeFile = "link-mode.txt";

    private static readonly string[] DeviceTimes = ["paired", "lastSeen"];
    private static readonly string[] HistoryTimes = ["received"];
    private static readonly string[] OutboxTimes = ["queued", "taken"];
    private static readonly string[] IncomingTimes = ["modified", "started", "finished"];

    public static void ToRust(SendPaths paths)
    {
        string rust = paths.RustDirectory;
        string marker = Path.Combine(rust, Done);
        if (File.Exists(marker)) return;
        Directory.CreateDirectory(rust);
        string oldMode = Path.Combine(paths.State, OldModeFile);
        bool rustRanLast = File.Exists(oldMode) && File.ReadAllText(oldMode).Trim() == "rust";
        if (!rustRanLast)
        {
            Convert(paths.DevicesFile, Path.Combine(rust, "devices.json"), "devices", DeviceTimes);
            Convert(paths.HistoryFile, Path.Combine(rust, "history.json"), "items", HistoryTimes);
            Convert(paths.OutboxFile, Path.Combine(rust, "outbox.json"), "items", OutboxTimes);
            ConvertEach(paths.IncomingDirectory, Path.Combine(rust, "incoming"), IncomingTimes);
            Merge(paths.IndexDirectory, Path.Combine(rust, "index"));
        }
        // Every file above is on the disk before the marker says so. NTFS keeps a rename in its journal, so no folder needs flushing.
        WriteFlushed(marker, "1"u8.ToArray());
        if (File.Exists(oldMode)) File.Delete(oldMode);
    }

    private static void Convert(string from, string to, string list, string[] fields)
    {
        if (Read(from) is not { } root) return;
        foreach (var item in root[list]?.AsArray().OfType<JsonObject>() ?? []) Change(item, fields);
        Write(to, root);
    }

    /// <summary>Each *.json in <paramref name="from"/> (a file of one object) into <paramref name="to"/>, which is emptied of such files first.</summary>
    private static void ConvertEach(string from, string to, string[] fields)
    {
        Directory.CreateDirectory(to);
        foreach (string old in Directory.EnumerateFiles(to, "*.json")) File.Delete(old);
        if (!Directory.Exists(from)) return;
        foreach (string file in Directory.EnumerateFiles(from, "*.json"))
        {
            if (Read(file) is not { } item) continue;
            Change(item, fields);
            Write(Path.Combine(to, Path.GetFileName(file)), item);
        }
    }

    /// <summary>The ids of every file of <paramref name="from"/> added to the same file of <paramref name="to"/>.</summary>
    private static void Merge(string from, string to)
    {
        if (!Directory.Exists(from)) return;
        Directory.CreateDirectory(to);
        foreach (string file in Directory.EnumerateFiles(from, "*.txt"))
        {
            string target = Path.Combine(to, Path.GetFileName(file));
            var known = File.Exists(target) ? File.ReadLines(target).Where(l => l.Length > 0).ToHashSet(StringComparer.Ordinal) : [];
            var added = File.ReadLines(file).Where(l => l.Length > 0 && known.Add(l)).ToList();
            if (added.Count == 0) continue;
            using var stream = new FileStream(target, FileMode.Append, FileAccess.Write, FileShare.None);
            stream.Write(Encoding.UTF8.GetBytes(string.Concat(added.Select(id => id + (char)10))));
            stream.Flush(flushToDisk: true);
        }
    }

    private static void Change(JsonObject item, string[] fields)
    {
        foreach (string field in fields)
        {
            if (item[field] is not JsonValue value) continue;
            if (value.TryGetValue<string>(out var text) && DateTimeOffset.TryParse(text, CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind, out var time))
            {
                item[field] = time.ToUnixTimeMilliseconds();
            }
        }
    }

    private static JsonObject? Read(string path)
    {
        try
        {
            return JsonNode.Parse(File.ReadAllBytes(path)) as JsonObject;
        }
        catch (Exception e) when (e is FileNotFoundException or DirectoryNotFoundException or JsonException)
        {
            return null;
        }
    }

    private static void Write(string path, JsonNode node)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        WriteFlushed(path, JsonSerializer.SerializeToUtf8Bytes(node, new JsonSerializerOptions { WriteIndented = true }));
    }

    /// <summary>Written whole to a temporary file, flushed to the disk and renamed, so a crash leaves the old file or the new one.</summary>
    private static void WriteFlushed(string path, byte[] bytes)
    {
        string temp = path + ".tmp";
        using (var stream = new FileStream(temp, FileMode.Create, FileAccess.Write, FileShare.None))
        {
            stream.Write(bytes);
            stream.Flush(flushToDisk: true);
        }
        File.Move(temp, path, overwrite: true);
    }
}
