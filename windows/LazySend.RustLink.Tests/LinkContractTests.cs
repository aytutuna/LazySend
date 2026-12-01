using System.Collections.Concurrent;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using LazySend.Core;
using LazySend.RustCore;
using uniffi.lazy_link_ffi;
using LinkException = LazySend.Core.LinkException;

namespace LazySend.RustLink.Tests;

/// <summary>A host and a guest over loopback on the Rust core, each with a folder of its own.</summary>
internal sealed class Rig : IAsyncDisposable
{
    private sealed class Platform(Rig rig) : SendPlatform
    {
        public ulong FreeBytes(string path) => (ulong)rig.FreeBytes;
        public int LocalOffsetSeconds(long atMs) => 0;
        public string[] Addresses() => ["127.0.0.1"];
        public bool AllowPeer(string address, string local) => true;
    }

    private static readonly Lazy<X509Certificate2> Certificate = new(() => SelfSignedCertificate.Create("test"));

    public static X509Certificate2 TestCertificate => Certificate.Value;

    /// <summary>The identity the host serves; the certificate's own when none is given.</summary>
    public SendIdentity? HostIdentity;

    public readonly string Root = Path.Combine(Path.GetTempPath(), "lazysend-contract-" + Guid.NewGuid().ToString("N"));
    public readonly SendPaths HostPaths;
    public readonly SendPaths GuestPaths;
    public readonly string GuestId = Protocol.NewId();
    public long FreeBytes = long.MaxValue;
    public string? GuestRoot;
    public TimeSpan Retry = TimeSpan.FromMilliseconds(200);

    public RustHostLink Host = null!;
    public RustGuestLink Guest = null!;
    public int Port;

    public readonly ConcurrentQueue<ReceivedItem> HostTexts = new();
    public readonly ConcurrentQueue<ReceivedFile> HostFiles = new();
    public readonly ConcurrentQueue<ReceivedItem> GuestTexts = new();
    public readonly ConcurrentQueue<ReceivedFile> GuestFiles = new();
    public readonly ConcurrentQueue<string> GuestFailures = new();
    public readonly ConcurrentQueue<string> Forgotten = new();
    public readonly ConcurrentQueue<PairedDevice> Paired = new();
    public int OutboxChanges;

    private Rig()
    {
        HostPaths = new SendPaths(Path.Combine(Root, "host", "settings"), Path.Combine(Root, "host", "state"), Path.Combine(Root, "host", "received"));
        GuestPaths = new SendPaths(Path.Combine(Root, "guest", "settings"), Path.Combine(Root, "guest", "state"), Path.Combine(Root, "guest", "received"));
    }

    public static async Task<Rig> CreateAsync() => await CreateWithIdentityAsync(null);

    public static async Task<Rig> CreateWithIdentityAsync(SendIdentity? identity)
    {
        var rig = new Rig { HostIdentity = identity };
        rig.OpenHost();
        rig.OpenGuest();
        await Task.CompletedTask;
        return rig;
    }

    public void OpenHost()
    {
        Host = RustHostLink.Open(HostPaths, new ReceivedHistory(HostPaths.GuestHistoryFile), "Test PC", HostIdentity ?? RustIdentity.From(Certificate.Value), new Platform(this));
        Host.TextReceived += (_, item) => HostTexts.Enqueue(item);
        Host.FileReceived += (_, file) => HostFiles.Enqueue(file);
        Host.DevicePaired += (_, device) => Paired.Enqueue(device);
        Host.OutboxChanged += (_, _) => Interlocked.Increment(ref OutboxChanges);
        Port = Host.Start(0);
    }

    public async Task RestartHostAsync()
    {
        await Host.DisposeAsync();
        OpenHost();
    }

    public void OpenGuest()
    {
        var hosts = new HostStore(Path.Combine(GuestPaths.Settings, "hosts.json"));
        var pending = new PendingSends(GuestPaths.PendingFile);
        var settings = new SendSettings(GuestPaths);
        if (GuestRoot is not null) settings.ReceiveRoot = GuestRoot;
        Guest = new RustGuestLink(hosts, pending, new ReceivedHistory(GuestPaths.GuestHistoryFile), () => [], () => GuestRoot ?? settings.ReceiveRoot,
                                  GuestPaths.GuestIndexDirectory, GuestId, "Test Guest", "1.0") { FirstRetry = Retry };
        Guest.TextReceived += (_, item) => GuestTexts.Enqueue(item);
        Guest.FileReceived += (_, file) => GuestFiles.Enqueue(file);
        Guest.Failed += (_, text) => GuestFailures.Enqueue(text);
        Guest.Forgotten += (_, name) => Forgotten.Enqueue(name);
    }

    public async Task<GuestHost> PairAsync()
    {
        Host.ApprovePairing = (_, _, _) => Task.FromResult(true);
        var offer = Host.OpenPairing(["127.0.0.1"]);
        Guest.Start();
        return await Guest.PairWithLinkAsync(PairingUri.Parse(offer.Text), _ => { }, CancellationToken.None);
    }

    public static byte[] Pattern(long length)
    {
        var data = new byte[length];
        for (long i = 0; i < length; i++) data[i] = (byte)(i % 251);
        return data;
    }

