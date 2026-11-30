using System.Text.Json.Nodes;
using LazySend.Core;

namespace LazySend.Core.Tests;

public sealed class StateMigrationTests : IDisposable
{
    private readonly string _root = Path.Combine(Path.GetTempPath(), "lazysend-migrate-" + Guid.NewGuid().ToString("N"));
    private readonly SendPaths _paths;

    public StateMigrationTests()
    {
        _paths = new SendPaths(Path.Combine(_root, "settings"), Path.Combine(_root, "state"), Path.Combine(_root, "received"));
    }

    public void Dispose()
    {
        try
        {
            Directory.Delete(_root, recursive: true);
        }
        catch (IOException)
        {
        }
    }

    private static readonly DateTimeOffset Stamp = new(2026, 11, 20, 8, 30, 15, 250, TimeSpan.FromHours(-5));

    private static void Put(string path, string text)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        File.WriteAllText(path, text);
    }

    /// <summary>What an earlier build leaves behind: a paired phone, two history items, one waiting file, a half received file and gallery ids.</summary>
    private (string DesktopId, string PhoneId) WriteCSharpState()
    {
        string desktop = Protocol.NewId();
        string phone = Protocol.NewId();
        Put(_paths.DevicesFile, $$"""{"desktopId":"{{desktop}}","devices":[{"id":"{{phone}}","name":"Pixel","platform":"android","appVersion":"1.2","secretHash":"{{new string('a', 64)}}","paired":"{{Stamp:o}}","lastSeen":"{{Stamp:o}}"}]}""");
        Put(_paths.HistoryFile, $$"""{"items":[{"id":"{{Protocol.NewId()}}","deviceId":"{{phone}}","deviceName":"Pixel","kind":"link","url":"https://alazy.app","received":"{{Stamp.AddMinutes(2):o}}"},{"id":"{{Protocol.NewId()}}","deviceId":"{{phone}}","deviceName":"Pixel","kind":"text","text":"first","received":"{{Stamp.AddMinutes(1):o}}","clip":true}]}""");
        Put(_paths.OutboxFile, $$"""{"items":[{"id":"{{Protocol.NewId()}}","deviceId":"{{phone}}","kind":"file","path":"C:\\to-send.bin","name":"to-send.bin","size":3,"sourceId":"asset-1","taken":"{{Stamp.AddDays(-3):o}}","clip":false,"queued":"{{Stamp:o}}"}]}""");
        string part = Path.Combine(_root, "received", "Pixel");
        Directory.CreateDirectory(part);
        string id = Protocol.NewId();
        File.WriteAllBytes(Path.Combine(part, id + ".part"), [1, 2]);
        Put(Path.Combine(_paths.IncomingDirectory, id + ".json"),
            $$"""{"id":"{{id}}","deviceId":"{{phone}}","deviceName":"Pixel","name":"a.bin","size":3,"modified":"{{Stamp:o}}","directory":"{{part.Replace("\\", "\\\\")}}","started":"{{Stamp:o}}","done":false}""");
        Put(Path.Combine(_paths.IndexDirectory, phone + ".txt"), "a\nb\n");
        return (desktop, phone);
    }

    private static JsonObject Json(string path) => (JsonObject)JsonNode.Parse(File.ReadAllText(path))!;

    [Fact]
    public void CSharpStateBecomesTheRustCoresWithTimesInMilliseconds()
    {
        var (desktop, phone) = WriteCSharpState();

        StateMigration.ToRust(_paths);

        var rust = _paths.RustDirectory;
        var devices = Json(Path.Combine(rust, "devices.json"));
        Assert.Equal(desktop, (string?)devices["desktopId"]);
        Assert.Equal(Stamp.ToUnixTimeMilliseconds(), (long?)devices["devices"]![0]!["paired"]);
        Assert.Equal(phone, (string?)devices["devices"]![0]!["id"]);
        Assert.Equal(new string('a', 64), (string?)devices["devices"]![0]!["secretHash"]);

        var history = Json(Path.Combine(rust, "history.json"))["items"]!.AsArray();
        Assert.Equal(2, history.Count);
        Assert.Equal(Stamp.AddMinutes(2).ToUnixTimeMilliseconds(), (long?)history[0]!["received"]);
        Assert.Equal(true, (bool?)history[1]!["clip"]);

        var item = Json(Path.Combine(rust, "outbox.json"))["items"]![0]!;
        Assert.Equal(Stamp.AddDays(-3).ToUnixTimeMilliseconds(), (long?)item["taken"]);
        Assert.Equal(Stamp.ToUnixTimeMilliseconds(), (long?)item["queued"]);
        Assert.Equal("asset-1", (string?)item["sourceId"]);

        var incoming = Directory.EnumerateFiles(Path.Combine(rust, "incoming"), "*.json").Single();
        Assert.Equal(Stamp.ToUnixTimeMilliseconds(), (long?)Json(incoming)["modified"]);
        Assert.Equal(Stamp.ToUnixTimeMilliseconds(), (long?)Json(incoming)["started"]);
        Assert.Equal(["a", "b"], File.ReadAllLines(Path.Combine(rust, "index", phone + ".txt")));
    }

    [Fact]
    public void TheCSharpFilesAreLeftWhereTheyAre()
    {
        WriteCSharpState();
        string before = File.ReadAllText(_paths.DevicesFile);

        StateMigration.ToRust(_paths);

        Assert.Equal(before, File.ReadAllText(_paths.DevicesFile));
        Assert.True(File.Exists(_paths.HistoryFile));
    }

    [Fact]
    public void RunningItAgainLeavesWhatTheRustCoreHasSinceAlone()
    {
        WriteCSharpState();
        StateMigration.ToRust(_paths);
        string devices = Path.Combine(_paths.RustDirectory, "devices.json");
        var changed = Json(devices);
        changed["devices"]!.AsArray().Clear();
        File.WriteAllText(devices, changed.ToJsonString());

        StateMigration.ToRust(_paths);

        Assert.Empty(Json(devices)["devices"]!.AsArray());
    }

    [Fact]
    public void ARunThatStoppedHalfWayStartsAgainAndDoesNotRepeatIds()
    {
        var (_, phone) = WriteCSharpState();
        StateMigration.ToRust(_paths);
        File.Delete(Path.Combine(_paths.RustDirectory, "migrated.txt"));
        File.AppendAllText(Path.Combine(_paths.IndexDirectory, phone + ".txt"), "c\n");

        StateMigration.ToRust(_paths);

        Assert.Equal(["a", "b", "c"], File.ReadAllLines(Path.Combine(_paths.RustDirectory, "index", phone + ".txt")));
        Assert.Single(Json(Path.Combine(_paths.RustDirectory, "devices.json"))["devices"]!.AsArray());
    }

    [Fact]
    public void StateABuildKeptInTheRustFolderIsTheCurrentOneAndIsNotOverwritten()
    {
        WriteCSharpState();
        Put(Path.Combine(_paths.RustDirectory, "devices.json"), """{"desktopId":"keepmekeepme","devices":[]}""");
        string mode = Path.Combine(_paths.State, "link-mode.txt");
        Put(mode, "rust");

        StateMigration.ToRust(_paths);

        Assert.Equal("keepmekeepme", (string?)Json(Path.Combine(_paths.RustDirectory, "devices.json"))["desktopId"]);
        Assert.False(File.Exists(mode));
        Assert.True(File.Exists(Path.Combine(_paths.RustDirectory, "migrated.txt")));
    }

    [Fact]
    public void ABuildThatLastRanTheCSharpCoreHasItsStateTaken()
    {
        var (desktop, _) = WriteCSharpState();
        Put(Path.Combine(_paths.RustDirectory, "devices.json"), """{"desktopId":"older-rust-id","devices":[]}""");
        Put(Path.Combine(_paths.State, "link-mode.txt"), "csharp");

        StateMigration.ToRust(_paths);

        Assert.Equal(desktop, (string?)Json(Path.Combine(_paths.RustDirectory, "devices.json"))["desktopId"]);
    }

    [Fact]
    public void ANewInstallHasNothingToTakeAndMakesNothingUp()
    {
        StateMigration.ToRust(_paths);

        Assert.False(File.Exists(Path.Combine(_paths.RustDirectory, "devices.json")));
        Assert.True(File.Exists(Path.Combine(_paths.RustDirectory, "migrated.txt")));
    }

    [Fact]
    public void AFileThatIsNotJsonIsLeftOutAndTheRestIsStillTaken()
    {
        var (desktop, _) = WriteCSharpState();
        Put(_paths.HistoryFile, "not json at all");

        StateMigration.ToRust(_paths);

        Assert.Equal(desktop, (string?)Json(Path.Combine(_paths.RustDirectory, "devices.json"))["desktopId"]);
        Assert.False(File.Exists(Path.Combine(_paths.RustDirectory, "history.json")));
    }
}
