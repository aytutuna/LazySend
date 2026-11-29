using System.Security.Cryptography.X509Certificates;

namespace LazySend.Core;

/// <summary>What the pairing window shows while a session is open: the code, the digits to compare and when it ends.</summary>
public sealed record PairingOffer(PairingUri Code, string Text, string ShortCodeText, string CheckCode, string MatchCode, DateTimeOffset Expires)
{
    public TimeSpan Remaining(DateTimeOffset now) => Expires > now ? Expires - now : TimeSpan.Zero;
}

/// <summary>
/// This computer's side of the phone link as the app uses it: the phones paired with it, what they sent, what waits for
/// them and the server. <see cref="CsHostLink"/> is the C# core, LazySend.RustCore's RustHostLink the Rust one.
/// Events may come from any thread.
/// </summary>
public interface IHostLink : IAsyncDisposable
{
    string DesktopId { get; }

    /// <summary>The name phones see.</summary>
    string DesktopName { get; }

    /// <summary>Starts listening on <paramref name="port"/>, or another free one; returns the port. Throws <see cref="System.Net.Sockets.SocketException"/> when none can be used.</summary>
    int Start(int port);

    Task StopAsync();

    /// <summary>Takes a renewed certificate into use (same key, so phones keep trusting it). Throws <see cref="CertificateKeyChangedException"/> for one on a new key.</summary>
    void ReplaceCertificate(X509Certificate2 certificate);

    /// <summary>Opens a pairing session, replacing any open one; the server must be running.</summary>
    PairingOffer OpenPairing(IReadOnlyList<string>? addresses = null);

    /// <summary>The open session's code with the addresses as they are now; null when none is open (closed, used or expired).</summary>
    PairingOffer? CurrentPairing(IReadOnlyList<string>? addresses = null);

    void ClosePairing();

    /// <summary>Phones that presented a valid code and wait for the user's answer.</summary>
    int AwaitingApproval { get; }

    /// <summary>
    /// Asked when a phone presented a valid code: its request, the six digits both screens show and a token that is
    /// cancelled when the question is over unanswered (timeout, phone hung up), so the dialog can close.
    /// </summary>
    Func<PairRequest, string, CancellationToken, Task<bool>> ApprovePairing { set; }

    event EventHandler<PairedDevice>? DevicePaired;
    event EventHandler<ReceivedItem>? TextReceived;
    event EventHandler<ReceivedFile>? FileReceived;

    IReadOnlyList<PairedDevice> Devices { get; }
    event EventHandler? DevicesChanged;
    void RemoveDevice(string id);

    /// <summary>The texts and links received, newest first.</summary>
    IReadOnlyList<ReceivedItem> History { get; }

    /// <summary>Throws <see cref="ArgumentException"/> for text that is empty or too long and <see cref="InvalidOperationException"/> when the phone has too many items waiting.</summary>
    OutboxItem QueueText(string deviceId, string text, bool clip);

    /// <summary>Throws as <see cref="QueueText"/> does.</summary>
    OutboxItem QueueLink(string deviceId, string url, bool clip);

    /// <summary>Queues the files that exist, as many as fit.</summary>
    IReadOnlyList<OutboxItem> QueueFiles(string deviceId, IReadOnlyList<string> paths, bool clip);

    IReadOnlyList<OutboxItem> Pending(string deviceId);
    OutboxItem? FindPending(string deviceId, string id);

    /// <summary>Takes an item back out of the outbox; whether it was still there.</summary>
    bool Withdraw(string deviceId, string id);

    event EventHandler? OutboxChanged;

    /// <summary>Whether a gallery file from the phone is coming in now.</summary>
    bool IsReceivingGallery(string deviceId);

    /// <summary>The folder received files go under.</summary>
    string ReceiveRoot { get; set; }

    /// <summary>The source ids already received from each phone (the cable import notes its files here too).</summary>
    IReceivedIndex Gallery { get; }
}

