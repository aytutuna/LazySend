using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace LazySend.Core;

/// <summary>
/// Moves what the host keeps between the C# files and the Rust core's. Both name their fields alike; the C# files hold
/// times as ISO text and the Rust ones as milliseconds, and the Rust core keeps everything in one folder (<see cref="SendPaths.RustDirectory"/>).
/// <c>link-mode.txt</c> says which core ran last: switching to the other one copies the state over, whole files for the
/// devices, history, outbox and unfinished receives and a union of the gallery ids, then writes the new mode last, so a run that
/// stopped half way starts again. Running it for the mode already last used does nothing. The files of the core being left stay
/// as they were, except that going back to C# replaces its files with what the Rust core knows. hosts.json, pending.json and
/// guest-index are the same for both and are not touched.
/// Known limit: a build older than this one runs the C# core without writing the mode, so after a Rust run the next
/// build of this one still sees "rust" and replaces the C# files with the Rust state, losing what the older build changed.
/// </summary>
public static class StateMigration
{
    public const string CSharp = "csharp";
    public const string Rust = "rust";

    private static readonly string[] DeviceTimes = ["paired", "lastSeen"];
    private static readonly string[] HistoryTimes = ["received"];
    private static readonly string[] OutboxTimes = ["queued", "taken"];
    private static readonly string[] IncomingTimes = ["modified", "started", "finished"];

    /// <summary>The core that ran last: <see cref="CSharp"/> when none is noted.</summary>
    public static string LastMode(SendPaths paths)
    {
        try
        {
            return File.ReadAllText(paths.LinkModeFile).Trim() == Rust ? Rust : CSharp;
        }
        catch (Exception e) when (e is FileNotFoundException or DirectoryNotFoundException)
        {
            return CSharp;
        }
    }

    /// <summary>Makes the Rust core's folder hold what the C# files hold. Does nothing when the Rust core ran last.</summary>
    public static void ToRust(SendPaths paths)
    {
        if (LastMode(paths) == Rust) return;
        string rust = paths.RustDirectory;
        Directory.CreateDirectory(rust);
        Convert(paths.DevicesFile, Path.Combine(rust, "devices.json"), "devices", DeviceTimes, toMilliseconds: true);
        Convert(paths.HistoryFile, Path.Combine(rust, "history.json"), "items", HistoryTimes, toMilliseconds: true);
        Convert(paths.OutboxFile, Path.Combine(rust, "outbox.json"), "items", OutboxTimes, toMilliseconds: true);
        ConvertEach(paths.IncomingDirectory, Path.Combine(rust, "incoming"), IncomingTimes, toMilliseconds: true);
        Merge(paths.IndexDirectory, Path.Combine(rust, "index"));
        Note(paths, Rust);
    }

    /// <summary>Makes the C# files hold what the Rust core knows. Does nothing when C# ran last.</summary>
    public static void ToCSharp(SendPaths paths)
    {
        if (LastMode(paths) != Rust) return;
        string rust = paths.RustDirectory;
        Convert(Path.Combine(rust, "devices.json"), paths.DevicesFile, "devices", DeviceTimes, toMilliseconds: false);
        MergeHistory(paths);
        Convert(Path.Combine(rust, "outbox.json"), paths.OutboxFile, "items", OutboxTimes, toMilliseconds: false);
        ConvertEach(Path.Combine(rust, "incoming"), paths.IncomingDirectory, IncomingTimes, toMilliseconds: false);
        Merge(Path.Combine(rust, "index"), paths.IndexDirectory);
        Note(paths, CSharp);
        // Only now: a run that stopped before the mode was written merges the guest's texts again.
        File.Delete(paths.GuestHistoryFile);
    }

    private static void Note(SendPaths paths, string mode)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(paths.LinkModeFile)!);
        string temp = paths.LinkModeFile + ".tmp";
        File.WriteAllText(temp, mode);
        File.Move(temp, paths.LinkModeFile, overwrite: true);
    }

    /// <summary>The texts the Rust host holds and the ones this computer received as a guest, newest first, as the C# history file.</summary>
    private static void MergeHistory(SendPaths paths)
    {
        var items = new List<JsonObject>();
        bool any = false;
        foreach (string file in new[] { Path.Combine(paths.RustDirectory, "history.json"), paths.GuestHistoryFile })
        {
            if (Read(file) is not { } root) continue;
            any = true;
            foreach (var item in root["items"]?.AsArray().OfType<JsonObject>().ToList() ?? [])
            {
                if (item["id"]?.GetValue<string>() is { } id && items.All(known => known["id"]?.GetValue<string>() != id)) items.Add(item);
            }
        }
        if (!any) return;
        foreach (var item in items) Change(item, HistoryTimes, toMilliseconds: false);
        // Both ISO strings carry an offset, so ordering by the instant they name is the order they arrived.
        var ordered = new JsonArray();
        foreach (var item in items.OrderByDescending(i => DateTimeOffset.Parse(i["received"]?.GetValue<string>() ?? "", CultureInfo.InvariantCulture)).Take(ReceivedHistory.MaxItems))
        {
            ordered.Add(item.DeepClone());
        }
        Write(paths.HistoryFile, new JsonObject { ["items"] = ordered });
    }

    private static void Convert(string from, string to, string list, string[] fields, bool toMilliseconds)
    {
        if (Read(from) is not { } root) return;
        foreach (var item in root[list]?.AsArray().OfType<JsonObject>() ?? []) Change(item, fields, toMilliseconds);
        Write(to, root);
    }

    /// <summary>Each *.json in <paramref name="from"/> (a file of one object) into <paramref name="to"/>, which is emptied of such files first.</summary>
    private static void ConvertEach(string from, string to, string[] fields, bool toMilliseconds)
    {
        Directory.CreateDirectory(to);
        foreach (string old in Directory.EnumerateFiles(to, "*.json")) File.Delete(old);
        if (!Directory.Exists(from)) return;
        foreach (string file in Directory.EnumerateFiles(from, "*.json"))
        {
            if (Read(file) is not { } item) continue;
            Change(item, fields, toMilliseconds);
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
            if (added.Count > 0) File.AppendAllLines(target, added);
        }
    }

    private static void Change(JsonObject item, string[] fields, bool toMilliseconds)
    {
        foreach (string field in fields)
        {
            if (item[field] is not JsonValue value) continue;
            if (toMilliseconds)
            {
                if (value.TryGetValue<string>(out var text) && DateTimeOffset.TryParse(text, CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind, out var time))
                {
                    item[field] = time.ToUnixTimeMilliseconds();
                }
            }
            else if (value.TryGetValue<long>(out long ms))
            {
                item[field] = DateTimeOffset.FromUnixTimeMilliseconds(ms).ToString("o", CultureInfo.InvariantCulture);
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
        string temp = path + ".tmp";
        File.WriteAllBytes(temp, JsonSerializer.SerializeToUtf8Bytes(node, new JsonSerializerOptions { WriteIndented = true }));
        File.Move(temp, path, overwrite: true);
    }
}
