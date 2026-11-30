using System.Security.Cryptography.X509Certificates;
using LazySend.Core;
using uniffi.lazy_link_ffi;
using LinkException = LazySend.Core.LinkException;

namespace LazySend.RustCore;

/// <summary>
/// The host side of the link: the phones paired with this computer, what they sent, what waits for them and the server, over the
/// Rust core. Its state is in <see cref="SendPaths.RustDirectory"/>; the receive folder is the app's setting. Calls into the core that
/// wait run on the thread pool, so the UI thread that asks never waits on a continuation that wants it.
/// </summary>
public sealed class RustHostLink : IAsyncDisposable
{
    private static readonly TimeSpan OutboxPoll = TimeSpan.FromSeconds(1);

    private readonly SendSettings _settings;
    private readonly ReceivedHistory _guestHistory;
    private readonly SendIdentity _identity;
    private readonly object _gate = new();
    private readonly Dictionary<string, CancellationTokenSource> _approvals = [];
    private SendHost _host = null!;
    private Func<PairRequest, string, CancellationToken, Task<bool>> _approver = (_, _, _) => Task.FromResult(false);
    private DateTimeOffset _pairingExpires;
    private HashSet<string> _waiting = [];
    private Timer? _watch;
    private bool _disposed;

    private RustHostLink(SendPaths paths, ReceivedHistory guestHistory, string name, SendIdentity identity)
    {
        _settings = new SendSettings(paths);
        _guestHistory = guestHistory;
        _identity = identity;
        DesktopName = name;
        Gallery = new IndexOf(this);
    }

    /// <summary>Opens the host on the Rust state in <paramref name="paths"/>; <paramref name="guestHistory"/> holds what this computer received as a guest.</summary>
    public static RustHostLink Open(SendPaths paths, ReceivedHistory guestHistory, string name, X509Certificate2 certificate) =>
        Open(paths, guestHistory, name, certificate, new WindowsPlatform());

    internal static RustHostLink Open(SendPaths paths, ReceivedHistory guestHistory, string name, X509Certificate2 certificate, SendPlatform platform) =>
        Open(paths, guestHistory, name, RustIdentity.From(certificate), platform);

    internal static RustHostLink Open(SendPaths paths, ReceivedHistory guestHistory, string name, SendIdentity identity, SendPlatform platform)
    {
        var link = new RustHostLink(paths, guestHistory, name, identity);
        var settings = new SendHostSettings(paths.RustDirectory, link._settings.ReceiveRoot, name);
        try
        {
            link._host = Task.Run(() => SendHost.Open(settings, link._identity, platform, new Events(link))).GetAwaiter().GetResult();
        }
        catch (SendFailure e)
        {
            throw Failures.ToException(e);
        }
        return link;
    }

    public string DesktopId => _host.HostId();
    public string DesktopName { get; }

    public int Start(int port)
    {
        try
        {
            int bound = Task.Run(() => _host.Start((ushort)port)).GetAwaiter().GetResult();
            _watch = new Timer(_ => Watch(), null, OutboxPoll, OutboxPoll);
            return bound;
        }
        catch (SendFailure e)
        {
            // The app words a port it cannot listen on, as it does for any other port it cannot use.
            throw new IOException(e.Message, e);
        }
    }

    public Task StopAsync() => Task.Run(() => _host.Stop());

    /// <summary>Presents the renewed certificate to the phones that connect from now on. Its key must be the one the host was opened with.</summary>
    public void ReplaceCertificate(X509Certificate2 certificate)
    {
        if (!SpkiFingerprint.Matches(_identity.Fingerprint(), SpkiFingerprint.Of(certificate))) throw new CertificateKeyChangedException();
        try
        {
            _identity.ReplaceCertificate(certificate.RawData);
        }
        catch (SendFailure e)
        {
            throw new IOException($"The renewed phone link certificate could not be taken into use: {e.Message}", e);
        }
    }

    public PairingOffer OpenPairing(IReadOnlyList<string>? addresses = null)
    {
        try
        {
            var offer = _host.OpenPairing([.. addresses ?? LocalNetworks.PairingAddresses()]);
            _pairingExpires = DateTimeOffset.UtcNow + ShortCode.Lifetime;
            return OfferOf(offer);
        }
        catch (SendFailure e)
        {
            throw Failures.ToException(e);
        }
    }