    public string MakeFile(string name, long length)
    {
        string path = Path.Combine(Root, "source", name);
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        File.WriteAllBytes(path, Pattern(length));
        return path;
    }

    public static string Sha(string path) => Convert.ToHexStringLower(SHA256.HashData(File.ReadAllBytes(path)));

    /// <summary>Polls until <paramref name="probe"/> says something; fails after <paramref name="seconds"/>.</summary>
    public static async Task<T> Until<T>(Func<T?> probe, int seconds = 30, string what = "the expected change")
    {
        var end = DateTime.UtcNow.AddSeconds(seconds);
        while (DateTime.UtcNow < end)
        {
            if (probe() is { } found && !found.Equals(false)) return found;
            await Task.Delay(50);
        }
        throw new TimeoutException($"Gave up waiting for {what}.");
    }

    public async ValueTask DisposeAsync()
    {
        Guest.Dispose();
        await Host.DisposeAsync();
        try
        {
            Directory.Delete(Root, recursive: true);
        }
        catch (IOException)
        {
        }
    }
}

/// <summary>What the app sees of the link, on the Rust core, host and guest over loopback.</summary>
public class LinkContractTests
{
    [Fact]
    public async Task APairingByTheCodeInTheQrIsAskedAboutAndKept()
    {
        await using var rig = await Rig.CreateAsync();
        PairRequest? asked = null;
        string? match = null;
        rig.Host.ApprovePairing = (request, digits, _) =>
        {
            (asked, match) = (request, digits);
            return Task.FromResult(true);
        };
        var offer = rig.Host.OpenPairing(["127.0.0.1"]);
        Assert.NotNull(rig.Host.CurrentPairing(["127.0.0.1"]));
        rig.Guest.Start();
        string? shown = null;

        var kept = await rig.Guest.PairWithLinkAsync(PairingUri.Parse(offer.Text), digits => shown = digits, CancellationToken.None);

        Assert.Equal(rig.Host.DesktopId, kept.Id);
        Assert.Equal("Test PC", kept.Name);
        Assert.Equal(rig.Port, kept.Port);
        Assert.Equal("Test Guest", asked!.PhoneName);
        Assert.Equal(rig.GuestId, asked.PhoneId);
        Assert.Equal("windows", asked.Platform);
        Assert.Equal(offer.CheckCode, match);
        Assert.Equal(offer.CheckCode, shown);
        var device = Assert.Single(rig.Host.Devices);
        Assert.Equal(rig.GuestId, device.Id);
        Assert.Equal("Test Guest", device.Name);
        Assert.Equal(device.Id, (await Rig.Until(() => rig.Paired.FirstOrDefault())).Id);
        Assert.NotNull(rig.Guest.FindHost(rig.Host.DesktopId));
        Assert.Null(rig.Host.CurrentPairing(["127.0.0.1"]));
        Assert.Equal(0, rig.Host.AwaitingApproval);
        Assert.True(offer.Remaining(DateTimeOffset.UtcNow) > TimeSpan.FromMinutes(4));
        Assert.Matches("^[0-9A-Z]{4}-[0-9A-Z]{4}$", offer.ShortCodeText);
    }

    [Fact]
    public async Task APairingByTheShortCodeShowsTheDigitsBeforeTheCodeIsSent()
    {
        await using var rig = await Rig.CreateAsync();
        string? approvedWith = null;
        rig.Host.ApprovePairing = (_, digits, _) =>
        {
            approvedWith = digits;
            return Task.FromResult(true);
        };
        var offer = rig.Host.OpenPairing(["127.0.0.1"]);
        rig.Guest.Start();
        string? compared = null;
        var nearby = new NearbyHost(rig.Host.DesktopId, "Test PC", ["127.0.0.1"], rig.Port);

        var kept = await rig.Guest.PairWithCodeAsync(nearby, offer.ShortCodeText.ToLowerInvariant(), digits =>
        {
            compared = digits;
            return Task.FromResult(true);
        }, CancellationToken.None);

        Assert.Equal(rig.Host.DesktopId, kept.Id);
        Assert.Equal(offer.MatchCode, compared);
        Assert.Equal(offer.MatchCode, approvedWith);
    }

    [Fact]
    public async Task ADigitMismatchOrADeclinePairsNothing()
    {
        await using var rig = await Rig.CreateAsync();
        rig.Host.ApprovePairing = (_, _, _) => Task.FromResult(false);
        var offer = rig.Host.OpenPairing(["127.0.0.1"]);
        rig.Guest.Start();
        var nearby = new NearbyHost(rig.Host.DesktopId, "Test PC", ["127.0.0.1"], rig.Port);

        var mismatch = await Assert.ThrowsAsync<LinkException>(() => rig.Guest.PairWithCodeAsync(nearby, offer.ShortCodeText, _ => Task.FromResult(false), CancellationToken.None));
        var declined = await Assert.ThrowsAsync<LinkException>(() => rig.Guest.PairWithLinkAsync(PairingUri.Parse(offer.Text), _ => { }, CancellationToken.None));

        Assert.Equal(403, mismatch.Status);
        Assert.Equal(ErrorCode.Declined, mismatch.Code);
        Assert.Equal(403, declined.Status);
        Assert.Empty(rig.Host.Devices);
        Assert.Empty(rig.Guest.Hosts);
        await Assert.ThrowsAsync<LinkException>(() => rig.Guest.PairWithCodeAsync(nearby, "nope", _ => Task.FromResult(true), CancellationToken.None));
    }