/// <summary>A renewed certificate is of another key than the one the host serves; phones that pinned the old key would not trust it.</summary>
public sealed class CertificateKeyChangedException() : IOException("The renewed certificate is made on a new key.");

/// <summary>The C# core as an <see cref="IHostLink"/>.</summary>
public sealed class CsHostLink : IHostLink
{
    public CsHostLink(LinkService service)
    {
        Service = service;
        service.Devices.Changed += (_, _) => DevicesChanged?.Invoke(this, EventArgs.Empty);
        service.Outbox.Changed += (_, _) => OutboxChanged?.Invoke(this, EventArgs.Empty);
        service.Router.DevicePaired += (_, device) => DevicePaired?.Invoke(this, device);
        service.Router.TextReceived += (_, item) => TextReceived?.Invoke(this, item);
        service.Inbox.FileReceived += (_, file) => FileReceived?.Invoke(this, file);
    }

    public LinkService Service { get; }

    public string DesktopId => Service.Devices.DesktopId;
    public string DesktopName => Service.Router.DesktopName();
    public int Start(int port) => Service.Start(port);
    public Task StopAsync() => Service.StopAsync();
    public void ReplaceCertificate(X509Certificate2 certificate) => Service.ReplaceCertificate(certificate);

    public PairingOffer OpenPairing(IReadOnlyList<string>? addresses = null) => OfferOf(Service.OpenPairing(addresses))!;

    public PairingOffer? CurrentPairing(IReadOnlyList<string>? addresses = null) => OfferOf(Service.PairingCode(addresses));

    private PairingOffer? OfferOf(PairingUri? code)
    {
        if (code is null || Service.Pairing is not { } session) return null;
        byte[] fingerprint = code.FingerprintBytes ?? [];
        return new PairingOffer(code, code.Format(), session.ShortCodeText, SpkiFingerprint.CheckCode(fingerprint),
                                SpkiFingerprint.MatchCode(fingerprint, session.ShortCode), session.Expires);
    }

    public void ClosePairing() => Service.ClosePairing();
    public int AwaitingApproval => Service.Router.AwaitingApproval;
    public Func<PairRequest, string, CancellationToken, Task<bool>> ApprovePairing { set => Service.Router.ApprovePairing = value; }

    public event EventHandler<PairedDevice>? DevicePaired;
    public event EventHandler<ReceivedItem>? TextReceived;
    public event EventHandler<ReceivedFile>? FileReceived;
    public event EventHandler? DevicesChanged;
    public event EventHandler? OutboxChanged;

    public IReadOnlyList<PairedDevice> Devices => Service.Devices.Devices;
    public void RemoveDevice(string id) => Service.Devices.Remove(id);
    public IReadOnlyList<ReceivedItem> History => Service.History.Items;
    public OutboxItem QueueText(string deviceId, string text, bool clip) => Service.Outbox.QueueText(deviceId, text, clip);
    public OutboxItem QueueLink(string deviceId, string url, bool clip) => Service.Outbox.QueueLink(deviceId, url, clip);
    public IReadOnlyList<OutboxItem> QueueFiles(string deviceId, IReadOnlyList<string> paths, bool clip) => Service.Outbox.QueueFiles(deviceId, paths, clip);
    public IReadOnlyList<OutboxItem> Pending(string deviceId) => Service.Outbox.Pending(deviceId);
    public OutboxItem? FindPending(string deviceId, string id) => Service.Outbox.Find(deviceId, id);
    public bool Withdraw(string deviceId, string id) => Service.Outbox.Acknowledge(deviceId, id);
    public bool IsReceivingGallery(string deviceId) => Service.Inbox.InProgress.Any(f => f.DeviceId == deviceId && f.SourceId is not null);

    public string ReceiveRoot
    {
        get => Service.Settings.ReceiveRoot;
        set => Service.Settings.ReceiveRoot = value;
    }

    public IReceivedIndex Gallery => Service.Gallery;

    public ValueTask DisposeAsync() => Service.DisposeAsync();
}
