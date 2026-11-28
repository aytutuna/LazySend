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

    /// <summary>What a C# run leaves behind: a paired phone, two history items, one waiting file, a half received file and gallery ids.</summary>
    private (string DesktopId, string PhoneId) WriteCSharpState()
    {
        var devices = new PairedDeviceStore(_paths.DevicesFile);
        string phone = Protocol.NewId();
        devices.Pair(phone, "Pixel", "android", "1.2", Stamp);
        var history = new ReceivedHistory(_paths.HistoryFile);
        var from = new PairedDevice { Id = phone, Name = "Pixel" };
        history.Add(from, ItemKind.Text, "first", null, Stamp.AddMinutes(1), clip: true);
        history.Add(from, ItemKind.Link, null, "https://alazy.app", Stamp.AddMinutes(2));
        string file = Path.Combine(_root, "to-send.bin");
        File.WriteAllBytes(file, [1, 2, 3]);
        new Outbox(_paths.OutboxFile).QueueFile(phone, file, "application/octet-stream", "asset-1", Stamp.AddDays(-3), clip: false);

        string part = Path.Combine(_root, "received", "Pixel");
        Directory.CreateDirectory(part);
        string id = Protocol.NewId();
        File.WriteAllBytes(Path.Combine(part, id + ".part"), [1, 2]);
        Directory.CreateDirectory(_paths.IncomingDirectory);
        File.WriteAllText(Path.Combine(_paths.IncomingDirectory, id + ".json"),
                          $$"""{"id":"{{id}}","deviceId":"{{phone}}","deviceName":"Pixel","name":"a.bin","size":3,"modified":"{{Stamp:o}}","directory":"{{part.Replace("\\", "\\\\")}}","started":"{{Stamp:o}}","done":false}""");
        Directory.CreateDirectory(_paths.IndexDirectory);
        File.WriteAllLines(Path.Combine(_paths.IndexDirectory, phone + ".txt"), ["a", "b"]);
        return (devices.DesktopId, phone);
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
        Assert.NotEmpty((string?)devices["devices"]![0]!["secretHash"] ?? "");

        var history = Json(Path.Combine(rust, "history.json"))["items"]!.AsArray();
        Assert.Equal(2, history.Count);
        Assert.Equal(Stamp.AddMinutes(2).ToUnixTimeMilliseconds(), (long?)history[0]!["received"]);
        Assert.Equal(true, (bool?)history[1]!["clip"]);

        var item = Json(Path.Combine(rust, "outbox.json"))["items"]![0]!;
        Assert.Equal(Stamp.AddDays(-3).ToUnixTimeMilliseconds(), (long?)item["taken"]);
        Assert.Equal("asset-1", (string?)item["sourceId"]);

        var incoming = Directory.EnumerateFiles(Path.Combine(rust, "incoming"), "*.json").Single();
        Assert.Equal(Stamp.ToUnixTimeMilliseconds(), (long?)Json(incoming)["modified"]);
        Assert.Equal(["a", "b"], File.ReadAllLines(Path.Combine(rust, "index", phone + ".txt")));
        Assert.Equal(StateMigration.Rust, StateMigration.LastMode(_paths));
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
        File.Delete(_paths.LinkModeFile);
        File.AppendAllText(Path.Combine(_paths.IndexDirectory, phone + ".txt"), "c\n");

        StateMigration.ToRust(_paths);

        Assert.Equal(["a", "b", "c"], File.ReadAllLines(Path.Combine(_paths.RustDirectory, "index", phone + ".txt")));
        Assert.Single(Json(Path.Combine(_paths.RustDirectory, "devices.json"))["devices"]!.AsArray());
    }

    [Fact]
    public void GoingBackGivesTheCSharpFilesWhatTheRustCoreLearnedAndTheyReadAsBefore()
    {
        var (desktop, phone) = WriteCSharpState();
        StateMigration.ToRust(_paths);
        string rust = _paths.RustDirectory;

        // The Rust core pairs another phone, receives a text, takes an item out of the outbox and finishes the gallery ids.
        var devices = Json(Path.Combine(rust, "devices.json"));
        var added = JsonNode.Parse($$"""{"id":"{{Protocol.NewId()}}","name":"iPhone","platform":"ios","appVersion":"1","secretHash":"{{new string('a', 64)}}","paired":{{Stamp.AddDays(1).ToUnixTimeMilliseconds()}},"lastSeen":{{Stamp.AddDays(1).ToUnixTimeMilliseconds()}}}""");
        devices["devices"]!.AsArray().Add(added);
        File.WriteAllText(Path.Combine(rust, "devices.json"), devices.ToJsonString());
        var history = Json(Path.Combine(rust, "history.json"));
        history["items"]!.AsArray().Insert(0, JsonNode.Parse($$"""{"id":"{{Protocol.NewId()}}","deviceId":"{{phone}}","deviceName":"Pixel","kind":"text","text":"from rust","received":{{Stamp.AddHours(5).ToUnixTimeMilliseconds()}}}"""));
        File.WriteAllText(Path.Combine(rust, "history.json"), history.ToJsonString());
        File.WriteAllText(Path.Combine(rust, "outbox.json"), """{"items":[]}""");
        File.AppendAllText(Path.Combine(rust, "index", phone + ".txt"), "c\n");
        // And a text received as a guest, kept in the guest's own file.
        var guest = new ReceivedHistory(_paths.GuestHistoryFile);
        guest.Add(new PairedDevice { Id = "0123456789abcdef0123456789abcdef", Name = "Laptop" }, ItemKind.Text, "as a guest", null, Stamp.AddHours(6));

        StateMigration.ToCSharp(_paths);

        Assert.Equal(StateMigration.CSharp, StateMigration.LastMode(_paths));
        var store = new PairedDeviceStore(_paths.DevicesFile);
        Assert.Equal(desktop, store.DesktopId);
        Assert.Equal(["Pixel", "iPhone"], store.Devices.Select(d => d.Name));
        Assert.Equal(Stamp, store.Devices[0].Paired);
        Assert.Equal(["as a guest", "from rust", null, "first"], new ReceivedHistory(_paths.HistoryFile).Items.Select(i => i.Text));
        Assert.Empty(new Outbox(_paths.OutboxFile).Pending(phone));
        Assert.Equal(["a", "b", "c"], File.ReadAllLines(Path.Combine(_paths.IndexDirectory, phone + ".txt")));
        Assert.False(File.Exists(_paths.GuestHistoryFile));
        var inbox = new Inbox(_paths.IncomingDirectory, () => _paths.DefaultReceiveRoot, new GalleryIndex(_paths.IndexDirectory));
        Assert.Equal(Stamp, Assert.Single(inbox.InProgress).Modified);
    }

    [Fact]
    public void ARunBackThatStoppedBeforeTheModeWasWrittenStillHasTheGuestTexts()
    {
        WriteCSharpState();
        StateMigration.ToRust(_paths);
        new ReceivedHistory(_paths.GuestHistoryFile).Add(new PairedDevice { Id = Protocol.NewId(), Name = "Laptop" }, ItemKind.Text, "as a guest", null, Stamp.AddHours(6));
        // The mode cannot be written: the run stops there.
        Directory.CreateDirectory(_paths.LinkModeFile + ".tmp");
        Assert.ThrowsAny<Exception>(() => StateMigration.ToCSharp(_paths));
        Assert.True(File.Exists(_paths.GuestHistoryFile));
        Directory.Delete(_paths.LinkModeFile + ".tmp");

        StateMigration.ToCSharp(_paths);

        Assert.Contains(new ReceivedHistory(_paths.HistoryFile).Items, i => i.Text == "as a guest");
        Assert.False(File.Exists(_paths.GuestHistoryFile));
    }

    [Fact]
    public void GoingBackWhenTheRustCoreNeverRanDoesNothing()
    {
        WriteCSharpState();
        string before = File.ReadAllText(_paths.DevicesFile);

        StateMigration.ToCSharp(_paths);

        Assert.Equal(before, File.ReadAllText(_paths.DevicesFile));
        Assert.False(File.Exists(_paths.LinkModeFile));
    }

    [Fact]
    public void GoingBackKeepsTheCSharpDesktopIdWhenTheRustFolderHasNoDevicesFile()
    {
        var (desktop, _) = WriteCSharpState();
        StateMigration.ToRust(_paths);
        File.Delete(Path.Combine(_paths.RustDirectory, "devices.json"));

        StateMigration.ToCSharp(_paths);

        Assert.Equal(desktop, new PairedDeviceStore(_paths.DevicesFile).DesktopId);
    }

    [Fact]
    public void BothWaysTwiceEndWhereTheyStarted()
    {
        var (desktop, phone) = WriteCSharpState();
        for (int round = 0; round < 2; round++)
        {
            StateMigration.ToRust(_paths);
            StateMigration.ToRust(_paths);
            StateMigration.ToCSharp(_paths);
            StateMigration.ToCSharp(_paths);
        }

        var store = new PairedDeviceStore(_paths.DevicesFile);
        Assert.Equal(desktop, store.DesktopId);
        Assert.Equal(phone, Assert.Single(store.Devices).Id);
        Assert.Equal(2, new ReceivedHistory(_paths.HistoryFile).Items.Count);
        Assert.Equal(Stamp.AddDays(-3), new Outbox(_paths.OutboxFile).Pending(phone).Single().Taken);
    }
}
