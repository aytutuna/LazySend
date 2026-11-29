using System.Collections.Concurrent;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using LazySend.Core;
using LazySend.RustCore;
using uniffi.lazy_link_ffi;
using LinkException = LazySend.Core.LinkException;
using PairingSession = LazySend.Core.PairingSession;

namespace LazySend.RustLink.Tests;

public enum Which
{
    CSharp,
    Rust,
}

/// <summary>A host and a guest over loopback, each on the C# core or the Rust one, with a folder of their own.</summary>
internal sealed class Rig : IAsyncDisposable
{
    private sealed class Platform(Rig rig) : SendPlatform
    {
        public ulong FreeBytes(string path) => (ulong)rig.FreeBytes;
        public int LocalOffsetSeconds(long atMs) => 0;
        public string[] Addresses() => ["127.0.0.1"];
        public bool AllowPeer(string address) => true;
    }

    private static readonly Lazy<System.Security.Cryptography.X509Certificates.X509Certificate2> Certificate = new(() => SelfSignedCertificate.Create("test"));

    public static System.Security.Cryptography.X509Certificates.X509Certificate2 TestCertificate => Certificate.Value;

    /// <summary>The identity the Rust host serves; the certificate's own when none is given.</summary>
    public SendIdentity? HostIdentity;

    private readonly Which _hostCore;
    private readonly Which _guestCore;
    public readonly string Root = Path.Combine(Path.GetTempPath(), "lazysend-contract-" + Guid.NewGuid().ToString("N"));
    public readonly SendPaths HostPaths;
    public readonly SendPaths GuestPaths;
    public readonly string GuestId = Protocol.NewId();
    public long FreeBytes = long.MaxValue;
    public string? GuestRoot;
    public TimeSpan Retry = TimeSpan.FromMilliseconds(200);

    public IHostLink Host = null!;
    public IGuestLink Guest = null!;
    public int Port;

    public readonly ConcurrentQueue<ReceivedItem> HostTexts = new();
    public readonly ConcurrentQueue<ReceivedFile> HostFiles = new();
    public readonly ConcurrentQueue<ReceivedItem> GuestTexts = new();
    public readonly ConcurrentQueue<ReceivedFile> GuestFiles = new();
    public readonly ConcurrentQueue<string> GuestFailures = new();
    public readonly ConcurrentQueue<string> Forgotten = new();
    public readonly ConcurrentQueue<PairedDevice> Paired = new();
    public int OutboxChanges;

    private Rig(Which host, Which guest)
    {
        _hostCore = host;
        _guestCore = guest;
        HostPaths = new SendPaths(Path.Combine(Root, "host", "settings"), Path.Combine(Root, "host", "state"), Path.Combine(Root, "host", "received"));
        GuestPaths = new SendPaths(Path.Combine(Root, "guest", "settings"), Path.Combine(Root, "guest", "state"), Path.Combine(Root, "guest", "received"));
    }

    public static async Task<Rig> CreateAsync(Which host, Which guest)
    {
        var rig = new Rig(host, guest);
        rig.OpenHost();
        rig.OpenGuest();
        await Task.CompletedTask;
        return rig;
    }

    public void OpenHost()
    {
        if (_hostCore == Which.CSharp)
        {
            var service = new LinkService(HostPaths, Certificate.Value, new LinkServerOptions(), freeSpace: _ => FreeBytes);
            service.Router.DesktopName = () => "Test PC";
            Host = new CsHostLink(service);
        }
        else
        {
            Host = RustHostLink.Open(HostPaths, new ReceivedHistory(HostPaths.GuestHistoryFile), "Test PC", HostIdentity ?? RustIdentity.From(Certificate.Value), new Platform(this));
        }
        Host.TextReceived += (_, item) => HostTexts.Enqueue(item);
        Host.FileReceived += (_, file) => HostFiles.Enqueue(file);
        Host.DevicePaired += (_, device) => Paired.Enqueue(device);
        Host.OutboxChanged += (_, _) => Interlocked.Increment(ref OutboxChanges);
        Port = Host.Start(0);
    }