    [Fact]
    public async Task TheApprovalDialogIsToldAtOnceWhenThePhoneHangsUp()
    {
        await using var rig = await Rig.CreateAsync();
        var asked = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
        var closed = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        rig.Host.ApprovePairing = async (request, _, cancellation) =>
        {
            asked.TrySetResult(request.PhoneName);
            try
            {
                await Task.Delay(Timeout.Infinite, cancellation);
            }
            catch (OperationCanceledException)
            {
                closed.TrySetResult(true);
            }
            return false;
        };
        var offer = rig.Host.OpenPairing(["127.0.0.1"]);
        // A phone that asks to pair over a connection of its own, and then drops it.
        using var phone = new System.Net.Sockets.TcpClient("127.0.0.1", rig.Port);
        using var tls = new System.Net.Security.SslStream(phone.GetStream(), false, (_, _, _, _) => true);
        await tls.AuthenticateAsClientAsync("test");
        byte[] body = System.Text.Encoding.UTF8.GetBytes(System.Text.Json.JsonSerializer.Serialize(
            new PairRequest(offer.Code.Token, Protocol.NewId(), "Hurried Phone", "ios", "1.0"), Protocol.Json));
        byte[] head = System.Text.Encoding.ASCII.GetBytes($"POST {Protocol.PairPath} HTTP/1.1\r\nHost: test\r\nContent-Type: application/json\r\nContent-Length: {body.Length}\r\n\r\n");
        await tls.WriteAsync(head);
        await tls.WriteAsync(body);
        await tls.FlushAsync();

        Assert.Equal("Hurried Phone", await asked.Task.WaitAsync(TimeSpan.FromSeconds(20)));
        Assert.Equal(1, rig.Host.AwaitingApproval);
        phone.Client.Close();

        Assert.True(await closed.Task.WaitAsync(TimeSpan.FromSeconds(20)));
        await Rig.Until(() => rig.Host.AwaitingApproval == 0, 20, "the count of waiting phones to fall");
        Assert.Empty(rig.Host.Devices);
    }

    [Fact]
    public async Task TextsLinksAndFilesGoFromTheGuestToTheHost()
    {
        await using var rig = await Rig.CreateAsync();
        await rig.PairAsync();
        string source = rig.MakeFile("photo.bin", 3 * 1024 * 1024 + 17);
        var progress = new List<long>();

        await rig.Guest.SendTextAsync(rig.Host.DesktopId, "plain words", CancellationToken.None, clip: true);
        await rig.Guest.SendLinkAsync(rig.Host.DesktopId, "https://alazy.app/send", CancellationToken.None);
        await rig.Guest.SendFileAsync(rig.Host.DesktopId, source, new Progress<long>(progress.Add), CancellationToken.None, clip: true);

        var texts = await Rig.Until(() => rig.HostTexts.Count >= 2 ? rig.HostTexts.ToArray() : null);
        Assert.Equal("plain words", texts[0].Text);
        Assert.Equal(true, texts[0].Clip);
        Assert.Equal(ItemKind.Link, texts[1].Kind);
        Assert.Equal("https://alazy.app/send", texts[1].Url);
        Assert.Equal("Test Guest", texts[1].DeviceName);
        var file = await Rig.Until(() => rig.HostFiles.FirstOrDefault());
        Assert.Equal(Rig.Sha(source), Rig.Sha(file.Path));
        Assert.Equal("photo.bin", Path.GetFileName(file.Path));
        Assert.StartsWith(rig.Host.ReceiveRoot, file.Path, StringComparison.OrdinalIgnoreCase);
        Assert.True(file.Clip);
        Assert.Equal(new FileInfo(source).Length, file.Size);
        Assert.Equal(["plain words", null], rig.Host.History.Select(i => i.Text).Reverse());
        // The event carries the time the history keeps.
        Assert.Equal(rig.Host.History.Last().Received, texts[0].Received);
    }