    public PairingOffer? CurrentPairing(IReadOnlyList<string>? addresses = null) =>
        _host.CurrentPairing([.. addresses ?? LocalNetworks.PairingAddresses()]) is { } offer ? OfferOf(offer) : null;

    private PairingOffer OfferOf(SendPairingOffer offer)
    {
        string code = offer.ShortCode;
        return new PairingOffer(PairingUri.Parse(offer.Link), offer.Link, $"{code[..4]}-{code[4..]}", offer.CheckCode.Replace(" ", ""),
                                offer.MatchCode.Replace(" ", ""), _pairingExpires);
    }

    public void ClosePairing() => _host.ClosePairing();

    public int AwaitingApproval => (int)_host.AwaitingApproval();

    public Func<PairRequest, string, CancellationToken, Task<bool>> ApprovePairing { set => _approver = value; }

    public event EventHandler<PairedDevice>? DevicePaired;
    public event EventHandler<ReceivedItem>? TextReceived;
    public event EventHandler<ReceivedFile>? FileReceived;
    public event EventHandler? DevicesChanged;
    public event EventHandler? OutboxChanged;

    public IReadOnlyList<PairedDevice> Devices => [.. _host.Devices().Select(Failures.Device)];

    public void RemoveDevice(string id) => _ = Task.Run(() => _host.RemoveDevice(id));

    public IReadOnlyList<ReceivedItem> History
    {
        get
        {
            var items = _host.History().Select(h => new ReceivedItem(h.Id, h.DeviceId, h.DeviceName, h.Kind, h.Text, h.Url,
                                                                      DateTimeOffset.FromUnixTimeMilliseconds(h.ReceivedMs), null, h.Clip ? true : null));
            // What this computer received as a guest, kept apart so the host's own file stays the Rust core's.
            return [.. items.Concat(_guestHistory.Items).DistinctBy(i => i.Id).OrderByDescending(i => i.Received)];
        }
    }

    public OutboxItem QueueText(string deviceId, string text, bool clip) =>
        Queue(() => _host.QueueText(deviceId, text, clip), deviceId, rejectsAsArgument: true);

    public OutboxItem QueueLink(string deviceId, string url, bool clip) =>
        Queue(() => _host.QueueLink(deviceId, url, clip), deviceId, rejectsAsArgument: true);

    public IReadOnlyList<OutboxItem> QueueFiles(string deviceId, IReadOnlyList<string> paths, bool clip)
    {
        var queued = new List<OutboxItem>();
        foreach (string path in paths)
        {
            if (!File.Exists(path)) continue;
            try
            {
                queued.Add(Queue(() => _host.QueueFile(deviceId, path, null, null, null, clip), deviceId, rejectsAsArgument: false));
            }
            catch (InvalidOperationException)
            {
                break;
            }
        }
        return queued;
    }

    /// <summary>Queues and returns the item as the outbox holds it. A full queue throws <see cref="InvalidOperationException"/>, anything else the core refuses <see cref="ArgumentException"/> when <paramref name="rejectsAsArgument"/> is set.</summary>
    private OutboxItem Queue(Func<string> queue, string deviceId, bool rejectsAsArgument)
    {
        try
        {
            string id = queue();
            var item = _host.FindPending(deviceId, id) ?? throw new InvalidOperationException("The item left the outbox before it could be read.");
            Watch();
            return Failures.Outbox(item);
        }
        catch (SendFailure.Invalid e) when (e.reason == "Full")
        {
            throw new InvalidOperationException("Too many items are waiting for that device.");
        }
        catch (SendFailure.Invalid e) when (rejectsAsArgument)
        {
            throw new System.ArgumentException(e.reason);
        }
        catch (SendFailure.Invalid e) when (e.reason == "NoFile")
        {
            throw new FileNotFoundException("The file does not exist.");
        }
        catch (SendFailure e)
        {
            throw Failures.ToException(e);
        }
    }

    public IReadOnlyList<OutboxItem> Pending(string deviceId) => [.. _host.Pending(deviceId).Select(Failures.Outbox)];