    public static async Task<Rig> CreateWithIdentityAsync(Which guest, SendIdentity identity)
    {
        var rig = new Rig(Which.Rust, guest) { HostIdentity = identity };
        rig.OpenHost();
        rig.OpenGuest();
        await Task.CompletedTask;
        return rig;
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
        if (_guestCore == Which.CSharp)
        {
            var service = new GuestService(hosts, new ReceivedHistory(GuestPaths.HistoryFile), settings, pending, GuestId, "Test Guest", "1.0");
            Guest = new CsGuestLink(service);
        }
        else
        {
            Guest = new RustGuestLink(hosts, pending, new ReceivedHistory(GuestPaths.GuestHistoryFile), () => [], () => GuestRoot ?? settings.ReceiveRoot,
                                      GuestPaths.GuestIndexDirectory, GuestId, "Test Guest", "1.0") { FirstRetry = Retry };
        }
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

    public string ReceivedBy(IReadOnlyList<ReceivedFile> files) => files.Single().Path;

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

/// <summary>
/// The same scenarios on each pairing of cores: what the app sees of the link must not depend on which core runs it.
/// </summary>
public class LinkContractTests
{
    public static IEnumerable<object[]> Cores =>
    [
        [Which.CSharp, Which.CSharp],
        [Which.Rust, Which.Rust],
        [Which.Rust, Which.CSharp],
        [Which.CSharp, Which.Rust],
    ];

    public static IEnumerable<object[]> Guests => [[Which.CSharp], [Which.Rust]];

    public static IEnumerable<object[]> Hosts => [[Which.CSharp], [Which.Rust]];

    [Theory]
    [MemberData(nameof(Cores))]
    public async Task APairingByTheCodeInTheQrIsAskedAboutAndKept(Which host, Which guest)
    {
        await using var rig = await Rig.CreateAsync(host, guest);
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

    [Theory]
    [MemberData(nameof(Cores))]
    public async Task APairingByTheShortCodeShowsTheDigitsBeforeTheCodeIsSent(Which host, Which guest)
    {
        await using var rig = await Rig.CreateAsync(host, guest);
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

    [Theory]
    [MemberData(nameof(Cores))]
    public async Task ADigitMismatchOrADeclinePairsNothing(Which host, Which guest)
    {
        await using var rig = await Rig.CreateAsync(host, guest);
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

    // The C# server cancels the question only when its 120 seconds are over; the Rust host also does when the phone hangs up.
    [Fact]
    public async Task TheApprovalDialogIsToldAtOnceWhenThePhoneHangsUp()
    {
        await using var rig = await Rig.CreateAsync(Which.Rust, Which.CSharp);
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
        using var client = new LinkClient("127.0.0.1", rig.Port, offer.Code.FingerprintBytes, null);
        using var hangUp = new CancellationTokenSource();
        var pairing = client.PairAsync(offer.Code.Token, Protocol.NewId(), "Hurried Phone", "ios", "1.0", hangUp.Token);

        Assert.Equal("Hurried Phone", await asked.Task.WaitAsync(TimeSpan.FromSeconds(20)));
        Assert.Equal(1, rig.Host.AwaitingApproval);
        hangUp.Cancel();

        Assert.True(await closed.Task.WaitAsync(TimeSpan.FromSeconds(20)));
        await Assert.ThrowsAnyAsync<Exception>(() => pairing);
        await Rig.Until(() => rig.Host.AwaitingApproval == 0, 20, "the count of waiting phones to fall");
        Assert.Empty(rig.Host.Devices);
    }

    [Theory]
    [MemberData(nameof(Cores))]
    public async Task TextsLinksAndFilesGoFromTheGuestToTheHost(Which host, Which guest)
    {
        await using var rig = await Rig.CreateAsync(host, guest);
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

    [Theory]
    [MemberData(nameof(Cores))]
    public async Task WhatTheHostQueuesIsTakenByTheGuestAndLeavesTheOutbox(Which host, Which guest)
    {
        await using var rig = await Rig.CreateAsync(host, guest);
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

    [Theory]
    [MemberData(nameof(Hosts))]
    public async Task AnItemTakenBackOutOfTheOutboxIsGoneAndTheListSaysSo(Which host)
    {
        await using var rig = await Rig.CreateAsync(host, Which.CSharp);
        rig.Host.ApprovePairing = (_, _, _) => Task.FromResult(true);
        var offer = rig.Host.OpenPairing(["127.0.0.1"]);
        using var client = new LinkClient("127.0.0.1", rig.Port, offer.Code.FingerprintBytes, null);
        await client.PairAsync(offer.Code.Token, rig.GuestId, "Phone", "android", "1.0", CancellationToken.None);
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

    [Theory]
    [MemberData(nameof(Cores))]
    public async Task ForgettingTheHostTellsItAndDropsItHere(Which host, Which guest)
    {
        await using var rig = await Rig.CreateAsync(host, guest);
        await rig.PairAsync();
        int changes = 0;
        rig.Guest.HostsChanged += (_, _) => Interlocked.Increment(ref changes);

        await rig.Guest.ForgetAsync(rig.Host.DesktopId);

        Assert.Null(rig.Guest.FindHost(rig.Host.DesktopId));
        Assert.True(changes > 0);
        await Rig.Until(() => rig.Host.Devices.Count == 0, 20, "the host to forget this computer");
    }

    [Theory]
    [MemberData(nameof(Cores))]
    public async Task AFullDiskIsRefusedWithTheSameWords(Which host, Which guest)
    {
        await using var rig = await Rig.CreateAsync(host, guest);
        await rig.PairAsync();
        string source = rig.MakeFile("big.bin", 2 * 1024 * 1024);
        rig.FreeBytes = 1024;

        var refused = await Assert.ThrowsAsync<LinkException>(() => rig.Guest.SendFileAsync(rig.Host.DesktopId, source, null, CancellationToken.None));

        Assert.Equal(507, refused.Status);
        Assert.Equal(ErrorCode.DiskFull, refused.Code);
        Assert.Equal(LinkError.DiskFull.Message, refused.Message);
        Assert.Empty(rig.Guest.WaitingPaths);
    }

    [Theory]
    [MemberData(nameof(Guests))]
    public async Task ACancelledSendStopsWhereItIsAndLeavesNothingToResume(Which guest)
    {
        await using var rig = await Rig.CreateAsync(Which.Rust, guest);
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

    [Theory]
    [MemberData(nameof(Cores))]
    public async Task AnUnfinishedSendCarriesOnAfterTheAppIsRestarted(Which host, Which guest)
    {
        await using var rig = await Rig.CreateAsync(host, guest);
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

    [Theory]
    [MemberData(nameof(Guests))]
    public async Task AnItemQueuedAfterAGuestStoppedIsTakenOnceByTheNextRun(Which guest)
    {
        await using var rig = await Rig.CreateAsync(Which.Rust, guest);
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

    [Theory]
    [MemberData(nameof(Hosts))]
    public async Task WhatTheHostReceivedIsStillThereAfterItRestarts(Which host)
    {
        await using var rig = await Rig.CreateAsync(host, Which.Rust);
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

    [Theory]
    [MemberData(nameof(Guests))]
    public async Task AFolderThatCannotBeUsedIsReportedOnceAndTheItemStaysQueued(Which guest)
    {
        await using var rig = await Rig.CreateAsync(Which.Rust, guest);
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

    [Theory]
    [MemberData(nameof(Guests))]
    public async Task AHostThatMovedIsFoundAgainThroughItsAnnouncement(Which guest)
    {
        await using var rig = await Rig.CreateAsync(Which.Rust, guest);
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

    [Theory]
    [MemberData(nameof(Cores))]
    public async Task AGuestTheHostForgotIsDroppedWhenItAsksAgain(Which host, Which guest)
    {
        await using var rig = await Rig.CreateAsync(host, guest);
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

    [Theory]
    [MemberData(nameof(Guests))]
    public async Task ASignatureThatFailsEndsOnlyThatConnection(Which guest)
    {
        var certificate = Rig.TestCertificate;
        var signer = new FailsOnce(new CertificateSigner(certificate.GetECDsaPrivateKey()!));
        await using var rig = await Rig.CreateWithIdentityAsync(guest, SendIdentity.FromSigner(certificate.RawData, signer));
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
        await using var rig = await Rig.CreateAsync(Which.Rust, Which.CSharp);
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
}
