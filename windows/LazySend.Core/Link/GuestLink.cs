namespace LazySend.Core;

/// <summary>
/// This computer as a guest of other computers, as the app uses it: pairing with them, sending to them and taking what they
/// queue. <see cref="CsGuestLink"/> is the C# core, LazySend.RustCore's RustGuestLink the Rust one. Events may come from any thread.
/// </summary>
public interface IGuestLink : IDisposable
{
    IReadOnlyList<GuestHost> Hosts { get; }
    GuestHost? FindHost(string id);
    event EventHandler? HostsChanged;

    /// <summary>The host with this id as it announces itself on the network now; asked when none of the kept addresses answers.</summary>
    Func<string, CancellationToken, Task<NearbyHost?>>? Announced { set; }

    event EventHandler<ReceivedItem>? TextReceived;
    event EventHandler<ReceivedFile>? FileReceived;

    /// <summary>An item could not be stored and was dropped from the host's queue; the argument says what and why.</summary>
    event EventHandler<string>? Failed;

    /// <summary>A host that no longer knows this computer was dropped; the argument is its name.</summary>
    event EventHandler<string>? Forgotten;

    event EventHandler<(string HostId, bool Reachable)>? ReachabilityChanged;

    /// <summary>A file left unfinished by an earlier run of the app is carrying on.</summary>
    event EventHandler<ResumedSend>? SendResumed;

    bool PendingListDamaged { get; }

    /// <summary>The files of sends that are not finished, so nothing that still needs one deletes it.</summary>
    IReadOnlyList<string> WaitingPaths { get; }

    bool IsReachable(string hostId);

    /// <summary>Whether a gallery file from the host is coming in now.</summary>
    bool IsReceivingGallery(string hostId);

    /// <summary>Starts taking what the paired hosts queue, and does so for each one paired later.</summary>
    void Start();

    Task<GuestHost> PairWithLinkAsync(PairingUri link, Action<string> showMatch, CancellationToken cancellation);

    Task<GuestHost> PairWithCodeAsync(NearbyHost host, string code, Func<string, Task<bool>> confirm, CancellationToken cancellation);

    Task SendTextAsync(string hostId, string text, CancellationToken cancellation, bool clip = false);
    Task SendLinkAsync(string hostId, string url, CancellationToken cancellation, bool clip = false);
    Task SendFileAsync(string hostId, string path, IProgress<long>? progress, CancellationToken cancellation, bool clip = false);

    /// <summary>Tells the host to forget this computer (when it answers) and drops it here either way.</summary>
    Task ForgetAsync(string hostId);
}

/// <summary>The C# core as an <see cref="IGuestLink"/>.</summary>
public sealed class CsGuestLink : IGuestLink
{
    public CsGuestLink(GuestService guest)
    {
        Service = guest;
        guest.Hosts.Changed += (_, _) => HostsChanged?.Invoke(this, EventArgs.Empty);
        guest.Receiver.TextReceived += (_, item) => TextReceived?.Invoke(this, item);
        guest.Receiver.FileReceived += (_, file) => FileReceived?.Invoke(this, file);
        guest.Receiver.Failed += (_, text) => Failed?.Invoke(this, text);
        guest.Forgotten += (_, name) => Forgotten?.Invoke(this, name);
        guest.ReachabilityChanged += (_, change) => ReachabilityChanged?.Invoke(this, change);
        guest.SendResumed += (_, resumed) => SendResumed?.Invoke(this, resumed);
    }

    public GuestService Service { get; }

    public IReadOnlyList<GuestHost> Hosts => Service.Hosts.Hosts;
    public GuestHost? FindHost(string id) => Service.Hosts.Find(id);
    public Func<string, CancellationToken, Task<NearbyHost?>>? Announced { set => Service.Connector.Announced = value; }

    public event EventHandler? HostsChanged;
    public event EventHandler<ReceivedItem>? TextReceived;
    public event EventHandler<ReceivedFile>? FileReceived;
    public event EventHandler<string>? Failed;
    public event EventHandler<string>? Forgotten;
    public event EventHandler<(string HostId, bool Reachable)>? ReachabilityChanged;
    public event EventHandler<ResumedSend>? SendResumed;

    public bool PendingListDamaged => Service.PendingListDamaged;
    public IReadOnlyList<string> WaitingPaths => Service.WaitingPaths;
    public bool IsReachable(string hostId) => Service.IsReachable(hostId);
    public bool IsReceivingGallery(string hostId) => Service.Receiver.IsReceivingGallery(hostId);
    public void Start() => Service.Start();

    public Task<GuestHost> PairWithLinkAsync(PairingUri link, Action<string> showMatch, CancellationToken cancellation) =>
        Service.PairWithLinkAsync(link, showMatch, cancellation);

    public Task<GuestHost> PairWithCodeAsync(NearbyHost host, string code, Func<string, Task<bool>> confirm, CancellationToken cancellation) =>
        Service.PairWithCodeAsync(host, code, confirm, cancellation);

    public Task SendTextAsync(string hostId, string text, CancellationToken cancellation, bool clip = false) => Service.SendTextAsync(hostId, text, cancellation, clip);
    public Task SendLinkAsync(string hostId, string url, CancellationToken cancellation, bool clip = false) => Service.SendLinkAsync(hostId, url, cancellation, clip);
    public Task SendFileAsync(string hostId, string path, IProgress<long>? progress, CancellationToken cancellation, bool clip = false) =>
        Service.SendFileAsync(hostId, path, progress, cancellation, clip);

    public Task ForgetAsync(string hostId) => Service.ForgetAsync(hostId);

    public void Dispose() => Service.Dispose();
}