    public OutboxItem? FindPending(string deviceId, string id) => _host.FindPending(deviceId, id) is { } item ? Failures.Outbox(item) : null;

    public bool Withdraw(string deviceId, string id)
    {
        bool removed = _host.Withdraw(deviceId, id);
        Watch();
        return removed;
    }

    /// <summary>Raises <see cref="OutboxChanged"/> when what waits for the devices is not what was seen last.</summary>
    private void Watch()
    {
        if (_disposed) return;
        HashSet<string> now;
        try
        {
            now = [.. _host.Devices().SelectMany(d => _host.Pending(d.Id).Select(i => d.Id + "/" + i.Id))];
        }
        catch (ObjectDisposedException)
        {
            return;
        }
        bool changed;
        lock (_gate)
        {
            changed = !now.SetEquals(_waiting);
            _waiting = now;
        }
        if (changed) OutboxChanged?.Invoke(this, EventArgs.Empty);
    }

    public bool IsReceivingGallery(string deviceId) => _host.ReceivingGallery(deviceId);

    public string ReceiveRoot
    {
        get => _settings.ReceiveRoot;
        set
        {
            _settings.ReceiveRoot = value;
            _host.SetReceiveRoot(_settings.ReceiveRoot);
        }
    }

    public IReceivedIndex Gallery { get; }

    private sealed class IndexOf(RustHostLink link) : IReceivedIndex
    {
        public bool Contains(string deviceId, string sourceId) => link._host.GalleryContains(deviceId, sourceId);

        public void Add(string deviceId, string sourceId) => link._host.GalleryAdd(deviceId, sourceId);
    }

    // The binding's own awaits come back to the context they started on; one that is blocked on this call would never get them.
    public ValueTask DisposeAsync() => new(Task.Run(async () =>
    {
        lock (_gate)
        {
            if (_disposed) return;
            _disposed = true;
        }
        if (_watch is { } watch) await watch.DisposeAsync().ConfigureAwait(false);
        lock (_gate)
        {
            foreach (var approval in _approvals.Values) approval.Cancel();
        }
        await _host.Stop().ConfigureAwait(false);
        _host.Dispose();
        _identity.Dispose();
    }));

    /// <summary>What the core tells the app. These run on the core's own threads.</summary>
    private sealed class Events(RustHostLink link) : SendHostEvents
    {
        public async Task<bool> ApprovePairing(string guestId, string guestName, string platform, string matchCode)
        {
            var cancellation = new CancellationTokenSource();
            lock (link._gate)
            {
                if (link._approvals.Remove(guestId, out var earlier)) earlier.Cancel();
                link._approvals[guestId] = cancellation;
            }
            try
            {
                return await link._approver(new PairRequest("", guestId, guestName, platform, ""), matchCode.Replace(" ", ""), cancellation.Token).ConfigureAwait(false);
            }
            finally
            {
                lock (link._gate)
                {
                    if (link._approvals.TryGetValue(guestId, out var current) && ReferenceEquals(current, cancellation)) link._approvals.Remove(guestId);
                }
                cancellation.Dispose();
            }
        }

        // The question is over, answered or not: the dialog that asked it closes.
        public void ApprovalSettled(string guestId)
        {
            lock (link._gate)
            {
                if (link._approvals.TryGetValue(guestId, out var cancellation)) cancellation.Cancel();
            }
        }

        public void DevicePaired(SendDevice device)
        {
            link.DevicePaired?.Invoke(link, Failures.Device(device));
            link.DevicesChanged?.Invoke(link, EventArgs.Empty);
        }

        public void DeviceRemoved(SendDevice device)
        {
            link.DevicesChanged?.Invoke(link, EventArgs.Empty);
            link.Watch();
        }

        public void TextReceived(SendReceivedText item) =>
            link.TextReceived?.Invoke(link, new ReceivedItem(item.Id, item.DeviceId, item.DeviceName, item.Kind, item.Text, item.Url,
                                                              DateTimeOffset.FromUnixTimeMilliseconds(item.ReceivedMs), null, item.Clip ? true : null));

        public void FileReceived(SendReceivedFile file) =>
            link.FileReceived?.Invoke(link, new ReceivedFile(file.DeviceId, file.DeviceName, file.Path, (long)file.Size, file.SourceId, file.Clip));
    }
}