    [Fact]
    public async Task WhatTheHostQueuesIsTakenByTheGuestAndLeavesTheOutbox()
    {
        await using var rig = await Rig.CreateAsync();
        await rig.PairAsync();
        string source = rig.MakeFile("report.bin", 1024 * 1024 + 5);

        var text = rig.Host.QueueText(rig.GuestId, "from the pc", clip: true);
        var link = rig.Host.QueueLink(rig.GuestId, "https://alazy.app", clip: false);
        var queued = rig.Host.QueueFiles(rig.GuestId, [source, Path.Combine(rig.Root, "nothing here")], clip: false);

        Assert.Equal(ItemKind.Text, text.Kind);
        Assert.Equal(rig.GuestId, link.DeviceId);
        Assert.Equal("report.bin", Assert.Single(queued).Name);
        Assert.Equal(new FileInfo(source).Length, queued[0].Size);
        Assert.True(rig.OutboxChanges > 0);
        var texts = await Rig.Until(() => rig.GuestTexts.Count >= 2 ? rig.GuestTexts.ToArray() : null);
        Assert.Contains(texts, t => t.Text == "from the pc" && t.Clip == true);
        Assert.Contains(texts, t => t.Url == "https://alazy.app");
        var file = await Rig.Until(() => rig.GuestFiles.FirstOrDefault());
        Assert.Equal(Rig.Sha(source), Rig.Sha(file.Path));
        Assert.Equal("Test PC", file.DeviceName);
        await Rig.Until(() => rig.Host.Pending(rig.GuestId).Count == 0, 20, "the outbox to empty");
        Assert.Null(rig.Host.FindPending(rig.GuestId, text.Id));
        Assert.True(await Rig.Until(() => rig.Guest.IsReachable(rig.Host.DesktopId)));
    }

    [Fact]
    public async Task AnItemTakenBackOutOfTheOutboxIsGoneAndTheListSaysSo()
    {
        await using var rig = await Rig.CreateAsync();
        await rig.PairAsync();
        // Nobody takes what is queued: the phone has gone.
        rig.Guest.Dispose();
        int before = rig.OutboxChanges;

        var item = rig.Host.QueueText(rig.GuestId, "never taken", clip: false);
        Assert.Equal(item.Id, Assert.Single(rig.Host.Pending(rig.GuestId)).Id);
        Assert.NotNull(rig.Host.FindPending(rig.GuestId, item.Id));
        Assert.True(rig.Host.Withdraw(rig.GuestId, item.Id));
        Assert.False(rig.Host.Withdraw(rig.GuestId, item.Id));

        Assert.Null(rig.Host.FindPending(rig.GuestId, item.Id));
        Assert.True(rig.OutboxChanges >= before + 2);
        Assert.Throws<ArgumentException>(() => rig.Host.QueueText(rig.GuestId, "", clip: false));
        Assert.Throws<ArgumentException>(() => rig.Host.QueueLink(rig.GuestId, "ftp://nope", clip: false));
    }

    [Fact]
    public async Task ForgettingTheHostTellsItAndDropsItHere()
    {
        await using var rig = await Rig.CreateAsync();
        await rig.PairAsync();
        int changes = 0;
        rig.Guest.HostsChanged += (_, _) => Interlocked.Increment(ref changes);

        await rig.Guest.ForgetAsync(rig.Host.DesktopId);

        Assert.Null(rig.Guest.FindHost(rig.Host.DesktopId));
        Assert.True(changes > 0);
        await Rig.Until(() => rig.Host.Devices.Count == 0, 20, "the host to forget this computer");
    }

    [Fact]
    public async Task AFullDiskIsRefusedWithTheSameWords()
    {
        await using var rig = await Rig.CreateAsync();
        await rig.PairAsync();
        string source = rig.MakeFile("big.bin", 2 * 1024 * 1024);
        rig.FreeBytes = 1024;

        var refused = await Assert.ThrowsAsync<LinkException>(() => rig.Guest.SendFileAsync(rig.Host.DesktopId, source, null, CancellationToken.None));

        Assert.Equal(507, refused.Status);
        Assert.Equal(ErrorCode.DiskFull, refused.Code);
        Assert.Equal("This computer is almost out of disk space.", refused.Message);
        Assert.Empty(rig.Guest.WaitingPaths);
    }

    [Fact]
    public async Task ACancelledSendStopsWhereItIsAndLeavesNothingToResume()
    {
        await using var rig = await Rig.CreateAsync();
        await rig.PairAsync();
        string source = rig.MakeFile("long.bin", 48 * 1024 * 1024);
        using var cancel = new CancellationTokenSource();
        var seen = new TaskCompletionSource();
        var progress = new Progress<long>(bytes =>
        {
            if (bytes > 0) seen.TrySetResult();
        });

        var sending = rig.Guest.SendFileAsync(rig.Host.DesktopId, source, progress, cancel.Token);
        await seen.Task.WaitAsync(TimeSpan.FromSeconds(30));
        cancel.Cancel();

        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => sending);
        Assert.Empty(rig.Guest.WaitingPaths);
        Assert.Empty(new PendingSends(rig.GuestPaths.PendingFile).Sends);
    }

    [Fact]
    public async Task AnUnfinishedSendCarriesOnAfterTheAppIsRestarted()
    {
        await using var rig = await Rig.CreateAsync();
        var kept = await rig.PairAsync();
        string source = rig.MakeFile("movie.bin", 40 * 1024 * 1024 + 3);
        var enough = new TaskCompletionSource();
        var progress = new Progress<long>(bytes =>
        {
            if (bytes >= 8 * 1024 * 1024) enough.TrySetResult();
        });

        var sending = rig.Guest.SendFileAsync(kept.Id, source, progress, CancellationToken.None);
        await enough.Task.WaitAsync(TimeSpan.FromSeconds(60));
        rig.Guest.Dispose();
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => sending);

        Assert.Equal(source, Assert.Single(new PendingSends(rig.GuestPaths.PendingFile).Sends).Path);
        Assert.Empty(rig.HostFiles);
        rig.OpenGuest();
        var resumed = new TaskCompletionSource<ResumedSend>(TaskCreationOptions.RunContinuationsAsynchronously);
        rig.Guest.SendResumed += (_, send) => resumed.TrySetResult(send);
        rig.Guest.Start();
        var carry = await resumed.Task.WaitAsync(TimeSpan.FromSeconds(30));
        await carry.Wait(CancellationToken.None).WaitAsync(TimeSpan.FromSeconds(30));
        await carry.Run(null, CancellationToken.None);

        var file = await Rig.Until(() => rig.HostFiles.FirstOrDefault());
        Assert.Equal(Rig.Sha(source), Rig.Sha(file.Path));
        Assert.Single(rig.HostFiles);
        Assert.Empty(new PendingSends(rig.GuestPaths.PendingFile).Sends);
    }

    [Fact]
    public async Task AnItemQueuedAfterAGuestStoppedIsTakenOnceByTheNextRun()
    {
        await using var rig = await Rig.CreateAsync();
        await rig.PairAsync();
        await Rig.Until(() => rig.Guest.IsReachable(rig.Host.DesktopId));
        rig.Guest.Dispose();

        rig.Host.QueueText(rig.GuestId, "while nobody listened", clip: false);
        await Task.Delay(500);
        Assert.Single(rig.Host.Pending(rig.GuestId));
        rig.OpenGuest();
        rig.Guest.Start();

        var text = await Rig.Until(() => rig.GuestTexts.FirstOrDefault(), 30, "the text to arrive");
        Assert.Equal("while nobody listened", text.Text);
        await Rig.Until(() => rig.Host.Pending(rig.GuestId).Count == 0, 20, "the outbox to empty");
        Assert.Single(rig.GuestTexts);
    }

    [Fact]
    public async Task ATextSentTwiceWithTheSameIdIsStoredOnce()
    {
        await using var rig = await Rig.CreateAsync();
        await rig.PairAsync();
        string id = Protocol.NewSendId();

        await rig.Guest.SendTextAsync(rig.Host.DesktopId, "said once", CancellationToken.None, sendId: id);
        await rig.Guest.SendTextAsync(rig.Host.DesktopId, "said once", CancellationToken.None, sendId: id);
        await rig.Guest.SendLinkAsync(rig.Host.DesktopId, "https://alazy.app/send", CancellationToken.None, sendId: id + "x");
        await rig.Guest.SendLinkAsync(rig.Host.DesktopId, "https://alazy.app/send", CancellationToken.None, sendId: id + "x");

        Assert.Equal(["said once", null], rig.Host.History.Select(i => i.Text).Reverse());
        Assert.Equal(2, rig.Host.History.Count);
    }

    [Fact]
    public async Task WhatTheHostReceivedIsStillThereAfterItRestarts()
    {
        await using var rig = await Rig.CreateAsync();
        await rig.PairAsync();
        await rig.Guest.SendTextAsync(rig.Host.DesktopId, "remember me", CancellationToken.None);
        await Rig.Until(() => rig.HostTexts.FirstOrDefault());
        rig.Host.QueueText(rig.GuestId, "waiting for a restart", clip: false);

        await rig.RestartHostAsync();

        Assert.Equal("remember me", Assert.Single(rig.Host.History).Text);
        Assert.Equal("Test Guest", Assert.Single(rig.Host.Devices).Name);
        Assert.Equal("Test Guest", rig.Host.Devices[0].Name);
        Assert.Contains(rig.Host.Pending(rig.GuestId), i => i.Text == "waiting for a restart" || rig.GuestTexts.Any(t => t.Text == i.Text));
    }

    [Fact]
    public async Task AFolderThatCannotBeUsedIsReportedOnceAndTheItemStaysQueued()
    {
        await using var rig = await Rig.CreateAsync();
        string blocker = Path.Combine(rig.Root, "a file");
        Directory.CreateDirectory(rig.Root);
        File.WriteAllText(blocker, "not a folder");
        rig.GuestRoot = Path.Combine(blocker, "inside");
        rig.OpenGuest();
        rig.Guest.Dispose();
        rig.OpenGuest();
        await rig.PairAsync();
        string source = rig.MakeFile("stuck.bin", 4096);

        rig.Host.QueueFiles(rig.GuestId, [source], clip: false);

        string problem = await Rig.Until(() => rig.GuestFailures.FirstOrDefault(), 30, "the folder problem to be reported");
        Assert.Contains("receive folder", problem);
        Assert.Single(rig.Host.Pending(rig.GuestId));
        Assert.Empty(rig.GuestFiles);
        await Task.Delay(1500);
        Assert.Single(rig.GuestFailures);

        string good = Path.Combine(rig.Root, "fixed");
        rig.GuestRoot = good;
        // A C# guest reads its folder from the settings it was made with.
        new SendSettings(rig.GuestPaths).ReceiveRoot = good;
        rig.Guest.Dispose();
        rig.OpenGuest();
        rig.Guest.Start();
        var file = await Rig.Until(() => rig.GuestFiles.FirstOrDefault(), 30, "the file to arrive once the folder works");
        Assert.StartsWith(good, file.Path, StringComparison.OrdinalIgnoreCase);
        Assert.Equal(Rig.Sha(source), Rig.Sha(file.Path));
    }

    [Fact]
    public async Task AHostThatMovedIsFoundAgainThroughItsAnnouncement()
    {
        await using var rig = await Rig.CreateAsync();
        await rig.PairAsync();
        await Rig.Until(() => rig.Guest.IsReachable(rig.Host.DesktopId));
        await rig.Host.StopAsync();
        int port = rig.Host.Start(0);
        Assert.NotEqual(rig.Port, port);
        rig.Guest.Announced = (id, _) => Task.FromResult<NearbyHost?>(new NearbyHost(id, "Test PC", ["127.0.0.1"], port));

        rig.Host.QueueText(rig.GuestId, "after the move", clip: false);

        await Rig.Until(() => rig.GuestTexts.FirstOrDefault(), 40, "the text to arrive at the new port");
        Assert.Equal(port, rig.Guest.FindHost(rig.Host.DesktopId)!.Port);
    }

    [Fact]
    public async Task AGuestTheHostForgotIsDroppedWhenItAsksAgain()
    {
        await using var rig = await Rig.CreateAsync();
        await rig.PairAsync();
        rig.Host.RemoveDevice(rig.GuestId);
        await Rig.Until(() => rig.Host.Devices.Count == 0, 20, "the host to drop the guest");
        rig.Guest.Dispose();

        rig.OpenGuest();
        rig.Guest.Start();

        Assert.Equal("Test PC", await Rig.Until(() => rig.Forgotten.FirstOrDefault(), 30, "the host to be dropped"));
        Assert.Null(rig.Guest.FindHost(rig.Host.DesktopId));
    }

    /// <summary>Signs with the real key, except for the first signature, which fails as a key that went away would.</summary>
    private sealed class FailsOnce(SendSigner real) : SendSigner
    {
        private int _calls;

        public byte[] Sign(byte[] message) =>
            Interlocked.Increment(ref _calls) == 1 ? throw new SendFailure.Invalid("the key is not there just now") : real.Sign(message);
    }

    [Fact]
    public async Task ASignatureThatFailsEndsOnlyThatConnection()
    {
        var certificate = Rig.TestCertificate;
        var signer = new FailsOnce(new CertificateSigner(certificate.GetECDsaPrivateKey()!));
        await using var rig = await Rig.CreateWithIdentityAsync(SendIdentity.FromSigner(certificate.RawData, signer));
        rig.Host.ApprovePairing = (_, _, _) => Task.FromResult(true);
        var offer = rig.Host.OpenPairing(["127.0.0.1"]);
        rig.Guest.Start();

        await Assert.ThrowsAnyAsync<Exception>(() => rig.Guest.PairWithLinkAsync(PairingUri.Parse(offer.Text), _ => { }, CancellationToken.None));
        var kept = await rig.Guest.PairWithLinkAsync(PairingUri.Parse(offer.Text), _ => { }, CancellationToken.None);

        Assert.Equal(rig.Host.DesktopId, kept.Id);
        Assert.Single(rig.Host.Devices);
    }

    private static byte[] ServedCertificate(int port)
    {
        using var client = new System.Net.Sockets.TcpClient("127.0.0.1", port);
        using var tls = new System.Net.Security.SslStream(client.GetStream(), false, (_, _, _, _) => true);
        tls.AuthenticateAsClient("test");
        return tls.RemoteCertificate!.GetRawCertData();
    }

    [Fact]
    public async Task ARenewedCertificateOfTheSameKeyIsServedFromThenOn()
    {
        await using var rig = await Rig.CreateAsync();
        var original = Rig.TestCertificate;
        using var key = original.GetECDsaPrivateKey()!;
        var request = new CertificateRequest("CN=renewed", key, HashAlgorithmName.SHA256);
        using var renewed = request.CreateSelfSigned(DateTimeOffset.UtcNow.AddDays(-1), DateTimeOffset.UtcNow.AddDays(900));
        Assert.Equal(original.RawData, ServedCertificate(rig.Port));

        rig.Host.ReplaceCertificate(renewed);

        Assert.Equal(renewed.RawData, ServedCertificate(rig.Port));
        using var other = new ECDsaCng(256);
        var foreign = new CertificateRequest("CN=other", other, HashAlgorithmName.SHA256).CreateSelfSigned(DateTimeOffset.UtcNow.AddDays(-1), DateTimeOffset.UtcNow.AddDays(9));
        Assert.Throws<CertificateKeyChangedException>(() => rig.Host.ReplaceCertificate(foreign));
        Assert.Equal(renewed.RawData, ServedCertificate(rig.Port));
    }

    [Fact]
    public void AKeyThatIsGoneIsFoundWhenTheHostOpensNotAtTheFirstPhone()
    {
        var cng = CngKey.Create(CngAlgorithm.ECDsaP256, "LazySendTest-" + Guid.NewGuid().ToString("N"),
                                new CngKeyCreationParameters { ExportPolicy = CngExportPolicies.None });
        using var key = new ECDsaCng(cng);
        var request = new CertificateRequest("CN=gone", key, HashAlgorithmName.SHA256);
        using var certificate = request.CreateSelfSigned(DateTimeOffset.UtcNow.AddDays(-1), DateTimeOffset.UtcNow.AddDays(30));
        using (RustIdentity.From(certificate)) { }

        cng.Delete();

        var failure = Assert.Throws<IOException>(() => RustIdentity.From(certificate));
        Assert.Contains("phone link key", failure.Message);
    }

    [Fact]
    public void TheRustCoresFailuresArePutTheWayTheAppAlreadyWordsThem()
    {
        var full = Assert.IsType<LinkException>(Failures.ToException(new SendFailure.DiskFull("no room")));
        Assert.Equal((507, ErrorCode.DiskFull, "no room"), (full.Status, full.Code, full.Message));
        var refused = Assert.IsType<LinkException>(Failures.ToException(new SendFailure.Refused(409, ErrorCode.OffsetMismatch, "go on from 5", 5)));
        Assert.Equal(5, refused.Offset);
        Assert.IsType<IOException>(Failures.ToException(new SendFailure.FolderUnusable("not there")));
        Assert.IsType<IOException>(Failures.ToException(new SendFailure.Network("reset")));
        Assert.True(Failures.IsCancelled(new SendFailure.Network("cancelled")));
        Assert.False(Failures.IsCancelled(new SendFailure.Network("reset")));
    }

    [Fact]
    public async Task AFileGoesToTheFolderTheHostWasMovedTo()
    {
        await using var rig = await Rig.CreateAsync();
        await rig.PairAsync();
        string moved = Path.Combine(rig.Root, "moved");
        string source = rig.MakeFile("after-the-move.bin", 70_000);

        rig.Host.ReceiveRoot = moved;
        await rig.Guest.SendFileAsync(rig.Host.DesktopId, source, null, CancellationToken.None);

        var file = await Rig.Until(() => rig.HostFiles.FirstOrDefault());
        Assert.StartsWith(moved, file.Path, StringComparison.OrdinalIgnoreCase);
        Assert.Equal(Rig.Sha(source), Rig.Sha(file.Path));
        Assert.Equal(moved, new SendSettings(rig.HostPaths).ReceiveRoot);
    }

    [Fact]
    public async Task RemovingAPhoneOnTheComputerClearsWhatWaitsForIt()
    {
        await using var rig = await Rig.CreateAsync();
        await rig.PairAsync();
        rig.Guest.Dispose();
        rig.Host.QueueText(rig.GuestId, "waiting", clip: false);
        Assert.Single(rig.Host.Pending(rig.GuestId));

        rig.Host.RemoveDevice(rig.GuestId);

        await Rig.Until(() => rig.Host.Devices.Count == 0 && rig.Host.Pending(rig.GuestId).Count == 0, 20, "the phone and what waited for it to go");
    }

    [Fact]
    public async Task AFileTheHostReceivedIsMarkedAsComingFromTheInternet()
    {
        await using var rig = await Rig.CreateAsync();
        await rig.PairAsync();
        string source = rig.MakeFile("downloaded.bin", 4096);

        await rig.Guest.SendFileAsync(rig.Host.DesktopId, source, null, CancellationToken.None);
        var received = await Rig.Until(() => rig.HostFiles.FirstOrDefault());
        rig.Host.QueueFiles(rig.GuestId, [source], clip: false);
        var taken = await Rig.Until(() => rig.GuestFiles.FirstOrDefault());

        Assert.Contains("ZoneId=3", File.ReadAllText(received.Path + ":Zone.Identifier"));
        Assert.Contains("ZoneId=3", File.ReadAllText(taken.Path + ":Zone.Identifier"));
    }

    [Fact]
    public async Task AKeyThatCannotBeReadOnThisAccountIsNotTakenForAForgottenHost()
    {
        await using var rig = await Rig.CreateAsync();
        var kept = await rig.PairAsync();
        rig.Guest.Dispose();
        string hosts = Path.Combine(rig.GuestPaths.Settings, "hosts.json");
        File.WriteAllText(hosts, System.Text.RegularExpressions.Regex.Replace(File.ReadAllText(hosts), "\"protectedSecret\": \"[^\"]*\"", "\"protectedSecret\": \"AAAA\""));
        rig.OpenGuest();

        var failure = await Assert.ThrowsAsync<LinkException>(() => rig.Guest.SendTextAsync(kept.Id, "hello", CancellationToken.None));

        Assert.Equal(0, failure.Status);
        Assert.Contains("cannot be read", failure.Message);
        Assert.NotNull(rig.Guest.FindHost(kept.Id));
    }

    [Fact]
    public async Task ADamagedListOfUnfinishedSendsIsKeptAsideAndStartGoesOn()
    {
        await using var rig = await Rig.CreateAsync();
        var kept = await rig.PairAsync();
        rig.Guest.Dispose();
        Directory.CreateDirectory(rig.GuestPaths.State);
        File.WriteAllText(rig.GuestPaths.PendingFile, "this is not json");
        rig.OpenGuest();

        rig.Guest.Start();

        Assert.True(rig.Guest.PendingListDamaged);
        Assert.True(File.Exists(rig.GuestPaths.PendingFile + ".bad"));
        Assert.Empty(rig.Guest.WaitingPaths);
        await Rig.Until(() => rig.Guest.IsReachable(kept.Id));
    }

    private async Task<(Rig Rig, string HostId, string Path)> WithAnUnfinishedSendAsync(Rig rig, long size)
    {
        var kept = await rig.PairAsync();
        rig.Guest.Dispose();
        string path = rig.MakeFile("left-over.bin", size);
        var info = new FileInfo(path);
        new PendingSends(rig.GuestPaths.PendingFile).Add(new PendingSend(kept.Id, Protocol.NewSendId(), path, info.Length, info.LastWriteTimeUtc, Rig.Sha(path)));
        rig.OpenGuest();
        return (rig, kept.Id, path);
    }

    [Fact]
    public async Task AnUnfinishedSendWaitsForTheHostAndCancellingItsWaitLeavesTheEntryUntilItIsDropped()
    {
        await using var rig = await Rig.CreateAsync();
        var (_, hostId, path) = await WithAnUnfinishedSendAsync(rig, 3000);
        await rig.Host.StopAsync();
        var resumed = new TaskCompletionSource<ResumedSend>(TaskCreationOptions.RunContinuationsAsynchronously);
        rig.Guest.SendResumed += (_, send) => resumed.TrySetResult(send);

        rig.Guest.Start();
        var carry = await resumed.Task.WaitAsync(TimeSpan.FromSeconds(20));
        Assert.Equal([path], rig.Guest.WaitingPaths);
        using var stop = new CancellationTokenSource(TimeSpan.FromMilliseconds(500));
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => carry.Wait(stop.Token));

        Assert.Single(new PendingSends(rig.GuestPaths.PendingFile).Sends);
        carry.Drop();
        Assert.Empty(new PendingSends(rig.GuestPaths.PendingFile).Sends);
        Assert.Equal(hostId, carry.Send.HostId);
    }

    [Fact]
    public async Task AFileThatChangedSinceItWasLeftUnfinishedIsDroppedAndFails()
    {
        await using var rig = await Rig.CreateAsync();
        var (_, _, path) = await WithAnUnfinishedSendAsync(rig, 3000);
        File.AppendAllText(path, "more");
        var resumed = new TaskCompletionSource<ResumedSend>(TaskCreationOptions.RunContinuationsAsynchronously);
        rig.Guest.SendResumed += (_, send) => resumed.TrySetResult(send);
        rig.Guest.Start();
        var carry = await resumed.Task.WaitAsync(TimeSpan.FromSeconds(20));
        await carry.Wait(CancellationToken.None).WaitAsync(TimeSpan.FromSeconds(20));

        var failure = await Assert.ThrowsAsync<IOException>(() => carry.Run(null, CancellationToken.None));

        Assert.Contains("changed", failure.Message);
        Assert.Empty(new PendingSends(rig.GuestPaths.PendingFile).Sends);
        Assert.Empty(rig.HostFiles);
    }

    [Fact]
    public async Task PairingAgainKeepsOneEntryAndTheNewSecretKeepsWorking()
    {
        await using var rig = await Rig.CreateAsync();
        var first = await rig.PairAsync();
        await rig.Guest.SendTextAsync(first.Id, "before", CancellationToken.None);

        var second = await rig.PairAsync();
        await rig.Guest.SendTextAsync(second.Id, "after", CancellationToken.None);

        Assert.Equal(first.Id, second.Id);
        Assert.Single(rig.Guest.Hosts);
        Assert.Single(rig.Host.Devices);
        await Rig.Until(() => rig.HostTexts.Count >= 2 ? rig.HostTexts.ToArray() : null);
        await Rig.Until(() => rig.Guest.IsReachable(second.Id));
        rig.Host.QueueText(rig.GuestId, "still watching", clip: false);
        await Rig.Until(() => rig.GuestTexts.FirstOrDefault(), 30, "the guest to keep taking what the host queues");
    }
}

public class LinkStartGuardTests
{
    [Fact]
    public void ACoreFailureOutsideTheNamedOnesIsAnIOExceptionTheAppCanReport()
    {
        var failure = Assert.Throws<IOException>(() => RustLinks.Guard<int>(() => throw new InternalException("the core broke")));

        Assert.Contains("the core broke", failure.Message);
        Assert.IsType<InternalException>(failure.InnerException);
    }

    [Fact]
    public void WhatTheCallReturnsComesBack()
    {
        Assert.Equal(7, RustLinks.Guard(() => 7));
    }
}

public class DisposeTests
{
    [Fact]
    public async Task ClosingTheHostTwiceIsHarmless()
    {
        await using var rig = await Rig.CreateAsync();
        await rig.PairAsync();

        await rig.Host.DisposeAsync();
        await rig.Host.DisposeAsync();
        rig.Guest.Dispose();
        rig.Guest.Dispose();
    }
}
